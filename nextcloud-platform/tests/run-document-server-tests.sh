#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-document-server-tests.sh: tests voor Nextcloud
# Office (tenant.components.documentServer): de chart
# charts/tenant-document-server, het values-blok van de ApplicationSet
# nextcloud-tenant-document-server en het documentServer-deel van het
# values-blok van nextcloud-tenants.
#
# De values-blokken worden met Helm gerenderd. Helm en Argo gebruiken allebei
# text/template met Sprig, maar Helm rendert met missingkey=zero en Argo met
# missingkey=default: een keten als .tenant.features.appapi door een
# ontbrekende map faalt alleen onder Helm. De invoer krijgt daarom lege
# tussenmaps (pad_tenant); de uitvoer verandert daar niet door, want elk
# gebruik staat achter een default.
#
# Met DOCSERVER_PARITY=1 en BASE_REF=<git-ref> rendert de suite ook het
# values-blok van nextcloud-tenants voor elk tenantbestand op die ref en op de
# werkboom, en eist dat tenants zonder documentServer byte voor byte gelijk
# blijven. Dat is een eenmalige meting voor de PR die documentServer invoert:
# een latere PR mag dat blok voor alle tenants legitiem veranderen (een
# generieke pin bijvoorbeeld), en zou dan op deze vergelijking falen.
# scripts/verify.sh zet beide alleen zolang origin/main de chart
# charts/tenant-document-server nog niet heeft; daarna nooit meer vanzelf.
# Anders meldt de suite SKIP.
#
# De matrix met de clusters-generator in nextcloud-tenant-document-server
# modelleert de suite door .metadata (de labels, en .annotations alleen als de
# Secret er heeft, zoals de clusters-generator het doet) naast .tenant in de
# invoer te zetten, zoals Argo de parameters van beide generators samenvoegt.
# Of Argo de matrix zo uitrekent, toetst `argocd appset generate` op het
# cluster; dat draait deze suite niet.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, helm, kubeconform, yq, git (alleen met BASE_REF)
#
# Usage:
#   ./run-document-server-tests.sh
#   DOCSERVER_PARITY=1 BASE_REF=origin/main ./run-document-server-tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly REPO_ROOT="${SCRIPT_DIR}/../.."
readonly CHART="${REPO_ROOT}/charts/tenant-document-server"
readonly APPSET_DS="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenant-document-server.yaml"
readonly APPSET_NC="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenants.yaml"
readonly TENANTS_DIR="${SCRIPT_DIR}/../values/tenants"
readonly DEMO_APP="${SCRIPT_DIR}/../argo/apps/demo-office.yaml"
readonly PROJECT="${SCRIPT_DIR}/../argo/projects/nextcloud-platform.yaml"
readonly VALIDATOR="${SCRIPT_DIR}/../scripts/validate-values.sh"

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

for tool in helm kubeconform yq; do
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
        FAILED=$((FAILED + 1))
    fi
}

pad_tenant() { # <tenantbestand> -> zelfde bestand met lege tussenmaps op stdout
    yq '.tenant.features = (.tenant.features // {})
        | .tenant.appapi = (.tenant.appapi // {})
        | .tenant.apps = (.tenant.apps // {})
        | .tenant.apps.versions = (.tenant.apps.versions // {})
        | .tenant.secrets = (.tenant.secrets // {})
        | .tenant.mail = (.tenant.mail // {})
        | .tenant.components = (.tenant.components // {})
        | .tenant.components.documentServer = (.tenant.components.documentServer // {})' "$1"
}

# Een annotatie zoals op Argo's cluster-Secret, als parameter van de
# clusters-generator. Adressen uit RFC 5737 (documentatie), geen echt cluster.
TEST_CIDRS="192.0.2.0/24,198.51.100.0/24"
render_values() { # <appset-bestand> <yq-pad naar values> <tenantbestand> [pod-cidrs|-] -> values op stdout
    local c="$WORK/appset-chart"
    rm -rf "$c" && mkdir -p "$c/templates"
    printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
    { printf '{{- with .Values }}\n'; yq -r "$2" "$1"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
    pad_tenant "$3" >"$WORK/padded.yaml"
    # "-": de cluster-Secret zonder annotaties. De clusters-generator laat
    # .metadata.annotations dan helemaal weg (argo-cd v3.4.6,
    # applicationset/generators/cluster.go zet hem alleen bij len > 0); alleen
    # de labels staan er. "{}": een lege annotatiemap.
    if [ "${4:--}" = "-" ]; then
        yq -i '.metadata = {"labels": {"argocd.argoproj.io/secret-type": "cluster", "nextcloud.platform/document-server": "true"}}' "$WORK/padded.yaml"
    elif [ "$4" = "{}" ]; then
        yq -i '.metadata.annotations = {}' "$WORK/padded.yaml"
    else
        CIDRS="$4" yq -i '.metadata.annotations["nextcloud.platform/pod-cidrs"] = strenv(CIDRS)' "$WORK/padded.yaml"
    fi
    helm template a "$c" -f "$WORK/padded.yaml" --show-only templates/values.yaml | sed '1,/^# Source:/d'
}
ds_values() { render_values "$APPSET_DS" '.spec.template.spec.source.helm.values' "$1" "${2-$TEST_CIDRS}"; }
nc_values() { render_values "$APPSET_NC" '.spec.template.spec.sources[0].helm.values' "$1"; }

# ---------------------------------------------------------------------------
# Deel 1: chart
# ---------------------------------------------------------------------------

DIGEST_TAG="26.04.7.1.1@sha256:4bd55e0ce1d019bd491c661136c69eac51d8e2d0b273ce3d3da33f54f2fc798d"
# Elk deel van de helm-argumenten een eigen array, zodat een case precies
# kiest wat hij weglaat (geen index-slices).
BASE=(--set documentServer.enabled=true --set tenant.name=officeeu-prod)
HOST=(--set documentServer.host=office.officeeu.commonground.nu)
NCHOST=(--set documentServer.nextcloudHost=officeeu.commonground.nu)
WOPI=(--set-json 'documentServer.wopiHosts=[{"namespace":"officeeu-prod","host":"officeeu.commonground.nu"}]')
CIDR=(--set-json 'wopiAllowlist.cidrs=["192.0.2.0/24"]')
ON=("${BASE[@]}" "${HOST[@]}" "${NCHOST[@]}" "${WOPI[@]}" "${CIDR[@]}")
sel() { yq "$1" "$2" | sed '/^$/d'; } # yq geeft per niet-gekozen document een lege regel
expect_fail() { # <melding> <helm-args...>: helm template moet falen met die melding
    local needle="$1" err rc
    shift
    set +e
    err="$(helm template t "$CHART" -n officeeu-prod "$@" 2>&1)"
    rc=$?
    set -e
    check "exit niet 0 ($needle)" test "$rc" -ne 0
    check "melding: $needle" grep -qF -- "$needle" <<<"$err"
}

start "chart: uit rendert niets"
out="$(helm template t "$CHART" -n officeeu-prod)"
check "lege render" test -z "${out//[[:space:]]/}"
finish

start "chart: aan rendert Collabora, Service, Ingress, de ConfigMap en de WOPI-Ingress voor Nextcloud"
helm template t "$CHART" -n officeeu-prod "${ON[@]}" >"$WORK/on.yaml"
check "kubeconform -strict" kubeconform -strict -ignore-missing-schemas "$WORK/on.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/on.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ConfigMap kind: Deployment kind: Ingress kind: Ingress kind: Service kind: Service "
yq 'select(.kind == "Deployment")' "$WORK/on.yaml" >"$WORK/on-dep.yaml"
dep() { yq "$1" "$WORK/on-dep.yaml"; }
envv() { dep ".spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value"; }
check "één replica" test "$(dep '.spec.replicas')" = "1"
check "strategy Recreate (nooit twee pods met hetzelfde document)" test "$(dep '.spec.strategy.type')" = "Recreate"
check "image met tag en digest" test "$(dep '.spec.template.spec.containers[0].image')" = "docker.io/collabora/code:${DIGEST_TAG}"
check "poort 9980" test "$(dep '.spec.template.spec.containers[0].ports[0].containerPort')" = "9980"
check "TLS eindigt op de Ingress" test "$(dep '[.spec.template.spec.containers[0].args[]] | join(" ")' | grep -o -- '--o:ssl.enable=false --o:ssl.termination=true')" = "--o:ssl.enable=false --o:ssl.termination=true"
check "admin console uit" grep -qxF -- '--o:admin_console.enable=false' <(dep '.spec.template.spec.containers[0].args[]')
check "alias groups in mode groups" grep -qxF -- '--o:storage.wopi.alias_groups[@mode]=groups' <(dep '.spec.template.spec.containers[0].args[]')
check "geen username of password" test -z "$(dep '.spec.template.spec.containers[0].env[] | select(.name == "username" or .name == "password") | .name')"
check "server_name = host" test "$(envv server_name)" = "office.officeeu.commonground.nu"
check "aliasgroup1: intern adres, publieke host als alias, zonder regex-escapes" test "$(envv aliasgroup1)" = 'http://nextcloud.officeeu-prod.svc.cluster.local:8080,https://officeeu.commonground.nu:443'
check "frame-ancestors met de publieke host" test "$(envv content_security_policy)" = "frame-ancestors https://officeeu.commonground.nu"
check "startup, readiness en liveness op / (zoals de chart van Collabora)" test \
    "$(dep '.spec.template.spec.containers[0] | [.startupProbe.httpGet.path, .readinessProbe.httpGet.path, .livenessProbe.httpGet.path] | join(" ")')" = "/ / /"
check "startupProbe >= 120 s" test "$(dep '.spec.template.spec.containers[0].startupProbe | (.periodSeconds * .failureThreshold) >= 120')" = "true"
check "restricted securityContext" test \
    "$(dep '.spec.template.spec | [.securityContext.runAsNonRoot, .containers[0].securityContext.allowPrivilegeEscalation, .containers[0].securityContext.privileged, (.containers[0].securityContext.capabilities.drop | join(","))] | map(tostring) | join(" ")')" = "true false false ALL"
check "ephemeral-storage request en limit" test "$(dep '.spec.template.spec.containers[0].resources | .requests["ephemeral-storage"] + " " + .limits["ephemeral-storage"]')" = "1Gi 4Gi"
check "/tmp met sizeLimit" test "$(dep '.spec.template.spec.volumes[] | select(.name == "tmp") | .emptyDir.sizeLimit')" = "1Gi"
check "geen PVC" test -z "$(dep '.spec.template.spec.volumes[] | select(.persistentVolumeClaim) | .name')"
check "Service op 9980" test "$(sel 'select(.kind == "Service" and .metadata.name == "collabora") | .spec.ports[0].port' "$WORK/on.yaml")" = "9980"
check "Ingress-host" test "$(sel 'select(.kind == "Ingress" and .metadata.name == "collabora") | .spec.rules[0].host' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "Ingress-TLS" test "$(sel 'select(.kind == "Ingress" and .metadata.name == "collabora") | .spec.tls[0].hosts[0]' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "upstream-hash-by op WOPISrc" test "$(sel 'select(.kind == "Ingress" and .metadata.name == "collabora") | .metadata.annotations["nginx.ingress.kubernetes.io/upstream-hash-by"]' "$WORK/on.yaml")" = '$arg_WOPISrc'
check "ConfigMap richdocuments-wopi met de allowlist" test "$(sel 'select(.kind == "ConfigMap") | .metadata.name + " " + .data.wopi_allowlist' "$WORK/on.yaml")" = "richdocuments-wopi 192.0.2.0/24"
check "labels: component en tenant" test "$(sel 'select(.kind == "Deployment") | .metadata.labels["nextcloud.platform/component"] + " " + .metadata.labels["nextcloud.platform/tenant"]' "$WORK/on.yaml")" = "document-server officeeu-prod"
check "geen JWT of ExternalSecret meer" not grep -qiE 'jwt|ExternalSecret' "$WORK/on.yaml"
finish

start "chart: de WOPI-Ingress zet beide WOPI-paden van de Nextcloud-host dicht, naar een Service zonder pods"
yq 'select(.metadata.name == "richdocuments-wopi-deny")' "$WORK/on.yaml" >"$WORK/deny.yaml"
check "host = Nextcloud-host" test "$(sel 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/deny.yaml")" = "officeeu.commonground.nu"
check "paden" test "$(sel 'select(.kind == "Ingress") | [.spec.rules[0].http.paths[] | .path + ":" + .pathType] | join(" ")' "$WORK/deny.yaml")" = \
    "/apps/richdocuments/wopi:Prefix /index.php/apps/richdocuments/wopi:Prefix"
check "backend is de deny-Service" test "$(sel 'select(.kind == "Ingress") | [.spec.rules[0].http.paths[].backend.service.name] | unique | join(" ")' "$WORK/deny.yaml")" = "richdocuments-wopi-deny"
check "deny-Service zonder selector" test "$(sel 'select(.kind == "Service") | .spec.selector' "$WORK/deny.yaml")" = "null"
check "geen eigen tls (het certificaat is van de Nextcloud-Ingress)" test "$(sel 'select(.kind == "Ingress") | .spec.tls' "$WORK/deny.yaml")" = "null"
finish

start "chart: zonder nextcloudHost rendert de tenant-kant niet (anders blijft het WOPI-pad open)"
expect_fail 'documentServer.nextcloudHost "" is geen hostnaam' "${BASE[@]}" "${HOST[@]}" "${WOPI[@]}" "${CIDR[@]}"
finish

start "chart: zonder wopiHosts geen aliasgroup en geen CSP, wel mode groups (coolwsd weigert dan elke WOPISrc, gemeten)"
helm template t "$CHART" -n officeeu-prod "${BASE[@]}" "${NCHOST[@]}" \
    --set documentServer.host=office.demo.commonground.nu "${CIDR[@]}" >"$WORK/none.yaml"
check "geen aliasgroup" test -z "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name | test("^aliasgroup")) | .name' "$WORK/none.yaml")"
check "geen content_security_policy" test -z "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "content_security_policy") | .name' "$WORK/none.yaml")"
check "wel mode groups" grep -qF -- '--o:storage.wopi.alias_groups[@mode]=groups' "$WORK/none.yaml"
finish

start "chart: twee wopiHosts geven aliasgroup1 en aliasgroup2 in de volgorde van de lijst, en één frame-ancestors met beide hosts"
helm template t "$CHART" -n platform-demo "${BASE[@]}" --set documentServer.host=office.demo.commonground.nu \
    --set documentServer.tenantConfig=false \
    --set-json 'documentServer.wopiHosts=[{"namespace":"zeta-demo","host":"zeta.demo.commonground.nu"},{"namespace":"alfa-demo","host":"alfa.demo.commonground.nu"}]' \
    >"$WORK/two.yaml"
two_env() { sel "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value" "$WORK/two.yaml"; }
check "aliasgroup1 = eerste regel" test "$(two_env aliasgroup1)" = "http://nextcloud.zeta-demo.svc.cluster.local:8080,https://zeta.demo.commonground.nu:443"
check "aliasgroup2 = tweede regel" test "$(two_env aliasgroup2)" = "http://nextcloud.alfa-demo.svc.cluster.local:8080,https://alfa.demo.commonground.nu:443"
check "geen aliasgroup3" test -z "$(two_env aliasgroup3)"
check "frame-ancestors met beide hosts, gescheiden door een spatie" test "$(two_env content_security_policy)" = \
    "frame-ancestors https://zeta.demo.commonground.nu https://alfa.demo.commonground.nu"
finish

start "chart: losse tag of tag zonder digest rendert niet"
expect_fail 'geen vaste versie met digest' "${ON[@]}" --set documentServer.image.tag=latest
expect_fail 'geen vaste versie met digest' "${ON[@]}" --set documentServer.image.tag=26.04.7.1.1
finish

start "chart: wopiAllowlist leeg, te breed, met witruimte, octet > 255, voorloopnul of geen CIDR rendert niet"
ON_NOCIDR=("${BASE[@]}" "${HOST[@]}" "${NCHOST[@]}" "${WOPI[@]}")
expect_fail 'wopiAllowlist.cidrs is leeg' "${ON_NOCIDR[@]}"
expect_fail 'wopiAllowlist.cidrs is leeg' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=[]'
expect_fail 'de prefix moet /8 tot en met /32 zijn' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["0.0.0.0/0"]'
expect_fail 'de prefix moet /8 tot en met /32 zijn' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["203.0.113.0/1"]'
expect_fail 'de prefix moet /8 tot en met /32 zijn' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["203.0.113.0/7"]'
expect_fail 'een adres dat met 0 begint' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["0.0.0.1/8"]'
for bad in 999.1.1.1/8 192.0.2.256/24 0192.0.2.0/24 00.0.0.0/8 192.0.2.01/32 192.0.002.0/24 192.0.2.0/024 192.0.2.0/08; do
    expect_fail 'zonder voorloopnul in een octet of de prefix' "${ON_NOCIDR[@]}" --set-json "wopiAllowlist.cidrs=[\"$bad\"]"
done
check "203.0.113.255/32, 198.51.100.0/8 en 192.0.2.10/24 renderen" helm template t "$CHART" -n officeeu-prod "${ON_NOCIDR[@]}" \
    --set-json 'wopiAllowlist.cidrs=["203.0.113.255/32","198.51.100.0/8","192.0.2.10/24"]' >/dev/null 2>&1
expect_fail 'verwacht een IPv4-CIDR zonder witruimte' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["192.0.2.0"]'
expect_fail 'verwacht een IPv4-CIDR zonder witruimte' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=[" 192.0.2.0/24"]'
expect_fail 'verwacht een IPv4-CIDR zonder witruimte' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["192.0.2.0/24",""]'
expect_fail 'verwacht een IPv4-CIDR zonder witruimte' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["fd00::/8"]'
finish

start "chart: values.yaml laat wopiAllowlist leeg (er staat geen clusteradres in git)"
check "cidrs leeg in git" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$CHART/values.yaml")" = "[]"
finish

start "chart: ongeldige wopiHosts renderen niet"
expect_fail 'geen geldige hostnaam' "${BASE[@]}" "${HOST[@]}" "${NCHOST[@]}" "${CIDR[@]}" --set-json 'documentServer.wopiHosts=[{"namespace":"officeeu-prod","host":"Office.EU"}]'
expect_fail 'geen geldige namespace' "${BASE[@]}" "${HOST[@]}" "${NCHOST[@]}" "${CIDR[@]}" --set-json 'documentServer.wopiHosts=[{"namespace":"Officeeu_prod","host":"officeeu.commonground.nu"}]'
finish

start "chart: zonder server alleen de ConfigMap en de WOPI-Ingress voor Nextcloud"
helm template t "$CHART" -n officeeu-prod "${BASE[@]}" "${NCHOST[@]}" \
    --set documentServer.server=false "${CIDR[@]}" >"$WORK/shared.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/shared.yaml" >/dev/null
check "kinds" test "$(grep -E '^kind:' "$WORK/shared.yaml" | sort | tr '\n' ' ')" = "kind: ConfigMap kind: Ingress kind: Service "
check "geen Collabora" test -z "$(sel 'select(.metadata.name == "collabora") | .kind' "$WORK/shared.yaml")"
check "in de eigen namespace" test "$(sel '.metadata.namespace' "$WORK/shared.yaml" | grep -vx -- '---' | sort -u)" = "officeeu-prod"
finish

start "demo-Application: values uit de chartmap, gedeelde server zonder tenant-kant"
check "valueFiles" test "$(yq -o=json -I=0 '.spec.source.helm.valueFiles' "$DEMO_APP")" = '["values-demo-office.yaml"]'
check "geen inline values" test "$(yq '.spec.source.helm.values' "$DEMO_APP")" = "null"
DEMO_VALUES="$CHART/$(yq '.spec.source.helm.valueFiles[0]' "$DEMO_APP")"
helm template demo-office "$CHART" -n "$(yq '.spec.destination.namespace' "$DEMO_APP")" -f "$DEMO_VALUES" >"$WORK/demo.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/demo.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/demo.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: Deployment kind: Ingress kind: Service "
check "geen tenant-label, wel component" test "$(sel 'select(.kind == "Deployment") | .metadata.labels | (has("nextcloud.platform/tenant") | tostring) + " " + .["nextcloud.platform/component"]' "$WORK/demo.yaml")" = "false document-server"
check "geen managedNamespaceMetadata (de namespace hoort niet bij Redis/PgBouncer)" test "$(yq '.spec.syncPolicy.managedNamespaceMetadata' "$DEMO_APP")" = "null"
check "retry" test "$(yq '.spec.syncPolicy.retry.limit' "$DEMO_APP")" = "5"
check "naam zonder platform-" test "$(yq '.metadata.name' "$DEMO_APP")" = "demo-office"
finish

start "demo-Application: het AppProject staat de namespace toe"
demo_ns="$(yq '.spec.destination.namespace' "$DEMO_APP")"
check "project" test "$(yq '.spec.project' "$DEMO_APP")" = "$(sel 'select(.kind == "AppProject") | .metadata.name' "$PROJECT")"
allowed=0
while read -r pattern; do
    # shellcheck disable=SC2053 # het patroon is een glob, zoals in het AppProject
    [[ "$demo_ns" == $pattern ]] && allowed=1
done < <(sel 'select(.kind == "AppProject") | .spec.destinations[].namespace' "$PROJECT")
check "$demo_ns valt onder een destination van het AppProject" test "$allowed" = "1"
finish

# Alle tenants met mode: shared en hun afgeleide host, als "namespace host".
shared_tenants() {
    local f name env hostname suffix org omgeving
    for f in "$TENANTS_DIR"/tenant-*.yaml; do
        [ "$(yq '.tenant.components.documentServer.enabled // false' "$f")" = "true" ] || continue
        [ "$(yq '.tenant.components.documentServer.mode // ""' "$f")" = "shared" ] || continue
        name="$(yq '.tenant.name' "$f")"
        env="$(yq '.tenant.environment' "$f")"
        hostname="$(yq '.tenant.hostname // ""' "$f")"
        suffix="$(grep -oE '(accept|test|prod)$' <<<"$name" || true)"
        org="${name%-"$suffix"}"
        omgeving="${suffix:-$env}"
        if [ -z "$hostname" ]; then
            if [ "$omgeving" = "prod" ]; then hostname="$org.commonground.nu"; else hostname="$org.$omgeving.commonground.nu"; fi
        fi
        echo "$(yq ".tenant.namespace // \"$name\"" "$f") $hostname"
    done | sort
}

start "demo-Application: wopiHosts noemt precies de tenants met mode: shared"
want="$(shared_tenants)"
have="$(yq -r '.documentServer.wopiHosts[] | .namespace + " " + .host' "$DEMO_VALUES" | sort)"
check "wopiHosts = tenants met mode: shared (verwacht: '${want//$'\n'/, }', staat er: '${have//$'\n'/, }')" test "$want" = "$have"
# aliasgroupN volgt de volgorde in het bestand, niet de gesorteerde lijst.
n=0
while read -r ns h; do
    [ -n "$ns" ] || continue
    n=$((n + 1))
    check "aliasgroup$n voor $ns" test "$(sel "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].env[] | select(.name == \"aliasgroup$n\") | .value" "$WORK/demo.yaml")" = \
        "http://nextcloud.${ns}.svc.cluster.local:8080,https://${h}:443"
    check "frame-ancestors noemt $h" grep -qF "https://$h" <(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "content_security_policy") | .value' "$WORK/demo.yaml")
done < <(yq -r '.documentServer.wopiHosts[] | .namespace + " " + .host' "$DEMO_VALUES")
finish

# ---------------------------------------------------------------------------
# Deel 2: values-blok van nextcloud-tenant-document-server
# ---------------------------------------------------------------------------

cat >"$WORK/min.yaml" <<'YAML'
tenant:
  name: officeeu-prod
  environment: prod
  components:
    documentServer:
      enabled: true
      mode: dedicated
YAML
cat >"$WORK/full.yaml" <<YAML
tenant:
  name: klant-prod
  environment: prod
  hostname: cloud.klant.nl
  components:
    documentServer:
      enabled: true
      mode: dedicated
      host: docs.klant.nl
      imageTag: "26.04.6.2.1@sha256:a2f5d4e88addd46033d8440f7a13b82f7e6fe444bf8c6b5a3eadc789f0b5342b"
      resources:
        limits:
          memory: 6Gi
YAML

start "appset document server: matrix van de cluster-Secret en de tenantbestanden, retry"
check "clusters-generator op het label" test \
    "$(yq '.spec.generators[0].matrix.generators[0].clusters.selector.matchLabels["nextcloud.platform/document-server"]' "$APPSET_DS")" = "true"
check "git-generator op release" test "$(yq '.spec.generators[0].matrix.generators[1].git.revision' "$APPSET_DS")" = "release"
check "selector-key" test "$(yq '.spec.generators[0].matrix.generators[1].selector.matchExpressions[0].key' "$APPSET_DS")" = "tenant.components.documentServer.enabled"
check "selector-waarde" test "$(yq -o=json -I=0 '.spec.generators[0].matrix.generators[1].selector.matchExpressions[0].values' "$APPSET_DS")" = '["true"]'
check "retry zoals nextcloud-tenants" test "$(yq -o=json -I=0 '.spec.template.spec.syncPolicy.retry' "$APPSET_DS")" = "$(yq -o=json -I=0 '.spec.template.spec.syncPolicy.retry' "$APPSET_NC")"
finish

start "appset document server: de allowlist komt uit de annotatie"
ds_values "$WORK/min.yaml" >"$WORK/v-min.yaml"
check "cidrs uit nextcloud.platform/pod-cidrs" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$WORK/v-min.yaml")" = '["192.0.2.0/24","198.51.100.0/24"]'
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-min.yaml" >"$WORK/m-min.yaml" || true # een renderfout telt hieronder als mis
check "ConfigMap met beide" test "$(sel 'select(.kind == "ConfigMap") | .data.wopi_allowlist' "$WORK/m-min.yaml")" = "192.0.2.0/24,198.51.100.0/24"
finish

start "appset document server: een Secret met alleen labels (geen annotations-sleutel) geeft [] en rendert de chart niet"
set +e
ds_values "$WORK/min.yaml" - >"$WORK/v-noann.yaml" 2>"$WORK/v-noann.err"
rc=$?
set -e
check "het values-blok rendert zonder .metadata.annotations ($(head -c 200 "$WORK/v-noann.err"))" test "$rc" -eq 0
check "de invoer heeft .metadata zonder annotations-sleutel" test "$(yq '.metadata | (has("labels") | tostring) + " " + (has("annotations") | tostring)' "$WORK/padded.yaml")" = "true false"
check "cidrs []" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$WORK/v-noann.yaml")" = "[]"
ds_values "$WORK/min.yaml" "{}" >"$WORK/v-emptymap.yaml"
check "lege annotatiemap: cidrs []" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$WORK/v-emptymap.yaml")" = "[]"
set +e
err="$(helm template t "$CHART" -n officeeu-prod -f "$WORK/v-noann.yaml" 2>&1)"
rc=$?
set -e
check "exit niet 0" test "$rc" -ne 0
check "melding" grep -qF 'wopiAllowlist.cidrs is leeg' <<<"$err"
finish

start "appset document server: een lege of foute annotatie rendert ook niet"
ds_values "$WORK/min.yaml" "" >"$WORK/v-empty.yaml"
check "lege annotatie wordt []" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$WORK/v-empty.yaml")" = "[]"
ds_values "$WORK/min.yaml" "192.0.2.0/24, 198.51.100.0/24" >"$WORK/v-space.yaml"
set +e
err="$(helm template t "$CHART" -n officeeu-prod -f "$WORK/v-space.yaml" 2>&1)"
rc=$?
set -e
check "witruimte na de komma: exit niet 0" test "$rc" -ne 0
check "witruimte na de komma: melding" grep -qF 'zonder witruimte' <<<"$err"
finish

# Een top-level sleutel in een tenantbestand is een param in de matrix. Argo
# voegt de params samen met mergo (WithOverride, diep): eerst die van het
# tweede kind (het tenantbestand), dan die van het eerste (clusters)
# eroverheen. De cluster wint dus, maar alleen voor sleutels die de Secret
# heeft: ontbreekt de annotatie, dan vult een top-level `metadata` in het
# tenantbestand hem aan. Een lege waarde ("") op de Secret wint ook niet:
# mergo WithOverride overschrijft niet met een nulwaarde, dus dan blijft de
# waarde uit het tenantbestand staan. Hier nagebootst met yq `*`, dat net zo
# diep samenvoegt maar de rechterkant ook met "" laat winnen; dat verschil telt
# niet zolang `metadata` een gereserveerde sleutel is. De echte
# validate-values.sh moet zo'n tenantbestand weigeren.
VV_DIR="$WORK/gereserveerd-vloot"
mkdir -p "$VV_DIR"
refuses_tenant() { # <tenantbestand> <deelstring>: precies één fout, met <deelstring>
    local out rc
    set +e
    out="$(VALIDATE_TENANT_DIR="$VV_DIR" bash "$VALIDATOR" "$1" 2>&1)"
    rc=$?
    set -e
    out="$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g')"
    [ "$rc" -ne 0 ] && grep -qF -- "$2" <<<"$out" && grep -qx 'Errors: 1' <<<"$out"
}
BASELINE="$SCRIPT_DIR/cases/tenant-baseline-geen-frontend.yaml"

start "botsing: een top-level metadata in het tenantbestand vult een ontbrekende annotatie aan, en de validator weigert het"
{ pad_tenant "$WORK/min.yaml"; printf 'metadata:\n  annotations:\n    nextcloud.platform/pod-cidrs: "203.0.113.0/24"\n'; } >"$WORK/botsing-tenant.yaml"
printf 'metadata:\n  labels:\n    nextcloud.platform/document-server: "true"\nname: in-cluster\nserver: https://kubernetes.default.svc\n' >"$WORK/botsing-cluster.yaml"
# shellcheck disable=SC2016 # $p is een yq-variabele
yq eval-all '. as $p ireduce ({}; . * $p)' "$WORK/botsing-tenant.yaml" "$WORK/botsing-cluster.yaml" >"$WORK/botsing-params.yaml"
c="$WORK/appset-chart"
rm -rf "$c" && mkdir -p "$c/templates"
printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
{ printf '{{- with .Values }}\n'; yq -r '.spec.template.spec.source.helm.values' "$APPSET_DS"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
helm template a "$c" -f "$WORK/botsing-params.yaml" --show-only templates/values.yaml | sed '1,/^# Source:/d' >"$WORK/botsing-values.yaml"
check "model: zonder annotatie op de Secret komt het adres uit het tenantbestand" test \
    "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$WORK/botsing-values.yaml")" = '["203.0.113.0/24"]'
check "matrix: clusters is het eerste kind, het tenantbestand het tweede" test \
    "$(yq -o=json -I=0 '[.spec.generators[0].matrix.generators[] | keys | .[0]]' "$APPSET_DS")" = '["clusters","git"]'
{ cat "$BASELINE"; printf 'metadata:\n  annotations:\n    nextcloud.platform/pod-cidrs: "203.0.113.0/24"\n'; } >"$WORK/botsing-fixture.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "validate-values.sh weigert top-level metadata.annotations" \
    refuses_tenant "$WORK/botsing-fixture.yaml" 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
finish

start "botsing: elke param van de clusters-generator en de lijst is als top-level sleutel geweigerd"
for key in metadata name nameNormalized server project values demoTenant reason path allowlist; do
    { cat "$BASELINE"; printf '%s: x\n' "$key"; } >"$WORK/gereserveerd.yaml"
    check "weigert $key" refuses_tenant "$WORK/gereserveerd.yaml" "sleutel \`$key\` op het hoogste niveau is niet toegestaan"
done
# Ook verstopt: via een merge key, in een tweede document of in een lijst
# (de git-generator maakt van elk element een param-set).
{ cat "$BASELINE"; printf 'x-anker: &a\n  metadata:\n    annotations: {}\n<<: *a\n'; } >"$WORK/verstopt-merge.yaml"
{ cat "$BASELINE"; printf -- '---\nmetadata:\n  annotations: {}\n'; } >"$WORK/verstopt-document.yaml"
printf -- '- metadata:\n    annotations: {}\n' >"$WORK/verstopt-lijst.yaml"
for v in merge document lijst; do
    out="$(VALIDATE_TENANT_DIR="$VV_DIR" bash "$VALIDATOR" "$WORK/verstopt-$v.yaml" 2>&1 || true)"
    # shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
    check "weigert metadata via $v" grep -qF 'sleutel `metadata` op het hoogste niveau is niet toegestaan' <<<"$out"
done
set +e
out="$(VALIDATE_TENANT_DIR="$VV_DIR" bash "$VALIDATOR" "$BASELINE" 2>&1)"
rc=$?
set -e
check "een tenantbestand met alleen tenant: komt erdoor" test "$rc" -eq 0
finish

start "appset document server: minimaal blok, afgeleide host en eigen alias group"
check "host office.<tenant-host>" test "$(yq .documentServer.host "$WORK/v-min.yaml")" = "office.officeeu.commonground.nu"
check "nextcloudHost = tenant-host" test "$(yq .documentServer.nextcloudHost "$WORK/v-min.yaml")" = "officeeu.commonground.nu"
check "wopiHosts = de eigen Nextcloud" test "$(yq -o=json -I=0 '.documentServer.wopiHosts' "$WORK/v-min.yaml")" = '[{"namespace":"officeeu-prod","host":"officeeu.commonground.nu"}]'
check "geen image-override" test "$(yq '.documentServer.image' "$WORK/v-min.yaml")" = "null"
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-min.yaml" >/dev/null
finish

start "appset document server: de WOPI-Ingress zit op dezelfde ingress-klasse als de Nextcloud-Ingress"
COMMON="$SCRIPT_DIR/../values/common.yaml"
nc_class="$(yq '.ingress.className' "$COMMON")"
check "chart-default ($(yq '.documentServer.ingress.className' "$CHART/values.yaml")) = ingress.className in values/common.yaml ($nc_class)" \
    test "$(yq '.documentServer.ingress.className' "$CHART/values.yaml")" = "$nc_class"
other=""
for f in "$SCRIPT_DIR"/../values/env/*.yaml "$SCRIPT_DIR"/../values/db/*.yaml "$SCRIPT_DIR"/../values/canary-overrides*.yaml; do
    [ -e "$f" ] || continue
    v="$(yq '.ingress.className // ""' "$f")"
    [ -z "$v" ] || [ "$v" = "$nc_class" ] || other="$other $(basename "$f")=$v"
done
check "geen env-, db- of canary-bestand met een andere klasse:${other:- geen}" test -z "$other"
check "zonder override geen ingress-blok (de chart-default geldt)" test "$(yq '.documentServer.ingress' "$WORK/v-min.yaml")" = "null"
{ cat "$WORK/min.yaml"; printf 'ingress:\n  className: nginx\n'; } >"$WORK/class.yaml"
ds_values "$WORK/class.yaml" >"$WORK/v-class.yaml"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-class.yaml" >"$WORK/m-class.yaml" || true # een renderfout telt hieronder als mis
check "een tenant-override nginx gaat mee naar de WOPI-Ingress" test \
    "$(sel 'select(.kind == "Ingress" and .metadata.name == "richdocuments-wopi-deny") | .spec.ingressClassName' "$WORK/m-class.yaml")" = "nginx"
check "cert-manager-issuer blijft de default" test \
    "$(sel 'select(.kind == "Ingress" and .metadata.name == "collabora") | .metadata.annotations["cert-manager.io/cluster-issuer"]' "$WORK/m-class.yaml")" = "letsencrypt-prod"
finish

start "appset document server: een andere klasse dan nginx (traefik) rendert niet, in dedicated en shared (de deny faalt daar open)"
{ cat "$WORK/min.yaml"; printf 'ingress:\n  className: traefik\n'; } >"$WORK/class-t.yaml"
yq '.tenant.components.documentServer.mode = "shared"' "$WORK/class-t.yaml" >"$WORK/class-ts.yaml"
for f in class-t class-ts; do
    ds_values "$WORK/$f.yaml" >"$WORK/v-$f.yaml"
    check "$f: de klasse komt door de ApplicationSet" test "$(yq '.documentServer.ingress.className' "$WORK/v-$f.yaml")" = "traefik"
    set +e
    err="$(helm template t "$CHART" -n officeeu-prod -f "$WORK/v-$f.yaml" 2>&1)"
    rc=$?
    set -e
    check "$f: exit niet 0" test "$rc" -ne 0
    check "$f: melding" grep -qF 'documentServer.ingress.className "traefik": alleen nginx' <<<"$err"
done
expect_fail 'alleen nginx' "${ON[@]}" --set documentServer.ingress.className=traefik
finish

start "appset document server: een ingress die geen map is (true, tekst, lijst) breekt de ApplicationSet niet"
for v in 'true' 'nginx' '[nginx]'; do
    { cat "$WORK/min.yaml"; printf 'ingress: %s\n' "$v"; } >"$WORK/ing.yaml"
    set +e
    ds_values "$WORK/ing.yaml" >"$WORK/v-ing.yaml" 2>"$WORK/v-ing.err"
    rc=$?
    set -e
    check "ingress: $v rendert ($(head -c 200 "$WORK/v-ing.err"))" test "$rc" -eq 0
    check "ingress: $v geeft geen ingress-blok" test "$(yq '.documentServer.ingress' "$WORK/v-ing.yaml")" = "null"
    { cat "$BASELINE"; printf 'ingress: %s\n' "$v"; } >"$WORK/ing-fixture.yaml"
    set +e
    out="$(VALIDATE_TENANT_DIR="$VV_DIR" bash "$VALIDATOR" "$WORK/ing-fixture.yaml" 2>&1)"
    rc=$?
    set -e
    check "ingress: $v: validate-values.sh weigert" test "$rc" -ne 0
    check "ingress: $v: melding" grep -qF 'ingress moet een map zijn' <<<"$out"
done
finish

start "appset document server: eigen host, tag en resources"
ds_values "$WORK/full.yaml" >"$WORK/v-full.yaml"
helm template t "$CHART" -n klant-prod -f "$WORK/v-full.yaml" >"$WORK/m-full.yaml" || true # een renderfout telt hieronder als mis
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-full.yaml" >/dev/null
check "host" test "$(sel 'select(.kind == "Ingress" and .metadata.name == "collabora") | .spec.rules[0].host' "$WORK/m-full.yaml")" = "docs.klant.nl"
check "WOPI-Ingress op de eigen hostname" test "$(sel 'select(.kind == "Ingress" and .metadata.name == "richdocuments-wopi-deny") | .spec.rules[0].host' "$WORK/m-full.yaml")" = "cloud.klant.nl"
check "server_name" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "server_name") | .value' "$WORK/m-full.yaml")" = "docs.klant.nl"
check "alias group met de eigen hostname" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "aliasgroup1") | .value' "$WORK/m-full.yaml")" = 'http://nextcloud.klant-prod.svc.cluster.local:8080,https://cloud.klant.nl:443'
check "tag" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$WORK/m-full.yaml")" = "docker.io/collabora/code:26.04.6.2.1@sha256:a2f5d4e88addd46033d8440f7a13b82f7e6fe444bf8c6b5a3eadc789f0b5342b"
check "limit uit tenant, request uit default" test \
    "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].resources | (.limits.memory + " " + .requests.memory)' "$WORK/m-full.yaml")" = "6Gi 512Mi"
finish

cat >"$WORK/shared-t.yaml" <<'YAML'
tenant:
  name: officeeu-prod
  environment: prod
  components:
    documentServer:
      enabled: true
      mode: shared
YAML

start "appset document server: shared levert alleen de ConfigMap en de WOPI-Ingress"
ds_values "$WORK/shared-t.yaml" >"$WORK/v-shared.yaml"
check "server false" test "$(yq .documentServer.server "$WORK/v-shared.yaml")" = "false"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-shared.yaml" >"$WORK/m-shared.yaml" || true # een renderfout telt hieronder als mis
check "kinds" test "$(grep -E '^kind:' "$WORK/m-shared.yaml" | sort | tr '\n' ' ')" = "kind: ConfigMap kind: Ingress kind: Service "
check "WOPI-Ingress op de tenant-host" test "$(sel 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/m-shared.yaml")" = "officeeu.commonground.nu"
finish

# ---------------------------------------------------------------------------
# Deel 2b: validator, office-hosts over tenantbestanden heen
# ---------------------------------------------------------------------------

start "validator: twee tenants met dezelfde office-host"
mkdir -p "$WORK/fleet"
for t in een twee; do
    cat >"$WORK/fleet/tenant-$t-prod.yaml" <<YAML
---
tenant:
  name: $t-prod
  environment: prod
  wave: "1"
  dbType: postgres
  apps:
    enabled:
      - richdocuments
  components:
    documentServer:
      enabled: true
      mode: dedicated
      host: office.gedeeld.commonground.nu
image:
  tag: "35.0.3-fpm"
YAML
done
set +e
out="$(VALIDATE_TENANT_DIR="$WORK/fleet" bash "$VALIDATOR" "$WORK/fleet/tenant-een-prod.yaml" 2>&1)"
rc=$?
set -e
check "exit niet 0" test "$rc" -ne 0
check "melding" grep -qF "is ook de office-host van tenant 'twee-prod'" <<<"$out"
sed -i 's/office.gedeeld.commonground.nu/office.twee.commonground.nu/' "$WORK/fleet/tenant-twee-prod.yaml"
set +e
out="$(VALIDATE_TENANT_DIR="$WORK/fleet" bash "$VALIDATOR" "$WORK/fleet/tenant-een-prod.yaml" 2>&1)"
rc=$?
set -e
check "verschillende hosts: geldig" test "$rc" -eq 0
finish

# ---------------------------------------------------------------------------
# Deel 3: Nextcloud-kant in nextcloud-tenants
# ---------------------------------------------------------------------------

ncenv() { yq ".nextcloud.extraEnv[] | select(.name == \"$1\") | .value" "$2"; }

start "nextcloud-tenants: dedicated geeft de hook de URL's en de allowlist-ref"
nc_values "$WORK/full.yaml" >"$WORK/nc-full.yaml"
check "wopi_url = interne Service in eigen namespace" test "$(ncenv RICHDOCUMENTS_WOPI_URL "$WORK/nc-full.yaml")" = "http://collabora.klant-prod.svc.cluster.local:9980"
check "public_wopi_url = Ingress-host" test "$(ncenv RICHDOCUMENTS_PUBLIC_WOPI_URL "$WORK/nc-full.yaml")" = "https://docs.klant.nl"
check "callback via de interne Nextcloud-Service" test "$(ncenv RICHDOCUMENTS_WOPI_CALLBACK_URL "$WORK/nc-full.yaml")" = "http://nextcloud.klant-prod.svc.cluster.local:8080"
check "allowlist uit de ConfigMap, optional" test \
    "$(yq '.nextcloud.extraEnv[] | select(.name == "RICHDOCUMENTS_WOPI_ALLOWLIST") | .valueFrom.configMapKeyRef | (.name + " " + .key + " " + (.optional | tostring))' "$WORK/nc-full.yaml")" = "richdocuments-wopi wopi_allowlist true"
check "trusted domain" test "$(yq -o=json -I=0 '.nextcloud.trustedDomains' "$WORK/nc-full.yaml")" = '["cloud.klant.nl","nextcloud.klant-prod.svc.cluster.local"]'
check "geen config.php en geen JWT-mount" test "$(yq '[.nextcloud.configs, .nextcloud.extraVolumes, .nextcloud.extraVolumeMounts] | map(. == null) | all' "$WORK/nc-full.yaml")" = "true"
finish

start "nextcloud-tenants: office-host gelijk in beide ApplicationSets (afgeleid)"
nc_values "$WORK/min.yaml" >"$WORK/nc-min.yaml"
check "public_wopi_url" test "$(ncenv RICHDOCUMENTS_PUBLIC_WOPI_URL "$WORK/nc-min.yaml")" = "https://$(yq .documentServer.host "$WORK/v-min.yaml")"
check "callback-host staat in aliasgroup1" grep -qF "$(ncenv RICHDOCUMENTS_WOPI_CALLBACK_URL "$WORK/nc-min.yaml")," \
    <(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "aliasgroup1") | .value' "$WORK/m-min.yaml")
finish

start "nextcloud-tenants: shared wijst naar de demo-server"
nc_values "$WORK/shared-t.yaml" >"$WORK/nc-shared.yaml"
demo_host="$(yq '.documentServer.host' "$DEMO_VALUES")"
demo_ns="$(yq '.spec.destination.namespace' "$DEMO_APP")"
check "public_wopi_url = host van de demo-Application" test "$(ncenv RICHDOCUMENTS_PUBLIC_WOPI_URL "$WORK/nc-shared.yaml")" = "https://${demo_host}"
check "wopi_url in de demo-namespace" test "$(ncenv RICHDOCUMENTS_WOPI_URL "$WORK/nc-shared.yaml")" = "http://collabora.${demo_ns}.svc.cluster.local:9980"
check "callback blijft de eigen Nextcloud" test "$(ncenv RICHDOCUMENTS_WOPI_CALLBACK_URL "$WORK/nc-shared.yaml")" = "http://nextcloud.officeeu-prod.svc.cluster.local:8080"
check "zelfde allowlist-ref" test "$(yq '.nextcloud.extraEnv[] | select(.name == "RICHDOCUMENTS_WOPI_ALLOWLIST") | .valueFrom.configMapKeyRef.name' "$WORK/nc-shared.yaml")" = "richdocuments-wopi"
finish

start "nextcloud-tenants: elk bestaand tenantbestand zonder documentServer krijgt niets"
leak=""
for f in "$TENANTS_DIR"/tenant-*.yaml; do
    [ "$(yq '.tenant.components.documentServer.enabled // false' "$f")" = "true" ] && continue
    nc_values "$f" >"$WORK/t.yaml"
    if grep -qE 'RICHDOCUMENTS|collabora|richdocuments-wopi|svc\.cluster\.local' "$WORK/t.yaml"; then leak="$leak $(basename "$f")"; fi
done
check "geen Office-sporen:${leak:- geen}" test -z "$leak"
finish

if [ "${DOCSERVER_PARITY:-0}" = "1" ] && [ -n "${BASE_REF:-}" ]; then
    start "nextcloud-tenants: tenants zonder documentServer byte-gelijk aan $BASE_REF"
    git -C "$REPO_ROOT" show "$BASE_REF:nextcloud-platform/argo/applicationsets/nextcloud-tenants.yaml" >"$WORK/base-appset.yaml"
    diffs=""
    for f in "$TENANTS_DIR"/tenant-*.yaml; do
        [ "$(yq '.tenant.components.documentServer.enabled // false' "$f")" = "true" ] && continue
        render_values "$WORK/base-appset.yaml" '.spec.template.spec.sources[0].helm.values' "$f" >"$WORK/a"
        nc_values "$f" >"$WORK/b"
        cmp -s "$WORK/a" "$WORK/b" || diffs="$diffs $(basename "$f")"
    done
    check "verschillen:${diffs:- geen}" test -z "$diffs"
    finish
else
    printf "SKIP nextcloud-tenants: byte-gelijk aan main (alleen met DOCSERVER_PARITY=1 en BASE_REF, zie scripts/verify.sh)\n"
fi

echo
echo "document-server-tests: $PASSED geslaagd, $FAILED gefaald"
[ "$FAILED" -eq 0 ]
