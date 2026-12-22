#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# demo-reset.sh: zet een demo-tenant terug naar een gouden momentopname.
#
#   demo-reset.sh golden   neem de momentopname (door een mens gestart)
#   demo-reset.sh reset    zet hem terug en laad de voorbeeldsets opnieuw
#                          (elke nacht, vanuit de CronJob)
#
# Draait in een Job in de namespace van de tenant en doet ALLES via
# `kubectl exec` in de pods die er al staan: occ in de Nextcloud-container,
# psql in de Postgres-container. Daardoor draaien occ en psql altijd in exact
# de versie die de tenant zelf draait, en heeft deze Job geen image-tag, geen
# databasewachtwoord en geen netwerkpad naar Postgres nodig. Het enige recht
# is `pods/exec` in de eigen namespace (zie templates/rbac.yaml).
#
# Wat de momentopname is, en waar hij staat:
#
#   database   een kopie van de tenant-database binnen dezelfde Postgres,
#              `<db>_demo_golden`, als template gemarkeerd en zonder
#              connecties. Terugzetten is CREATE DATABASE ... TEMPLATE: een
#              bestandskopie op de server, geen dump en geen restore.
#   bestanden  een kopie van de datamap (/var/www/html/data) naar
#              /var/www/demo-reset/golden op dezelfde PVC. /var/www/ is de
#              subPath `root` van de chart en valt buiten de codeboom die de
#              image-entrypoint bij een upgrade met rsync overschrijft.
#
# Wat NIET wordt teruggezet, met opzet:
#
#   config/       instanceid, passwordsalt en secret blijven die van de
#                 draaiende tenant. De momentopname weigert terug te zetten als
#                 de instanceid niet gelijk is aan die in de momentopname.
#   custom_apps/  de app-code is van de install-hook, net als zijn state-bestand
#                 data/.conduction-apps-state. Wat de live tenant aan apps anders
#                 heeft dan de momentopname, zet de reset na het terugzetten
#                 recht (app_plan), ook een app die na de momentopname nieuwer
#                 werd: die gaat uit en aan, zoals de install-hook het doet.
#                 Dat geldt alleen voor apps: draait de tenant een andere
#                 Nextcloud-versie dan de momentopname, dan weigert de reset
#                 (config.php houdt de nieuwe versie, de database is van de oude,
#                 en dan draait Nextcloud de core-migraties niet).
#   logs          nextcloud.log*, audit.log en conduction-apps.log blijven staan.
#
# Gedrag bij falen:
#
#   - Vóór de eerste onomkeerbare stap: onderhoudsmodus weer uit (als deze Job
#     hem aanzette), de tenant draait door zoals hij was.
#   - Ná de eerste onomkeerbare stap: onderhoudsmodus BLIJFT AAN. Een half
#     teruggezette tenant hoort niet te serveren. De momentopname zelf is niet
#     aangeraakt, dus de Job opnieuw starten maakt het af.
#   - Faalt alleen het laden van de voorbeeldsets, dan is de tenant al terug op
#     de momentopname en blijft hij in de lucht; de Job faalt wel zichtbaar.
#
# Writes: de tenant-database, de datamap en /var/www/demo-reset van de tenant
# Idempotent: ja; een herhaalde run zet opnieuw dezelfde momentopname terug
# Requires: bash, kubectl, jq, curl (alpine/k8s heeft ze alle drie)

set -euo pipefail
# Geen glob-expansie: de lijsten (EXAMPLE_SETS, LIMIT_APPS, ...) worden op
# spaties gesplitst, en een `*` zou anders bestandsnamen uit de cwd worden die
# daarna door de naamcontrole komen.
set -f

MODE="${1:-}"
case "${MODE}" in
  golden | reset) ;;
  *)
    echo "gebruik: demo-reset.sh golden|reset" >&2
    exit 2
    ;;
esac

KUBECTL="${KUBECTL:-kubectl}"
CURL="${CURL:-curl}"
WAIT_STEP="${WAIT_STEP:-5}"
CRON_WAIT_TRIES="${CRON_WAIT_TRIES:-180}"

readonly STORE="/var/www/demo-reset"
readonly DATA="/var/www/html/data"
readonly OCC="php /var/www/html/occ"

log() { printf '%s demo-reset %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${MODE}" "$*"; }
# WIPED wordt 1 bij de eerste onomkeerbare stap van een reset (en in een
# herstelrun) en daarna nooit meer 0. Tot dan eindigt elke FOUT van een reset
# op "Er is niets gewist.": daar zoekt het runbook op.
WIPED=0
die() {
  local msg="$*"
  if [ "${MODE}" = "reset" ] && [ "${WIPED}" -eq 0 ] && [[ "${msg}" != *"Er is niets gewist." ]]; then
    msg="${msg} Er is niets gewist."
  fi
  log "FOUT: ${msg}" >&2
  exit 1
}

# Een lege waarde is een fout, nooit een default. Zie docs/DEMO-RESET.md.
require() {
  local name="$1"
  [ -n "${!name:-}" ] || die "${name} is leeg. De chart hoort hem te zetten; zonder hem doet deze Job niets."
}

require POD_NAMESPACE
require TENANT_NAME
require TENANT_HOST
require CONFIRM_WIPE

# De bevestiging staat in het tenantbestand en moet de tenantnaam letterlijk
# herhalen. De validator en de chart toetsen dit ook; hier nog een keer, omdat
# dit de laatste plek is vóór het wissen.
[ "${CONFIRM_WIPE}" = "${TENANT_NAME}" ] ||
  die "confirmWipe '${CONFIRM_WIPE}' is niet de tenantnaam '${TENANT_NAME}'."

readonly NS="${POD_NAMESPACE}"
REQUESTED_BY="${REQUESTED_BY:-}"
if [ -n "${REQUESTED_BY}" ] && ! [[ "${REQUESTED_BY}" =~ ^[A-Za-z0-9._@+\ -]{1,128}$ ]]; then
  die "de annotatie demo-reset/requested-by ('${REQUESTED_BY}') bevat tekens die hier niet horen."
fi
# De momentopname komt elke nacht terug; wie hem nam, moet erin staan.
if [ "${MODE}" = "golden" ] && [ -z "${REQUESTED_BY}" ]; then
  die "geen annotatie demo-reset/requested-by op deze Job. Start de golden-Job met je naam erin (docs/DEMO-RESET.md). Er is niets veranderd."
fi
[ -z "${REQUESTED_BY}" ] || log "gestart door ${REQUESTED_BY}"
readonly STATUS_URL="${STATUS_URL:-http://nextcloud.${NS}.svc.cluster.local:8080/status.php}"
EXAMPLE_SETS="${EXAMPLE_SETS:-}"
EXAMPLE_SET_MODE="${EXAMPLE_SET_MODE:-install}"
PASSWORD_FILE="${PASSWORD_FILE:-}"
LIMIT_APPS="${LIMIT_APPS:-}"
LIMIT_EXCEPT_GROUPS="${LIMIT_EXCEPT_GROUPS:-}"

case "${EXAMPLE_SET_MODE}" in
  install | reinstall) ;;
  *) die "EXAMPLE_SET_MODE '${EXAMPLE_SET_MODE}' is onbekend; verwacht install of reinstall." ;;
esac
for set_id in ${EXAMPLE_SETS}; do
  [[ "${set_id}" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "voorbeeldset '${set_id}' heeft een ongeldige naam."
done
if [ -n "${PASSWORD_FILE}" ] && [ ! -s "${PASSWORD_FILE}" ]; then
  die "PASSWORD_FILE ${PASSWORD_FILE} is leeg of bestaat niet. Er is niets gewist."
fi
for app in ${LIMIT_APPS}; do
  [[ "${app}" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || die "app '${app}' in LIMIT_APPS is geen app-id. Er is niets gewist."
done
for group in ${LIMIT_EXCEPT_GROUPS}; do
  [[ "${group}" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || die "groep '${group}' in LIMIT_EXCEPT_GROUPS heeft een ongeldige naam. Er is niets gewist."
done
if [ -n "${LIMIT_APPS}" ] && [ -z "${LIMIT_EXCEPT_GROUPS}" ]; then
  die "LIMIT_APPS is gezet zonder LIMIT_EXCEPT_GROUPS; dan krijgt elke groep de apps en beperkt de stap niets. Er is niets gewist."
fi

# ---------------------------------------------------------------------------
# Pods en exec
# ---------------------------------------------------------------------------

# Drukt "<naam> <Ready-status>" af. Running zegt niet genoeg: een pod is dat al
# terwijl de entrypoint nog een `occ upgrade` of de install-hook draait.
one_pod() {
  local selector="$1" what="$2" out line
  local -a pods=()
  out="$("${KUBECTL}" get pods -n "${NS}" -l "${selector}" --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')"
  while IFS= read -r line; do
    [ -n "${line// /}" ] && pods+=("${line}")
  done <<<"${out}"
  [ "${#pods[@]}" -eq 1 ] ||
    die "verwacht precies één draaiende ${what}-pod in ${NS}, gevonden: ${#pods[@]} (${pods[*]:-geen})."
  printf '%s' "${pods[0]}"
}

# bash draait als PID 1 in de Job-pod. Zonder handler negeert hij SIGTERM
# (deadline, eviction, drain), en een trap draait pas als het lopende commando
# klaar is. Daarom lopen de exec-aanroepen op de achtergrond met `wait`: die
# breekt een trap wel af, zodat on_exit de onderhoudsmodus nog uitzet.
CHILD=""
interruptible() {
  local rc=0
  "$@" <&0 &
  CHILD=$!
  wait "${CHILD}" || rc=$?
  CHILD=""
  return "${rc}"
}

nc() { interruptible "${KUBECTL}" exec -n "${NS}" "${NC_POD}" -c nextcloud -- "$@"; }
nc_in() { interruptible "${KUBECTL}" exec -i -n "${NS}" "${NC_POD}" -c nextcloud -- "$@"; }

# occ als www-data, op dezelfde manier als de entrypoint van de image het doet
# (`su -p` houdt de omgeving van de container, dus ook REDIS_HOST en de S3-env).
# Alleen vaste woorden en gevalideerde set-namen komen hier doorheen.
occ() { nc su -p www-data -s /bin/sh -c "${OCC} $*"; }

pg() { interruptible "${KUBECTL}" exec -n "${NS}" "${PG_POD}" -c postgresql -- "$@"; }

# Eén SQL-statement als de postgres-superuser, via 127.0.0.1 in de pod zelf.
# Het wachtwoord leest de pod uit zijn eigen secret-bestand (Bitnami
# usePasswordFiles) of env; het komt nooit in deze Job.
sql() { sql_in postgres "$1"; }

sql_in() { # <database> <statement>
  # shellcheck disable=SC2016 # $-variabelen horen in de Postgres-pod uitgewerkt te worden
  pg sh -c 'PGPASSWORD="${POSTGRES_POSTGRES_PASSWORD:-$(cat "${POSTGRES_POSTGRES_PASSWORD_FILE}")}" exec psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U postgres -d "$1" -At -c "$2"' sql "$1" "$2"
}

db_exists() { [ "$(sql "SELECT 1 FROM pg_database WHERE datname = '$1'")" = "1" ]; }

terminate() {
  sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '$1' AND pid <> pg_backend_pid()" >/dev/null
}

# CREATE DATABASE ... TEMPLATE en RENAME weigeren zolang er nog een connectie
# op de bron staat. In onderhoudsmodus komen er geen nieuwe bij, maar een
# lopend verzoek kan net nog bezig zijn: kort opnieuw proberen.
with_retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" && return 0
    log "nog connecties op de database, poging ${i} van 5"
    sleep "${WAIT_STEP}"
  done
  return 1
}

# STRATEGY FILE_COPY (Postgres 15+; de vloot draait 16): een bestandskopie met
# een checkpoint, in plaats van de hele database nog eens door de WAL te
# schrijven. Dat scheelt een piek op de 8Gi-PVC van Postgres.
clone_db() { # <bron> <doel> [eigenaar]
  terminate "$1"
  sql "CREATE DATABASE \"$2\" TEMPLATE \"$1\" STRATEGY FILE_COPY${3:+ OWNER \"$3\"}"
}

# ---------------------------------------------------------------------------
# Ruimte
# ---------------------------------------------------------------------------

# Vrije ruimte in KiB op het bestandssysteem van een pad.
free_kb() { # <nc|pg> <pad>
  "$1" df -Pk "$2" | awk 'NR == 2 { print $4 }'
}

# Weiger vóór de onderhoudsmodus als een kopie niet past. 10% marge: een vol
# volume kost de live tenant zijn uploads en sessies, en Postgres gaat bij een
# volle WAL in PANIC.
need_space() { # <wat> <nodig KiB> <vrij KiB>
  local what="$1" need="$2" free="$3"
  [[ "${need}" =~ ^[0-9]+$ ]] && [[ "${free}" =~ ^[0-9]+$ ]] ||
    die "ruimte voor ${what} niet te bepalen (nodig '${need}', vrij '${free}')."
  need=$((need + need / 10))
  [ "${free}" -ge "${need}" ] ||
    die "te weinig ruimte voor ${what}: nodig ${need} KiB (met 10% marge), vrij ${free} KiB."
  log "ruimte voor ${what}: nodig ${need} KiB, vrij ${free} KiB"
}

pg_free_kb() {
  local dir
  dir="$(sql "SHOW data_directory")"
  free_kb pg "${dir}"
}
db_size_kb() { echo $(($(sql "SELECT pg_database_size('$1')") / 1024)); }

rename_db() { # <van> <naar>
  terminate "$1"
  sql "ALTER DATABASE \"$1\" RENAME TO \"$2\""
}

drop_db() { # <naam>; een template moet eerst geen template meer zijn
  if db_exists "$1"; then
    sql "ALTER DATABASE \"$1\" WITH IS_TEMPLATE false"
    sql "DROP DATABASE \"$1\" WITH (FORCE)"
  fi
}

# ---------------------------------------------------------------------------
# Onderhoudsmodus en cron
# ---------------------------------------------------------------------------

MAINT_BY_US=0
MARKER_BY_US=0
DESTRUCTIVE=0
CLEAN_INCOMING=0

# Staat er zolang een reset de onderhoudsmodus vasthoudt. Zo kan een volgende
# run zijn eigen achtergebleven onderhoudsmodus onderscheiden van die van een
# upgrade of een beheerder.
readonly MARKER="${STORE}/reset-in-progress"

maint_on() {
  occ maintenance:mode --on >/dev/null
  MAINT_BY_US=1
  log "onderhoudsmodus aan"
}

maint_off() {
  occ maintenance:mode --off >/dev/null
  MAINT_BY_US=0
  log "onderhoudsmodus uit"
}

# cron.php stopt zelf in onderhoudsmodus, maar een run die al liep loopt door.
# Wacht tot er geen meer is. Het patroon `cron[.]php` matcht niet zichzelf.
wait_for_cron() {
  local containers i n
  containers="$("${KUBECTL}" get pod -n "${NS}" "${NC_POD}" -o jsonpath='{.spec.containers[*].name}')"
  if [[ " ${containers} " != *" nextcloud-cron "* ]]; then
    # Draait cron als losse Kubernetes-CronJob (cronjob.type in de chart), dan
    # loopt cron.php in een eigen pod. Op die pods wachten.
    log "WARN: geen nextcloud-cron-container in ${NC_POD}; wachten op draaiende pods van een Nextcloud-cron-Job" >&2
    for ((i = 1; i <= CRON_WAIT_TRIES; i++)); do
      n="$("${KUBECTL}" get pods -n "${NS}" -l 'app.kubernetes.io/name=nextcloud,batch.kubernetes.io/job-name' \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}')"
      [ -z "${n// /}" ] && return 0
      [ "${i}" -eq 1 ] && log "cron-Job-pod loopt nog (${n}), wachten"
      sleep "${WAIT_STEP}"
    done
    die "een Nextcloud-cron-Job loopt na ${CRON_WAIT_TRIES} pogingen nog steeds."
  fi
  for ((i = 1; i <= CRON_WAIT_TRIES; i++)); do
    n="$("${KUBECTL}" exec -n "${NS}" "${NC_POD}" -c nextcloud-cron -- \
      sh -c 'grep -l "cron[.]php" /proc/[0-9]*/cmdline 2>/dev/null | wc -l')"
    if [ "${n//[[:space:]]/}" = "0" ]; then
      return 0
    fi
    [ "${i}" -eq 1 ] && log "cron.php loopt nog, wachten"
    sleep "${WAIT_STEP}"
  done
  die "cron.php loopt na ${CRON_WAIT_TRIES} pogingen nog steeds."
}

on_exit() {
  local rc=$?
  if [ "${rc}" -ne 0 ]; then
    if [ "${DESTRUCTIVE}" -eq 1 ]; then
      log "FOUT na de eerste onomkeerbare stap: de onderhoudsmodus BLIJFT AAN." >&2
      log "De momentopname is niet aangeraakt. Start de Job opnieuw (docs/DEMO-RESET.md)." >&2
    elif [ "${MAINT_BY_US}" -eq 1 ]; then
      log "fout vóór het wissen: onderhoudsmodus gaat weer uit, de tenant draait door zoals hij was" >&2
      maint_off || log "onderhoudsmodus uitzetten mislukte ook; zet hem met de hand uit" >&2
    fi
    if [ "${DESTRUCTIVE}" -eq 0 ] && [ "${MARKER_BY_US}" -eq 1 ] && [ "${MAINT_BY_US}" -eq 0 ]; then
      nc rm -f "${MARKER}" || true
    fi
    # Een halve golden-kopie neemt ruimte in naast de live tenant en de vorige
    # momentopname; weg ermee.
    if [ "${CLEAN_INCOMING}" -eq 1 ]; then
      log "halve kopie opruimen: ${STORE}/incoming en ${INCOMING_DB}" >&2
      nc rm -rf "${STORE}/incoming" || log "${STORE}/incoming opruimen mislukte; ruim hem met de hand op" >&2
      drop_db "${INCOMING_DB}" || log "${INCOMING_DB} opruimen mislukte; ruim hem met de hand op" >&2
    fi
  fi
  exit "${rc}"
}
on_term() {
  log "SIGTERM of SIGINT ontvangen; stoppen" >&2
  if [ -n "${CHILD}" ]; then kill "${CHILD}" 2>/dev/null || true; fi
  exit 143
}
trap on_exit EXIT
trap on_term TERM INT

# ---------------------------------------------------------------------------
# Gedeelde voorcontrole
# ---------------------------------------------------------------------------

# De gouden en de nachtelijke Job mogen nooit tegelijk lopen. concurrencyPolicy
# dekt alleen runs van dezelfde CronJob; deze check dekt ze samen.
OWN_RUNS="$("${KUBECTL}" get pods -n "${NS}" -l app.kubernetes.io/name=tenant-demo-reset \
  --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}')"
read -r -a own_runs <<<"${OWN_RUNS}"
[ "${#own_runs[@]}" -le 1 ] ||
  die "er loopt al een andere demo-reset-Job (${OWN_RUNS})."

NC_INFO="$(one_pod 'app.kubernetes.io/name=nextcloud,app.kubernetes.io/component=app' nextcloud)"
PG_INFO="$(one_pod 'app.kubernetes.io/name=postgresql,app.kubernetes.io/component=primary' postgresql)"
NC_POD="${NC_INFO%% *}"
PG_POD="${PG_INFO%% *}"
log "nextcloud-pod ${NC_POD}, postgres-pod ${PG_POD}"
[ "${PG_INFO##* }" = "True" ] || die "postgres-pod ${PG_POD} is niet Ready."

# De marker is JSON: {id, enable, disable, upgrade}, met het app-plan dat de
# onderbroken run uit de live tenant afleidde (zie app_plan).
IN_PROGRESS="$(nc cat "${MARKER}" 2>/dev/null || true)"
IN_PROGRESS_ID=""
if [ -n "${IN_PROGRESS}" ]; then
  IN_PROGRESS_ID="$(jq -er '.id' <<<"${IN_PROGRESS}" 2>/dev/null)" ||
    die "${MARKER} is onleesbaar ('${IN_PROGRESS}'). Herstel met de hand: docs/DEMO-RESET.md."
fi
if [ "${MODE}" = "golden" ] && [ -n "${IN_PROGRESS}" ]; then
  die "er staat een onderbroken demo-reset (${MARKER}). Maak die eerst af met een reset-Job. Er is niets veranderd."
fi
# Niet Ready mag alleen als een vorige reset hier halverwege stopte: dan kan
# status.php falen en is de pod daarom niet Ready.
if [ "${NC_INFO##* }" != "True" ] && [ -z "${IN_PROGRESS}" ]; then
  die "nextcloud-pod ${NC_POD} is niet Ready (draait de entrypoint nog een upgrade of de install-hook?)."
fi

LIVE_DB="$(pg printenv POSTGRES_DATABASE || true)"
DB_OWNER="$(pg printenv POSTGRES_USER || true)"
for v in LIVE_DB DB_OWNER; do
  [[ "${!v}" =~ ^[a-z_][a-z0-9_]{0,40}$ ]] ||
    die "${v} uit de Postgres-pod is leeg of geen gewone naam ('${!v}'). Is dit een tenant met dbType postgres?"
done
readonly GOLDEN_DB="${LIVE_DB}_demo_golden"
readonly INCOMING_DB="${LIVE_DB}_demo_incoming"
readonly PREVIOUS_DB="${LIVE_DB}_demo_previous"

system_config_set() { # <sleutel>: 0 = gezet, 1 = niet gezet, anders stoppen
  local out rc=0
  out="$(occ config:system:get "$1" 2>&1)" || rc=$?
  [ "${rc}" -eq 0 ] && return 0
  [ "${rc}" -eq 1 ] && [ -z "${out}" ] && return 1
  die "kan niet vaststellen of '$1' in config.php staat (occ exit ${rc}: ${out:-geen uitvoer})."
}

# Herstel: een vorige reset stopte tussen de twee renames, dus de live database
# bestaat niet. occ kan dan niet starten (occ status leest de apps uit de
# database), dus de occ-controles hieronder kunnen niet. Die deed de run die de
# marker schreef al; de marker staat er pas als ze allemaal slaagden.
RECOVERY=0
if ! db_exists "${LIVE_DB}"; then
  [ "${MODE}" = "reset" ] && [ -n "${IN_PROGRESS}" ] ||
    die "database ${LIVE_DB} bestaat niet en er is geen onderbroken demo-reset (${MARKER} ontbreekt). Deze Job herstelt dat niet; zie docs/DEMO-RESET.md."
  RECOVERY=1
  WIPED=1
  log "database ${LIVE_DB} ontbreekt en ${MARKER} staat er: een vorige reset stopte tijdens de wissel; deze run maakt hem af"
fi

STATUS='{}'
INSTANCEID=""
if [ "${RECOVERY}" -eq 0 ]; then
  STATUS="$(occ status --output=json)"
  jq -e '.installed == true' >/dev/null <<<"${STATUS}" || die "Nextcloud is niet geïnstalleerd volgens occ status."

  INSTANCEID="$(occ config:system:get instanceid || true)"
  [ -n "${INSTANCEID}" ] || die "instanceid is leeg in config.php."

  # Deze component zet alleen een lokale datamap terug. Staan de bestanden in S3
  # (primary objectstore), dan zou een teruggezette database naar objecten
  # wijzen die er niet meer zijn. Dan stoppen in plaats van half werk.
  # Alleen "exit 1 zonder uitvoer" betekent "niet gezet". Elke andere fout
  # (exec, PHP) is geen bewijs dat er geen S3 is, en deze check staat hier om
  # een wis te stoppen.
  if system_config_set objectstore || system_config_set objectstore_multibucket; then
    die "deze tenant heeft een S3 primary objectstore. demo-reset zet alleen een lokale datamap terug."
  fi
fi

# ---------------------------------------------------------------------------
# golden: neem de momentopname
# ---------------------------------------------------------------------------

# De momentopname komt elke nacht terug, dus ook wat erin zit aan toegang. Een
# permanent app-wachtwoord of een OAuth2-client overleeft dan elke opruiming
# van de live tenant. Weigeren: trek ze eerst in. De beheerders gaan in het
# manifest, zodat elke reset ze in de log zet.
table_prefix() {
  local p
  p="$(occ config:system:get dbtableprefix 2>/dev/null || true)"
  p="${p:-oc_}"
  [[ "${p}" =~ ^[a-z0-9_]{0,16}$ ]] || die "dbtableprefix '${p}' is geen gewone naam."
  printf '%s' "${p}"
}

check_golden_credentials() {
  local p n
  p="$(table_prefix)"
  n="$(sql_in "${LIVE_DB}" "SELECT count(*) FROM ${p}authtoken WHERE type = 1")"
  [ "${n}" = "0" ] ||
    die "de tenant heeft ${n} permanente app-wachtwoorden (${p}authtoken, type 1). Die kwamen elke nacht terug. Trek ze in en neem dan de momentopname (docs/DEMO-RESET.md, Na een incident). Er is niets veranderd."
  if [ "$(sql_in "${LIVE_DB}" "SELECT to_regclass('${p}oauth2_clients') IS NOT NULL")" = "t" ]; then
    n="$(sql_in "${LIVE_DB}" "SELECT count(*) FROM ${p}oauth2_clients")"
    [ "${n}" = "0" ] ||
      die "de tenant heeft ${n} OAuth2-clients (${p}oauth2_clients). Die kwamen elke nacht terug. Haal ze weg en neem dan de momentopname. Er is niets veranderd."
  fi
}

golden_admins() {
  local p
  p="$(table_prefix)"
  sql_in "${LIVE_DB}" "SELECT coalesce(string_agg(uid, ',' ORDER BY uid), '') FROM ${p}group_user WHERE gid = 'admin'"
}

take_golden() {
  jq -e '.maintenance == false' >/dev/null <<<"${STATUS}" ||
    die "de tenant staat al in onderhoudsmodus. Is iemand anders bezig? Er is niets veranderd."

  local apps id admins
  apps="$(occ app:list --output=json)"
  id="$(date -u +%Y%m%dT%H%M%SZ)"
  check_golden_credentials
  admins="$(golden_admins)"
  log "beheerders in deze momentopname: ${admins:-geen}"

  # Tijdens het nemen staan er drie kopieën: live, de vorige momentopname en
  # incoming. De vorige gaat pas weg als incoming compleet is.
  need_space "de kopie van de datamap" "$(nc du -sk "${DATA}" | cut -f1)" "$(free_kb nc /var/www)"
  need_space "de kopie van database ${LIVE_DB}" "$(db_size_kb "${LIVE_DB}")" "$(pg_free_kb)"

  maint_on
  wait_for_cron

  log "database ${LIVE_DB} kopiëren naar ${INCOMING_DB}"
  CLEAN_INCOMING=1
  drop_db "${INCOMING_DB}"
  with_retry clone_db "${LIVE_DB}" "${INCOMING_DB}"

  log "datamap kopiëren naar ${STORE}/incoming"
  nc sh -c "rm -rf '${STORE}/incoming' && mkdir -p '${STORE}/incoming/data' && cd '${DATA}' && \
tar -cf - --exclude=./nextcloud.log --exclude='./nextcloud.log.*' --exclude=./audit.log \
--exclude=./conduction-apps.log --exclude=./.conduction-apps-state . | tar -xpf - -C '${STORE}/incoming/data'"
  # De kopie is van root en niet schrijfbaar voor groep en anderen. tar -p
  # hield www-data als eigenaar; dan kon code die als www-data draait
  # bestanden in de momentopname zetten die elke nacht terugkomen. De map
  # zelf ook: een www-data die demo-reset/ mag schrijven, kan golden/ vervangen.
  nc sh -c "chown root:root '${STORE}' && chmod 0755 '${STORE}' && \
chown -R root:root '${STORE}/incoming' && chmod -R go-w '${STORE}/incoming'"

  # De live staat is vanaf hier niet meer nodig: zo kort mogelijk offline.
  maint_off

  jq -n --arg id "${id}" --arg instanceid "${INSTANCEID}" --arg tenant "${TENANT_NAME}" \
    --arg database "${LIVE_DB}" --argjson status "${STATUS}" --argjson apps "${apps}" --arg admins "${admins}" \
    --arg requested_by "${REQUESTED_BY}" \
    '{id: $id, tenant: $tenant, instanceid: $instanceid, database: $database, requested_by: $requested_by,
      nextcloud: $status.versionstring, version: $status.version, apps: $apps.enabled,
      admins: ($admins | split(",") | map(select(. != "")))}' |
    nc_in sh -c "cat > '${STORE}/incoming/manifest.json'"

  # Wisselen. Eerst de oude momentopname ongeldig maken, dan pas de database en
  # de map vervangen: een run die halverwege stopt laat zo nooit een
  # database en een map achter die van verschillende momenten zijn maar
  # geldig lijken.
  log "momentopname ${id} wordt de gouden"
  CLEAN_INCOMING=0
  nc rm -f "${STORE}/golden/COMPLETE"
  drop_db "${GOLDEN_DB}"
  with_retry rename_db "${INCOMING_DB}" "${GOLDEN_DB}"
  sql "COMMENT ON DATABASE \"${GOLDEN_DB}\" IS 'demo-reset ${id}'"
  sql "ALTER DATABASE \"${GOLDEN_DB}\" WITH IS_TEMPLATE true ALLOW_CONNECTIONS false"
  nc sh -c "rm -rf '${STORE}/golden' && mv '${STORE}/incoming' '${STORE}/golden' && echo '${id}' > '${STORE}/golden/COMPLETE'"

  log "klaar: momentopname ${id}, database $(sql "SELECT pg_size_pretty(pg_database_size('${GOLDEN_DB}'))"), bestanden $(nc du -sh "${STORE}/golden" | cut -f1)"
}

# ---------------------------------------------------------------------------
# reset: zet de momentopname terug
# ---------------------------------------------------------------------------

# Een set die faalt, stopt de rest niet: de volgende sets en de stap
# limitApps draaien nog. De functie geeft aan het eind 1 als er een faalde.
# Wordt aangeroepen met `||`, dus set -e geldt hier niet: elke stap toetst
# zelf zijn exit-code.
load_example_sets() {
  local set_id args failed=0
  for set_id in ${EXAMPLE_SETS}; do
    if [ "${EXAMPLE_SET_MODE}" = "reinstall" ]; then
      log "voorbeeldset ${set_id} verwijderen"
      if ! occ openregister:example-set:remove "${set_id}"; then
        log "FOUT: voorbeeldset ${set_id} verwijderen mislukte; niet opnieuw geladen" >&2
        failed=1
        continue
      fi
    fi
    log "voorbeeldset ${set_id} laden"
    if [ -n "${PASSWORD_FILE}" ]; then
      # Het wachtwoord gaat over stdin, niet als argument: dan staat het niet in
      # de exec-aanroep en dus niet in een audit-log van de API-server.
      args="openregister:example-set:install ${set_id} --password-from-env"
      # shellcheck disable=SC2016 # OC_PASS hoort in de Nextcloud-container gelezen te worden
      if ! nc_in sh -c 'IFS= read -r OC_PASS; export OC_PASS; exec su -p www-data -s /bin/sh -c "$1"' sh "${OCC} ${args}" <"${PASSWORD_FILE}"; then
        log "FOUT: voorbeeldset ${set_id} laden mislukte" >&2
        failed=1
      fi
    elif ! occ openregister:example-set:install "${set_id}"; then
      log "FOUT: voorbeeldset ${set_id} laden mislukte" >&2
      failed=1
    fi
  done
  return "${failed}"
}

# Zet elke app uit LIMIT_APPS aan voor alle groepen behalve LIMIT_EXCEPT_GROUPS.
# Draait na de voorbeeldsets, omdat een set groepen aanmaakt die er in de
# momentopname nog niet waren. Alleen een app die Nextcloud uitdrukkelijk niet
# tot groepen laat beperken ("can't be enabled for groups", bv. spreed, photos,
# activity) gaat aan voor iedereen, met een WARN. Elke andere fout zet de app
# UIT: liever een app weg dan werkplek-apps open voor elke bezoeker. De functie
# geeft dan 1, zodat de Job faalt.
# Per app apart: één weigering in een gezamenlijke aanroep liet de rest uit.
# Wordt aangeroepen met `||`, dus set -e geldt hier niet.
limit_apps_to_groups() {
  local groups_json apps_json app group g except out failed=0
  local -a groups=() group_args=()
  [ -n "${LIMIT_APPS}" ] || return 0

  groups_json="$(occ group:list --output=json)" || die "occ group:list mislukte; apps niet beperkt."
  while IFS= read -r group; do
    except=0
    for g in ${LIMIT_EXCEPT_GROUPS}; do [ "${group}" = "${g}" ] && except=1; done
    [ "${except}" = 1 ] && continue
    [[ "${group}" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] ||
      die "groep '${group}' heeft een naam die niet veilig door occ kan; apps niet beperkt."
    groups+=("${group}")
  done < <(jq -r 'keys[]' <<<"${groups_json}")
  [ "${#groups[@]}" -gt 0 ] ||
    die "geen groepen over na het weglaten van '${LIMIT_EXCEPT_GROUPS}'; apps niet beperkt."
  for group in "${groups[@]}"; do group_args+=("--groups=${group}"); done

  apps_json="$(occ app:list --output=json)" || die "occ app:list mislukte; apps niet beperkt."
  for app in ${LIMIT_APPS}; do
    if ! jq -e --arg a "${app}" '(.enabled // {}) + (.disabled // {}) | has($a)' >/dev/null <<<"${apps_json}"; then
      log "app ${app} is niet geïnstalleerd; overgeslagen"
      continue
    fi
    # occ app:enable schrijft zijn weigering naar stdout, dus 2>&1.
    if out="$(occ app:enable "${group_args[@]}" "${app}" 2>&1)"; then
      log "app ${app} beperkt tot ${#groups[@]} groepen"
    elif [[ "${out}" == *"can't be enabled for groups"* ]]; then
      log "WARN: app ${app} laat zich niet tot groepen beperken; aan voor iedereen" >&2
      if ! occ app:enable "${app}" >/dev/null; then
        log "FOUT: app ${app} aanzetten mislukte" >&2
        failed=1
      fi
    else
      log "FOUT: app ${app} beperken mislukte (${out:-geen uitvoer}); de app gaat uit, zodat hij niet voor iedereen open staat" >&2
      occ app:disable "${app}" >/dev/null || log "FOUT: app ${app} uitzetten mislukte ook; zet hem met de hand uit" >&2
      failed=1
    fi
  done
  return "${failed}"
}

# De database gaat terug naar de momentopname, de app-code en de state van de
# install-hook (data/.conduction-apps-state) niet. Die hook slaat zijn werk over
# zolang zijn state klopt, dus een app die na de momentopname bij kwam, zou na
# het terugzetten stil ontbreken. Het plan legt vóór het wissen vast wat de live
# tenant anders heeft dan de momentopname; na het terugzetten zet de reset dat
# recht, zodat de database weer bij de code en bij de hook-state past.
#   enable   aan in de live tenant, niet in de momentopname
#   disable  aan in de momentopname, niet meer in de live tenant
#   upgrade  in allebei aan, live op een andere versie: de code is nieuwer dan
#            de database van de momentopname. Uit en weer aan, zoals de
#            install-hook het doet; app:enable draait dan de migraties van
#            alleen die app. Nooit `occ upgrade`: die werkt ook elke ongepinde
#            app-store-app bij die een update heeft.
# De live tenant zelf mag niet op een upgrade wachten, anders zijn zijn
# versies niet die van de code.
app_plan() { # <manifest>
  local live_apps app g l
  jq -e '.needsDbUpgrade != true' >/dev/null <<<"${STATUS}" ||
    die "de tenant wacht zelf op een upgrade (needsDbUpgrade). Laat die eerst afronden."
  live_apps="$(occ app:list --output=json)"
  # Een momentopname die een app op een nieuwere versie heeft dan de code, kan
  # niet terug: Nextcloud draait geen downgrade.
  while IFS=$'\t' read -r app g l; do
    [ -n "${app}" ] || continue
    [ "$(printf '%s\n%s\n' "${g}" "${l}" | sort -V | tail -n1)" = "${l}" ] ||
      die "app ${app} staat in de momentopname op ${g}, de code is ${l}. Een downgrade kan niet; neem een nieuwe momentopname."
  done < <(jq -rn --argjson g "$(jq -c '.apps // {}' <<<"$1")" --argjson l "$(jq -c '.enabled // {}' <<<"${live_apps}")" '
    $l | keys[] | . as $k | select(($g | has($k)) and (($g[$k] | tostring) != ($l[$k] | tostring)))
    | [$k, ($g[$k] | tostring), ($l[$k] | tostring)] | @tsv')
  jq -cn --argjson g "$(jq -c '.apps // {}' <<<"$1")" --argjson l "$(jq -c '.enabled // {}' <<<"${live_apps}")" '
    {enable: [$l | keys[] | select(. as $k | $g | has($k) | not)],
     disable: [$g | keys[] | select(. as $k | $l | has($k) | not)],
     upgrade: [$l | keys[] | . as $k | select(($g | has($k)) and (($g[$k] | tostring) != ($l[$k] | tostring)))]}'
}

check_app_plan() { # <plan>
  local app
  while IFS= read -r app; do
    [[ "${app}" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || die "app '${app}' in het app-plan is geen app-id."
  done < <(jq -r '(.enable // []) + (.disable // []) + (.upgrade // []) | .[]' <<<"$1")
}

apply_app_plan() { # <plan>
  local app
  for app in $(jq -r '.disable // [] | .[]' <<<"$1"); do
    log "app ${app} staat in de live tenant niet aan: uit"
    occ app:disable "${app}" >/dev/null
  done
  for app in $(jq -r '.enable // [] | .[]' <<<"$1"); do
    log "app ${app} kwam na de momentopname: aan"
    occ app:enable "${app}" >/dev/null
  done
  for app in $(jq -r '.upgrade // [] | .[]' <<<"$1"); do
    log "app ${app} is nieuwer dan de momentopname: uit en aan, dat draait zijn migraties"
    occ app:disable "${app}" >/dev/null
    occ app:enable "${app}" >/dev/null
  done
}

reset_to_golden() {
  local golden_id manifest golden_comment

  golden_id="$(nc cat "${STORE}/golden/COMPLETE" 2>/dev/null || true)"
  [ -n "${golden_id}" ] ||
    die "geen geldige momentopname (${STORE}/golden/COMPLETE ontbreekt). Neem er eerst een: docs/DEMO-RESET.md. Er is niets gewist."
  manifest="$(nc cat "${STORE}/golden/manifest.json")"
  [ "$(jq -r .id <<<"${manifest}")" = "${golden_id}" ] ||
    die "manifest.json hoort niet bij COMPLETE (${golden_id}). Er is niets gewist."
  if [ "${RECOVERY}" -eq 1 ]; then
    [ "${IN_PROGRESS_ID}" = "${golden_id}" ] ||
      die "${MARKER} hoort bij momentopname '${IN_PROGRESS_ID}', niet bij ${golden_id}. Herstel met de hand: docs/DEMO-RESET.md."
  fi
  [ "${RECOVERY}" -eq 1 ] || [ "$(jq -r .instanceid <<<"${manifest}")" = "${INSTANCEID}" ] ||
    die "de momentopname is van een andere instantie (instanceid verschilt). Er is niets gewist."
  # config/ gaat niet terug, dus config.php houdt de versie van de draaiende
  # core. Een database van een oudere core zou dan zonder core-migraties en
  # repair-stappen draaien: occ status meldt geen upgrade, want die vergelijkt
  # de code met config.php, niet met de database.
  local golden_version live_version
  golden_version="$(jq -r '.version // .nextcloud // ""' <<<"${manifest}")"
  if jq -e 'has("version")' >/dev/null <<<"${manifest}"; then
    live_version="$(jq -r '.version // ""' <<<"${STATUS}")"
  else
    live_version="$(jq -r '.versionstring // ""' <<<"${STATUS}")"
  fi
  [ "${RECOVERY}" -eq 1 ] || { [ -n "${golden_version}" ] && [ "${golden_version}" = "${live_version}" ]; } ||
    die "de momentopname is van Nextcloud ${golden_version:-onbekend}, de tenant draait ${live_version:-onbekend}. Neem een nieuwe momentopname (docs/DEMO-RESET.md). Er is niets gewist."
  db_exists "${GOLDEN_DB}" || die "database ${GOLDEN_DB} ontbreekt. Er is niets gewist."
  golden_comment="$(sql "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = '${GOLDEN_DB}'")"
  [ "${golden_comment}" = "demo-reset ${golden_id}" ] ||
    die "database ${GOLDEN_DB} ('${golden_comment}') hoort niet bij momentopname ${golden_id}. Er is niets gewist."

  local plan
  if [ -n "${IN_PROGRESS}" ]; then
    plan="${IN_PROGRESS}"
  else
    plan="$(app_plan "${manifest}")"
  fi
  check_app_plan "${plan}"

  # Postgres: incoming naast live en de momentopname. Datamap: de live inhoud
  # gaat eerst weg, dus de kopie past als vrij plus live genoeg is.
  local live_kb
  live_kb="$(nc du -sk "${DATA}" | cut -f1)"
  need_space "de database uit de momentopname" "$(db_size_kb "${GOLDEN_DB}")" "$(pg_free_kb)"
  need_space "de datamap uit de momentopname" "$(nc du -sk "${STORE}/golden/data" | cut -f1)" \
    "$(($(free_kb nc /var/www) + ${live_kb:-0}))"
  log "momentopname ${golden_id} terugzetten; beheerders erin: $(jq -r '(.admins // []) | join(",") | if . == "" then "geen (of onbekend)" else . end' <<<"${manifest}")"

  if [ "${RECOVERY}" -eq 1 ]; then
    log "herstel: onderhoudsmodus blijft zoals hij is tot de database terug is"
  elif jq -e '.maintenance == true' >/dev/null <<<"${STATUS}"; then
    # Alleen een eigen, onderbroken run mag hier doorgaan. Onderhoudsmodus van
    # een upgrade of een beheerder is van iemand anders.
    [ -n "${IN_PROGRESS}" ] ||
      die "de tenant staat in onderhoudsmodus, maar niet door een onderbroken demo-reset (${MARKER} ontbreekt). Is iemand anders bezig?"
    [ "${IN_PROGRESS_ID}" = "${golden_id}" ] ||
      die "${MARKER} hoort bij momentopname '${IN_PROGRESS_ID}', niet bij ${golden_id}."
    log "de tenant stond al in onderhoudsmodus door een onderbroken reset; doorgaan, en hij gaat aan het eind uit"
  else
    jq -c --arg id "${golden_id}" '. + {id: $id}' <<<"${plan}" | nc_in sh -c "cat > '${MARKER}'"
    MARKER_BY_US=1
    maint_on
  fi
  wait_for_cron

  drop_db "${INCOMING_DB}"
  clone_db "${GOLDEN_DB}" "${INCOMING_DB}" "${DB_OWNER}"

  # Vanaf hier is de bezoekersstaat weg zodra het lukt, en half als het faalt.
  DESTRUCTIVE=1
  WIPED=1
  drop_db "${PREVIOUS_DB}"
  if db_exists "${LIVE_DB}"; then
    with_retry rename_db "${LIVE_DB}" "${PREVIOUS_DB}"
  else
    log "database ${LIVE_DB} bestaat niet (vorige run stopte tijdens de wissel); doorgaan"
  fi
  rename_db "${INCOMING_DB}" "${LIVE_DB}"
  drop_db "${PREVIOUS_DB}"
  log "database teruggezet"

  nc sh -c "find '${DATA}' -mindepth 1 -maxdepth 1 ! -name nextcloud.log ! -name 'nextcloud.log.*' \
! -name audit.log ! -name conduction-apps.log ! -name .conduction-apps-state -exec rm -rf {} + && \
cp -a '${STORE}/golden/data/.' '${DATA}/' && chown -R www-data:www-data '${DATA}'"
  log "datamap teruggezet"

  apply_app_plan "${plan}"

  # APCu (memcache.local) leeft in het geheugen van de php-fpm-master. Een
  # reload (USR2) begint met een leeg geheugen. Faalt dat, dan verlopen die
  # waarden vanzelf; geen reden om de tenant offline te houden.
  # shellcheck disable=SC2016 # /proc/1/comm hoort in de Nextcloud-container gelezen te worden
  if nc sh -c 'case "$(cat /proc/1/comm)" in php-fpm*) exit 0 ;; esac; exit 1'; then
    if nc kill -USR2 1; then
      log "php-fpm herladen (lokale cache leeg)"
    else
      log "php-fpm herladen mislukte; ga door"
    fi
  else
    log "PID 1 is geen php-fpm; lokale cache niet geleegd"
  fi

  # Wil Nextcloud na het app-plan nog een upgrade, dan klopte het plan niet.
  # Geen `occ upgrade` als vangnet: die werkt ongepinde app-store-apps bij.
  occ status --output=json | jq -e '.needsDbUpgrade == false' >/dev/null ||
    die "Nextcloud wil na het terugzetten nog een upgrade die het app-plan niet dekt. Neem een nieuwe momentopname (docs/DEMO-RESET.md)."

  maint_off
  # Gedeelde Redis: alleen de sleutels van deze instantie (prefix = instanceid +
  # app-versies), nooit FLUSHALL. Moet NA maintenance:mode --off, want in
  # onderhoudsmodus rekent Nextcloud met een andere prefix.
  occ memcache:distributed:clear >/dev/null
  nc rm -f "${MARKER}"
  DESTRUCTIVE=0
  log "tenant staat op momentopname ${golden_id}"

  # Een falende set slaat limitApps niet over: dan zouden de werkplek-apps open
  # blijven zoals de momentopname ze heeft. Eerst allebei, dan pas falen.
  local after_failed=0
  load_example_sets || after_failed=1
  limit_apps_to_groups || after_failed=1

  STATUS="$(occ status --output=json)"
  jq -e '.installed == true and .maintenance == false and .needsDbUpgrade == false' >/dev/null <<<"${STATUS}" ||
    die "occ status na afloop klopt niet: ${STATUS}"
  "${CURL}" -fsS --max-time 30 -H "Host: ${TENANT_HOST}" "${STATUS_URL}" |
    jq -e '.installed == true and .maintenance == false' >/dev/null ||
    die "status.php via de service geeft geen gezonde tenant."
  [ "${after_failed}" -eq 0 ] ||
    die "de tenant staat op momentopname ${golden_id} en is in de lucht, maar een voorbeeldset of limitApps faalde; zie de FOUT-regels hierboven."

  nc sh -c "echo '$(date -u +%Y-%m-%dT%H:%M:%SZ) ${golden_id}' > '${STORE}/last-reset'"
  log "klaar"
}

case "${MODE}" in
  golden) take_golden ;;
  reset) reset_to_golden ;;
esac
