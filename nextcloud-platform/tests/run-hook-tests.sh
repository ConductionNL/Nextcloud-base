#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-hook-tests.sh — fixture-tests voor de
# Conduction-apps install-hook (nextcloud.hooks.before-starting en
# post-installation in values/common.yaml).
#
# De hook draait in de Nextcloud-pod, maar hij is gewoon bash. Deze suite haalt
# de tekst uit common.yaml en draait hem lokaal tegen een nep-/var/www/html
# (CONDUCTION_NC_ROOT), met stubs voor `php` (occ), `curl` (GitHub-releases uit
# een fixture-map), `chown` en `mv` (echt, met faalinjectie). tar, sha256sum
# en awk zijn echt.
#
# Twee soorten cases:
#
#   pariteit  de bevroren oude hook (hook-fixtures/legacy-before-starting.sh,
#             van main vóór de generieke pins) en de huidige hook draaien op
#             identieke fixtures. occ-aanroepen, downloads, de bestandsboom en
#             het state-bestand moeten gelijk zijn. Dat is het bewijs dat een
#             bestaande tenant hetzelfde gedrag houdt.
#   nieuw     generieke pins, checksum, mapnaam, links, info.xml-id, falen dat luid
#             is en de vorige code laat staan of terugzet (bij een eerste
#             installatie is er geen vorige code: mislukte nieuwe code blijft
#             dan in custom_apps), state-sleutel per pin.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, yq, tar, gzip, sha256sum, awk, python3
#
# Usage:
#   ./run-hook-tests.sh            # alle cases
#   VERBOSE=1 ./run-hook-tests.sh  # toon de hook-log bij een falende case

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly COMMON="${SCRIPT_DIR}/../values/common.yaml"
readonly LEGACY_HOOK="${SCRIPT_DIR}/hook-fixtures/legacy-before-starting.sh"

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly NC='\033[0m'

PASSED=0
FAILED=0
CASE=""
CASE_OK=1

WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Stubs
# ---------------------------------------------------------------------------
STUBS="${WORK}/stubs"
mkdir -p "$STUBS"

# php occ <cmd>: gedraagt zich als Nextcloud 32.0.13 voor wat de hook gebruikt.
# Per tenant-root houdt hij de OPGESLAGEN versie (appconfig installed_version)
# bij, los van de code in custom_apps of apps: $STUB_DIR/enabled/<id> voor een
# ingeschakelde app, $STUB_DIR/disabled/<id> voor een uitgeschakelde.
#   app:enable   een app die al aan staat: '<id> already enabled', verder niets
#                (core/Command/App/Enable.php). Anders Installer::installApp:
#                migraties tot 'latest' (komen in $STUB_DIR/migrations) en de
#                versie uit info.xml opslaan (installAppLastSteps).
#   app:disable  zet de app uit; de opgeslagen versie blijft.
#   config:app:get <id> installed_version  de opgeslagen versie (aan of uit);
#   config:app:get <id> enabled            yes of no.
#   app:list     toont voor een ingeschakelde app de opgeslagen versie, niet die
#                uit info.xml (core/Command/App/ListApps.php).
#   upgrade      de Updater: zet maintenance aan ($STUB_DIR/maintenance) en
#                alleen weer uit als alles slaagt (lib/private/Updater.php).
#                De hook hoort hem nooit aan te roepen.
#   status       needsDbUpgrade: true zolang een ingeschakelde app nieuwere code
#                heeft dan de opgeslagen versie; maintenance: true|false.
#   config:app:set <app> <key> --value=<v>  bewaart de waarde in
#                $STUB_DIR/appconfig/<app>.<key>; STUB_APPCONFIG_FAIL=<key> laat
#                het zetten van die sleutel falen.
#   config:app:delete <app> <key>  haalt die waarde weg;
#                STUB_APPCONFIG_DELETE_FAIL=<key> laat dat falen.
#   config:system:get trusted_domains --output=json  zoals Nextcloud: een
#                JSON-array als de indexen 0..n-1 zijn, anders een object;
#                exit 1 als er geen trusted_domains zijn (zoals Nextcloud; op
#                een geinstalleerde instantie staat er altijd minstens één, dus
#                de hook behandelt dat als fout, en setup_office zet index 0).
#                Opslag: een bestand per index in $STUB_DIR/trusted/.
#                STUB_TRUSTED_GET=fail laat de get falen, =noise zet een
#                PHP-melding voor de JSON op stdout, =garbled geeft geen JSON,
#                =empty geeft [].
#   config:system:set trusted_domains <i> --value=<v>  zet index i.
#   config:system:delete trusted_domains <i>  haalt index i weg (de andere
#                indexen schuiven niet op).
# Faalinjectie: STUB_ENABLE_FAIL=<id> laat app:enable van die app falen (bv.
# max-version); STUB_ENABLE_FAIL_VERSIONS="<v> ..." doet dat voor code met een
# van die versies; STUB_DISABLE_FAIL=<id> laat app:disable falen. Elke aanroep komt in $STUB_DIR/calls.
cat > "${STUBS}/php" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/calls"
[ "${1:-}" = "occ" ] || exit 1
shift
mkdir -p "$STUB_DIR/disabled"
info_version() { grep -o '<version>[^<]*</version>' "$1" | head -1 | sed -e 's#<version>##' -e 's#</version>##'; }
code_version() { # de versie in info.xml van de code die Nextcloud laadt
  local d
  for d in "$NC_FAKE_ROOT/custom_apps/$1" "$NC_FAKE_ROOT/apps/$1"; do
    if [ -f "$d/appinfo/info.xml" ]; then info_version "$d/appinfo/info.xml"; return 0; fi
  done
  return 1
}
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }
needs_upgrade() { # <id>: code nieuwer dan de opgeslagen versie
  local code
  code="$(code_version "$1")" || return 1
  newer "$code" "$(cat "$STUB_DIR/enabled/$1")"
}
case "${1:-}" in
  app:list)
    echo "Enabled:"
    for f in "$STUB_DIR"/enabled/*; do
      [ -e "$f" ] || continue
      echo "  - $(basename "$f"): $(cat "$f")"
    done
    ;;
  app:install)
    if [ -e "$STUB_DIR/enabled/$2" ]; then echo "$2 already installed" >&2; exit 1; fi
    if [ -f "$STUB_DIR/appstore/$2" ]; then cp "$STUB_DIR/appstore/$2" "$STUB_DIR/enabled/$2"; exit 0; fi
    echo "Could not download app $2" >&2; exit 1
    ;;
  config:app:get)
    if [ "${3:-}" = enabled ]; then
      if [ -e "$STUB_DIR/enabled/$2" ]; then echo yes; exit 0; fi
      if [ -e "$STUB_DIR/disabled/$2" ]; then echo no; exit 0; fi
      exit 1
    fi
    for f in "$STUB_DIR/enabled/$2" "$STUB_DIR/disabled/$2"; do
      if [ "${3:-}" = installed_version ] && [ -e "$f" ]; then cat "$f"; exit 0; fi
    done
    exit 1
    ;;
  config:app:set)
    # config:app:set <app> <key> --value=<v>: bewaard in $STUB_DIR/appconfig/<app>.<key>
    if [ "${STUB_APPCONFIG_FAIL:-}" = "$3" ]; then echo "Could not set $2 $3" >&2; exit 1; fi
    mkdir -p "$STUB_DIR/appconfig"
    printf '%s' "${4#--value=}" > "$STUB_DIR/appconfig/$2.$3"
    echo "$2 config value $3 set"
    ;;
  config:app:delete)
    if [ "${STUB_APPCONFIG_DELETE_FAIL:-}" = "$3" ]; then echo "Could not delete $2 $3" >&2; exit 1; fi
    rm -f "$STUB_DIR/appconfig/$2.$3"
    echo "Config value $3 of app $2 deleted"
    ;;
  config:system:get)
    [ "${2:-}" = trusted_domains ] || exit 1
    case "${STUB_TRUSTED_GET:-}" in
      fail) echo "An unhandled exception has been thrown" >&2; exit 1 ;;
      garbled) echo "Nextcloud is in maintenance mode"; exit 0 ;;
      empty) echo "[]"; exit 0 ;;
      noise) echo "PHP Deprecated:  Creation of dynamic property in /var/www/html/lib/base.php on line 1" ;;
    esac
    ls "$STUB_DIR/trusted" 2>/dev/null | grep -q . || exit 1
    idx="$(ls "$STUB_DIR/trusted" | sort -n)"
    n=0 list=1
    for i in $idx; do [ "$i" = "$n" ] || list=0; n=$((n + 1)); done
    out=""
    for i in $idx; do
      v="$(cat "$STUB_DIR/trusted/$i")"
      if [ "$list" = 1 ]; then out="${out:+$out,}\"$v\""; else out="${out:+$out,}\"$i\":\"$v\""; fi
    done
    if [ "$list" = 1 ]; then echo "[$out]"; else echo "{$out}"; fi
    ;;
  config:system:set)
    [ "${2:-}" = trusted_domains ] || exit 0
    if [ -n "${STUB_TRUSTED_SET_FAIL:-}" ]; then echo "Could not set trusted_domains" >&2; exit 1; fi
    mkdir -p "$STUB_DIR/trusted"
    printf '%s' "${4#--value=}" > "$STUB_DIR/trusted/$3"
    echo "System config value trusted_domains => $3 set to string ${4#--value=}"
    ;;
  config:system:delete)
    [ "${2:-}" = trusted_domains ] || exit 0
    rm -f "$STUB_DIR/trusted/$3"
    echo "System config value trusted_domains => $3 deleted"
    ;;
  app:disable)
    if [ "${STUB_DISABLE_FAIL:-}" = "$2" ]; then echo "Error disabling $2" >&2; exit 1; fi
    if [ -e "$STUB_DIR/enabled/$2" ]; then mv "$STUB_DIR/enabled/$2" "$STUB_DIR/disabled/$2"; echo "$2 disabled"; exit 0; fi
    echo "No such app enabled: $2"; exit 0
    ;;
  app:enable)
    if [ -e "$STUB_DIR/enabled/$2" ]; then echo "$2 already enabled"; exit 0; fi
    if ! v="$(code_version "$2")"; then echo "$2 not found"; exit 1; fi
    if [ "${STUB_ENABLE_FAIL:-}" = "$2" ] || [[ " ${STUB_ENABLE_FAIL_VERSIONS:-} " == *" $v "* ]]; then
      echo "App \"$2\" cannot be installed because it is not compatible with this version of the server."; exit 1
    fi
    echo "$2 $v" >> "$STUB_DIR/migrations"
    echo "$v" > "$STUB_DIR/enabled/$2"; rm -f "$STUB_DIR/disabled/$2"
    echo "$2 $v enabled"
    ;;
  upgrade)
    touch "$STUB_DIR/maintenance"
    for f in "$STUB_DIR"/enabled/*; do
      [ -e "$f" ] || continue
      if needs_upgrade "$(basename "$f")"; then code_version "$(basename "$f")" > "$f"; fi
    done
    rm -f "$STUB_DIR/maintenance"
    ;;
  status)
    nu=false
    for f in "$STUB_DIR"/enabled/*; do
      [ -e "$f" ] || continue
      if needs_upgrade "$(basename "$f")"; then nu=true; fi
    done
    echo "  - needsDbUpgrade: $nu"
    if [ -e "$STUB_DIR/maintenance" ]; then echo "  - maintenance: true"; else echo "  - maintenance: false"; fi
    ;;
  *) exit 0 ;;
esac
EOF

# curl: serveert https://github.com/<pad> uit $STUB_DIR/release/<pad>. De
# volledige aanroep komt in $STUB_DIR/curl-args (voor de grenzen-check).
cat > "${STUBS}/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/curl-args"
out="" fmt="" failflag=0 url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    --retry|--retry-delay|--retry-max-time|--connect-timeout|--max-time|--speed-limit|--speed-time|--proto|--proto-redir) shift ;;
    --*) ;;
    -*) [[ "$1" == *f* ]] && failflag=1 ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$url" >> "$STUB_DIR/curl-calls"
src="$STUB_DIR/release${url#https://github.com}"
if [ -f "$src" ]; then
  cp "$src" "$out"
  [ -n "$fmt" ] && printf '200'
  exit 0
fi
if [ "$failflag" = 1 ]; then echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; fi
printf 'Not Found' > "$out"
[ -n "$fmt" ] && printf '404'
exit 0
EOF

printf '#!/usr/bin/env bash\nexit 0\n' > "${STUBS}/chown"

# mv: echt, behalve met STUB_MV_FAIL=1: dan faalt de stap die de nieuwe code
# uit de staging-map naar custom_apps zet (bv. een vol of read-only volume).
cat > "${STUBS}/mv" <<'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_MV_FAIL:-}" ] && [[ "${1:-}" == *"/.conduction-staging-"* ]]; then
  echo "mv: cannot move '$1': No space left on device" >&2; exit 1
fi
exec /bin/mv "$@"
EOF
chmod +x "${STUBS}/php" "${STUBS}/curl" "${STUBS}/chown" "${STUBS}/mv"

# ---------------------------------------------------------------------------
# Hooks
# ---------------------------------------------------------------------------
NEW_HOOK="${WORK}/hooks/before-starting/helm.sh"
mkdir -p "$(dirname "$NEW_HOOK")"
yq 'explode(.) | .nextcloud.hooks.before-starting' "$COMMON" > "$NEW_HOOK"
POST_INSTALL_HOOK="${WORK}/post.sh"
yq 'explode(.) | .nextcloud.hooks.post-installation' "$COMMON" > "$POST_INSTALL_HOOK"

# ---------------------------------------------------------------------------
# Fixture-helpers. Een "tenant" is een map met root/ (nep /var/www/html) en
# stub/ (occ-staat, appstore, releases, aanroeplogs).
# ---------------------------------------------------------------------------
new_tenant() {
    local t="${WORK}/t/$1"
    rm -rf "$t"
    mkdir -p "$t/root/config" "$t/root/data" "$t/root/apps" "$t/root/custom_apps" "$t/root/tmp" \
        "$t/stub/enabled" "$t/stub/appstore" "$t/stub/release"
    echo '<?php $CONFIG = array();' > "$t/root/config/config.php"
    : > "$t/stub/calls"
    : > "$t/stub/curl-calls"
    echo "$t"
}

# make_app_dir <dir> <id> <version>
make_app_dir() {
    mkdir -p "$1/appinfo" "$1/lib"
    printf '<?xml version="1.0"?>\n<info>\n  <id>%s</id>\n  <name>%s</name>\n  <version>%s</version>\n</info>\n' \
        "$2" "$2" "$3" > "$1/appinfo/info.xml"
    echo "<?php // $2 $3" > "$1/lib/App.php"
}

# make_release <tenant> <repo> <version> [sha=good|bad|none] [folder] [xml-id] [xml-version] [asset-id]
# Legt een GitHub-release neer zoals de vloot hem publiceert.
make_release() {
    local t="$1" repo="$2" ver="$3" sha="${4:-good}" folder="${5:-$2}" xid="${6:-$2}" xver="${7:-$3}" asset_id="${8:-$2}"
    local dir="$t/stub/release/ConductionNL/$repo/releases/download/v$ver"
    local asset="$dir/$asset_id-$ver.tar.gz" src="${WORK}/src-$$-$RANDOM"
    mkdir -p "$dir" "$src"
    make_app_dir "$src/$folder" "$xid" "$xver"
    tar -czf "$asset" -C "$src" "$folder"
    rm -rf "$src"
    case "$sha" in
        good) echo "$(sha256sum "$asset" | awk '{print $1}')  $asset_id-$ver.tar.gz" > "$asset.sha256" ;;
        bad) echo "$(printf '0%.0s' {1..64})  $asset_id-$ver.tar.gz" > "$asset.sha256" ;;
        none) ;;
    esac
}

# run_hook <tenant> <script> [VAR=waarde ...] — schone omgeving, geen lekkende env.
run_hook() {
    local t="$1" script="$2"
    shift 2
    local hook="$script"
    if [ "$script" = "legacy" ]; then
        # De oude hook kent alleen /var/www/html en /tmp; die worden hier de nep-root.
        hook="$t/legacy/before-starting/helm.sh"
        mkdir -p "$(dirname "$hook")"
        # Volgorde telt: eerst /tmp/, anders herschrijft die regel de al
        # vervangen nep-root (die zelf onder /tmp staat).
        sed -e "s#/tmp/#$t/root/tmp/#g" -e "s#/var/www/html#$t/root#g" "$LEGACY_HOOK" > "$hook"
        grep -q "/var/www/html" "$hook" && { echo "legacy-hook niet volledig omgezet" >&2; exit 1; }
    fi
    local rc=0
    (cd "$t/root" && env -i PATH="${STUBS}:/usr/bin:/bin" HOME="$t" STUB_DIR="$t/stub" \
        NC_FAKE_ROOT="$t/root" CONDUCTION_NC_ROOT="$t/root" TMPDIR="$t/root/tmp" "$@" \
        bash "$hook" > "$t/stdout" 2> "$t/stderr") || rc=$?
    echo "$rc" > "$t/rc"
}

# Wat telt als gedrag: occ-aanroepen, tarball-downloads (de .sha256-check is
# nieuw en telt niet mee), de app-bomen en het state-bestand.
snapshot() {
    local t="$1"
    echo "## occ"; cat "$t/stub/calls"
    echo "## downloads"; grep -v '\.sha256$' "$t/stub/curl-calls" || true
    echo "## enabled"; for f in "$t/stub/enabled"/*; do [ -e "$f" ] && echo "$(basename "$f")=$(cat "$f")"; done
    echo "## tree"; (cd "$t/root" && find apps custom_apps -path '*/appinfo/info.xml' | sort | while read -r f; do
        echo "$f $(grep -o '<version>[^<]*</version>' "$f")"; done)
    echo "## state"; cat "$t/root/data/.conduction-apps-state" 2>/dev/null || echo "(geen)"
}

# occ status zoals een beheerder hem na de start zou draaien (telt niet als
# hook-aanroep).
occ_status() {
    STUB_DIR="$1/stub" NC_FAKE_ROOT="$1/root" "${STUBS}/php" occ status
    sed -i '$d' "$1/stub/calls"
}

# ---------------------------------------------------------------------------
# Asserties
# ---------------------------------------------------------------------------
begin() { CASE="$1"; CASE_OK=1; }
nok() {
    printf "${RED}FAIL${NC} %s — %s\n" "$CASE" "$1" >&2
    CASE_OK=0
}
end() {
    if [ "$CASE_OK" = 1 ]; then
        printf "${GREEN}PASS${NC} %s\n" "$CASE"; PASSED=$((PASSED + 1))
    else
        FAILED=$((FAILED + 1))
        if [ -n "${VERBOSE:-}" ] && [ -n "${1:-}" ]; then sed 's/^/    /' "$1/root/data/conduction-apps.log" >&2 || true; fi
    fi
}
expect_eq() { [ "$1" = "$2" ] || nok "$3: verwacht '$2', kreeg '$1'"; }
expect_file_has() { grep -qF -- "$2" "$1" 2>/dev/null || nok "$(basename "$1") mist '$2'"; }
expect_file_lacks() { if grep -qF -- "$2" "$1" 2>/dev/null; then nok "$(basename "$1") bevat onverwacht '$2'"; fi; }
expect_state() { expect_eq "$(cat "$1/root/data/.conduction-apps-state" 2>/dev/null || echo '(geen)')" "$2" "state"; }
expect_app() { # <tenant> <custom_apps|apps> <id> <versie|absent>
    local f="$1/root/$2/$3/appinfo/info.xml"
    if [ "$4" = "absent" ]; then [ ! -e "$1/root/$2/$3" ] || nok "$2/$3 bestaat nog"; return; fi
    grep -qF "<version>$4</version>" "$f" 2>/dev/null || nok "$2/$3 is niet versie $4"
}
expect_no_leftovers() {
    local left
    left="$(find "$1/root/custom_apps" -maxdepth 1 -name '.conduction-staging-*' | wc -l)"
    expect_eq "$left" "0" "staging-mappen achtergebleven"
    left="$(find "$1/root/custom_apps" "$1/root/apps" -maxdepth 1 -name '.conduction-previous-*' | wc -l)"
    expect_eq "$left" "0" "opzijgezette vorige versies achtergebleven"
    left="$(find "$1/root/tmp" -mindepth 1 -maxdepth 1 -name 'conduction-*' | wc -l)"
    expect_eq "$left" "0" "tijdelijke downloadmappen achtergebleven"
    # De hook draait nooit de Updater, dus kan hij maintenance niet aan laten.
    expect_file_lacks "$1/stub/calls" "occ upgrade"
    [ ! -e "$1/stub/maintenance" ] || nok "maintenance staat nog aan"
}
STATUS_OK="$(printf '  - needsDbUpgrade: false\n  - maintenance: false')"

# Pariteit: <naam> <setup-functie> [VAR=waarde ...]
parity() {
    local name="$1" setup="$2"
    shift 2
    begin "pariteit: $name"
    local a b
    a="$(new_tenant "p-old")"; b="$(new_tenant "p-new")"
    "$setup" "$a"; "$setup" "$b"
    run_hook "$a" legacy "$@"
    run_hook "$b" "$NEW_HOOK" "$@"
    snapshot "$a" > "$a/snap"; snapshot "$b" > "$b/snap"
    if ! diff -u "$a/snap" "$b/snap" > "$WORK/diff"; then
        nok "gedrag wijkt af van de oude hook:"
        sed 's/^/    /' "$WORK/diff" >&2
    fi
    expect_eq "$(cat "$b/rc")" "0" "exitcode nieuwe hook"
    expect_eq "$(wc -c < "$b/stderr" | tr -d ' ')" "0" "stderr nieuwe hook (geen fouten verwacht)"
    end "$b"
}

# ---------------------------------------------------------------------------
# Setups voor de pariteitscases (de vloot zoals hij nu is)
# ---------------------------------------------------------------------------
LEGACY_PINS_OLD=(OPENCATALOGI_VERSION=0.7.12 OPENCONNECTOR_VERSION=0.2.16 OPENREGISTER_VERSION=0.2.11)
LEGACY_PINS_NEW=(OPENCATALOGI_VERSION=1.0.9 OPENCONNECTOR_VERSION=0.2.20 OPENREGISTER_VERSION=1.1.5)
APPS3="CONDUCTION_APPS=opencatalogi openconnector openregister"

setup_legacy_old() { # gouda-prod-achtig: oude releases zonder .sha256, gebundelde openregister in /apps
    make_release "$1" opencatalogi 0.7.12 none
    make_release "$1" openconnector 0.2.16 none
    make_release "$1" openregister 0.2.11 none
    make_app_dir "$1/root/apps/openregister" openregister 0.0.1
}
setup_legacy_new() { # almere-accept-achtig: deels met .sha256
    make_release "$1" opencatalogi 1.0.9 good
    make_release "$1" openconnector 0.2.20 none
    make_release "$1" openregister 1.1.5 good
}
setup_unpinned() {
    echo "1.0.0" > "$1/stub/enabled/opencatalogi"
    echo "0.2.30" > "$1/stub/appstore/openconnector"
    echo "1.2.0" > "$1/stub/appstore/openregister"
}
setup_mixed() {
    echo "1.2.0" > "$1/stub/appstore/openregister"
    echo "1.2.27" > "$1/stub/appstore/thematiq"
    echo "1.0.0" > "$1/stub/enabled/opencatalogi"
}
setup_partial_failure() { # openconnector-release ontbreekt
    make_release "$1" opencatalogi 1.0.9 good
    make_release "$1" openregister 1.1.5 good
}
setup_nothing() { :; }
setup_no_config() { rm -f "$1/root/config/config.php"; }

parity "drie oude pins, releases zonder checksum, gebundelde app" setup_legacy_old "$APPS3" "${LEGACY_PINS_OLD[@]}"
parity "drie oude pins, deels met checksum" setup_legacy_new "$APPS3" "${LEGACY_PINS_NEW[@]}"
parity "geen pins, drie oude apps uit de appstore" setup_unpinned "$APPS3"
parity "geen pins, CONDUCTION_APPS leeg (default-lijst)" setup_unpinned
parity "geen pins, extra app uit de appstore" setup_mixed "CONDUCTION_APPS=opencatalogi openregister thematiq"
parity "uitgeschakeld" setup_legacy_new "CONDUCTION_APPS_ENABLED=false" "$APPS3" "${LEGACY_PINS_NEW[@]}"
parity "Nextcloud nog niet geconfigureerd" setup_no_config "$APPS3" "${LEGACY_PINS_NEW[@]}"
parity "geen pins, niets te doen" setup_nothing "CONDUCTION_APPS=opencatalogi"

# De kern van achterwaartse compatibiliteit: een state die de OUDE hook schreef,
# moet de nieuwe hook als 'klaar' herkennen. Ook nu de ApplicationSet voor die
# tenants CONDUCTION_APP_VERSIONS meegeeft. Anders installeert de hele vloot
# opnieuw bij de herstart die de nieuwe hooktekst veroorzaakt.
begin "pariteit: state van de oude hook wordt herkend (geen herinstallatie)"
t="$(new_tenant state-compat)"
setup_legacy_new "$t"
run_hook "$t" legacy "$APPS3" "${LEGACY_PINS_NEW[@]}"
before="$(cat "$t/root/data/.conduction-apps-state")"
: > "$t/stub/calls"; : > "$t/stub/curl-calls"
run_hook "$t" "$NEW_HOOK" "$APPS3" "${LEGACY_PINS_NEW[@]}" \
    "CONDUCTION_APP_VERSIONS=opencatalogi=1.0.9 openconnector=0.2.20 openregister=1.1.5"
expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen"
expect_eq "$(wc -l < "$t/stub/curl-calls" | tr -d ' ')" "0" "downloads"
expect_state "$t" "$before"
expect_file_has "$t/root/data/conduction-apps.log" "already in desired state (skip)"
end "$t"

# Bewust verschil: een pin-bump op een app die al aan staat. De oude hook
# verving de code en riep alleen app:enable aan; op Nextcloud 32 doet dat niets
# voor een ingeschakelde app, dus bleef de instantie op "upgrade vereist" staan.
# De nieuwe hook zet zo'n app uit en weer aan (app:disable + app:enable), wat
# de migraties draait en de nieuwe versie opslaat. Daarom geen pariteit voor dit
# geval, wel voor geen pin, ongewijzigde pin en state van de oude hook (boven).
begin "verschil: pin-bump op een ingeschakelde app (oude hook liet 'upgrade vereist' achter)"
a="$(new_tenant bump-old)"; b="$(new_tenant bump-new)"
for x in "$a" "$b"; do
    make_release "$x" openregister 1.1.5 good
    make_app_dir "$x/root/custom_apps/openregister" openregister 1.1.4
    echo "1.1.4" > "$x/stub/enabled/openregister"
done
run_hook "$a" legacy "CONDUCTION_APPS=openregister" "OPENREGISTER_VERSION=1.1.5"
run_hook "$b" "$NEW_HOOK" "CONDUCTION_APPS=openregister" "OPENREGISTER_VERSION=1.1.5"
expect_eq "$(occ_status "$a" | head -1)" "  - needsDbUpgrade: true" "occ status na de oude hook"
expect_eq "$(occ_status "$b")" "$STATUS_OK" "occ status na de nieuwe hook"
expect_no_leftovers "$b"
expect_eq "$(cat "$b/stub/enabled/openregister")" "1.1.5" "opgeslagen versie na de nieuwe hook"
expect_state "$b" "APPS=openregister;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=1.1.5"
end "$b"

# ---------------------------------------------------------------------------
# Nieuw gedrag
# ---------------------------------------------------------------------------
PQ1="0.2.10-unstable.20261012182937"
PQ2="0.2.11-unstable.20261014090000"
OR1="2.1.41-unstable.20261012091248"
DEMO_APPS="CONDUCTION_APPS=openregister portaliq dossiq"
echo "0.4.40" > "${WORK}/dossiq-store"

setup_demo() {
    make_release "$1" portaliq "$PQ1" good
    make_release "$1" openregister "$OR1" good
    cp "${WORK}/dossiq-store" "$1/stub/appstore/dossiq"
}

begin "nieuw: generieke pin installeert een unstable build van GitHub"
t="$(new_tenant demo)"
setup_demo "$t"
run_hook "$t" "$NEW_HOOK" "$DEMO_APPS" "OPENREGISTER_VERSION=$OR1" \
    "CONDUCTION_APP_VERSIONS=openregister=$OR1 portaliq=$PQ1"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
expect_app "$t" custom_apps portaliq "$PQ1"
expect_app "$t" custom_apps openregister "$OR1"
expect_file_has "$t/stub/curl-calls" "https://github.com/ConductionNL/portaliq/releases/download/v$PQ1/portaliq-$PQ1.tar.gz"
expect_file_has "$t/root/data/conduction-apps.log" "portaliq v$PQ1: sha256 verified"
expect_file_has "$t/stub/calls" "occ app:install dossiq"
expect_eq "$(cat "$t/stub/enabled/portaliq")" "$PQ1" "enabled versie portaliq"
expect_state "$t" "APPS=openregister portaliq dossiq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=$OR1;PINS=portaliq=$PQ1"
expect_eq "$(wc -c < "$t/stderr" | tr -d ' ')" "0" "stderr"
expect_no_leftovers "$t"
# Elke download alleen over https en met --connect-timeout. De tarball krijgt
# een stall-guard (--speed-limit/--speed-time) en GEEN totale --max-time, zodat
# een trage maar lopende download niet afbreekt; de kleine .sha256 wel.
expect_eq "$(wc -l < "$t/stub/curl-args" | tr -d ' ')" "4" "curl-aanroepen"
expect_eq "$(grep -c -- '--proto =https --proto-redir =https --connect-timeout [0-9]* ' "$t/stub/curl-args")" "4" \
    "curl-aanroepen met --proto/--proto-redir =https en --connect-timeout"
expect_eq "$(grep -v '\.sha256$' "$t/stub/curl-args" | grep -- '--speed-limit [0-9]* --speed-time [0-9]* ' | grep -vc -- '--max-time')" "2" \
    "tarball-downloads met stall-guard en zonder --max-time"
expect_eq "$(grep '\.sha256$' "$t/stub/curl-args" | grep -c -- '--max-time [0-9]* ')" "2" ".sha256-downloads met --max-time"
end "$t"

begin "nieuw: een gewijzigde pin herinstalleert die app"
make_release "$t" portaliq "$PQ2" good
: > "$t/stub/curl-calls"; : > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "$DEMO_APPS" "OPENREGISTER_VERSION=$OR1" \
    "CONDUCTION_APP_VERSIONS=openregister=$OR1 portaliq=$PQ2"
expect_app "$t" custom_apps portaliq "$PQ2"
expect_file_has "$t/stub/curl-calls" "portaliq-$PQ2.tar.gz"
expect_state "$t" "APPS=openregister portaliq dossiq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=$OR1;PINS=portaliq=$PQ2"
# portaliq stond al aan: app:enable alleen doet dan niets ('already enabled'). Uit en weer aan
# draait de migraties van de nieuwe code en slaat de nieuwe versie op, zonder
# de Updater (geen maintenance mode, geen appstore-updates).
expect_eq "$(grep -E 'app:(disable|enable) portaliq' "$t/stub/calls" | tr '\n' ',')" \
    "occ app:enable portaliq,occ app:disable portaliq,occ app:enable portaliq," "occ-aanroepen voor portaliq"
expect_file_has "$t/stub/migrations" "portaliq $PQ2"
expect_eq "$(cat "$t/stub/enabled/portaliq")" "$PQ2" "opgeslagen versie portaliq"
expect_eq "$(occ_status "$t")" "$STATUS_OK" "occ status na de bump"
expect_no_leftovers "$t"
expect_eq "$(wc -c < "$t/stderr" | tr -d ' ')" "0" "stderr"
end "$t"

begin "nieuw: dezelfde pins nog eens is een no-op"
: > "$t/stub/calls"; : > "$t/stub/curl-calls"
run_hook "$t" "$NEW_HOOK" "$DEMO_APPS" "OPENREGISTER_VERSION=$OR1" \
    "CONDUCTION_APP_VERSIONS=portaliq=$PQ2 openregister=$OR1"
expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen"
expect_eq "$(wc -l < "$t/stub/curl-calls" | tr -d ' ')" "0" "downloads (volgorde van pins maakt niet uit)"
end "$t"

# Een pin die faalt vóór de wissel: luid, vorige versie blijft, geen state,
# volgende start probeert opnieuw.
fail_case() { # <naam> <setup> <verwachte-logtekst> [env...]
    local name="$1" setup="$2" needle="$3"
    shift 3
    begin "nieuw: $name"
    local t
    t="$(new_tenant "f-$RANDOM")"
    make_app_dir "$t/root/custom_apps/portaliq" portaliq 0.2.1
    echo "0.2.1" > "$t/stub/enabled/portaliq"
    "$setup" "$t"
    run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "$@"
    expect_eq "$(cat "$t/rc")" "0" "exitcode (pod moet blijven starten)"
    expect_file_has "$t/root/data/conduction-apps.log" "ERROR: "
    expect_file_has "$t/root/data/conduction-apps.log" "$needle"
    expect_file_has "$t/root/data/conduction-apps.log" "INCOMPLETE"
    expect_file_has "$t/stderr" "conduction-apps ERROR"
    expect_app "$t" custom_apps portaliq 0.2.1
    expect_file_lacks "$t/stub/calls" "app:enable portaliq"
    expect_state "$t" "(geen)"
    expect_no_leftovers "$t"
    end "$t"
}
f_missing() { :; }
f_badsha() { make_release "$1" portaliq "$PQ1" bad; }
f_wrongfolder() { make_release "$1" portaliq "$PQ1" good integriq integriq; }
f_wrongid() { make_release "$1" portaliq "$PQ1" good portaliq notportaliq; }
f_abs() {
    make_release "$1" portaliq "$PQ1" none
    local asset="$1/stub/release/ConductionNL/portaliq/releases/download/v$PQ1/portaliq-$PQ1.tar.gz"
    mkdir -p "$1/evil"; echo x > "$1/evil/x"
    tar -czPf "$asset" "$1/evil/x"
}
f_garbage() {
    make_release "$1" portaliq "$PQ1" none
    echo "not a tarball" > "$1/stub/release/ConductionNL/portaliq/releases/download/v$PQ1/portaliq-$PQ1.tar.gz"
}
f_wrongver() { make_release "$1" portaliq "$PQ1" good portaliq portaliq 9.9.9; }
# Een verder geldige release met één link-entry erbij (python3 tarfile, zodat
# het doel letterlijk in de tarball staat). <soort>: abs | dotdot | hard
add_link_entry() {
    local asset="$1/stub/release/ConductionNL/portaliq/releases/download/v$PQ1/portaliq-$PQ1.tar.gz"
    python3 -I - "$asset" "$2" <<'PY_EOF'
import io, sys, tarfile
asset, kind = sys.argv[1], sys.argv[2]
with tarfile.open(asset) as src:
    members = [(m, src.extractfile(m).read() if m.isfile() else None) for m in src.getmembers()]
link = tarfile.TarInfo("portaliq/cfg.css")
if kind == "abs":
    link.type, link.linkname = tarfile.SYMTYPE, "/var/www/html/config/config.php"
elif kind == "dotdot":
    link.type, link.linkname = tarfile.SYMTYPE, "../../outside_rel"
else:
    link.type, link.linkname = tarfile.LNKTYPE, "portaliq/appinfo/info.xml"
with tarfile.open(asset, "w:gz") as dst:
    for m, data in members:
        dst.addfile(m, None if data is None else io.BytesIO(data))
    dst.addfile(link)
PY_EOF
}
f_symlink_abs() { make_release "$1" portaliq "$PQ1" none; add_link_entry "$1" abs; }
f_symlink_dotdot() { make_release "$1" portaliq "$PQ1" none; add_link_entry "$1" dotdot; }
f_hardlink() { make_release "$1" portaliq "$PQ1" none; add_link_entry "$1" hard; }

fail_case "release bestaat niet (404)" f_missing "GitHub download failed" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "checksum klopt niet" f_badsha "sha256 mismatch" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "tarball heeft een andere topmap" f_wrongfolder "top folder of portaliq-$PQ1.tar.gz is 'integriq'" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "info.xml noemt een ander app-id" f_wrongid "has id 'notportaliq'" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "tarball met absoluut pad" f_abs "absolute or '..' paths" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "tarball met symlink naar een absoluut pad" f_symlink_abs "contains link entries" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "tarball met symlink naar '..'" f_symlink_dotdot "contains link entries" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "tarball met hardlink" f_hardlink "contains link entries" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "download is geen tar.gz" f_garbage "is not a readable tar.gz" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
fail_case "ongeldige pin-tekst, app blijft staan (geen appstore-fallback)" f_missing "invalid pin 'portaliq=v0.2.10'" \
    "CONDUCTION_APP_VERSIONS=portaliq=v0.2.10"

begin "nieuw: pin zonder app-id faalt luid zonder de hook te breken"
t="$(new_tenant noid)"
echo "1.0.0" > "$t/stub/enabled/opencatalogi"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=opencatalogi" "CONDUCTION_APP_VERSIONS==0.2.10"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
expect_file_has "$t/root/data/conduction-apps.log" "invalid pin '=0.2.10'"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_state "$t" "(geen)"
end "$t"

# Een andere versie in info.xml dan de pin faalt vóór er iets vervangen wordt.
fail_case "info.xml noemt een andere versie dan de pin" f_wrongver "info.xml says version '9.9.9'" \
    "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
# De nieuwe code naar custom_apps zetten faalt: de vorige versie staat terug.
f_good() { make_release "$1" portaliq "$PQ1" good; }
fail_case "verplaatsen naar custom_apps faalt, vorige versie blijft" f_good "moving into custom_apps failed" \
    "CONDUCTION_APP_VERSIONS=portaliq=$PQ1" "STUB_MV_FAIL=1"

begin "nieuw: enable faalt, de vorige (uitgeschakelde) versie staat terug"
t="$(new_tenant enablefail)"
make_app_dir "$t/root/custom_apps/portaliq" portaliq 0.2.1
make_release "$t" portaliq "$PQ1" good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1" "STUB_ENABLE_FAIL=portaliq"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
expect_file_has "$t/root/data/conduction-apps.log" "occ app:enable portaliq failed"
expect_file_has "$t/root/data/conduction-apps.log" "previous version restored"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_app "$t" custom_apps portaliq 0.2.1
expect_state "$t" "(geen)"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: enable van de nieuwe versie faalt na disable, vorige versie staat terug en weer aan"
t="$(new_tenant reenablefail)"
make_app_dir "$t/root/custom_apps/portaliq" portaliq 0.2.1
echo "0.2.1" > "$t/stub/enabled/portaliq"
make_app_dir "$t/root/apps/openconnector" openconnector 0.2.24
echo "0.2.24" > "$t/stub/enabled/openconnector"
make_release "$t" portaliq "$PQ1" good
make_release "$t" openconnector 0.2.25 good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq openconnector" "OPENCONNECTOR_VERSION=0.2.25" \
    "CONDUCTION_APP_VERSIONS=portaliq=$PQ1" "STUB_ENABLE_FAIL_VERSIONS=$PQ1 0.2.25"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
expect_file_has "$t/root/data/conduction-apps.log" "occ app:enable portaliq failed"
expect_file_has "$t/root/data/conduction-apps.log" "occ app:enable openconnector failed"
expect_file_has "$t/root/data/conduction-apps.log" "portaliq: previous version restored and enabled again"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_app "$t" custom_apps portaliq 0.2.1
expect_app "$t" apps openconnector 0.2.24
expect_app "$t" custom_apps openconnector absent
expect_eq "$(cat "$t/stub/enabled/portaliq" 2>/dev/null || echo uit)" "0.2.1" "portaliq weer aan op 0.2.1"
expect_eq "$(cat "$t/stub/enabled/openconnector" 2>/dev/null || echo uit)" "0.2.24" "openconnector weer aan op 0.2.24"
expect_eq "$(occ_status "$t")" "$STATUS_OK" "occ status na het terugzetten"
expect_state "$t" "(geen)"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: openconnector gepind op een integriq-build faalt luid en laat de gebundelde app staan"
t="$(new_tenant oc-integriq)"
# integriq-tijdperk: de repo heet integriq, het asset ook. Onder de naam
# openconnector bestaat die tarball niet, dus 404.
make_release "$t" integriq 0.4.12-unstable.20261012180338 good
make_app_dir "$t/root/apps/openconnector" openconnector 0.2.24
echo "0.2.24" > "$t/stub/enabled/openconnector"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=openconnector" "OPENCONNECTOR_VERSION=0.4.12-unstable.20261012180338"
expect_file_has "$t/root/data/conduction-apps.log" "GitHub download failed"
expect_app "$t" apps openconnector 0.2.24
expect_state "$t" "(geen)"
end "$t"

begin "nieuw: integriq zelf pinnen werkt"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=integriq" "CONDUCTION_APP_VERSIONS=integriq=0.4.12-unstable.20261012180338"
expect_app "$t" custom_apps integriq 0.4.12-unstable.20261012180338
expect_state "$t" "APPS=integriq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=;PINS=integriq=0.4.12-unstable.20261012180338"
end "$t"

begin "nieuw: na een mislukte run slaagt de volgende start als de release er is"
t="$(new_tenant retry)"
# Achtergebleven staging van een eerdere, afgebroken run (andere PID).
mkdir -p "$t/root/custom_apps/.conduction-staging-portaliq.1/portaliq"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_state "$t" "(geen)"
make_release "$t" portaliq "$PQ1" good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_app "$t" custom_apps portaliq "$PQ1"
expect_state "$t" "APPS=portaliq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=;PINS=portaliq=$PQ1"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: een afgebroken swap wordt hersteld, ook als de download daarna faalt"
t="$(new_tenant interrupted)"
# Een eerdere run (andere PID) zette portaliq opzij en werd toen gestopt.
make_app_dir "$t/root/custom_apps/.conduction-previous-portaliq.1" portaliq 0.2.1
echo "0.2.1" > "$t/stub/enabled/portaliq"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "left aside by an interrupted run"
expect_app "$t" custom_apps portaliq 0.2.1
expect_no_leftovers "$t"
end "$t"

# Een fout die blijft (tikfout in een pin, 404) mag niet elke start de dure
# maintenance draaien; de ERROR blijft wel elke start op stderr staan.
begin "nieuw: een blijvend falende pin draait bij een herstart geen maintenance"
t="$(new_tenant persistent)"
make_app_dir "$t/root/custom_apps/portaliq" portaliq 0.2.1
echo "0.2.1" > "$t/stub/enabled/portaliq"
for run in 1 2; do
    : > "$t/stub/calls"
    run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
    expect_file_has "$t/stderr" "conduction-apps ERROR"
    expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen in start $run"
done
expect_state "$t" "(geen)"
end "$t"

begin "nieuw: naast een falende pin draait maintenance alleen in de start die iets installeerde"
t="$(new_tenant persistent-mixed)"
make_release "$t" openregister "$OR1" good
for run in 1 2; do
    : > "$t/stub/calls"
    run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=openregister portaliq" \
        "CONDUCTION_APP_VERSIONS=openregister=$OR1 portaliq=$PQ1"
    expect_file_has "$t/stderr" "conduction-apps ERROR"
    cp "$t/stub/calls" "$t/calls-$run"
done
expect_file_has "$t/calls-1" "occ maintenance:repair --include-expensive"
expect_file_lacks "$t/calls-2" "maintenance:repair"
expect_file_lacks "$t/calls-2" "db:add-missing-indices"
expect_app "$t" custom_apps openregister "$OR1"
expect_state "$t" "(geen)"
end "$t"

# Gestopt NA het binnenzetten van de nieuwe code, vóór de versiecheck: de
# opzijgezette originele code gaat altijd terug, de ongecontroleerde nieuwe code
# weg, en daarna loopt de pin gewoon (met maintenance, want de versie wisselt).
interrupted_after_move() {
    make_app_dir "$1/root/custom_apps/.conduction-previous-portaliq.1" portaliq 0.2.1
    make_app_dir "$1/root/custom_apps/portaliq" portaliq "$PQ1"
    echo "0.2.1" > "$1/stub/enabled/portaliq"
}
begin "nieuw: gestopt na het binnenzetten van de nieuwe code, release beschikbaar"
t="$(new_tenant interrupted-moved)"
interrupted_after_move "$t"
make_release "$t" portaliq "$PQ1" good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "left aside by an interrupted run"
expect_app "$t" custom_apps portaliq "$PQ1"
expect_eq "$(cat "$t/stub/enabled/portaliq")" "$PQ1" "opgeslagen versie portaliq"
expect_file_has "$t/stub/calls" "occ maintenance:repair --include-expensive"
expect_state "$t" "APPS=portaliq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION=;PINS=portaliq=$PQ1"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: gestopt na enable van de nieuwe code, download faalt daarna: nieuwe code blijft"
t="$(new_tenant interrupted-enabled-404)"
interrupted_after_move "$t"
echo "$PQ1" > "$t/stub/enabled/portaliq"   # enable + migraties waren al gedaan
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "already enabled and migrated"
expect_file_has "$t/root/data/conduction-apps.log" "GitHub download failed"
expect_app "$t" custom_apps portaliq "$PQ1"
expect_eq "$(cat "$t/stub/enabled/portaliq")" "$PQ1" "opgeslagen versie portaliq"
expect_eq "$(occ_status "$t")" "$STATUS_OK" "occ status"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: gestopt tussen app:disable en app:enable, download faalt daarna: oude code terug en weer aan"
t="$(new_tenant interrupted-disabled-404)"
interrupted_after_move "$t"
mkdir -p "$t/stub/disabled"; mv "$t/stub/enabled/portaliq" "$t/stub/disabled/portaliq"   # uit, opgeslagen 0.2.1
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "enabled again after an interrupted run"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_app "$t" custom_apps portaliq 0.2.1
expect_eq "$(cat "$t/stub/enabled/portaliq" 2>/dev/null || echo uit)" "0.2.1" "portaliq weer aan op 0.2.1"
expect_eq "$(occ_status "$t")" "$STATUS_OK" "occ status"
expect_state "$t" "(geen)"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: gestopt na het binnenzetten van de nieuwe code, download faalt daarna"
t="$(new_tenant interrupted-moved-404)"
interrupted_after_move "$t"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "GitHub download failed"
expect_app "$t" custom_apps portaliq 0.2.1
expect_state "$t" "(geen)"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: app:disable faalt, vorige versie staat terug en blijft aan"
t="$(new_tenant disablefail)"
make_app_dir "$t/root/custom_apps/portaliq" portaliq 0.2.1
echo "0.2.1" > "$t/stub/enabled/portaliq"
make_release "$t" portaliq "$PQ1" good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=portaliq" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1" "STUB_DISABLE_FAIL=portaliq"
expect_file_has "$t/root/data/conduction-apps.log" "occ app:disable portaliq failed"
expect_file_has "$t/root/data/conduction-apps.log" "portaliq: previous version restored and enabled again"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_app "$t" custom_apps portaliq 0.2.1
expect_eq "$(cat "$t/stub/enabled/portaliq" 2>/dev/null || echo uit)" "0.2.1" "portaliq aan op 0.2.1"
expect_eq "$(occ_status "$t")" "$STATUS_OK" "occ status"
expect_state "$t" "(geen)"
expect_no_leftovers "$t"
end "$t"

begin "nieuw: pin voor een app die niet in CONDUCTION_APPS staat wordt niet geïnstalleerd"
t="$(new_tenant notenabled)"
make_release "$t" portaliq "$PQ1" good
echo "1.0.0" > "$t/stub/enabled/opencatalogi"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=opencatalogi" "CONDUCTION_APP_VERSIONS=portaliq=$PQ1"
expect_file_has "$t/root/data/conduction-apps.log" "portaliq is pinned but not in CONDUCTION_APPS"
expect_eq "$(wc -l < "$t/stub/curl-calls" | tr -d ' ')" "0" "downloads"
expect_app "$t" custom_apps portaliq absent
end "$t"

begin "nieuw: legacy env var wint van de generieke lijst"
t="$(new_tenant precedence)"
make_release "$t" openregister 1.1.5 good
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=openregister" "OPENREGISTER_VERSION=1.1.5" \
    "CONDUCTION_APP_VERSIONS=openregister=$OR1"
expect_app "$t" custom_apps openregister 1.1.5
expect_file_has "$t/root/data/conduction-apps.log" "openregister pinned twice"
end "$t"

# ---------------------------------------------------------------------------
# Nextcloud Office: richdocuments-app-config uit de env van nextcloud-tenants
# ---------------------------------------------------------------------------
# Adressen uit RFC 5737 (documentatie), geen echt cluster.
RD_APPS="CONDUCTION_APPS=richdocuments thematiq"
RD_URLS=("RICHDOCUMENTS_WOPI_URL=http://collabora.platform-demo.svc.cluster.local:9980"
    "RICHDOCUMENTS_PUBLIC_WOPI_URL=https://office.demo.commonground.nu"
    "RICHDOCUMENTS_WOPI_CALLBACK_URL=http://nextcloud.officeeu-prod.svc.cluster.local:8080")
RD_ALLOW="RICHDOCUMENTS_WOPI_ALLOWLIST=192.0.2.0/24"
RD_ENV=("$RD_APPS" "${RD_URLS[@]}" "$RD_ALLOW")
RD_BASE_STATE="APPS=richdocuments thematiq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION="
RD_STATE_OK="${RD_BASE_STATE};RICHDOCUMENTS=wopi_allowlist=192.0.2.0/24|wopi_url=http://collabora.platform-demo.svc.cluster.local:9980|public_wopi_url=https://office.demo.commonground.nu|wopi_callback_url=http://nextcloud.officeeu-prod.svc.cluster.local:8080"
RD_INTERNAL="nextcloud.officeeu-prod.svc.cluster.local"
setup_office() {
    echo "12.0.4" > "$1/stub/appstore/richdocuments"
    echo "1.3.0" > "$1/stub/appstore/thematiq"
    # Zoals na een installatie: de publieke host staat op index 0.
    mkdir -p "$1/stub/trusted"
    printf '%s' "officeeu.commonground.nu" > "$1/stub/trusted/0"
}
rd_value() { cat "$1/stub/appconfig/richdocuments.$2" 2>/dev/null || echo "(niet gezet)"; }
rd_sets() { grep -c '^occ config:app:set richdocuments' "$1/stub/calls" || true; }
trusted() { # <tenant>: "index=waarde" per trusted domain, gesorteerd op index
    local i out=""
    for i in $(ls "$1/stub/trusted" 2>/dev/null | sort -n); do out="${out:+$out }$i=$(cat "$1/stub/trusted/$i")"; done
    echo "${out:-(geen)}"
}

begin "office: zet de vier waarden, disable_certificate_verification en het interne trusted domain, allowlist eerst"
t="$(new_tenant office)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
expect_eq "$(wc -c < "$t/stderr" | tr -d ' ')" "0" "stderr"
expect_eq "$(rd_value "$t" wopi_url)" "http://collabora.platform-demo.svc.cluster.local:9980" "wopi_url"
expect_eq "$(rd_value "$t" public_wopi_url)" "https://office.demo.commonground.nu" "public_wopi_url"
expect_eq "$(rd_value "$t" wopi_callback_url)" "http://nextcloud.officeeu-prod.svc.cluster.local:8080" "wopi_callback_url"
expect_eq "$(rd_value "$t" wopi_allowlist)" "192.0.2.0/24" "wopi_allowlist"
expect_eq "$(rd_value "$t" disable_certificate_verification)" "no" "disable_certificate_verification"
expect_eq "$(grep '^occ config:app:set richdocuments' "$t/stub/calls" | head -1 | awk '{print $4}')" "wopi_allowlist" "eerste sleutel"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 1=$RD_INTERNAL" "trusted_domains"
[ "$(grep -n '^occ config:app:set' "$t/stub/calls" | head -1 | cut -d: -f1)" -gt \
    "$(grep -n '^occ app:enable' "$t/stub/calls" | tail -1 | cut -d: -f1)" ] || nok "config:app:set voor de installatie van de apps"
expect_file_has "$t/root/data/conduction-apps.log" "richdocuments: wopi_url set to http://collabora.platform-demo.svc.cluster.local:9980"
expect_state "$t" "$RD_STATE_OK"
expect_no_leftovers "$t"
end "$t"

begin "office: tweede start met dezelfde waarden doet niets"
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "already in desired state (skip)"
end "$t"

begin "office: een andere allowlist draait de hook opnieuw, het trusted domain komt er niet dubbel in"
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "$RD_APPS" "${RD_URLS[@]}" "RICHDOCUMENTS_WOPI_ALLOWLIST=192.0.2.0/24,198.51.100.0/24"
expect_eq "$(rd_value "$t" wopi_allowlist)" "192.0.2.0/24,198.51.100.0/24" "wopi_allowlist"
expect_eq "$(rd_sets "$t")" "5" "config:app:set-aanroepen"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 1=$RD_INTERNAL" "trusted_domains"
expect_state "$t" "${RD_STATE_OK/wopi_allowlist=192.0.2.0\/24/wopi_allowlist=192.0.2.0/24,198.51.100.0/24}"
end "$t"

begin "office: trusted_domains met een gat, het interne domein komt op de eerste vrije index erna"
t="$(new_tenant office-gap)"
setup_office "$t"
printf '%s' "extra.example.org" > "$t/stub/trusted/2"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 2=extra.example.org 3=$RD_INTERNAL" "trusted_domains"
expect_state "$t" "$RD_STATE_OK"
end "$t"

begin "office: het interne domein staat er al (eerste installatie met de component), niet nog eens"
t="$(new_tenant office-fresh)"
setup_office "$t"
printf '%s' "$RD_INTERNAL" > "$t/stub/trusted/1"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 1=$RD_INTERNAL" "trusted_domains"
expect_eq "$(grep -c '^occ config:system:set' "$t/stub/calls" || true)" "0" "config:system:set-aanroepen"
expect_state "$t" "$RD_STATE_OK"
end "$t"

begin "office: trusted domain zetten faalt, dan geen app-config en geen state"
t="$(new_tenant office-trustfail)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "STUB_TRUSTED_SET_FAIL=1"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "could not add trusted domain $RD_INTERNAL"
expect_state "$t" "(geen)"
end "$t"

begin "office: zonder allowlist (ConfigMap ontbreekt) zet de hook niets en faalt luid"
t="$(new_tenant office-noallow)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "$RD_APPS" "${RD_URLS[@]}"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "RICHDOCUMENTS_WOPI_ALLOWLIST not set"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_eq "$(cat "$t/stub/enabled/richdocuments" 2>/dev/null || echo uit)" "12.0.4" "richdocuments wel geïnstalleerd"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
expect_state "$t" "(geen)"
end "$t"

# Elke waarde hieronder moet geweigerd worden, met de melding erachter.
RD_BAD_ALLOW=(
    ",|has an empty entry"
    " |contains whitespace"
    "192.0.2.0/24,|has an empty entry"
    "192.0.2.0/24,,198.51.100.0/24|has an empty entry"
    "192.0.2.0/24, 198.51.100.0/24|contains whitespace"
    "192.0.2.0/24"$'\n'"0.0.0.0/0|contains whitespace"
    "192.0.2.0/24"$'\t'"198.51.100.0/24|contains whitespace"
    "192.0.2.0/24,198.51.100.0/24"$'\n'"|contains whitespace"
    "0.0.0.0/0|entry '0.0.0.0/0'"
    "0.0.0.0/1,128.0.0.0/1|entry '0.0.0.0/1'"
    "203.0.113.0/7|entry '203.0.113.0/7'"
    "999.999.999.999/8|entry '999.999.999.999/8'"
    "192.0.2.256/24|entry '192.0.2.256/24'"
    "0192.0.2.0/24|entry '0192.0.2.0/24'"
    "00.0.0.0/8|entry '00.0.0.0/8'"
    "192.0.2.01/32|entry '192.0.2.01/32'"
    "192.0.2.0/024|entry '192.0.2.0/024'"
    "192.0.2.0/08|entry '192.0.2.0/08'"
    "0.1.2.0/24|entry '0.1.2.0/24'"
    "192.0.2.0/33|entry '192.0.2.0/33'"
    "192.0.2.0|entry '192.0.2.0'"
)
begin "office: een ongeldige allowlist wordt geweigerd (leeg item, witruimte ook een newline, octet > 255, voorloopnul, prefix < /8, geen CIDR)"
n=0
for rd_case in "${RD_BAD_ALLOW[@]}"; do
    n=$((n + 1))
    t="$(new_tenant "office-badallow-$n")"
    setup_office "$t"
    run_hook "$t" "$NEW_HOOK" "$RD_APPS" "${RD_URLS[@]}" "RICHDOCUMENTS_WOPI_ALLOWLIST=${rd_case%%|*}"
    expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen bij '${rd_case%%|*}'"
    expect_eq "$(grep -c '^occ config:system:set' "$t/stub/calls" || true)" "0" "config:system:set-aanroepen bij '${rd_case%%|*}'"
    expect_file_has "$t/root/data/conduction-apps.log" "${rd_case#*|}"
    expect_state "$t" "(geen)"
done
end "$t"

begin "office: een URL met een pad of aanhalingsteken wordt geweigerd"
t="$(new_tenant office-badurl)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "RICHDOCUMENTS_WOPI_URL=http://collabora/'x"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "RICHDOCUMENTS_WOPI_URL"
expect_state "$t" "(geen)"
end "$t"

begin "office: public_wopi_url over http wordt geweigerd"
t="$(new_tenant office-httppublic)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "RICHDOCUMENTS_PUBLIC_WOPI_URL=http://office.demo.commonground.nu"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "RICHDOCUMENTS_PUBLIC_WOPI_URL 'http://office.demo.commonground.nu' is not a URL like https://"
expect_state "$t" "(geen)"
end "$t"

begin "office: richdocuments niet in CONDUCTION_APPS"
t="$(new_tenant office-noapp)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_URLS[@]}" "$RD_ALLOW" "CONDUCTION_APPS=thematiq"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "richdocuments is not in CONDUCTION_APPS"
expect_state "$t" "(geen)"
end "$t"

begin "office: richdocuments niet te installeren (app store weg)"
t="$(new_tenant office-nostore)"
echo "1.3.0" > "$t/stub/appstore/thematiq"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_file_has "$t/root/data/conduction-apps.log" "richdocuments: the app is not enabled"
expect_state "$t" "(geen)"
end "$t"

begin "office: config:app:set faalt halverwege, de sleutels ervoor blijven staan en de state blijft ongeschreven"
t="$(new_tenant office-setfail)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "STUB_APPCONFIG_FAIL=wopi_url"
expect_file_has "$t/root/data/conduction-apps.log" "occ config:app:set richdocuments wopi_url failed"
expect_eq "$(rd_value "$t" wopi_allowlist)" "192.0.2.0/24" "wopi_allowlist voor de fout"
expect_eq "$(rd_value "$t" public_wopi_url)" "(niet gezet)" "public_wopi_url na de fout"
expect_file_has "$t/stderr" "conduction-apps ERROR"
expect_state "$t" "(geen)"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_eq "$(rd_value "$t" public_wopi_url)" "https://office.demo.commonground.nu" "public_wopi_url bij de volgende start"
expect_state "$t" "$RD_STATE_OK"
end "$t"

begin "office: zonder Office-env geen config:app:set en geen RICHDOCUMENTS in de state"
t="$(new_tenant office-none)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
expect_eq "$(grep -c '^occ config:\(app:delete\|system\)' "$t/stub/calls" || true)" "0" "opruim-aanroepen"
expect_state "$t" "$RD_BASE_STATE"
end "$t"

begin "office uit: sleutels en trusted domain weg, richdocuments uit als het ook uit de applijst ging"
t="$(new_tenant office-off)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
expect_state "$t" "$RD_STATE_OK"
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=thematiq"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
for k in wopi_allowlist wopi_url public_wopi_url wopi_callback_url disable_certificate_verification; do
    expect_eq "$(rd_value "$t" "$k")" "(niet gezet)" "$k na uitzetten"
done
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
expect_eq "$(cat "$t/stub/disabled/richdocuments" 2>/dev/null || echo aan)" "12.0.4" "richdocuments uitgeschakeld"
expect_file_has "$t/root/data/conduction-apps.log" "richdocuments: disabled (Office switched off)"
expect_state "$t" "APPS=thematiq;OPENCATALOGI_VERSION=;OPENCONNECTOR_VERSION=;OPENREGISTER_VERSION="
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "CONDUCTION_APPS=thematiq"
expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen bij de start daarna"
end "$t"

begin "office uit, richdocuments blijft in de applijst: sleutels weg, app blijft aan met een WARNING"
t="$(new_tenant office-off-keepapp)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(rd_value "$t" wopi_url)" "(niet gezet)" "wopi_url na uitzetten"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
expect_eq "$(cat "$t/stub/enabled/richdocuments" 2>/dev/null || echo uit)" "12.0.4" "richdocuments blijft aan"
expect_file_has "$t/root/data/conduction-apps.log" "WARNING: richdocuments stays enabled without a document server"
expect_state "$t" "$RD_BASE_STATE"
end "$t"

begin "office uit, config:app:delete faalt: state blijft staan, de volgende start ruimt op"
t="$(new_tenant office-off-fail)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
run_hook "$t" "$NEW_HOOK" "$RD_APPS" "STUB_APPCONFIG_DELETE_FAIL=wopi_url"
expect_file_has "$t/root/data/conduction-apps.log" "occ config:app:delete richdocuments wopi_url failed"
expect_state "$t" "$RD_STATE_OK"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(rd_value "$t" wopi_url)" "(niet gezet)" "wopi_url bij de volgende start"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
expect_state "$t" "$RD_BASE_STATE"
end "$t"

# trusted_domains niet te lezen: nooit schrijven, want next=0 zou de publieke
# host op index 0 overschrijven.
for rd_get in fail noise garbled empty; do
    begin "office: config:system:get trusted_domains geeft '$rd_get', dan ERROR en geen config:system:set of app-config"
    t="$(new_tenant "office-get-$rd_get")"
    setup_office "$t"
    run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "STUB_TRUSTED_GET=$rd_get"
    expect_eq "$(grep -c '^occ config:system:set' "$t/stub/calls" || true)" "0" "config:system:set-aanroepen"
    expect_eq "$(rd_sets "$t")" "0" "config:app:set-aanroepen"
    expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
    expect_file_has "$t/stderr" "conduction-apps ERROR: richdocuments: could not add trusted domain $RD_INTERNAL"
    expect_state "$t" "(geen)"
    end "$t"
done

begin "office uit, trusted_domains niet te lezen: ERROR, niets verwijderd, state blijft, de volgende start ruimt op"
t="$(new_tenant office-off-get)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}"
run_hook "$t" "$NEW_HOOK" "$RD_APPS" "STUB_TRUSTED_GET=noise"
expect_eq "$(grep -c '^occ config:system:delete' "$t/stub/calls" || true)" "0" "config:system:delete-aanroepen"
expect_file_has "$t/stderr" "could not remove trusted domain $RD_INTERNAL"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 1=$RD_INTERNAL" "trusted_domains"
expect_state "$t" "$RD_STATE_OK"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains bij de volgende start"
expect_state "$t" "$RD_BASE_STATE"
end "$t"

begin "office uit na een run die nooit slaagde: de hook ruimt toch op (marker), ook als de state gelijk is"
t="$(new_tenant office-off-neverok)"
setup_office "$t"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_state "$t" "$RD_BASE_STATE"
run_hook "$t" "$NEW_HOOK" "${RD_ENV[@]}" "STUB_APPCONFIG_FAIL=wopi_url"
expect_eq "$(rd_value "$t" wopi_allowlist)" "192.0.2.0/24" "wopi_allowlist na de mislukte run"
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu 1=$RD_INTERNAL" "trusted_domains na de mislukte run"
expect_state "$t" "$RD_BASE_STATE"
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(cat "$t/rc")" "0" "exitcode"
for k in wopi_allowlist wopi_url public_wopi_url wopi_callback_url disable_certificate_verification; do
    expect_eq "$(rd_value "$t" "$k")" "(niet gezet)" "$k na uitzetten"
done
expect_eq "$(trusted "$t")" "0=officeeu.commonground.nu" "trusted_domains"
expect_file_has "$t/root/data/conduction-apps.log" "an earlier run did not finish"
[ ! -e "$t/root/data/.conduction-apps-richdocuments" ] || nok "marker staat er nog"
expect_state "$t" "$RD_BASE_STATE"
: > "$t/stub/calls"
run_hook "$t" "$NEW_HOOK" "$RD_APPS"
expect_eq "$(wc -l < "$t/stub/calls" | tr -d ' ')" "0" "occ-aanroepen bij de start daarna"
end "$t"

begin "nieuw: before-starting en post-installation zijn dezelfde tekst"
if ! cmp -s "$NEW_HOOK" "$POST_INSTALL_HOOK"; then nok "de twee hooks verschillen"; fi
[ "$(wc -l < "$NEW_HOOK")" -gt 100 ] || nok "hooktekst leeg of afgekapt"
end

echo
echo "hook-tests: ${PASSED} geslaagd, ${FAILED} gefaald"
[ "$FAILED" -eq 0 ]
