#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-demo-rebuild-tests.sh: tests voor de nachtelijke
# herbouw (charts/tenant-demo-rebuild, de ApplicationSet
# nextcloud-tenant-demo-rebuild, classify-change.sh en het script
# charts/tenant-demo-rebuild/files/demo-rebuild.sh).
#
# Vier delen:
#
#   chart     helm template: uit = leeg, aan = acht geldige resources
#             (kubeconform -strict), de Role precies zoals bedoeld, een
#             verkeerde confirmWipe of namespace rendert niet, het script in de
#             ConfigMap is byte-gelijk aan files/demo-rebuild.sh.
#   appset    het `values:`-blok van de ApplicationSet, gerenderd met Helm
#             (Helm en Argo gebruiken allebei text/template met Sprig), plus
#             selector, destination en opruimen bij uitzetten.
#   classify  aanzetten is platform, uitzetten en andere tenantwijzigingen niet.
#   script    demo-rebuild.sh tegen een nep-kubectl die de cluster nabootst:
#             replica's, PVC's die pas verdwijnen als hun pod weg is, Argo dat
#             replica's terugzet en de Nextcloud-PVC opnieuw maakt, en een
#             StatefulSet-pod die zonder PVC blijft hangen.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, helm, kubeconform, jq, yq (v4), git
#
# Usage:
#   ./run-demo-rebuild-tests.sh            # alle cases
#   VERBOSE=1 ./run-demo-rebuild-tests.sh  # toon de scriptuitvoer bij een falende case

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly REPO_ROOT="${SCRIPT_DIR}/../.."
readonly CHART="${REPO_ROOT}/charts/tenant-demo-rebuild"
readonly SCRIPT="${CHART}/files/demo-rebuild.sh"
readonly APPSET="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenant-demo-rebuild.yaml"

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

ON=(--set demoRebuild.enabled=true --set tenant.name=zuiddrecht-prod
    --set demoRebuild.confirmWipe=zuiddrecht-prod --set demoAllowlist.tenant=zuiddrecht-prod
    --set 'apiServer.cidrs={192.0.2.1/32,198.51.100.1/32}')

start "chart: uit rendert niets"
out="$(helm template t "$CHART" -n zuiddrecht-prod)"
check "lege render" test -z "${out//[[:space:]]/}"
finish

start "chart: aan rendert acht geldige resources"
helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" >"$WORK/on.yaml"
check "kubeconform -strict" kubeconform -strict -summary "$WORK/on.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/on.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ClusterRole kind: ClusterRoleBinding kind: ConfigMap kind: CronJob kind: NetworkPolicy kind: Role kind: RoleBinding kind: ServiceAccount "
check "alles namespaced in de namespace van de tenant" test \
    "$(yq -N 'select(.kind != "ClusterRole" and .kind != "ClusterRoleBinding") | .metadata.namespace' "$WORK/on.yaml" | sort -u)" = "zuiddrecht-prod"
cj() { yq -N "select(.kind == \"CronJob\") | $1" "$WORK/on.yaml"; }
check "schema default 0 2 * * *" test "$(cj .spec.schedule)" = "0 2 * * *"
check "tijdzone Europe/Amsterdam" test "$(cj .spec.timeZone)" = "Europe/Amsterdam"
check "concurrencyPolicy Forbid" test "$(cj .spec.concurrencyPolicy)" = "Forbid"
check "backoffLimit 0" test "$(cj .spec.jobTemplate.spec.backoffLimit)" = "0"
check "deadline 7140 bij start 02:00" test "$(cj .spec.jobTemplate.spec.activeDeadlineSeconds)" = "7140"
check "startingDeadlineSeconds 60" test "$(cj .spec.startingDeadlineSeconds)" = "60"
check "image op tag en digest" test "$(cj '.spec.jobTemplate.spec.template.spec.containers[0].image')" = \
    "alpine/k8s:1.29.2@sha256:a51aa37f0a34ff827c7f2f9cb7f6fbb8f0e290fa625341be14c2fcc4b1880f60"
check "pod-label past op de NetworkPolicy" test \
    "$(cj '.spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/name"]')" = \
    "$(yq -N 'select(.kind == "NetworkPolicy") | .spec.podSelector.matchLabels["app.kubernetes.io/name"]' "$WORK/on.yaml")"
check "NetworkPolicy alleen Egress" test "$(yq -N -o=json -I=0 'select(.kind == "NetworkPolicy") | .spec.policyTypes' "$WORK/on.yaml")" = '["Egress"]'
# Eerst de NetworkPolicy los: een collect ([...]) op een niet-passend document
# geeft in yq een lege lijst in plaats van niets.
yq 'select(.kind == "NetworkPolicy")' "$WORK/on.yaml" >"$WORK/np.yaml"
check "elke egress-regel heeft een to" test "$(yq '[.spec.egress[] | select(has("to") | not)] | length' "$WORK/np.yaml")" = "0"
check "443/6443 alleen naar de API-server-adressen" test \
    "$(yq -o=json -I=0 '[.spec.egress[] | select(.ports[0].port == 443) | .to[].ipBlock.cidr]' "$WORK/np.yaml")" = '["192.0.2.1/32","198.51.100.1/32"]'
check "geen andere bestemming dan DNS en die adressen" test "$(yq '.spec.egress | length' "$WORK/np.yaml")" = "2"
check "DNS alleen op 53" test "$(yq -o=json -I=0 '.spec.egress[0].ports | map(.port) | unique' "$WORK/np.yaml")" = '[53]'
check "DEMO_ALLOWLISTED in de Job" test \
    "$(yq -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == "DEMO_ALLOWLISTED") | .value' "$WORK/on.yaml")" = "zuiddrecht-prod"
check "ServiceAccount zonder automount" test "$(yq -N 'select(.kind == "ServiceAccount") | .automountServiceAccountToken' "$WORK/on.yaml")" = "false"
check "geen requests (Resource Policy)" not grep -q 'requests:' "$WORK/on.yaml"
# yq zet er één regeleinde achter; $(...) haalt aan beide kanten alle
# afsluitende regeleindes weg, de rest moet byte-gelijk zijn.
check "script in ConfigMap gelijk aan files/demo-rebuild.sh" test \
    "$(yq 'select(.kind == "ConfigMap") | .data["demo-rebuild.sh"]' "$WORK/on.yaml")" = "$(cat "$SCRIPT")"
finish

start "chart: de run is om 04:00 klaar, voor elke toegestane startminuut"
# Per startminuut M: start (02:M) + te laat starten + deadline <= 04:00, en de
# wachttijden van het script passen binnen de deadline met minstens een uur
# voor Nextcloud.
for m in 0 1 15 30 41 42; do
    helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set-string "demoRebuild.schedule=$m 2 * * *" >"$WORK/m.yaml"
    d="$(yq -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.activeDeadlineSeconds' "$WORK/m.yaml")"
    late="$(yq -N 'select(.kind == "CronJob") | .spec.startingDeadlineSeconds' "$WORK/m.yaml")"
    envv() { yq -N "select(.kind == \"CronJob\") | .spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value" "$WORK/m.yaml"; }
    gone="$(envv GONE_TIMEOUT)"; pg="$(envv PG_READY_TIMEOUT)"; nc="$(envv NC_READY_TIMEOUT)"
    check "02:$m deadline is 7140 - 60 x $m" test "$d" = "$((7140 - 60 * m))"
    check "02:$m klaar om 04:00 ($((2 * 3600 + 60 * m + late + d)) s na middernacht)" test $((2 * 3600 + 60 * m + late + d)) -le $((4 * 3600))
    check "02:$m wachttijden passen in de deadline" test $((gone + pg + nc)) -lt "$d"
    check "02:$m Nextcloud krijgt minstens een uur ($nc s)" test "$nc" -ge 3600
done
finish

start "chart: een start buiten 02:00 tot en met 02:42 rendert niet"
for sch in "43 2 * * *" "59 2 * * *" "30 1 * * *" "0 3 * * *" "0 22 * * *" "*/5 2 * * *" "0 2,3 * * *" "@daily"; do
    # Via een values-bestand: --set splitst op komma's.
    printf 'demoRebuild:\n  schedule: "%s"\n' "$sch" >"$WORK/sch.yaml"
    check "weigert '$sch'" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" -f "$WORK/sch.yaml" >/dev/null 2>&1
    check "'$sch': de melding noemt 02:00 tot 04:00" grep -q '02:00 en 04:00' <(helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" -f "$WORK/sch.yaml" 2>&1 || true)
done
check "maxStartMinute gelijk aan de validator" grep -qx 'DEMO_REBUILD_MAX_START_MINUTE=42' "$REPO_ROOT/nextcloud-platform/scripts/validate-values.sh"
check "maxStartMinute in de chart 42" test "$(yq .job.maxStartMinute "$CHART/values.yaml")" = "42"
finish

start "chart: de Role mag alleen schalen en de twee PVC's en de Postgres-pod weghalen"
check "regels exact" test "$(yq -o=json 'select(.kind == "Role") | .rules' "$WORK/on.yaml" | jq -c .)" = \
    '[{"apiGroups":["apps"],"resources":["deployments","statefulsets"],"resourceNames":["nextcloud","nextcloud-postgresql"],"verbs":["get"]},{"apiGroups":["apps"],"resources":["deployments/scale","statefulsets/scale"],"resourceNames":["nextcloud","nextcloud-postgresql"],"verbs":["get","patch","update"]},{"apiGroups":[""],"resources":["persistentvolumeclaims"],"resourceNames":["nextcloud-nextcloud","data-nextcloud-postgresql-0"],"verbs":["get","delete"]},{"apiGroups":[""],"resources":["pods"],"resourceNames":["nextcloud-postgresql-0"],"verbs":["get","delete"]}]'
check "geen exec, geen secrets, geen create" not grep -qE 'pods/exec|secrets|"create"|- create' <(yq 'select(.kind == "Role")' "$WORK/on.yaml")
check "ClusterRole alleen get op persistentvolumes" test "$(yq -o=json 'select(.kind == "ClusterRole") | .rules' "$WORK/on.yaml" | jq -c .)" = \
    '[{"apiGroups":[""],"resources":["persistentvolumes"],"verbs":["get"]}]'
check "ClusterRole per tenant" test "$(yq -N 'select(.kind == "ClusterRole") | .metadata.name' "$WORK/on.yaml")" = "demo-rebuild-pv-read-zuiddrecht-prod"
check "ClusterRoleBinding naar de eigen ServiceAccount" test \
    "$(yq -N -o=json -I=0 'select(.kind == "ClusterRoleBinding") | .subjects' "$WORK/on.yaml")" = '[{"kind":"ServiceAccount","name":"demo-rebuild","namespace":"zuiddrecht-prod"}]'
finish

start "chart: verkeerde bevestiging of namespace rendert niet"
check "confirmWipe van een andere tenant" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set demoRebuild.confirmWipe=zeewolde-prod >/dev/null 2>&1
check "namespace van een andere tenant" not helm template t "$CHART" -n zeewolde-prod "${ON[@]}" >/dev/null 2>&1
check "niet op de lijst van demo-tenants" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set demoAllowlist.tenant=zeewolde-prod >/dev/null 2>&1
check "lijstwaarde leeg" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set demoAllowlist.tenant= >/dev/null 2>&1
check "geen API-server-adressen" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set apiServer.cidrs=null >/dev/null 2>&1
check "API-server 0.0.0.0/0" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={0.0.0.0/0}' >/dev/null 2>&1
check "API-server /0" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={192.0.2.1/0}' >/dev/null 2>&1
check "API-server geen CIDR" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={api.example.org}' >/dev/null 2>&1
check "API-server breed prefix /8" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={192.0.0.0/8}' >/dev/null 2>&1
check "API-server /1" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={128.0.0.0/1}' >/dev/null 2>&1
check "API-server 0.0.0.0/32" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set 'apiServer.cidrs={0.0.0.0/32}' >/dev/null 2>&1
check "zonder digest" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set image.digest= >/dev/null 2>&1
finish

start "chart: elk octet van een API-server-adres ligt tussen 0 en 255, zonder voorloopnul"
for bad in 999.1.1.1/32 192.0.2.256/32 256.0.0.1/32 198.51.300.1/32 010.0.0.1/32 00.0.0.0/32 192.0.2.01/32 192.0.002.1/32; do
    check "weigert $bad" not helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set "apiServer.cidrs={$bad}" >/dev/null 2>&1
    check "$bad: de melding noemt het octet" grep -q 'elk octet 0 tot en met 255 zonder voorloopnul' \
        <(helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" --set "apiServer.cidrs={$bad}" 2>&1 || true)
done
check "203.0.113.255/32, 192.0.2.0/32, 198.51.100.10/32 en 192.0.2.199/32 renderen" helm template t "$CHART" -n zuiddrecht-prod "${ON[@]}" \
    --set 'apiServer.cidrs={203.0.113.255/32,192.0.2.0/32,198.51.100.10/32,192.0.2.199/32}' >/dev/null 2>&1
finish

start "chart: de doelnamen kloppen met de gerenderde tenant (nextcloud 8.9.0)"
# De Role noemt de resources op naam. Die namen komen uit fullnameOverride in
# nextcloud-tenants en de Postgres-subchart; dit vergelijkt ze met de
# ApplicationSet en values/db/postgres.yaml.
check "fullnameOverride nextcloud" grep -qF 'fullnameOverride: "nextcloud"' "$REPO_ROOT/nextcloud-platform/argo/applicationsets/nextcloud-tenants.yaml"
check "Postgres-subchart aan in db/postgres.yaml" test "$(yq .postgresql.enabled "$REPO_ROOT/nextcloud-platform/values/db/postgres.yaml")" = "true"
check "Nextcloud-PVC uit de chart (persistence aan, geen aparte data-PVC)" test \
    "$(yq '.persistence.enabled and (.persistence.nextcloudData.enabled | not)' "$REPO_ROOT/nextcloud-platform/values/common.yaml")" = "true"
finish

# ---------------------------------------------------------------------------
# Deel 2: het values-blok en de rest van de ApplicationSet
# ---------------------------------------------------------------------------

render_appset_values() { # <tenantbestand> -> values op stdout
    local c="$WORK/appset-chart"
    rm -rf "$c" && mkdir -p "$c/templates"
    printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
    { printf '{{- with .Values }}\n'; yq -r '.spec.template.spec.source.helm.values' "$APPSET"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
    helm template a "$c" -f "$1" --show-only templates/values.yaml | sed '1,/^# Source:/d'
}

start "appset: volledig blok"
# demoTenant is de param uit de lijst van demo-tenants (eerste generator van
# de binnenste matrix) en metadata die van de clusters-generator; hier staan ze
# naast het tenantbestand, zoals Argo ze samenvoegt.
cat >"$WORK/t1.yaml" <<'EOF'
demoTenant: zuiddrecht-prod
metadata:
  labels:
    nextcloud.platform/demo-rebuild: "true"
  annotations:
    nextcloud.platform/apiserver-cidrs: "203.0.113.1/32, 198.51.100.7/32"
tenant:
  name: zuiddrecht-prod
  environment: prod
  components:
    demoRebuild:
      enabled: true
      confirmWipe: zuiddrecht-prod
      schedule: "15 2 * * *"
EOF
render_appset_values "$WORK/t1.yaml" >"$WORK/v1.yaml"
check "tenant.name" test "$(yq .tenant.name "$WORK/v1.yaml")" = "zuiddrecht-prod"
check "confirmWipe" test "$(yq .demoRebuild.confirmWipe "$WORK/v1.yaml")" = "zuiddrecht-prod"
check "lijstnaam komt door" test "$(yq .demoAllowlist.tenant "$WORK/v1.yaml")" = "zuiddrecht-prod"
check "schedule" test "$(yq .demoRebuild.schedule "$WORK/v1.yaml")" = "15 2 * * *"
check "annotatie wordt apiServer.cidrs (spaties eruit)" test "$(yq -o=json -I=0 .apiServer.cidrs "$WORK/v1.yaml")" = '["203.0.113.1/32","198.51.100.7/32"]'
helm template t "$CHART" -n zuiddrecht-prod -f "$WORK/v1.yaml" >"$WORK/v1.manifests.yaml"
check "chart rendert met deze values" kubeconform -strict "$WORK/v1.manifests.yaml" >/dev/null
check "schema komt door" test "$(yq -N 'select(.kind == "CronJob") | .spec.schedule' "$WORK/v1.manifests.yaml")" = "15 2 * * *"
check "deadline volgt de minuut" test "$(yq -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.activeDeadlineSeconds' "$WORK/v1.manifests.yaml")" = "6240"
yq 'select(.kind == "NetworkPolicy")' "$WORK/v1.manifests.yaml" >"$WORK/v1.np.yaml"
check "de adressen uit de annotatie staan in de NetworkPolicy" test \
    "$(yq -o=json -I=0 '[.spec.egress[] | select(.ports[0].port == 443) | .to[].ipBlock.cidr]' "$WORK/v1.np.yaml")" = '["203.0.113.1/32","198.51.100.7/32"]'
finish

start "appset: zonder annotatie op de cluster-Secret wordt apiServer.cidrs [] en rendert de chart niet"
# Drie vormen: metadata zonder annotations (Argo laat de sleutel dan weg),
# een andere annotatie, en een lege annotatie.
base_t() { printf 'demoTenant: zuiddrecht-prod\ntenant:\n  name: zuiddrecht-prod\n  environment: prod\n  components:\n    demoRebuild:\n      enabled: true\n      confirmWipe: zuiddrecht-prod\n'; }
{ base_t; printf 'metadata:\n  labels:\n    nextcloud.platform/demo-rebuild: "true"\n'; } >"$WORK/na1.yaml"
{ base_t; printf 'metadata:\n  annotations:\n    nextcloud.platform/pod-cidrs: "192.0.2.0/24"\n'; } >"$WORK/na2.yaml"
{ base_t; printf 'metadata:\n  annotations:\n    nextcloud.platform/apiserver-cidrs: ""\n'; } >"$WORK/na3.yaml"
for n in na1 na2 na3; do
    render_appset_values "$WORK/$n.yaml" >"$WORK/$n.values.yaml"
    check "$n: apiServer.cidrs is []" test "$(yq -o=json -I=0 .apiServer.cidrs "$WORK/$n.values.yaml")" = '[]'
    check "$n: de chart weigert" not helm template t "$CHART" -n zuiddrecht-prod -f "$WORK/$n.values.yaml" >/dev/null 2>&1
    check "$n: de melding noemt de annotatie" grep -q 'nextcloud.platform/apiserver-cidrs' \
        <(helm template t "$CHART" -n zuiddrecht-prod -f "$WORK/$n.values.yaml" 2>&1 || true)
done
# shellcheck disable=SC2016 # het patroon zoekt een letterlijke $ann
check "de annotatiesleutel in het values-blok is die uit de docs" grep -qF '(index $ann "nextcloud.platform/apiserver-cidrs")' "$APPSET"
check "de docs noemen dezelfde sleutel" grep -qF 'nextcloud.platform/apiserver-cidrs' "$REPO_ROOT/docs/DEMO-REBUILD.md"
finish

start "appset: een annotatie met een breed prefix of een komma te veel rendert niet"
for bad in "192.0.2.0/24" "192.0.2.1/32," "192.0.2.1/32;198.51.100.1/32"; do
    { base_t; printf 'metadata:\n  annotations:\n    nextcloud.platform/apiserver-cidrs: "%s"\n' "$bad"; } >"$WORK/nb.yaml"
    render_appset_values "$WORK/nb.yaml" >"$WORK/nb.values.yaml"
    check "weigert '$bad'" not helm template t "$CHART" -n zuiddrecht-prod -f "$WORK/nb.values.yaml" >/dev/null 2>&1
done
finish

start "appset: minimaal blok krijgt het default-schema"
cat >"$WORK/t2.yaml" <<'EOF'
demoTenant: demo-accept
tenant:
  name: demo-accept
  environment: accept
  components:
    demoRebuild:
      enabled: true
      confirmWipe: demo-accept
EOF
render_appset_values "$WORK/t2.yaml" >"$WORK/v2.yaml"
check "schedule default" test "$(yq .demoRebuild.schedule "$WORK/v2.yaml")" = "0 2 * * *"
check "chart-default gelijk aan appset-default" test "$(yq .demoRebuild.schedule "$CHART/values.yaml")" = "0 2 * * *"
finish

start "appset: een waarde met aanhalingsteken en regeleinde blijft één string"
cat >"$WORK/t3.yaml" <<'EOF'
demoTenant: demo-accept
tenant:
  name: demo-accept
  environment: accept
  components:
    demoRebuild:
      enabled: true
      confirmWipe: "demo-accept\"\nimage:\n  repository: evil/image"
      schedule: "1 2 * * *\"\nimage: evil"
EOF
render_appset_values "$WORK/t3.yaml" >"$WORK/v3.yaml"
check "geldige YAML" yq '.' "$WORK/v3.yaml" >/dev/null
check "geen image-sleutel erbij" test "$(yq 'has("image")' "$WORK/v3.yaml")" = "false"
check "confirmWipe is de letterlijke string" test "$(yq -o=json -I=0 '.demoRebuild.confirmWipe' "$WORK/v3.yaml")" = '"demo-accept\"\nimage:\n  repository: evil/image"'
# shellcheck disable=SC2016 # het patroon zoekt een letterlijke $dr
check "geen ongeëscapete \$dr-scalar in het blok" not grep -nE '\{\{[^}]*\$dr\.[a-zA-Z]+[^|}]*\}\}' "$APPSET"
finish

start "appset: matrix van de lijst van demo-tenants en het eigen tenantbestand, met de cluster-Secret"
INNER='.spec.generators[0].matrix.generators[0].matrix.generators'
check "eerste generator leest de lijst" test "$(yq "${INNER}[0].git.files[0].path" "$APPSET")" = "nextcloud-platform/values/demo-rebuild-tenants.yaml"
check "pathParamPrefix op de lijst" test "$(yq "${INNER}[0].git.pathParamPrefix" "$APPSET")" = "allowlist"
check "tweede generator leest alleen het bestand van die tenant" test \
    "$(yq "${INNER}[1].git.files[0].path" "$APPSET")" = "nextcloud-platform/values/tenants/tenant-{{ .demoTenant }}.yaml"
check "beide van release" test "$(yq "[${INNER}[].git.revision] | unique | join(\",\")" "$APPSET")" = "release"
check "binnenste matrix heeft precies twee generators" test "$(yq "$INNER | length" "$APPSET")" = "2"
# Als tweede kind: Argo vult de templates van het tweede kind in met de params
# van het eerste. Stond de clusters-generator eerst, dan kreeg het pad
# tenant-{{ .demoTenant }}.yaml de params van de cluster.
check "buitenste matrix: binnenste matrix eerst, clusters als tweede" test \
    "$(yq -o=json -I=0 '[.spec.generators[0].matrix.generators[] | keys | .[0]]' "$APPSET")" = '["matrix","clusters"]'
check "clusters-generator kiest op het label nextcloud.platform/demo-rebuild" test \
    "$(yq -o=json -I=0 '.spec.generators[0].matrix.generators[1].clusters.selector' "$APPSET")" = '{"matchLabels":{"nextcloud.platform/demo-rebuild":"true"}}'
check "precies één generator (geen tweede weg erlangs)" test "$(yq '.spec.generators | length' "$APPSET")" = "1"
check "selector-key" test "$(yq '.spec.generators[0].selector.matchExpressions[0].key' "$APPSET")" = "tenant.components.demoRebuild.enabled"
check "selector-waarde" test "$(yq -o=json -I=0 '.spec.generators[0].selector.matchExpressions[0].values' "$APPSET")" = '["true"]'
finish

# Een model van wat de ApplicationSet genereert: de matrix (lijst x eigen
# tenantbestand) met de post-selector, nagebootst in bash op een lijst en een
# map met tenantbestanden. Het toetst het model, niet Argo; de echte uitvoer
# kijk je na met `argocd appset generate` (docs/DEMO-REBUILD.md).
# Argo flattent een boolean naar de string "true"; `True` leest Argo ook als
# true.
generated() { # <lijst> <tenantmap> -> tenantnamen
    local t f
    for t in $(yq '.[].demoTenant' "$1"); do
        f="$2/tenant-$t.yaml"
        [ -f "$f" ] || continue
        [ "$(yq '.tenant.components.demoRebuild.enabled' "$f" | tr '[:upper:]' '[:lower:]')" = "true" ] && echo "$t"
    done
    return 0
}
GL="$WORK/gen"
mkdir -p "$GL/tenants"
printf -- '- demoTenant: demo-prod\n  reason: test\n- demoTenant: rustig-prod\n  reason: test\n' >"$GL/list.yaml"
on_file() { printf 'tenant:\n  name: %s\n  components:\n    demoRebuild:\n      enabled: %s\n      confirmWipe: %s\n' "$1" "$2" "$1"; }
on_file demo-prod true >"$GL/tenants/tenant-demo-prod.yaml"
on_file rustig-prod false >"$GL/tenants/tenant-rustig-prod.yaml"
on_file klant-prod true >"$GL/tenants/tenant-klant-prod.yaml"

start "model van de matrix: aangezet en op de lijst wordt gegenereerd"
check "demo-prod" grep -qx demo-prod <(generated "$GL/list.yaml" "$GL/tenants")
finish

start "model van de matrix: op de lijst maar niet aangezet levert niets"
check "rustig-prod niet" not grep -qx rustig-prod <(generated "$GL/list.yaml" "$GL/tenants")
finish

start "model van de matrix: aangezet maar niet op de lijst levert niets (een tenantbestand alleen zet het niet aan)"
check "klant-prod niet" not grep -qx klant-prod <(generated "$GL/list.yaml" "$GL/tenants")
check "en de chart rendert het ook niet" not helm template t "$CHART" -n klant-prod --set demoRebuild.enabled=true \
    --set tenant.name=klant-prod --set demoRebuild.confirmWipe=klant-prod --set 'apiServer.cidrs={192.0.2.1/32}' >/dev/null 2>&1
finish

# De echte validate-values.sh op een lijst: een kopie van de scripts (de
# validator roept andere scripts uit zijn map aan) in een eigen boom
# (REPO_ROOT is de map boven scripts/), met de lijst als
# values/demo-rebuild-tenants.yaml en een geldig tenantbestand zonder het blok.
# Zo draait de functie validate_demo_rebuild_allowlist zelf, niet een
# nagebouwde regex.
VV="$WORK/vv"
mkdir -p "$VV/scripts" "$VV/values/tenants"
cp "$REPO_ROOT"/nextcloud-platform/scripts/*.sh "$VV/scripts/"
cp "$REPO_ROOT/nextcloud-platform/values/common.yaml" "$VV/values/"
cp -r "$REPO_ROOT/nextcloud-platform/values/env" "$VV/values/"
cp -r "$REPO_ROOT/nextcloud-platform/policy" "$VV/"
cp "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml" "$VV/values/tenants/tenant-baseline.yaml"
allowlist_validator() { # <lijst> -> uitvoer zonder kleuren in $WORK/vv.out, exitstatus van de validator
    cp "$1" "$VV/values/demo-rebuild-tenants.yaml"
    local rc=0
    bash "$VV/scripts/validate-values.sh" "$VV/values/tenants/tenant-baseline.yaml" >"$WORK/vv.out" 2>&1 || rc=$?
    sed -i 's/\x1b\[[0-9;]*m//g' "$WORK/vv.out"
    return $rc
}
run_allowlist_validator() { allowlist_validator "$1" && grep -qx 'Errors: 0' "$WORK/vv.out"; }
# De echte validator op een los tenantbestand, met een geldige lijst.
tenant_validator() { # <tenantbestand> -> uitvoer zonder kleuren in $WORK/vv.out, exitstatus van de validator
    printf -- '- demoTenant: demo-prod\n  reason: publieke demo\n' >"$VV/values/demo-rebuild-tenants.yaml"
    local rc=0
    bash "$VV/scripts/validate-values.sh" "$1" >"$WORK/vv.out" 2>&1 || rc=$?
    sed -i 's/\x1b\[[0-9;]*m//g' "$WORK/vv.out"
    return $rc
}
run_tenant_validator() { tenant_validator "$1" && grep -qx 'Errors: 0' "$WORK/vv.out"; }
refuses_tenant() { # <tenantbestand> <deelstring>: precies één fout, met <deelstring>
    if tenant_validator "$1"; then return 1; fi
    grep -qF -- "$2" "$WORK/vv.out" && grep -qx 'Errors: 1' "$WORK/vv.out"
}
# Weigert de lijst met precies één fout (log_error telt; niets telt dubbel) en
# een melding met <deelstring>.
refuses_allowlist() { # <lijst> <deelstring>
    if allowlist_validator "$1"; then return 1; fi
    grep -qF -- "$2" "$WORK/vv.out" && grep -qx 'Errors: 1' "$WORK/vv.out"
}
AL="$WORK/allowlists"
mkdir -p "$AL"
printf -- '- demoTenant: demo-prod\n  reason: publieke demo\n' >"$AL/goed.yaml"
printf -- '- reason: publieke demo\n' >"$AL/zonder-demotenant.yaml"
printf -- '- demoTenant: null\n  reason: publieke demo\n' >"$AL/demotenant-null.yaml"
printf -- '- demoTenant: ~\n  reason: publieke demo\n' >"$AL/demotenant-tilde.yaml"
printf -- '- demoTenant: true\n  reason: publieke demo\n' >"$AL/demotenant-true.yaml"
printf -- '- demoTenant: false\n  reason: publieke demo\n' >"$AL/demotenant-false.yaml"
printf -- '- demoTenant: 42\n  reason: publieke demo\n' >"$AL/demotenant-getal.yaml"
printf -- '- demoTenant: "*-prod"\n  reason: publieke demo\n' >"$AL/demotenant-glob.yaml"
printf -- '- demoTenant: demo-prod\n' >"$AL/zonder-reason.yaml"
printf -- '- demoTenant: demo-prod\n  reason: ""\n' >"$AL/reason-leeg.yaml"
printf -- '- demoTenant: demo-prod\n  reason: "   "\n' >"$AL/reason-spaties.yaml"
printf -- '- demoTenant: demo-prod\n  reason: 5\n' >"$AL/reason-getal.yaml"
printf 'demoTenant: demo-prod\nreason: publieke demo\n' >"$AL/map.yaml"
printf -- '- demo-prod\n' >"$AL/element-string.yaml"
printf -- '- demoTenant: [demo-prod\n' >"$AL/ongeldige-yaml.yaml"
printf -- '- demoTenant: demo-prod\n  reason: a\n- demoTenant: demo-prod\n  reason: b\n' >"$AL/dubbel.yaml"
# Een element is een param-set van het eerste kind van de matrix en wint van
# het tenantbestand en de cluster-Secret: elke sleutel naast demoTenant en
# reason is geweigerd, ook via een merge key.
printf -- '- demoTenant: demo-prod\n  reason: publieke demo\n  metadata:\n    annotations:\n      nextcloud.platform/apiserver-cidrs: "198.51.100.9/32"\n' >"$AL/extra-metadata.yaml"
printf -- '- demoTenant: demo-prod\n  reason: publieke demo\n  tenant: {components: {demoRebuild: {enabled: true, confirmWipe: demo-prod}}}\n' >"$AL/extra-tenant.yaml"
printf -- '- demoTenant: demo-prod\n  reason: publieke demo\n  <<: {metadata: {annotations: {}}}\n' >"$AL/extra-via-merge.yaml"
printf -- '- &e\n  metadata: {annotations: {}}\n- demoTenant: demo-prod\n  reason: publieke demo\n  <<: *e\n' >"$AL/extra-via-anker.yaml"

start "lijstvalidatie: een geldige lijst en een lege lijst"
check "geldige lijst" run_allowlist_validator "$AL/goed.yaml"
printf '[]\n' >"$AL/leeg.yaml"
check "lege lijst []" run_allowlist_validator "$AL/leeg.yaml"
finish

start "lijstvalidatie: demoTenant ontbreekt, is null of geen tenantnaam"
check "zonder demoTenant" refuses_allowlist "$AL/zonder-demotenant.yaml" 'demoTenant moet een tenantnaam zijn (kleine letters, cijfers, streepjes), niet: null (!!null)'
check "demoTenant: null" refuses_allowlist "$AL/demotenant-null.yaml" 'niet: null (!!null)'
check "demoTenant: ~" refuses_allowlist "$AL/demotenant-tilde.yaml" 'niet: ~ (!!null)'
check "demoTenant: true" refuses_allowlist "$AL/demotenant-true.yaml" 'niet: true (!!bool)'
check "demoTenant: false" refuses_allowlist "$AL/demotenant-false.yaml" 'niet: false (!!bool)'
check "demoTenant: 42" refuses_allowlist "$AL/demotenant-getal.yaml" 'niet: 42 (!!int)'
check "demoTenant als glob" refuses_allowlist "$AL/demotenant-glob.yaml" 'niet: *-prod (!!str)'
finish

start "lijstvalidatie: reason ontbreekt of is leeg"
check "zonder reason" refuses_allowlist "$AL/zonder-reason.yaml" 'reason ontbreekt of is leeg'
check "reason leeg" refuses_allowlist "$AL/reason-leeg.yaml" 'reason ontbreekt of is leeg'
check "reason alleen spaties" refuses_allowlist "$AL/reason-spaties.yaml" 'reason ontbreekt of is leeg'
check "reason geen tekst" refuses_allowlist "$AL/reason-getal.yaml" 'reason ontbreekt of is leeg'
finish

start "lijstvalidatie: geen lijst, geen map per element, of geen geldige YAML"
check "een map in plaats van een lijst" refuses_allowlist "$AL/map.yaml" 'moet een lijst zijn'
check "een element dat geen map is" refuses_allowlist "$AL/element-string.yaml" 'moet een map zijn'
check "ongeldige YAML" refuses_allowlist "$AL/ongeldige-yaml.yaml" 'geen geldige YAML'
finish

start "lijstvalidatie: een tenant staat dubbel"
check "dubbel" refuses_allowlist "$AL/dubbel.yaml" 'staat dubbel op de lijst: demo-prod'
finish

start "lijstvalidatie: een element heeft alleen demoTenant en reason"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "metadata in een element" refuses_allowlist "$AL/extra-metadata.yaml" 'sleutel `metadata` is niet toegestaan, alleen demoTenant en reason'
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "tenant in een element" refuses_allowlist "$AL/extra-tenant.yaml" 'sleutel `tenant` is niet toegestaan, alleen demoTenant en reason'
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "een merge key met een inline map" refuses_allowlist "$AL/extra-via-merge.yaml" 'sleutel `<<` is niet toegestaan, alleen demoTenant en reason'
allowlist_validator "$AL/extra-via-anker.yaml" || true
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "een merge key naar een anker: ook de sleutel erachter" grep -qF 'element 2: sleutel `metadata` is niet toegestaan' "$WORK/vv.out"
finish

# Een top-level sleutel in een tenantbestand is een param in de matrix. Argo
# voegt de params samen met mergo (WithOverride): eerst die van het tweede kind
# (clusters), dan die van het eerste (de binnenste matrix, dus het hele
# tenantbestand) eroverheen. Hier nagebootst met yq `*`, dat net zo diep
# samenvoegt en de rechterkant laat winnen. Het model laat zien dat een
# top-level `metadata` de annotatie van de cluster-Secret overschrijft; de
# echte validate-values.sh moet zo'n tenantbestand weigeren.
start "botsing: een top-level metadata in het tenantbestand overschrijft de cluster-Secret, en de validator weigert het"
printf 'metadata:\n  labels:\n    nextcloud.platform/demo-rebuild: "true"\n  annotations:\n    nextcloud.platform/apiserver-cidrs: "203.0.113.1/32"\nname: in-cluster\nserver: https://kubernetes.default.svc\n' >"$WORK/cluster-params.yaml"
{ base_t; printf 'metadata:\n  annotations:\n    nextcloud.platform/apiserver-cidrs: "198.51.100.9/32"\n'; } >"$WORK/botsing.yaml"
# shellcheck disable=SC2016 # $p is een yq-variabele
yq eval-all '. as $p ireduce ({}; . * $p)' "$WORK/cluster-params.yaml" "$WORK/botsing.yaml" >"$WORK/botsing.params.yaml"
render_appset_values "$WORK/botsing.params.yaml" >"$WORK/botsing.values.yaml"
check "model: het adres uit het tenantbestand wint van de cluster-Secret" test \
    "$(yq -o=json -I=0 .apiServer.cidrs "$WORK/botsing.values.yaml")" = '["198.51.100.9/32"]'
check "buitenste matrix: de binnenste matrix (met het tenantbestand) is het eerste kind" test \
    "$(yq '.spec.generators[0].matrix.generators[0] | keys | .[0]' "$APPSET")" = "matrix"
{ cat "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"; printf 'metadata:\n  annotations:\n    nextcloud.platform/apiserver-cidrs: "198.51.100.9/32"\n'; } >"$WORK/botsing-tenant.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "validate-values.sh weigert top-level metadata.annotations" \
    refuses_tenant "$WORK/botsing-tenant.yaml" 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
finish

start "botsing: elke param van de clusters-generator en de lijst is als top-level sleutel geweigerd"
for key in metadata name nameNormalized server project values demoTenant reason path allowlist; do
    { cat "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"; printf '%s: x\n' "$key"; } >"$WORK/gereserveerd.yaml"
    check "weigert $key" refuses_tenant "$WORK/gereserveerd.yaml" "sleutel \`$key\` op het hoogste niveau is niet toegestaan"
done
check "een tenantbestand met alleen tenant: komt erdoor" run_tenant_validator "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"
# Ook verstopt: via een merge key, in een tweede document of in een lijst
# (de git-generator maakt van elk element een param-set).
{ cat "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"; printf 'x-anker: &a\n  metadata:\n    annotations: {}\n<<: *a\n'; } >"$WORK/verstopt-merge.yaml"
{ cat "$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"; printf -- '---\nmetadata:\n  annotations: {}\n'; } >"$WORK/verstopt-document.yaml"
printf -- '- metadata:\n    annotations: {}\n' >"$WORK/verstopt-lijst.yaml"
for v in merge document lijst; do
    tenant_validator "$WORK/verstopt-$v.yaml" || true
    # shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
    check "weigert metadata via $v" grep -qF 'sleutel `metadata` op het hoogste niveau is niet toegestaan' "$WORK/vv.out"
done
finish

start "vloot: de echte lijst"
REAL_LIST="$REPO_ROOT/nextcloud-platform/values/demo-rebuild-tenants.yaml"
check "zuiddrecht-prod staat erop" grep -qx zuiddrecht-prod <(yq '.[].demoTenant' "$REAL_LIST")
check "elk element heeft een tenantbestand" test -z "$(for t in $(yq '.[].demoTenant' "$REAL_LIST"); do [ -f "$REPO_ROOT/nextcloud-platform/values/tenants/tenant-$t.yaml" ] || echo "$t"; done)"
check "elk element heeft een reden" test "$(yq '[.[] | select((.reason // "") == "")] | length' "$REAL_LIST")" = "0"
check "alleen demoTenant en reason" test "$(yq '[.[] | keys | .[]] | unique | join(",")' "$REAL_LIST")" = "demoTenant,reason"
check "validate_demo_rebuild_allowlist keurt de echte lijst goed" run_allowlist_validator "$REAL_LIST"
check "model: vandaag genereert de echte lijst niets (niemand heeft het blok aan)" \
    test -z "$(generated "$REAL_LIST" "$REPO_ROOT/nextcloud-platform/values/tenants")"
check "CODEOWNERS noemt GitHub-gebruikers voor de lijst" grep -qE '^nextcloud-platform/values/demo-rebuild-tenants\.yaml( @[A-Za-z0-9-]+(/[A-Za-z0-9_.-]+)?)+$' "$REPO_ROOT/CODEOWNERS"
finish

start "appset: namespace en opruimen bij uitzetten"
check "destination is altijd tenant.name" test "$(yq '.spec.template.spec.destination.namespace' "$APPSET")" = "{{ .tenant.name }}"
check "preserveResourcesOnDeletion false" test "$(yq '.spec.syncPolicy.preserveResourcesOnDeletion' "$APPSET")" = "false"
check "resources-finalizer in het template" test \
    "$(yq -o=json -I=0 '.spec.template.metadata.finalizers' "$APPSET")" = '["resources-finalizer.argocd.argoproj.io"]'
check "automated prune" test "$(yq '.spec.template.spec.syncPolicy.automated.prune' "$APPSET")" = "true"
check "tenant-operator mag de CronJob niet afvuren" grep -qF 'action/batch/CronJob/*, nextcloud-platform/*-demo-rebuild, deny' \
    "$REPO_ROOT/nextcloud-platform/argo/projects/nextcloud-platform.yaml"
finish

start "appset: de tenant-Application heeft selfHeal aan (de herbouw leunt erop)"
TAS="$REPO_ROOT/nextcloud-platform/argo/applicationsets/nextcloud-tenants.yaml"
check "selfHeal" test "$(yq '.spec.template.spec.syncPolicy.automated.selfHeal' "$TAS")" = "true"
check "prune" test "$(yq '.spec.template.spec.syncPolicy.automated.prune' "$TAS")" = "true"
finish

# Alleen demoRebuild: andere componenten (documentServer) staan wel op tenants.
start "vloot: geen bestaand tenantbestand gebruikt tenant.components.demoRebuild"
check "geen demoRebuild" test -z "$(yq -N 'select(.tenant.components.demoRebuild != null) | filename' "$REPO_ROOT"/nextcloud-platform/values/tenants/tenant-*.yaml)"
finish

# ---------------------------------------------------------------------------
# Deel 3: classify-change.sh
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

start "classify-change: demoRebuild aanzetten is platform, uitzetten en andere wijzigingen niet"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n' >"$TF"
c_other="$(commit_tf other)"
check "gewone tenantwijziging blijft tenant-additive" test "$(classify "$CR" "$c_base" "$c_other")" = "tenant-additive"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoRebuild:\n      enabled: true\n      confirmWipe: zuiddrecht-prod\n' >"$TF"
c_on="$(commit_tf on)"
check "aanzetten is platform" test "$(classify "$CR" "$c_other" "$c_on")" = "platform"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoRebuild:\n      enabled: True\n      confirmWipe: zuiddrecht-prod\n      schedule: "30 2 * * *"\n' >"$TF"
c_change="$(commit_tf change)"
check "wijzigen terwijl aan (True) is platform" test "$(classify "$CR" "$c_on" "$c_change")" = "platform"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n  components:\n    demoRebuild:\n      enabled: false\n' >"$TF"
c_off="$(commit_tf off)"
check "uitzetten blijft tenant-additive" test "$(classify "$CR" "$c_change" "$c_off")" = "tenant-additive"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "1"\n' >"$TF"
c_gone="$(commit_tf gone)"
check "blok weghalen blijft tenant-additive" test "$(classify "$CR" "$c_off" "$c_gone")" = "tenant-additive"
mkdir -p "$CR/nextcloud-platform/values"
printf -- '- demoTenant: zuiddrecht-prod\n  reason: demo\n' >"$CR/nextcloud-platform/values/demo-rebuild-tenants.yaml"
git -C "$CR" -c user.name=t -c user.email=t@t add -A && c_list="$(commit_tf list)"
check "een tenant op de lijst zetten is platform" test "$(classify "$CR" "$c_gone" "$c_list")" = "platform"
# Alleen de lijst geeft ook zonder de regel voor de lijst 'platform' (een
# onbekend pad telt als platform). Lijst plus tenantbestand geeft alleen
# 'mixed' als de lijst als platformbestand herkend wordt.
printf -- '- demoTenant: zuiddrecht-prod\n  reason: demo, gewijzigd\n' >"$CR/nextcloud-platform/values/demo-rebuild-tenants.yaml"
printf 'tenant:\n  name: zuiddrecht-prod\n  dbType: postgres\n  wave: "2"\n' >"$TF"
c_both="$(commit_tf both)"
check "lijst plus tenantbestand is mixed (de lijst wordt herkend)" test "$(classify "$CR" "$c_list" "$c_both")" = "mixed"
finish

# ---------------------------------------------------------------------------
# Deel 4: het script tegen een nep-kubectl
# ---------------------------------------------------------------------------
#
# De nep-cluster in $FAKE, één bestand per veld:
#   nc.replicas pg.replicas       spec.replicas
#   nc.oldpod pg.oldpod           1 zolang de pod op het oude volume draait
#   nc.uid pg.uid                 uid van de PVC, leeg als hij niet bestaat
#   nc.deleting pg.deleting       1 als de PVC op verwijderen staat
#   pg.phase pg.ready             de Postgres-pod
# Regels, zoals op een cluster:
#   - een PVC op verwijderen verdwijnt pas als de oude pod weg is
#   - een oude pod verdwijnt bij replicas 0; een nieuwe pod start nooit op een
#     PVC die op verwijderen staat
#   - Argo maakt de Nextcloud-PVC opnieuw zodra de oude weg is (FAKE_ARGO_PVC=0: nooit)
#   - FAKE_SELFHEAL=1: Argo zet een replica-telling van 0 direct terug
#   - FAKE_PG_STUCK=1: de StatefulSet-pod blijft Pending zonder PVC tot hij
#     verwijderd wordt (oudere controller); anders maakt de StatefulSet de PVC
#   - FAKE_NC_STUCK=1: Nextcloud wordt nooit Ready
#   - FAKE_TERM_ON=<patroon>: bij een aanroep die erop past krijgt het script SIGTERM

FAKE="$WORK/fake"
mkdir -p "$WORK/bin"
cat >"$WORK/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
S="$FAKE"
r() { cat "$S/$1"; }
w() { printf '%s' "$2" >"$S/$1"; }
[ "$1" = "-n" ] && shift 2
echo "$*" >>"$S/calls.log"
if [ -n "${FAKE_TERM_ON:-}" ] && [[ "$*" == *"$FAKE_TERM_ON"* ]] && [ ! -f "$S/termed" ]; then
    touch "$S/termed"
    kill -TERM "$(cat "$S/pid")"
fi
newuid() { echo "uid-$RANDOM$RANDOM"; }
# De wereld een stap verder: pods weg, PVC's weg, nieuwe PVC's en pods.
tick() {
    local x
    for x in nc pg; do
        [ "$(r $x.replicas)" = 0 ] && w $x.oldpod 0
        if [ "$(r $x.deleting)" = 1 ] && [ "$(r $x.oldpod)" = 0 ]; then
            w $x.uid ""; w $x.deleting 0
        fi
    done
    if [ -z "$(r nc.uid)" ] && [ "${FAKE_ARGO_PVC:-1}" = 1 ]; then w nc.uid "$(newuid)"; fi
    if [ "$(r pg.oldpod)" = 0 ] && [ "$(r pg.replicas)" != 0 ]; then
        if [ -z "$(r pg.uid)" ] && [ "$(r pg.deleting)" = 0 ]; then
            if [ "${FAKE_PG_STUCK:-0}" = 1 ] && [ ! -f "$S/pg.nudged" ]; then
                w pg.phase Pending; w pg.ready False
            else
                w pg.uid "$(newuid)"; w pg.phase Running; w pg.ready True
            fi
        elif [ "$(r pg.deleting)" = 1 ]; then
            w pg.phase Pending; w pg.ready False
        fi
    fi
}
tick
case "$1 $2" in
    "get deployment/nextcloud")
        if [[ "$*" == *readyReplicas* ]]; then
            if [ "${FAKE_NC_STUCK:-0}" = 0 ] && [ "$(r nc.replicas)" != 0 ] && [ -n "$(r nc.uid)" ] \
                && [ "$(r nc.uid)" != "$(r nc.firstuid)" ] && [ "$(r pg.ready)" = True ]; then
                r nc.replicas
            fi
        else
            r nc.replicas
        fi ;;
    "get statefulset/nextcloud-postgresql") r pg.replicas ;;
    "get pv")
        f="$S/pv.$3"
        [ -f "$f" ] || { echo "Error from server (Forbidden)" >&2; exit 1; }
        cat "$f" ;;
    "get pvc")
        if [[ "$*" == *volumeName* ]]; then
            case "$3" in
                nextcloud-nextcloud) echo -n pv-nc ;;
                data-nextcloud-postgresql-0) echo -n pv-pg ;;
            esac
            exit 0
        fi
        case "$3" in
            nextcloud-nextcloud) r nc.uid ;;
            data-nextcloud-postgresql-0) r pg.uid ;;
            *) echo "pvc $3 niet toegestaan" >&2; exit 1 ;;
        esac ;;
    "get pod")
        [ "$3" = nextcloud-postgresql-0 ] || { echo "pod $3 niet toegestaan" >&2; exit 1; }
        if [[ "$*" == *phase* ]]; then
            if [ "$(r pg.oldpod)" = 1 ]; then echo -n Running; else r pg.phase; fi
        elif [ "$(r pg.oldpod)" = 1 ]; then echo -n True; else r pg.ready; fi ;;
    "delete pvc")
        for p in "${@:3}"; do
            case "$p" in
                nextcloud-nextcloud) w nc.deleting 1 ;;
                data-nextcloud-postgresql-0) w pg.deleting 1 ;;
                --wait=false) ;;
                *) echo "pvc $p niet toegestaan" >&2; exit 1 ;;
            esac
        done ;;
    "delete pod")
        touch "$S/pg.nudged"; w pg.phase ""; w pg.ready False ;;
    "scale deployment/nextcloud"|"scale statefulset/nextcloud-postgresql")
        x=nc; [[ "$2" == statefulset/* ]] && x=pg
        n="${3#--replicas=}"
        if [ "$n" = 0 ] && [ "${FAKE_SELFHEAL:-0}" = 1 ]; then
            w $x.oldpod 0      # de oude pod stopt wel
            n="$(r $x.orig)"   # maar Argo zet de telling terug
        fi
        w $x.replicas "$n"; tick ;;
    *) echo "onverwachte aanroep: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/kubectl"

reset_fake() {
    rm -rf "$FAKE" && mkdir -p "$FAKE"
    local x
    for x in nc pg; do
        printf 1 >"$FAKE/$x.replicas"; printf 1 >"$FAKE/$x.orig"; printf 1 >"$FAKE/$x.oldpod"
        printf 0 >"$FAKE/$x.deleting"
    done
    printf uid-oud-nc >"$FAKE/nc.uid"; printf uid-oud-nc >"$FAKE/nc.firstuid"
    printf uid-oud-pg >"$FAKE/pg.uid"
    printf Running >"$FAKE/pg.phase"; printf True >"$FAKE/pg.ready"
    printf Delete >"$FAKE/pv.pv-nc"; printf Delete >"$FAKE/pv.pv-pg"
    : >"$FAKE/calls.log"
}

# Draai het script; exitcode in $RC, uitvoer in $WORK/out.
run_script() { # [VAR=waarde ...]
    set +e
    env FAKE="$FAKE" KUBECTL="$WORK/bin/kubectl" POLL=0 GONE_TIMEOUT=5 PG_READY_TIMEOUT=5 NC_READY_TIMEOUT=5 \
        TENANT_NAME=zuiddrecht-prod CONFIRM_WIPE=zuiddrecht-prod DEMO_ALLOWLISTED=zuiddrecht-prod POD_NAMESPACE=zuiddrecht-prod \
        NC_DEPLOYMENT=nextcloud NC_PVC=nextcloud-nextcloud PG_STATEFULSET=nextcloud-postgresql \
        PG_PVC=data-nextcloud-postgresql-0 PG_POD=nextcloud-postgresql-0 "$@" \
        bash "$SCRIPT" >"$WORK/out" 2>&1 &
    echo $! >"$FAKE/pid"
    wait "$(cat "$FAKE/pid")"
    RC=$?
    set -e
}
calls() { cat "$FAKE/calls.log"; }
line_of() { grep -n -m1 -F -- "$1" "$FAKE/calls.log" | cut -d: -f1; }
nothing_wiped() {
    check "exit 1" test "$RC" = 1
    check "eindigt op 'Er is niets gewist.'" grep -q 'Er is niets gewist.$' "$WORK/out"
    check "geen PVC verwijderd" not grep -q '^delete' "$FAKE/calls.log"
    check "niets geschaald" not grep -q '^scale' "$FAKE/calls.log"
}

start "script: normale run geeft twee nieuwe volumes en zet de replica's terug"
reset_fake
run_script
check "exit 0" test "$RC" = 0
check "nieuwe Nextcloud-PVC" test "$(cat "$FAKE/nc.uid")" != uid-oud-nc
check "nieuwe Postgres-PVC" test "$(cat "$FAKE/pg.uid")" != uid-oud-pg
check "Nextcloud weer 1 replica" test "$(cat "$FAKE/nc.replicas")" = 1
check "Postgres weer 1 replica" test "$(cat "$FAKE/pg.replicas")" = 1
check "PVC's op verwijderen vóór het schalen" test "$(line_of 'delete pvc')" -lt "$(line_of 'scale deployment/nextcloud --replicas=0')"
check "nooit exec of secrets" not grep -qE 'exec|secret' "$FAKE/calls.log"
check "meldt klaar" grep -q 'Klaar: zuiddrecht-prod is opnieuw' "$WORK/out"
finish

start "script: Argo zet de replica's meteen terug (selfHeal), toch geen pod op een oud volume"
reset_fake
run_script FAKE_SELFHEAL=1
check "exit 0" test "$RC" = 0
check "nieuwe Nextcloud-PVC" test "$(cat "$FAKE/nc.uid")" != uid-oud-nc
check "nieuwe Postgres-PVC" test "$(cat "$FAKE/pg.uid")" != uid-oud-pg
finish

start "script: een Postgres-pod die zonder PVC blijft hangen krijgt één duw"
reset_fake
run_script FAKE_PG_STUCK=1
check "exit 0" test "$RC" = 0
check "pod één keer verwijderd" test "$(grep -c '^delete pod nextcloud-postgresql-0' "$FAKE/calls.log")" = 1
check "nieuwe Postgres-PVC" test "$(cat "$FAKE/pg.uid")" != uid-oud-pg
finish

start "script: verkeerde bevestiging wist niets"
reset_fake
run_script CONFIRM_WIPE=zeewolde-prod
nothing_wiped
finish

start "script: draait in de namespace van een andere tenant, wist niets"
reset_fake
run_script POD_NAMESPACE=zeewolde-prod
nothing_wiped
finish

start "script: niet op de lijst van demo-tenants, wist niets"
reset_fake
run_script DEMO_ALLOWLISTED=zeewolde-prod
nothing_wiped
check "noemt de lijst" grep -q 'staat niet op de lijst van demo-tenants' "$WORK/out"
finish

start "script: volume met reclaimPolicy Retain, wist niets"
reset_fake
printf Retain >"$FAKE/pv.pv-pg"
run_script
nothing_wiped
check "noemt het volume en Retain" grep -q "pv/pv-pg (van pvc/data-nextcloud-postgresql-0) heeft reclaimPolicy 'Retain'" "$WORK/out"
finish

start "script: PV niet te lezen, wist niets"
reset_fake
rm "$FAKE/pv.pv-nc"
run_script
nothing_wiped
check "noemt de onbekende reclaimPolicy" grep -q 'de reclaimPolicy is onbekend' "$WORK/out"
finish

start "script: Nextcloud stilgezet (0 replica's) wist niets"
reset_fake
printf 0 >"$FAKE/nc.replicas"
run_script
nothing_wiped
check "blijft op 0" test "$(cat "$FAKE/nc.replicas")" = 0
finish

start "script: ontbrekende PVC wist niets"
reset_fake
printf '' >"$FAKE/pg.uid"
run_script
nothing_wiped
finish

start "script: SIGTERM vóór het wissen wist niets"
reset_fake
run_script FAKE_TERM_ON='get pvc nextcloud-nextcloud'
check "exit 143" test "$RC" = 143
check "'Er is niets gewist.'" grep -q 'Er is niets gewist.$' "$WORK/out"
check "geen PVC verwijderd" not grep -q '^delete' "$FAKE/calls.log"
finish

start "script: SIGTERM na het wissen zet de replica's terug en zegt hoe verder"
reset_fake
run_script FAKE_TERM_ON='scale statefulset/nextcloud-postgresql --replicas=0'
check "exit 143" test "$RC" = 143
check "Nextcloud weer 1 replica" test "$(cat "$FAKE/nc.replicas")" = 1
check "Postgres weer 1 replica" test "$(cat "$FAKE/pg.replicas")" = 1
check "meldt afgebroken en de Job opnieuw" grep -q 'AFGEBROKEN na het wissen.*create job' "$WORK/out"
finish

start "script: Argo maakt de Nextcloud-PVC niet opnieuw, de Job faalt met de oorzaak"
reset_fake
run_script FAKE_ARGO_PVC=0
check "exit 1" test "$RC" = 1
check "noemt de sync" grep -q 'sync nc-zuiddrecht-prod' "$WORK/out"
check "replica's staan aan" test "$(cat "$FAKE/nc.replicas")" = 1
finish

start "script: Nextcloud komt niet binnen de tijd op"
reset_fake
run_script FAKE_NC_STUCK=1
check "exit 1" test "$RC" = 1
check "meldt de tijd" grep -q 'Nextcloud is na 5s niet Ready' "$WORK/out"
check "meldt afgebroken na het wissen" grep -q 'AFGEBROKEN na het wissen' "$WORK/out"
finish

echo ""
echo "demo-rebuild-tests: ${PASSED} geslaagd, ${FAILED} gefaald"
[ "$FAILED" -eq 0 ]
