#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-demo-reset-tests.sh: tests voor de demo-reset
# (charts/tenant-demo-reset, de ApplicationSet nextcloud-tenant-demo-reset en
# het script charts/tenant-demo-reset/files/demo-reset.sh).
#
# Drie delen:
#
#   chart        helm template: uit = leeg, aan = zeven geldige resources
#                (kubeconform -strict), een verkeerde confirmWipe rendert niet,
#                paused en het wachtwoord-Secret komen goed door, het script in
#                de ConfigMap is byte-gelijk aan files/demo-reset.sh.
#   appset       het `values:`-blok van de ApplicationSet, gerenderd met Helm.
#                Helm en Argo gebruiken allebei text/template met Sprig; het
#                blok gebruikt overal `default`, dus het verschil in missingkey
#                speelt niet. Zo dekt CI het blok zonder Argo.
#   script       demo-reset.sh tegen een nep-kubectl. Bestandsoperaties in de
#                Nextcloud-container draaien ECHT, op een nep-boom onder een
#                mktemp-map (paden /var/www en /proc/1/comm worden omgezet).
#                Postgres is een map per database. `occ` is een stub die de
#                onderhoudsmodus bijhoudt en elke aanroep logt, met de stand van
#                de onderhoudsmodus erbij, zodat de volgorde toetsbaar is.
#                `kill` wordt nooit uitgevoerd, alleen gelogd.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, helm, kubeconform, jq, yq (v4), git, tar, find, cp
#
# Usage:
#   ./run-demo-reset-tests.sh            # alle cases
#   VERBOSE=1 ./run-demo-reset-tests.sh  # toon de scriptuitvoer bij een falende case

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly REPO_ROOT="${SCRIPT_DIR}/../.."
readonly CHART="${REPO_ROOT}/charts/tenant-demo-reset"
readonly SCRIPT="${CHART}/files/demo-reset.sh"
readonly APPSET="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenant-demo-reset.yaml"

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

for tool in helm kubeconform jq yq git; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool ontbreekt" >&2; exit 1; }
done

start() { CASE="$1"; CASE_OK=1; }
not() { ! "$@"; }
check() { # <omschrijving> <commando...>
    local what="$1"
    shift
    if ! "$@"; then
        printf "${RED}  mis${NC} %s: %s\n" "$CASE" "$what" >&2
        CASE_OK=0
    fi
}
finish() {
    if [ "$CASE_OK" -eq 1 ]; then
        printf "${GREEN}PASS${NC} %s\n" "$CASE"
        PASSED=$((PASSED + 1))
    else
        printf "${RED}FAIL${NC} %s\n" "$CASE" >&2
        if [ -n "${VERBOSE:-}" ] && [ -f "$WORK/out" ]; then sed 's/^/    /' "$WORK/out" >&2; fi
        FAILED=$((FAILED + 1))
    fi
}

# ---------------------------------------------------------------------------
# Deel 1: chart
# ---------------------------------------------------------------------------

ON=(--set demoReset.enabled=true --set tenant.name=zuiddrecht-prod
    --set tenant.host=cloud.zuiddrecht.nl --set demoReset.confirmWipe=zuiddrecht-prod
    --set 'demoReset.exampleSets={zuiddrecht}')

start "chart: uit rendert niets"
out="$(helm template t "$CHART" -n zuiddrecht-prod)"
check "lege render" test -z "${out//[[:space:]]/}"
finish

start "chart: aan rendert zeven geldige resources"
helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" >"$WORK/on.yaml"
check "kubeconform -strict" kubeconform -strict -summary "$WORK/on.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/on.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ConfigMap kind: CronJob kind: CronJob kind: NetworkPolicy kind: Role kind: RoleBinding kind: ServiceAccount "
check "reset-CronJob niet gepauzeerd" test "$(yq 'select(.kind == "CronJob" and .metadata.name == "demo-reset") | .spec.suspend' "$WORK/on.yaml")" = "false"
check "golden-CronJob altijd suspend" test "$(yq 'select(.kind == "CronJob" and .metadata.name == "demo-reset-golden") | .spec.suspend' "$WORK/on.yaml")" = "true"
check "Role alleen pods get/list en pods/exec create/get" test \
    "$(yq -o=json 'select(.kind == "Role") | .rules' "$WORK/on.yaml" | jq -c .)" = \
    '[{"apiGroups":[""],"resources":["pods"],"verbs":["get","list"]},{"apiGroups":[""],"resources":["pods/exec"],"verbs":["create","get"]}]'
# yq zet er één regeleinde achter; $(...) haalt aan beide kanten alle
# afsluitende regeleindes weg, de rest moet byte-gelijk zijn.
check "script in ConfigMap gelijk aan files/demo-reset.sh" test \
    "$(yq 'select(.kind == "ConfigMap") | .data["demo-reset.sh"]' "$WORK/on.yaml")" = "$(cat "$SCRIPT")"
check "geen requests (Resource Policy)" not grep -q 'requests:' "$WORK/on.yaml"
check "image op tag en digest" test \
    "$(yq -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].image' "$WORK/on.yaml" | sort -u)" = \
    "alpine/k8s:1.29.2@sha256:a51aa37f0a34ff827c7f2f9cb7f6fbb8f0e290fa625341be14c2fcc4b1880f60"
finish

start "chart: egress van de Job-pods is beperkt (NetworkPolicy)"
np() { yq -o=json -I=0 "select(.kind == \"NetworkPolicy\") | $1" "$WORK/on.yaml"; }
check "selecteert de Job-pods" test "$(np .spec.podSelector.matchLabels)" = '{"app.kubernetes.io/name":"tenant-demo-reset"}'
check "label van de pod-template past" test \
    "$(yq 'select(.kind == "CronJob" and .metadata.name == "demo-reset") | .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/name"]' "$WORK/on.yaml")" = "tenant-demo-reset"
check "policyTypes alleen Egress" test "$(np .spec.policyTypes)" = '["Egress"]'
check "drie egress-regels: DNS, API-server, Nextcloud" test "$(np '.spec.egress | length')" = "3"
check "API-server alleen op 443 en 6443" test "$(np '.spec.egress[1].ports | map(.port)')" = '[443,6443]'
check "Nextcloud-pods" test "$(np .spec.egress[2].to[0].podSelector.matchLabels)" = '{"app.kubernetes.io/name":"nextcloud"}'
finish

start "admission policy: ServiceAccount demo-reset alleen voor de Jobs van de chart"
VAP="$REPO_ROOT/nextcloud-platform/platform/demo-reset-admission/demo-reset-serviceaccount.yaml"
check "kubeconform -strict" kubeconform -strict "$VAP" >/dev/null
vap_rules="$(yq -N 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations[].expression' "$VAP")"
check "match op serviceAccountName demo-reset" grep -qF "object.spec.serviceAccountName == 'demo-reset'" "$VAP"
check "eist het label van de chart" grep -qF "object.metadata.labels['app.kubernetes.io/name'] == 'tenant-demo-reset'" <<<"$vap_rules"
check "eist een Job als eigenaar" grep -qF "o.kind == 'Job'" <<<"$vap_rules"
check "geen debug-containers" grep -qF "request.subResource != 'ephemeralcontainers'" <<<"$vap_rules"
chart_image="$(yq '.image.repository + ":" + .image.tag + "@" + .image.digest' "$CHART/values.yaml")"
check "image in de policy gelijk aan de chart ($chart_image)" grep -qF "c.image == '$chart_image'" <<<"$vap_rules"
check "binding weigert (Deny)" test "$(yq -N -o=json -I=0 'select(.kind == "ValidatingAdmissionPolicyBinding") | .spec.validationActions' "$VAP")" = '["Deny"]'
check "eigen Application in platform-components" grep -qF 'path: nextcloud-platform/platform/demo-reset-admission' \
    "$REPO_ROOT/nextcloud-platform/argo/applicationsets/nextcloud-platform-components.yaml"
check "AppProject staat de policy toe" test "$(yq '[.spec.clusterResourceWhitelist[] | select(.group == "admissionregistration.k8s.io") | .kind] | sort | join(",")' \
    "$REPO_ROOT/nextcloud-platform/argo/projects/nextcloud-platform-core.yaml")" = "ValidatingAdmissionPolicy,ValidatingAdmissionPolicyBinding"
finish

start "chart: limitApps komt als env door, en ontbreekt als hij leeg is"
reset_env() { yq "select(.metadata.name == \"demo-reset\") | .spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == \"$2\") | .value" "$1"; }
check "zonder limitApps geen LIMIT_APPS-env" test -z "$(reset_env "$WORK/on.yaml" LIMIT_APPS)"
helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'demoReset.limitApps.apps={dossiq,mail}' \
    --set 'demoReset.limitApps.exceptGroups={inwoners}' >"$WORK/l.yaml"
check "kubeconform" kubeconform -strict "$WORK/l.yaml" >/dev/null
check "LIMIT_APPS" test "$(reset_env "$WORK/l.yaml" LIMIT_APPS)" = "dossiq mail"
check "LIMIT_EXCEPT_GROUPS" test "$(reset_env "$WORK/l.yaml" LIMIT_EXCEPT_GROUPS)" = "inwoners"
finish

start "chart: verkeerde confirmWipe rendert niet"
set +e
err="$(helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set demoReset.confirmWipe=alkmaar-prod 2>&1)"
rc=$?
set -e
check "exit niet 0" test "$rc" -ne 0
check "melding noemt confirmWipe" grep -qF 'confirmWipe moet letterlijk de tenantnaam zijn' <<<"$err"
finish

start "chart: paused en wachtwoord-Secret"
helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set demoReset.paused=true \
    --set demoReset.exampleSetPasswordSecret=demo-reset-password >"$WORK/p.yaml"
check "kubeconform" kubeconform -strict "$WORK/p.yaml" >/dev/null
check "reset-CronJob suspend" test "$(yq 'select(.kind == "CronJob" and .metadata.name == "demo-reset") | .spec.suspend' "$WORK/p.yaml")" = "true"
check "PASSWORD_FILE gezet" grep -qF 'value: /secrets/demo-password' "$WORK/p.yaml"
check "Secret-volume" grep -qF 'secretName: "demo-reset-password"' "$WORK/p.yaml"
finish

# ---------------------------------------------------------------------------
# Deel 2: het values-blok van de ApplicationSet
# ---------------------------------------------------------------------------

render_appset_values() { # <tenantbestand> -> values op stdout
    local c="$WORK/appset-chart"
    rm -rf "$c" && mkdir -p "$c/templates"
    printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
    { printf '{{- with .Values }}\n'; yq -r '.spec.template.spec.source.helm.values' "$APPSET"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
    helm template a "$c" -f "$1" --show-only templates/values.yaml | sed '1,/^# Source:/d'
}

start "appset: volledig blok"
cat >"$WORK/t1.yaml" <<'EOF'
tenant:
  name: zuiddrecht-prod
  environment: prod
  hostname: cloud.zuiddrecht.nl
  components:
    demoReset:
      enabled: true
      confirmWipe: zuiddrecht-prod
      schedule: "30 2 * * *"
      paused: true
      exampleSets: [zuiddrecht, extra]
      exampleSetMode: reinstall
      exampleSetPasswordSecret: demo-reset-password
      limitApps:
        apps: [dossiq, mail]
        exceptGroups: [inwoners]
EOF
render_appset_values "$WORK/t1.yaml" >"$WORK/v1.yaml"
check "host uit tenant.hostname" test "$(yq .tenant.host "$WORK/v1.yaml")" = "cloud.zuiddrecht.nl"
check "schedule" test "$(yq .demoReset.schedule "$WORK/v1.yaml")" = "30 2 * * *"
check "chart-default gelijk aan appset-default" test "$(yq .demoReset.schedule "$CHART/values.yaml")" = "30 1 * * *"
check "paused" test "$(yq .demoReset.paused "$WORK/v1.yaml")" = "true"
check "exampleSets" test "$(yq -o=json -I=0 .demoReset.exampleSets "$WORK/v1.yaml")" = '["zuiddrecht","extra"]'
check "mode" test "$(yq .demoReset.exampleSetMode "$WORK/v1.yaml")" = "reinstall"
check "limitApps.apps" test "$(yq -o=json -I=0 .demoReset.limitApps.apps "$WORK/v1.yaml")" = '["dossiq","mail"]'
check "limitApps.exceptGroups" test "$(yq -o=json -I=0 .demoReset.limitApps.exceptGroups "$WORK/v1.yaml")" = '["inwoners"]'
helm template t "$CHART" -n zuiddrecht-prod -f "$WORK/v1.yaml" >"$WORK/v1.manifests.yaml"
check "chart rendert met deze values" kubeconform -strict "$WORK/v1.manifests.yaml" >/dev/null
finish

start "appset: minimaal blok krijgt defaults en afgeleide host"
cat >"$WORK/t2.yaml" <<'EOF'
tenant:
  name: demo-accept
  environment: accept
  components:
    demoReset:
      enabled: true
      confirmWipe: demo-accept
EOF
render_appset_values "$WORK/t2.yaml" >"$WORK/v2.yaml"
check "afgeleide host" test "$(yq .tenant.host "$WORK/v2.yaml")" = "demo.accept.commonground.nu"
check "schedule default" test "$(yq .demoReset.schedule "$WORK/v2.yaml")" = "30 1 * * *"
check "paused default" test "$(yq .demoReset.paused "$WORK/v2.yaml")" = "false"
check "exampleSets leeg" test "$(yq -o=json -I=0 .demoReset.exampleSets "$WORK/v2.yaml")" = '[]'
check "mode default" test "$(yq .demoReset.exampleSetMode "$WORK/v2.yaml")" = "install"
check "limitApps.apps leeg" test "$(yq -o=json -I=0 .demoReset.limitApps.apps "$WORK/v2.yaml")" = '[]'
helm template t "$CHART" -n demo-accept -f "$WORK/v2.yaml" >"$WORK/v2.manifests.yaml"
check "chart rendert met deze values" kubeconform -strict "$WORK/v2.manifests.yaml" >/dev/null
finish

start "appset: een waarde met aanhalingsteken en regeleinde blijft één string"
cat >"$WORK/t3.yaml" <<'EOF'
tenant:
  name: demo-accept
  environment: accept
  components:
    demoReset:
      enabled: true
      confirmWipe: "demo-accept\"\nimage:\n  repository: evil/image"
      schedule: "1 2 * * *\"\nimage: evil"
EOF
render_appset_values "$WORK/t3.yaml" >"$WORK/v3.yaml"
check "geldige YAML" yq '.' "$WORK/v3.yaml" >/dev/null
check "geen image-sleutel erbij" test "$(yq 'has("image")' "$WORK/v3.yaml")" = "false"
check "confirmWipe is de letterlijke string" test "$(yq -o=json -I=0 '.demoReset.confirmWipe' "$WORK/v3.yaml")" = '"demo-accept\"\nimage:\n  repository: evil/image"'
# shellcheck disable=SC2016 # het patroon zoekt een letterlijke $dr
check "geen ongeëscapete \$dr-scalar in het blok" not grep -nE '\{\{[^}]*\$dr\.[a-zA-Z]+[^|}]*\}\}' "$APPSET"
check "geen scalar tussen aanhalingstekens" not grep -nE ': "\{\{' <(yq -r '.spec.template.spec.source.helm.values' "$APPSET")
finish

start "appset: selector matcht alleen enabled true"
check "selector-key" test "$(yq '.spec.generators[0].selector.matchExpressions[0].key' "$APPSET")" = "tenant.components.demoReset.enabled"
check "selector-waarde" test "$(yq -o=json -I=0 '.spec.generators[0].selector.matchExpressions[0].values' "$APPSET")" = '["true"]'
finish

start "appset: uitzetten haalt de CronJobs weg (geen preserveResourcesOnDeletion)"
check "preserveResourcesOnDeletion false" test "$(yq '.spec.syncPolicy.preserveResourcesOnDeletion // false' "$APPSET")" = "false"
check "resources-finalizer in het template" test \
    "$(yq -o=json -I=0 '.spec.template.metadata.finalizers' "$APPSET")" = '["resources-finalizer.argocd.argoproj.io"]'
finish

# ---------------------------------------------------------------------------
# Deel 2b: classify-change.sh. Een tenantbestand dat de reset aanzet, is een
# platformwijziging en wordt niet automatisch gepromoveerd.
# ---------------------------------------------------------------------------

classify() { # <repo> <base> <head> -> classification
    (cd "$1" && bash nextcloud-platform/scripts/classify-change.sh "$2" "$3" | sed -n 's/^classification=//p')
}
CR="$WORK/classify-repo"
mkdir -p "$CR/nextcloud-platform/scripts" "$CR/nextcloud-platform/values/tenants"
cp "$REPO_ROOT/nextcloud-platform/scripts/classify-change.sh" "$CR/nextcloud-platform/scripts/"
TF="$CR/nextcloud-platform/values/tenants/tenant-zuiddrecht-prod.yaml"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n' >"$TF"
git -C "$CR" init -q && git -C "$CR" -c user.name=t -c user.email=t@t add -A && git -C "$CR" -c user.name=t -c user.email=t@t commit -qm base
c_base="$(git -C "$CR" rev-parse HEAD)"
commit_tf() { git -C "$CR" -c user.name=t -c user.email=t@t commit -qam "$1" && git -C "$CR" rev-parse HEAD; }

start "classify-change: demoReset aanzetten is platform, andere tenantwijziging niet"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n' >"$TF"
c_other="$(commit_tf other)"
check "gewone tenantwijziging blijft tenant-additive" test "$(classify "$CR" "$c_base" "$c_other")" = "tenant-additive"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoReset:\n      enabled: true\n      confirmWipe: zuiddrecht-prod\n' >"$TF"
c_on="$(commit_tf on)"
check "demoReset aanzetten is platform" test "$(classify "$CR" "$c_other" "$c_on")" = "platform"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoReset:\n      enabled: True\n      confirmWipe: zuiddrecht-prod\n      paused: true\n' >"$TF"
c_change="$(commit_tf change)"
check "wijzigen terwijl hij aan staat (ook True) is platform" test "$(classify "$CR" "$c_on" "$c_change")" = "platform"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoReset:\n      enabled: false\n' >"$TF"
c_off="$(commit_tf off)"
check "uitzetten blijft tenant-additive" test "$(classify "$CR" "$c_change" "$c_off")" = "tenant-additive"
check "melding noemt het bestand" grep -qF 'tenant-zuiddrecht-prod.yaml' <(cd "$CR" && bash nextcloud-platform/scripts/classify-change.sh "$c_other" "$c_on")
finish

# ---------------------------------------------------------------------------
# Deel 3: het script tegen een nep-kubectl
# ---------------------------------------------------------------------------

STUBS="$WORK/stubs"
mkdir -p "$STUBS"

# kubectl: get pods / get pod / exec. Alles komt in $FAKE_STATE/kubectl.log.
cat >"$STUBS/kubectl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
S="$FAKE_STATE"
echo "$*" >>"$S/kubectl.log"
if [ "$1" = "get" ]; then
    case "$*" in
        *"app.kubernetes.io/name=tenant-demo-reset"*) echo -n "${FAKE_OWN_PODS-demo-reset-job-x}" ;;
        *"batch.kubernetes.io/job-name"*)
            n="$(cat "$S/cronjob-pods" 2>/dev/null || echo 0)"
            [ "$n" -gt 0 ] && { echo -n "nextcloud-cron-123"; echo $((n - 1)) >"$S/cronjob-pods"; } ;;
        *"app.kubernetes.io/name=nextcloud,"*)
            for p in ${FAKE_NC_PODS-nextcloud-abc}; do printf '%s %s\n' "$p" "${FAKE_NC_READY-True}"; done ;;
        *"app.kubernetes.io/name=postgresql,"*) printf 'nextcloud-postgresql-0 %s\n' "${FAKE_PG_READY-True}" ;;
        *"{.spec.containers[*].name}"*) echo -n "${FAKE_CONTAINERS-nextcloud nextcloud-nginx nextcloud-cron}" ;;
        *) echo "nep-kubectl: onbekende get: $*" >&2; exit 1 ;;
    esac
    exit 0
fi
[ "$1" = "exec" ] || { echo "nep-kubectl: onbekend: $*" >&2; exit 1; }
shift
container=""
while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    case "$1" in -c) container="$2"; shift 2 ;; *) shift ;; esac
done
shift
case "$container" in
postgresql)
    if [ "$1" = "df" ]; then
        printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/pg 8388608 0 %s 0%% /bitnami\n' "${FAKE_PG_DF_KB-8000000}"
        exit 0
    fi
    if [ "$1" = "printenv" ]; then
        case "$2" in POSTGRES_DATABASE) echo nextcloud ;; POSTGRES_USER) echo nextcloud ;; *) exit 1 ;; esac
        exit 0
    fi
    exec "$FAKE_STUBS/fake-sql" "${@: -1}"
    ;;
nextcloud-cron)
    n="$(cat "$S/cron" 2>/dev/null || echo 0)"
    echo "$n"
    [ "$n" -gt 0 ] && echo $((n - 1)) >"$S/cron"
    exit 0
    ;;
nextcloud)
    if [ "$1" = "kill" ]; then echo "kill $*" >>"$S/occ.log"; exit 0; fi
    args=()
    for a in "$@"; do
        a="${a//\/var\/www/$FAKE_ROOT/var/www}"
        a="${a//\/proc\/1\/comm/$FAKE_ROOT/proc/1/comm}"
        args+=("$a")
    done
    if [ -n "${FAKE_SLEEP_EXEC:-}" ] && [[ "${args[*]}" == *"$FAKE_SLEEP_EXEC"* ]]; then
        touch "$S/sleeping"
        exec sleep 30
    fi
    if [ -n "${FAKE_FAIL_EXEC:-}" ] && [[ "${args[*]}" == *"$FAKE_FAIL_EXEC"* ]]; then
        echo "nep-kubectl: faalinjectie op '$FAKE_FAIL_EXEC'" >&2
        exit 1
    fi
    PATH="$FAKE_STUBS:$PATH" exec "${args[@]}"
    ;;
*) echo "nep-kubectl: onbekende container '$container'" >&2; exit 1 ;;
esac
EOF

# df -Pk <pad> in de Nextcloud-container: met FAKE_DF_KB een vaste vrije ruimte.
cat >"$STUBS/df" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_DF_KB:-}" ]; then
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/nc 52428800 0 %s 0%% /var/www\n' "$FAKE_DF_KB"
    exit 0
fi
exec /bin/df "$@"
EOF

# chown: de tests draaien niet als root; log alleen wat er gevraagd werd.
cat >"$STUBS/chown" <<'EOF'
#!/usr/bin/env bash
echo "chown $*" >>"$FAKE_STATE/chown.log"
EOF

# su -p www-data -s /bin/sh -c "<cmd>": draai <cmd> met dezelfde omgeving.
cat >"$STUBS/su" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != "-c" ]; do shift; done
exec sh -c "$2"
EOF

# php <pad>/occ <args>: de occ-stub. Logt "maint=<0|1> <args>".
cat >"$STUBS/php" <<'EOF'
#!/usr/bin/env bash
S="$FAKE_STATE"
shift
m=0; [ -f "$S/maintenance" ] && m=1
line="maint=$m $*"
[ -n "${OC_PASS:-}" ] && line="$line OC_PASS=$OC_PASS"
echo "$line" >>"$S/occ.log"
if [ -n "${FAKE_FAIL_OCC:-}" ] && [[ "$*" == *"$FAKE_FAIL_OCC"* ]]; then exit 1; fi
# Zonder live database start occ niet (Util::needUpgrade leest de apps uit de
# database); alleen maintenance:mode schrijft config.php en werkt nog.
if [ ! -d "$S/db/nextcloud" ] && [[ "$*" != maintenance:mode* ]]; then
    echo "occ-stub: database nextcloud bestaat niet" >&2; exit 1
fi
case "$*" in
    "status --output=json")
        up=false; [ -f "$S/needs-upgrade" ] && up=true
        # Een upgrade die pas na het terugzetten opduikt (terwijl de marker staat).
        [ -n "${FAKE_UPGRADE_DURING_RESET:-}" ] && [ -f "$FAKE_ROOT/var/www/demo-reset/reset-in-progress" ] && up=true
        mm=false; [ "$m" = 1 ] && mm=true
        v="${FAKE_NC_VERSION-32.0.13.1}"
        echo "{\"installed\":true,\"version\":\"$v\",\"versionstring\":\"${v%.*}\",\"maintenance\":$mm,\"needsDbUpgrade\":$up}" ;;
    "config:system:get instanceid") echo "${FAKE_INSTANCEID-oc1234}" ;;
    "config:system:get dbtableprefix") echo "oc_" ;;
    "config:system:get objectstore")
        [ -n "${FAKE_OBJECTSTORE_ERROR:-}" ] && { echo "PHP Fatal error: faalinjectie" >&2; exit 255; }
        [ -n "${FAKE_OBJECTSTORE:-}" ] && { echo S3; exit 0; }; exit 1 ;;
    "config:system:get objectstore_multibucket") [ -n "${FAKE_MULTIBUCKET:-}" ] && { echo S3; exit 0; }; exit 1 ;;
    "maintenance:mode --on") touch "$S/maintenance" ;;
    "maintenance:mode --off") rm -f "$S/maintenance" ;;
    "app:list --output=json")
        if [ -f "$S/apps.json" ]; then cat "$S/apps.json"; else
            echo '{"enabled":{"openregister":"2.1.41","dossiq":"0.4.53","spreed":"22.0.0"},"disabled":{"mail":"5.0.0"}}'
        fi ;;
    "app:disable "*) ;;
    "group:list --output=json") echo "${FAKE_GROUPS-{\"admin\":[\"admin\"],\"inwoners\":[],\"medewerkers\":[]}}" ;;
    "app:enable --groups="*)
        if [ -n "${FAKE_NO_GROUP_LIMIT:-}" ] && [[ "$*" == *" $FAKE_NO_GROUP_LIMIT" ]]; then
            echo "$FAKE_NO_GROUP_LIMIT can't be enabled for groups." >&2; exit 1
        fi ;;
    "app:enable "*) rm -f "$S/needs-upgrade" ;;
    "upgrade") rm -f "$S/needs-upgrade" ;;
    "memcache:distributed:clear") ;;
    openregister:example-set:*)
        # App-commando's laden niet in onderhoudsmodus (core Console\Application).
        if [ "$m" = 1 ]; then echo "Command not found" >&2; exit 1; fi ;;
    *) echo "occ-stub: onbekend: $*" >&2; exit 1 ;;
esac
EOF

# Postgres als een map per database: $FAKE_STATE/db/<naam>/{content,template,comment}.
cat >"$STUBS/fake-sql" <<'EOF'
#!/usr/bin/env bash
S="$FAKE_STATE/db"
q="$1"
echo "$q" >>"$FAKE_STATE/sql.log"
if [ -n "${FAKE_FAIL_SQL:-}" ] && [[ "$q" =~ $FAKE_FAIL_SQL ]]; then echo "ERROR: faalinjectie" >&2; exit 1; fi
if [[ "$q" =~ ^SELECT\ 1\ FROM\ pg_database\ WHERE\ datname\ =\ \'([a-z_]+)\'$ ]]; then
    [ -d "$S/${BASH_REMATCH[1]}" ] && echo 1; exit 0
elif [[ "$q" =~ ^SELECT\ count\(pg_terminate_backend ]]; then
    echo 0
elif [[ "$q" =~ ^CREATE\ DATABASE\ \"([a-z_]+)\"\ TEMPLATE\ \"([a-z_]+)\" ]]; then
    d="${BASH_REMATCH[1]}"; t="${BASH_REMATCH[2]}"
    [ -d "$S/$t" ] && [ ! -d "$S/$d" ] || { echo "ERROR: create $d from $t" >&2; exit 1; }
    mkdir "$S/$d" && cp "$S/$t/content" "$S/$d/content"
elif [[ "$q" =~ ^ALTER\ DATABASE\ \"([a-z_]+)\"\ RENAME\ TO\ \"([a-z_]+)\"$ ]]; then
    [ -d "$S/${BASH_REMATCH[1]}" ] && [ ! -d "$S/${BASH_REMATCH[2]}" ] || { echo "ERROR: rename" >&2; exit 1; }
    mv "$S/${BASH_REMATCH[1]}" "$S/${BASH_REMATCH[2]}"
elif [[ "$q" =~ ^ALTER\ DATABASE\ \"([a-z_]+)\"\ WITH\ IS_TEMPLATE\ (true|false) ]]; then
    [ -d "$S/${BASH_REMATCH[1]}" ] || exit 1
    echo "${BASH_REMATCH[2]}" >"$S/${BASH_REMATCH[1]}/template"
elif [[ "$q" =~ ^DROP\ DATABASE\ \"([a-z_]+)\" ]]; then
    [ "$(cat "$S/${BASH_REMATCH[1]}/template" 2>/dev/null)" = "true" ] && { echo "ERROR: cannot drop a template database" >&2; exit 1; }
    rm -rf "${S:?}/${BASH_REMATCH[1]}"
elif [[ "$q" =~ ^COMMENT\ ON\ DATABASE\ \"([a-z_]+)\"\ IS\ \'(.*)\'$ ]]; then
    echo "${BASH_REMATCH[2]}" >"$S/${BASH_REMATCH[1]}/comment"
elif [[ "$q" =~ datname\ =\ \'([a-z_]+)\'$ ]] && [[ "$q" == *shobj_description* ]]; then
    cat "$S/${BASH_REMATCH[1]}/comment" 2>/dev/null; exit 0
elif [[ "$q" == *pg_size_pretty* ]]; then
    echo "8 MB"
elif [[ "$q" =~ ^SELECT\ pg_database_size\(\'([a-z_]+)\'\)$ ]]; then
    [ -d "$S/${BASH_REMATCH[1]}" ] || { echo "ERROR: database bestaat niet" >&2; exit 1; }
    echo "${FAKE_DB_BYTES-8388608}"
elif [ "$q" = "SHOW data_directory" ]; then
    echo /bitnami/postgresql/data
elif [ "$q" = "SELECT count(*) FROM oc_authtoken WHERE type = 1" ]; then
    echo "${FAKE_APP_PASSWORDS-0}"
elif [ "$q" = "SELECT to_regclass('oc_oauth2_clients') IS NOT NULL" ]; then
    echo t
elif [ "$q" = "SELECT count(*) FROM oc_oauth2_clients" ]; then
    echo "${FAKE_OAUTH_CLIENTS-0}"
elif [[ "$q" == *"FROM oc_group_user WHERE gid = 'admin'" ]]; then
    echo "admin,sanne"
else
    echo "fake-sql: onbekend: $q" >&2; exit 1
fi
EOF

# curl -fsS ... -H "Host: x" <url>: status.php uit de stand van de stub.
cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_STATE/curl.log"
mm=false; [ -f "$FAKE_STATE/maintenance" ] && mm=true
echo "{\"installed\":true,\"maintenance\":$mm}"
EOF
chmod +x "$STUBS"/*

# Een verse tenant: live database "bezoekers", een datamap met logs, de
# state van de apps-hook en gebruikersbestanden.
new_tenant() {
    export FAKE_ROOT="$WORK/root" FAKE_STATE="$WORK/state" FAKE_STUBS="$STUBS"
    rm -rf "$FAKE_ROOT" "$FAKE_STATE"
    mkdir -p "$FAKE_STATE/db/nextcloud" "$FAKE_ROOT/proc/1" "$FAKE_ROOT/var/www/html/data/sanne/files" \
        "$FAKE_ROOT/var/www/html/data/appdata_oc1234"
    echo "php-fpm" >"$FAKE_ROOT/proc/1/comm"
    echo "demo" >"$FAKE_STATE/db/nextcloud/content"
    local d="$FAKE_ROOT/var/www/html/data"
    echo "brief" >"$d/sanne/files/brief.txt"
    echo "preview" >"$d/appdata_oc1234/p"
    echo "# Nextcloud data directory" >"$d/.ocdata"
    echo "log-voor" >"$d/nextcloud.log"
    echo "hook-state" >"$d/.conduction-apps-state"
    : >"$FAKE_STATE/kubectl.log"
    : >"$FAKE_STATE/occ.log"
    unset FAKE_FAIL_EXEC FAKE_FAIL_OCC FAKE_FAIL_SQL FAKE_OBJECTSTORE FAKE_INSTANCEID FAKE_OWN_PODS FAKE_NC_PODS \
        FAKE_GROUPS FAKE_NO_GROUP_LIMIT FAKE_NC_VERSION FAKE_NC_READY FAKE_PG_READY FAKE_UPGRADE_DURING_RESET \
        FAKE_OBJECTSTORE_ERROR FAKE_MULTIBUCKET FAKE_CONTAINERS FAKE_SLEEP_EXEC FAKE_DF_KB FAKE_PG_DF_KB FAKE_DB_BYTES FAKE_APP_PASSWORDS FAKE_OAUTH_CLIENTS
}

# Bezoekers doen dingen: database anders, een upload, een verwijderd bestand,
# meer log.
visitors_were_here() {
    local d="$FAKE_ROOT/var/www/html/data"
    echo "bezoekers" >"$FAKE_STATE/db/nextcloud/content"
    mkdir -p "$d/bezoeker1/files" && echo "upload" >"$d/bezoeker1/files/upload.pdf"
    rm -f "$d/sanne/files/brief.txt"
    echo "log-na" >"$d/nextcloud.log"
    echo "hook-state-nieuw" >"$d/.conduction-apps-state"
}

run_script() { # <mode> ; zet RC en schrijft uitvoer naar $WORK/out
    set +e
    script_env "$@" >"$WORK/out" 2>&1
    RC=$?
    set -e
}

script_env() {
    env PATH="$STUBS:$PATH" KUBECTL="$STUBS/kubectl" CURL="$STUBS/curl" WAIT_STEP=0 CRON_WAIT_TRIES=3 \
        POD_NAMESPACE=zuiddrecht-prod TENANT_NAME=zuiddrecht-prod TENANT_HOST=cloud.zuiddrecht.nl \
        CONFIRM_WIPE="${CONFIRM:-zuiddrecht-prod}" EXAMPLE_SETS="${SETS-zuiddrecht}" \
        EXAMPLE_SET_MODE="${SETMODE:-install}" PASSWORD_FILE="${PWFILE:-}" \
        LIMIT_APPS="${LIMITAPPS-}" LIMIT_EXCEPT_GROUPS="${LIMITEXCEPT-}" \
        REQUESTED_BY="${REQUESTER-ruben@conduction.nl}" \
        bash "$SCRIPT" "$1"
}

db() { cat "$FAKE_STATE/db/$1/content" 2>/dev/null || echo "<geen>"; }
maint_on_now() { [ -f "$FAKE_STATE/maintenance" ]; }
data() { echo "$FAKE_ROOT/var/www/html/data/$1"; }
# Regelnummer van de eerste occ-aanroep die op het patroon past (0 = geen).
occ_line() { grep -n -m1 -F -- "$1" "$FAKE_STATE/occ.log" | cut -d: -f1 || true; }
before() { local a b; a="$(occ_line "$1")"; b="$(occ_line "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }

golden_ready() {
    new_tenant
    run_script golden
    [ "$RC" -eq 0 ] || { cat "$WORK/out" >&2; echo "golden_ready faalde" >&2; exit 1; }
    : >"$FAKE_STATE/occ.log"
}

start "script: golden neemt database en datamap, zonder logs en hook-state"
new_tenant
echo 2 >"$FAKE_STATE/cron"
run_script golden
check "exit 0" test "$RC" -eq 0
check "gouden database is kopie" test "$(db nextcloud_demo_golden)" = "demo"
check "gouden database is template" test "$(cat "$FAKE_STATE/db/nextcloud_demo_golden/template")" = "true"
id="$(cat "$FAKE_ROOT/var/www/demo-reset/golden/COMPLETE" 2>/dev/null || true)"
check "COMPLETE heeft een id" test -n "$id"
check "database-commentaar hoort bij COMPLETE" test "$(cat "$FAKE_STATE/db/nextcloud_demo_golden/comment")" = "demo-reset $id"
check "manifest instanceid" test "$(jq -r .instanceid "$FAKE_ROOT/var/www/demo-reset/golden/manifest.json")" = "oc1234"
check "brief.txt in de momentopname" test -f "$FAKE_ROOT/var/www/demo-reset/golden/data/sanne/files/brief.txt"
check "nextcloud.log niet in de momentopname" test ! -e "$FAKE_ROOT/var/www/demo-reset/golden/data/nextcloud.log"
check ".conduction-apps-state niet in de momentopname" test ! -e "$FAKE_ROOT/var/www/demo-reset/golden/data/.conduction-apps-state"
check "geen incoming-database over" test ! -d "$FAKE_STATE/db/nextcloud_demo_incoming"
check "onderhoudsmodus weer uit" not maint_on_now
check "eerst onderhoud, dan kopie" grep -q 'CREATE DATABASE "nextcloud_demo_incoming" TEMPLATE "nextcloud"' "$FAKE_STATE/sql.log"
check "gewacht op cron" test "$(cat "$FAKE_STATE/cron")" = "0"
finish

start "script: SIGTERM na maint_on zet onderhoud weer uit (deadline of eviction)"
new_tenant
FAKE_SLEEP_EXEC='tar -cf' script_env golden >"$WORK/out" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -f "$FAKE_STATE/sleeping" ] && break; sleep 0.1; done
check "script hing in de kopie" test -f "$FAKE_STATE/sleeping"
check "onderhoud stond aan" maint_on_now
# $pid is de subshell van de functie; het script zelf is zijn kind (env doet exec).
script_pid="$(pgrep -P "$pid" | head -n1)"
kill -TERM "$script_pid"
set +e
wait "$pid"
RC=$?
set -e
check "exit 143" test "$RC" -eq 143
check "onderhoudsmodus weer uit" not maint_on_now
check "melding" grep -qF 'SIGTERM of SIGINT ontvangen' "$WORK/out"
check "geen gouden database" test ! -d "$FAKE_STATE/db/nextcloud_demo_golden"
finish

start "chart: terminationGracePeriodSeconds voor on_exit"
check "grace period gezet" test "$(yq 'select(.kind == "CronJob" and .metadata.name == "demo-reset") | .spec.jobTemplate.spec.template.spec.terminationGracePeriodSeconds' "$WORK/on.yaml")" = "120"
finish

start "script: golden weigert vóór onderhoud als de datamap of database niet past"
new_tenant
FAKE_DF_KB=1 run_script golden
check "exit 1" test "$RC" -eq 1
check "melding datamap" grep -qF 'te weinig ruimte voor de kopie van de datamap' "$WORK/out"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
check "geen incoming-map" test ! -e "$FAKE_ROOT/var/www/demo-reset/incoming"
new_tenant
FAKE_PG_DF_KB=1 run_script golden
check "postgres: exit 1" test "$RC" -eq 1
check "postgres: melding" grep -qF 'te weinig ruimte voor de kopie van database nextcloud' "$WORK/out"
check "postgres: nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: een mislukte golden-kopie ruimt incoming op"
new_tenant
FAKE_FAIL_EXEC='tar -cf' run_script golden
check "exit 1" test "$RC" -eq 1
check "incoming-map weg" test ! -e "$FAKE_ROOT/var/www/demo-reset/incoming"
check "incoming-database weg" test ! -d "$FAKE_STATE/db/nextcloud_demo_incoming"
check "onderhoud uit" not maint_on_now
check "kopie met STRATEGY FILE_COPY" grep -q 'TEMPLATE "nextcloud" STRATEGY FILE_COPY' "$FAKE_STATE/sql.log"
finish

start "script: reset weigert vóór onderhoud als de momentopname niet past"
golden_ready
visitors_were_here
FAKE_PG_DF_KB=1 run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'te weinig ruimte voor de database uit de momentopname' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
# De momentopname is groter dan wat er live staat; vrij is niets.
head -c 400000 /dev/zero >"$FAKE_ROOT/var/www/demo-reset/golden/data/sanne/files/groot.bin"
FAKE_DF_KB=0 FAKE_DB_BYTES=1 run_script reset
check "datamap: exit 1" test "$RC" -eq 1
check "datamap: melding" grep -qF 'te weinig ruimte voor de datamap uit de momentopname' "$WORK/out"
finish

start "script: golden weigert een tenant met permanente app-wachtwoorden of OAuth2-clients"
new_tenant
FAKE_APP_PASSWORDS=2 run_script golden
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF '2 permanente app-wachtwoorden' "$WORK/out"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
check "geen gouden database" test ! -d "$FAKE_STATE/db/nextcloud_demo_golden"
new_tenant
FAKE_OAUTH_CLIENTS=1 run_script golden
check "oauth2: exit 1" test "$RC" -eq 1
check "oauth2: melding" grep -qF '1 OAuth2-clients' "$WORK/out"
check "oauth2: nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: de beheerders staan in het manifest en in de log van elke reset"
golden_ready
check "manifest admins" test "$(jq -c .admins "$FAKE_ROOT/var/www/demo-reset/golden/manifest.json")" = '["admin","sanne"]'
check "credential-check in de tenant-database" grep -qF 'oc_authtoken WHERE type = 1' "$FAKE_STATE/sql.log"
run_script reset
check "exit 0" test "$RC" -eq 0
check "reset logt de beheerders" grep -qF 'beheerders erin: admin,sanne' "$WORK/out"
finish

start "script: de momentopname is van root en niet schrijfbaar voor groep of anderen"
new_tenant
chmod -R g+w,o+w "$FAKE_ROOT/var/www/html/data/sanne"
run_script golden
check "exit 0" test "$RC" -eq 0
G="$FAKE_ROOT/var/www/demo-reset"
check "incoming naar root" grep -qxF "chown -R root:root $G/incoming" "$FAKE_STATE/chown.log"
check "demo-reset/ zelf naar root" grep -qxF "chown root:root $G" "$FAKE_STATE/chown.log"
check "niets in de momentopname schrijfbaar voor groep of anderen" test -z "$(find "$G/golden" -perm /022)"
check "demo-reset/ 0755" test "$(stat -c %a "$G")" = "755"
: >"$FAKE_STATE/chown.log"
run_script reset
check "reset: exit 0" test "$RC" -eq 0
check "teruggezette datamap weer van www-data" grep -qxF "chown -R www-data:www-data $FAKE_ROOT/var/www/html/data" "$FAKE_STATE/chown.log"
finish

start "script: golden eist demo-reset/requested-by en zet hem in het manifest"
new_tenant
REQUESTER="" run_script golden
check "zonder annotatie: exit 1" test "$RC" -eq 1
check "melding" grep -qF 'geen annotatie demo-reset/requested-by' "$WORK/out"
check "zonder annotatie: geen kubectl-aanroep" test ! -s "$FAKE_STATE/kubectl.log"
# shellcheck disable=SC2016 # bewust letterlijk: het script mag het niet uitvoeren
REQUESTER='x$(id)' run_script golden
check "rare tekens: exit 1" test "$RC" -eq 1
run_script golden
check "met annotatie: exit 0" test "$RC" -eq 0
check "manifest requested_by" test "$(jq -r .requested_by "$FAKE_ROOT/var/www/demo-reset/golden/manifest.json")" = "ruben@conduction.nl"
REQUESTER="" run_script reset
check "nachtelijke reset zonder annotatie: exit 0" test "$RC" -eq 0
finish

start "chart en AppProject: wie de demo-reset-CronJobs mag afvuren"
golden_env() { yq -o=json -I=0 "select(.kind == \"CronJob\" and .metadata.name == \"$1\") | .spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == \"REQUESTED_BY\") | .valueFrom.fieldRef.fieldPath" "$WORK/on.yaml"; }
check "REQUESTED_BY uit de annotatie" test "$(golden_env demo-reset-golden)" = "\"metadata.annotations['demo-reset/requested-by']\""
check "tenant-operator mag de CronJob-acties niet" grep -qF 'p, proj:nextcloud-platform:tenant-operator, applications, action/batch/CronJob/*, nextcloud-platform/*-demo-reset, deny' \
    "$REPO_ROOT/nextcloud-platform/argo/projects/nextcloud-platform.yaml"
finish

start "script: zonder cron-sidecar WARN en wachten op een cron-Job-pod"
golden_ready
echo 2 >"$FAKE_STATE/cronjob-pods"
FAKE_CONTAINERS="nextcloud nextcloud-nginx" run_script reset
check "exit 0" test "$RC" -eq 0
check "WARN" grep -qF 'WARN: geen nextcloud-cron-container' "$WORK/out"
check "gewacht op de cron-Job" test "$(cat "$FAKE_STATE/cronjob-pods")" = "0"
check "gewacht vóór de wissel" grep -qF 'cron-Job-pod loopt nog' "$WORK/out"
echo 9 >"$FAKE_STATE/cronjob-pods"
FAKE_CONTAINERS="nextcloud" run_script reset
check "blijft lopen: exit 1" test "$RC" -eq 1
check "blijft lopen: onderhoud weer uit" not maint_on_now
finish

start "script: golden weigert als de tenant al in onderhoud staat"
new_tenant
touch "$FAKE_STATE/maintenance"
run_script golden
check "exit 1" test "$RC" -eq 1
check "geen gouden database" test ! -d "$FAKE_STATE/db/nextcloud_demo_golden"
check "onderhoud blijft zoals het was (aan)" maint_on_now
finish

start "script: reset zet database en datamap terug, logs en hook-state blijven"
golden_ready
visitors_were_here
run_script reset
check "exit 0" test "$RC" -eq 0
check "database terug" test "$(db nextcloud)" = "demo"
check "gouden database staat er nog" test "$(db nextcloud_demo_golden)" = "demo"
check "geen previous/incoming over" test ! -d "$FAKE_STATE/db/nextcloud_demo_previous" -a ! -d "$FAKE_STATE/db/nextcloud_demo_incoming"
check "upload van bezoeker weg" test ! -e "$(data bezoeker1)"
check "brief.txt terug" test -f "$(data sanne/files/brief.txt)"
check "appdata terug" test -f "$(data appdata_oc1234/p)"
check "nextcloud.log blijft de live versie" test "$(cat "$(data nextcloud.log)")" = "log-na"
check "hook-state blijft de live versie" test "$(cat "$(data .conduction-apps-state)")" = "hook-state-nieuw"
check "onderhoudsmodus uit" not maint_on_now
check "onderhoud aan vóór de wissel" before "maintenance:mode --on" "maintenance:mode --off"
check "cache legen na onderhoud uit" before "maint=0 memcache:distributed:clear" "openregister:example-set:install"
check "cache legen niet in onderhoud" not grep -q 'maint=1 memcache:distributed:clear' "$FAKE_STATE/occ.log"
check "set laden buiten onderhoud" grep -q '^maint=0 openregister:example-set:install zuiddrecht$' "$FAKE_STATE/occ.log"
check "php-fpm herladen" grep -q '^kill kill -USR2 1$' "$FAKE_STATE/occ.log"
check "status.php met de tenant-host" grep -qF 'Host: cloud.zuiddrecht.nl' "$FAKE_STATE/curl.log"
check "last-reset geschreven" test -s "$FAKE_ROOT/var/www/demo-reset/last-reset"
finish

start "script: reset twee keer achter elkaar is gelijk"
run_script reset
check "exit 0" test "$RC" -eq 0
check "database nog steeds terug" test "$(db nextcloud)" = "demo"
check "brief.txt" test -f "$(data sanne/files/brief.txt)"
finish

start "script: reset zonder momentopname wist niets"
new_tenant
visitors_were_here
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'geen geldige momentopname' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "upload staat er nog" test -f "$(data bezoeker1/files/upload.pdf)"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: momentopname van een andere instantie wordt geweigerd"
golden_ready
visitors_were_here
FAKE_INSTANCEID=ocANDERS run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'andere instantie' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "upload staat er nog" test -f "$(data bezoeker1/files/upload.pdf)"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: momentopname van een andere Nextcloud-versie wordt geweigerd"
golden_ready
visitors_were_here
check "manifest bewaart de volledige versie" test "$(jq -r .version "$FAKE_ROOT/var/www/demo-reset/golden/manifest.json")" = "32.0.13.1"
FAKE_NC_VERSION=32.0.15.0 run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'de momentopname is van Nextcloud 32.0.13.1, de tenant draait 32.0.15.0' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "upload staat er nog" test -f "$(data bezoeker1/files/upload.pdf)"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
check "onderhoud uit" not maint_on_now
finish

start "script: database en map van verschillende momenten worden geweigerd"
golden_ready
visitors_were_here
echo "demo-reset 19990101T000000Z" >"$FAKE_STATE/db/nextcloud_demo_golden/comment"
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'hoort niet bij momentopname' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "upload staat er nog" test -f "$(data bezoeker1/files/upload.pdf)"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: S3 primary objectstore stopt alles"
golden_ready
visitors_were_here
FAKE_OBJECTSTORE=1 run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'S3 primary objectstore' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: S3-check faalt dicht: een occ-fout is geen 'geen S3', multibucket telt ook"
golden_ready
visitors_were_here
FAKE_OBJECTSTORE_ERROR=1 run_script reset
check "occ-fout: exit 1" test "$RC" -eq 1
check "occ-fout: melding" grep -qF "kan niet vaststellen of 'objectstore' in config.php staat (occ exit 255" "$WORK/out"
check "occ-fout: database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "occ-fout: nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
FAKE_MULTIBUCKET=1 run_script reset
check "multibucket: exit 1" test "$RC" -eq 1
check "multibucket: melding" grep -qF 'S3 primary objectstore' "$WORK/out"
check "multibucket: database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
finish

start "script: fout vóór het wissen zet onderhoud weer uit"
golden_ready
visitors_were_here
FAKE_FAIL_SQL='^CREATE DATABASE "nextcloud_demo_incoming"' run_script reset
check "exit 1" test "$RC" -eq 1
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "onderhoudsmodus weer uit" not maint_on_now
check "melding" grep -qF 'fout vóór het wissen' "$WORK/out"
finish

start "script: fout ná het wissen laat onderhoud AAN"
golden_ready
visitors_were_here
FAKE_FAIL_EXEC='cp -a' run_script reset
check "exit 1" test "$RC" -eq 1
check "onderhoudsmodus blijft aan" maint_on_now
check "melding" grep -qF 'BLIJFT AAN' "$WORK/out"
check "momentopname onaangeroerd" test "$(db nextcloud_demo_golden)" = "demo"
check "gouden map onaangeroerd" test -f "$FAKE_ROOT/var/www/demo-reset/golden/data/sanne/files/brief.txt"
# En een tweede run maakt het af, ook al stond onderhoud nog aan.
unset FAKE_FAIL_EXEC
run_script reset
check "herstart: exit 0" test "$RC" -eq 0
check "herstart: onderhoud uit" not maint_on_now
check "herstart: brief.txt terug" test -f "$(data sanne/files/brief.txt)"
finish

start "script: herstart na een wissel die halverwege stopte"
golden_ready
visitors_were_here
# Stand na een crash tussen de twee renames: live weg, previous en incoming er.
mv "$FAKE_STATE/db/nextcloud" "$FAKE_STATE/db/nextcloud_demo_previous"
mkdir "$FAKE_STATE/db/nextcloud_demo_incoming" && echo "demo" >"$FAKE_STATE/db/nextcloud_demo_incoming/content"
touch "$FAKE_STATE/maintenance"
jq -cn --arg id "$(cat "$FAKE_ROOT/var/www/demo-reset/golden/COMPLETE")" '{id: $id, enable: ["pipelinq"], disable: []}' \
    >"$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
# Zonder database faalt status.php, dus de pod is niet Ready.
FAKE_NC_READY=False run_script reset
check "exit 0" test "$RC" -eq 0
check "herstelpad gekozen" grep -qF 'deze run maakt hem af' "$WORK/out"
check "app-plan uit de marker toegepast" grep -q '^maint=1 app:enable pipelinq$' "$FAKE_STATE/occ.log"
check "database terug" test "$(db nextcloud)" = "demo"
check "geen previous/incoming over" test ! -d "$FAKE_STATE/db/nextcloud_demo_previous" -a ! -d "$FAKE_STATE/db/nextcloud_demo_incoming"
check "onderhoud uit" not maint_on_now
check "marker weg" test ! -e "$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
finish

start "script: live database weg zonder marker: geen herstelpoging"
golden_ready
mv "$FAKE_STATE/db/nextcloud" "$FAKE_STATE/db/nextcloud_demo_previous"
touch "$FAKE_STATE/maintenance"
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'bestaat niet en er is geen onderbroken demo-reset' "$WORK/out"
check "previous niet weggegooid" test -d "$FAKE_STATE/db/nextcloud_demo_previous"
finish

start "script: onderhoudsmodus van iemand anders (geen marker) wist niets"
golden_ready
visitors_were_here
touch "$FAKE_STATE/maintenance"
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'niet door een onderbroken demo-reset' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "upload staat er nog" test -f "$(data bezoeker1/files/upload.pdf)"
check "onderhoud blijft van de ander (aan)" maint_on_now
check "nooit onderhoud uitgezet" not grep -q 'maintenance:mode --off' "$FAKE_STATE/occ.log"
finish

start "script: een Nextcloud-pod die Running maar niet Ready is, wist niets"
golden_ready
visitors_were_here
FAKE_NC_READY=False run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'is niet Ready' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
FAKE_PG_READY=False run_script reset
check "postgres niet Ready: exit 1" test "$RC" -eq 1
check "postgres niet Ready: melding" grep -qF 'postgres-pod nextcloud-postgresql-0 is niet Ready' "$WORK/out"
finish

start "script: een geslaagde reset laat geen marker achter, een fout vóór het wissen ook niet"
golden_ready
run_script reset
check "exit 0" test "$RC" -eq 0
check "geen marker na succes" test ! -e "$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
FAKE_FAIL_SQL='^CREATE DATABASE "nextcloud_demo_incoming"' run_script reset
check "fout: exit 1" test "$RC" -eq 1
check "geen marker na een fout vóór het wissen" test ! -e "$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
FAKE_FAIL_EXEC='cp -a' run_script reset
check "fout na het wissen: marker blijft" test -s "$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
finish

start "script: golden weigert tijdens een onderbroken reset"
golden_ready
echo '{"id":"x"}' >"$FAKE_ROOT/var/www/demo-reset/reset-in-progress"
run_script golden
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'onderbroken demo-reset' "$WORK/out"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: falende voorbeeldset laat de tenant op de momentopname, in de lucht"
golden_ready
visitors_were_here
FAKE_FAIL_OCC='openregister:example-set:install' run_script reset
check "exit 1" test "$RC" -eq 1
check "database terug" test "$(db nextcloud)" = "demo"
check "onderhoud uit" not maint_on_now
finish

start "script: reinstall verwijdert eerst, dan install"
golden_ready
SETMODE=reinstall run_script reset
check "exit 0" test "$RC" -eq 0
check "remove vóór install" before "openregister:example-set:remove zuiddrecht" "openregister:example-set:install zuiddrecht"
finish

start "script: wachtwoord gaat via stdin, nooit als argument"
golden_ready
printf 'geheim-demo-wachtwoord\n' >"$WORK/pw"
PWFILE="$WORK/pw" run_script reset
check "exit 0" test "$RC" -eq 0
check "install met --password-from-env en OC_PASS" grep -q 'openregister:example-set:install zuiddrecht --password-from-env OC_PASS=geheim-demo-wachtwoord' "$FAKE_STATE/occ.log"
check "wachtwoord niet in een kubectl-aanroep" not grep -q 'geheim-demo-wachtwoord' "$FAKE_STATE/kubectl.log"
check "wachtwoord niet in de uitvoer" not grep -q 'geheim-demo-wachtwoord' "$WORK/out"
finish

start "script: nieuwere app-code krijgt per app uit/aan vóór onderhoud uit, nooit occ upgrade"
golden_ready
# Na de momentopname is dossiq gebumpt; de database van de momentopname heeft 0.4.53.
echo '{"enabled":{"openregister":"2.1.41","dossiq":"0.4.54","spreed":"22.0.0"},"disabled":{"mail":"5.0.0"}}' >"$FAKE_STATE/apps.json"
run_script reset
check "exit 0" test "$RC" -eq 0
check "dossiq uit in onderhoud" grep -q '^maint=1 app:disable dossiq$' "$FAKE_STATE/occ.log"
check "dossiq aan in onderhoud" grep -q '^maint=1 app:enable dossiq$' "$FAKE_STATE/occ.log"
check "uit vóór aan" before "app:disable dossiq" "app:enable dossiq"
check "vóór onderhoud uit" before "maint=1 app:enable dossiq" "maintenance:mode --off"
check "nooit occ upgrade" not grep -q ' upgrade$' "$FAKE_STATE/occ.log"
check "andere apps niet aangeraakt" not grep -qE 'app:(en|dis)able (openregister|spreed)' "$FAKE_STATE/occ.log"
finish

start "script: een upgrade die het app-plan niet dekt, laat onderhoud aan en draait geen occ upgrade"
golden_ready
FAKE_UPGRADE_DURING_RESET=1 run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'nog een upgrade die het app-plan niet dekt' "$WORK/out"
check "onderhoud blijft aan" maint_on_now
check "BLIJFT AAN" grep -qF 'BLIJFT AAN' "$WORK/out"
check "nooit occ upgrade" not grep -q ' upgrade$' "$FAKE_STATE/occ.log"
finish

start "script: een momentopname met een nieuwere app dan de code wist niets"
golden_ready
visitors_were_here
echo '{"enabled":{"openregister":"2.1.41","dossiq":"0.4.52","spreed":"22.0.0"},"disabled":{}}' >"$FAKE_STATE/apps.json"
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'Een downgrade kan niet' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
check "nooit onderhoud aangezet" not grep -q 'maintenance:mode --on' "$FAKE_STATE/occ.log"
finish

start "script: een live tenant die zelf op een upgrade wacht, wist niets"
golden_ready
visitors_were_here
touch "$FAKE_STATE/needs-upgrade"
run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'wacht zelf op een upgrade' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
finish

start "script: een app die na de momentopname kwam, staat na de reset aan"
golden_ready
visitors_were_here
# Live: pipelinq erbij (de hook installeerde hem en schreef zijn state), spreed uit.
echo '{"enabled":{"openregister":"2.1.41","dossiq":"0.4.53","pipelinq":"1.0.0"},"disabled":{"mail":"5.0.0","spreed":"22.0.0"}}' \
    >"$FAKE_STATE/apps.json"
run_script reset
check "exit 0" test "$RC" -eq 0
check "pipelinq aan na het terugzetten, in onderhoud" grep -q '^maint=1 app:enable pipelinq$' "$FAKE_STATE/occ.log"
check "spreed weer uit" grep -q '^maint=1 app:disable spreed$' "$FAKE_STATE/occ.log"
check "na de datamap, vóór onderhoud uit" before "app:enable pipelinq" "maintenance:mode --off"
check "geen andere app aangeraakt" not grep -qE 'app:(en|dis)able (dossiq|openregister)' "$FAKE_STATE/occ.log"
finish

start "script: zonder voorbeeldsets alleen terugzetten"
golden_ready
SETS="" run_script reset
check "exit 0" test "$RC" -eq 0
check "geen example-set-aanroep" not grep -q 'example-set' "$FAKE_STATE/occ.log"
finish

start "script: verkeerde confirmWipe raakt de cluster niet"
golden_ready
: >"$FAKE_STATE/kubectl.log"
CONFIRM=alkmaar-prod run_script reset
check "exit 1" test "$RC" -eq 1
check "geen enkele kubectl-aanroep" test ! -s "$FAKE_STATE/kubectl.log"
finish

start "script: een * in een lijst wordt geen bestandsnaam (set -f)"
golden_ready
: >"$FAKE_STATE/kubectl.log"
mkdir -p "$WORK/cwd" && touch "$WORK/cwd/bin"
(cd "$WORK/cwd" && SETS='*' run_script reset; echo "$RC" >"$WORK/rc")
check "exit 1" test "$(cat "$WORK/rc")" -eq 1
check "melding noemt de letterlijke *" grep -qF "voorbeeldset '*' heeft een ongeldige naam" "$WORK/out"
check "geen enkele kubectl-aanroep" test ! -s "$FAKE_STATE/kubectl.log"
(cd "$WORK/cwd" && LIMITAPPS='*' LIMITEXCEPT=inwoners run_script reset; echo "$RC" >"$WORK/rc")
check "limitApps: exit 1" test "$(cat "$WORK/rc")" -eq 1
check "limitApps: letterlijke *" grep -qF "app '*' in LIMIT_APPS is geen app-id" "$WORK/out"
finish

start "script: een tweede demo-reset-Job tegelijk stopt"
golden_ready
visitors_were_here
FAKE_OWN_PODS="demo-reset-a demo-reset-golden-b" run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'er loopt al een andere demo-reset-Job' "$WORK/out"
check "database onaangeroerd" test "$(db nextcloud)" = "bezoekers"
finish

start "script: twee Nextcloud-pods stopt (lege of dubbele waarde is een fout)"
golden_ready
FAKE_NC_PODS="nextcloud-a nextcloud-b" run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'precies één draaiende nextcloud-pod' "$WORK/out"
check "melding eindigt op 'Er is niets gewist.'" grep -qE 'FOUT: verwacht precies één draaiende nextcloud-pod.*\. Er is niets gewist\.$' "$WORK/out"
FAKE_NC_PODS="" run_script reset
check "geen pod: exit 1" test "$RC" -eq 1
finish

start "script: limitApps beperkt na de sets, per app, buiten onderhoud"
golden_ready
FAKE_NO_GROUP_LIMIT=spreed LIMITAPPS="dossiq spreed mail kalender" LIMITEXCEPT=inwoners run_script reset
check "exit 0" test "$RC" -eq 0
check "dossiq voor alle groepen behalve inwoners" grep -q '^maint=0 app:enable --groups=admin --groups=medewerkers dossiq$' "$FAKE_STATE/occ.log"
check "een uitgeschakelde app telt als geïnstalleerd" grep -q '^maint=0 app:enable --groups=admin --groups=medewerkers mail$' "$FAKE_STATE/occ.log"
check "inwoners nooit in --groups" not grep -q -- '--groups=inwoners' "$FAKE_STATE/occ.log"
check "spreed weigert groepen en gaat aan voor iedereen" grep -q '^maint=0 app:enable spreed$' "$FAKE_STATE/occ.log"
check "WARN voor spreed" grep -qF 'WARN: app spreed' "$WORK/out"
check "niet-geïnstalleerde app overgeslagen" grep -qF 'app kalender is niet geïnstalleerd' "$WORK/out"
check "kalender nooit aangezet" not grep -q 'app:enable.*kalender' "$FAKE_STATE/occ.log"
check "na de voorbeeldset" before "openregister:example-set:install zuiddrecht" "app:enable --groups=admin --groups=medewerkers dossiq"
finish

start "script: limitApps met een gewone fout zet de app uit, nooit aan voor iedereen"
golden_ready
FAKE_FAIL_OCC='app:enable --groups=admin --groups=medewerkers dossiq' LIMITAPPS="dossiq mail" LIMITEXCEPT=inwoners run_script reset
check "exit 1" test "$RC" -eq 1
check "dossiq nooit aan voor iedereen" not grep -q '^maint=0 app:enable dossiq$' "$FAKE_STATE/occ.log"
check "dossiq uit" grep -q '^maint=0 app:disable dossiq$' "$FAKE_STATE/occ.log"
check "mail nog wel beperkt" grep -q '^maint=0 app:enable --groups=admin --groups=medewerkers mail$' "$FAKE_STATE/occ.log"
check "FOUT in de log" grep -qF 'FOUT: app dossiq beperken mislukte' "$WORK/out"
check "tenant in de lucht" not maint_on_now
finish

start "script: een falende voorbeeldset slaat limitApps niet over"
golden_ready
FAKE_FAIL_OCC='openregister:example-set:install' LIMITAPPS="dossiq" LIMITEXCEPT=inwoners run_script reset
check "exit 1" test "$RC" -eq 1
check "limitApps draaide toch" grep -q '^maint=0 app:enable --groups=admin --groups=medewerkers dossiq$' "$FAKE_STATE/occ.log"
check "melding" grep -qF 'een voorbeeldset of limitApps faalde' "$WORK/out"
finish

start "script: elke FOUT vóór het wissen eindigt op 'Er is niets gewist.', erna niet"
golden_ready
FAKE_OWN_PODS="demo-reset-a demo-reset-golden-b" run_script reset
check "andere Job" grep -qE 'FOUT: .*\. Er is niets gewist\.$' "$WORK/out"
FAKE_OBJECTSTORE=1 run_script reset
check "S3 eindigt op de marker" grep -qE 'FOUT: .*S3.*\. Er is niets gewist\.$' "$WORK/out"
FAKE_FAIL_EXEC='cp -a' run_script reset
check "na het wissen geen 'Er is niets gewist.'" not grep -qF 'Er is niets gewist.' "$WORK/out"
check "na het wissen wel BLIJFT AAN" grep -qF 'BLIJFT AAN' "$WORK/out"
finish

start "script: zonder limitApps geen groepsstap"
golden_ready
run_script reset
check "exit 0" test "$RC" -eq 0
check "geen group:list" not grep -q 'group:list' "$FAKE_STATE/occ.log"
check "geen app:enable" not grep -q 'app:enable' "$FAKE_STATE/occ.log"
finish

start "script: limitApps zonder uitzondering raakt de cluster niet"
golden_ready
: >"$FAKE_STATE/kubectl.log"
LIMITAPPS="dossiq" LIMITEXCEPT="" run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'LIMIT_APPS is gezet zonder LIMIT_EXCEPT_GROUPS' "$WORK/out"
check "geen enkele kubectl-aanroep" test ! -s "$FAKE_STATE/kubectl.log"
finish

start "script: geen groep over faalt zichtbaar, tenant blijft op de momentopname"
golden_ready
visitors_were_here
FAKE_GROUPS='{"inwoners":[]}' LIMITAPPS="dossiq" LIMITEXCEPT=inwoners run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'geen groepen over' "$WORK/out"
check "database terug" test "$(db nextcloud)" = "demo"
check "onderhoud uit" not maint_on_now
check "geen app:enable" not grep -q 'app:enable' "$FAKE_STATE/occ.log"
finish

start "script: groepsnaam die niet veilig door occ kan stopt de stap"
golden_ready
FAKE_GROUPS='{"admin":[],"a b;id":[],"inwoners":[]}' LIMITAPPS="dossiq" LIMITEXCEPT=inwoners run_script reset
check "exit 1" test "$RC" -eq 1
check "melding" grep -qF 'niet veilig door occ' "$WORK/out"
check "geen app:enable" not grep -q 'app:enable' "$FAKE_STATE/occ.log"
finish

echo
echo "tests: ${PASSED} geslaagd, ${FAILED} gefaald"
[[ $FAILED -eq 0 ]]
