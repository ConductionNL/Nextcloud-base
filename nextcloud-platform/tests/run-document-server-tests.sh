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
# Met BASE_REF=<git-ref> rendert de suite ook het values-blok van
# nextcloud-tenants voor elk tenantbestand op die ref en op de werkboom, en
# eist dat tenants zonder documentServer byte voor byte gelijk blijven.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, helm, kubeconform, yq, git (alleen met BASE_REF)
#
# Usage:
#   ./run-document-server-tests.sh
#   BASE_REF=origin/main ./run-document-server-tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly REPO_ROOT="${SCRIPT_DIR}/../.."
readonly CHART="${REPO_ROOT}/charts/tenant-document-server"
readonly APPSET_DS="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenant-document-server.yaml"
readonly APPSET_NC="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenants.yaml"
readonly TENANTS_DIR="${SCRIPT_DIR}/../values/tenants"
readonly DEMO_APP="${SCRIPT_DIR}/../argo/apps/platform-demo-office.yaml"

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

render_values() { # <appset-bestand> <yq-pad naar values> <tenantbestand> -> values op stdout
    local c="$WORK/appset-chart"
    rm -rf "$c" && mkdir -p "$c/templates"
    printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
    { printf '{{- with .Values }}\n'; yq -r "$2" "$1"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
    pad_tenant "$3" >"$WORK/padded.yaml"
    helm template a "$c" -f "$WORK/padded.yaml" --show-only templates/values.yaml | sed '1,/^# Source:/d'
}
ds_values() { render_values "$APPSET_DS" '.spec.template.spec.source.helm.values' "$1"; }
nc_values() { render_values "$APPSET_NC" '.spec.template.spec.sources[0].helm.values' "$1"; }

# ---------------------------------------------------------------------------
# Deel 1: chart
# ---------------------------------------------------------------------------

DIGEST_TAG="26.04.7.1.1@sha256:4bd55e0ce1d019bd491c661136c69eac51d8e2d0b273ce3d3da33f54f2fc798d"
# Het platform vult wopiAllowlist.cidrs per cluster in; de tests geven er een.
CIDR=(--set-json 'wopiAllowlist.cidrs=["100.96.0.0/11"]')
ON=(--set documentServer.enabled=true --set tenant.name=officeeu-prod
    --set documentServer.host=office.officeeu.commonground.nu
    --set-json 'documentServer.wopiHosts=[{"namespace":"officeeu-prod","host":"officeeu.commonground.nu"}]'
    "${CIDR[@]}")
sel() { yq "$1" "$2" | sed '/^$/d'; } # yq geeft per niet-gekozen document een lege regel
expect_fail() { # <melding> <helm-args...>: helm template moet falen met die melding
    local needle="$1" err rc
    shift
    set +e
    err="$(helm template t "$CHART" -n officeeu-prod "$@" 2>&1)"
    rc=$?
    set -e
    check "exit niet 0" test "$rc" -ne 0
    check "melding: $needle" grep -qF -- "$needle" <<<"$err"
}

start "chart: uit rendert niets"
out="$(helm template t "$CHART" -n officeeu-prod)"
check "lege render" test -z "${out//[[:space:]]/}"
finish

start "chart: aan rendert Collabora, Service, Ingress en de ConfigMap voor Nextcloud"
helm template t "$CHART" -n officeeu-prod "${ON[@]}" >"$WORK/on.yaml"
check "kubeconform -strict" kubeconform -strict -ignore-missing-schemas "$WORK/on.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/on.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ConfigMap kind: Deployment kind: Ingress kind: Service "
yq 'select(.kind == "Deployment")' "$WORK/on.yaml" >"$WORK/on-dep.yaml"
dep() { yq "$1" "$WORK/on-dep.yaml"; }
envv() { dep ".spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value"; }
check "één replica" test "$(dep '.spec.replicas')" = "1"
check "image met tag en digest" test "$(dep '.spec.template.spec.containers[0].image')" = "docker.io/collabora/code:${DIGEST_TAG}"
check "poort 9980" test "$(dep '.spec.template.spec.containers[0].ports[0].containerPort')" = "9980"
check "TLS eindigt op de Ingress" test "$(dep '[.spec.template.spec.containers[0].args[]] | join(" ")' | grep -o -- '--o:ssl.enable=false --o:ssl.termination=true')" = "--o:ssl.enable=false --o:ssl.termination=true"
check "admin console uit" grep -qxF -- '--o:admin_console.enable=false' <(dep '.spec.template.spec.containers[0].args[]')
check "alias groups in mode groups" grep -qxF -- '--o:storage.wopi.alias_groups[@mode]=groups' <(dep '.spec.template.spec.containers[0].args[]')
check "geen username of password" test -z "$(dep '.spec.template.spec.containers[0].env[] | select(.name == "username" or .name == "password") | .name')"
check "server_name = host" test "$(envv server_name)" = "office.officeeu.commonground.nu"
check "aliasgroup1: intern adres, publieke host als alias" test "$(envv aliasgroup1)" = 'http://nextcloud.officeeu-prod.svc.cluster.local:8080,https://officeeu\.commonground\.nu:443'
check "frame-ancestors met de publieke host" test "$(envv content_security_policy)" = "frame-ancestors https://officeeu.commonground.nu"
check "startup en liveness op /livez, readiness op /readyz" test \
    "$(dep '.spec.template.spec.containers[0] | [.startupProbe.httpGet.path, .livenessProbe.httpGet.path, .readinessProbe.httpGet.path] | join(" ")')" = "/livez /livez /readyz"
check "startupProbe >= 120 s" test "$(dep '.spec.template.spec.containers[0].startupProbe | (.periodSeconds * .failureThreshold) >= 120')" = "true"
check "restricted securityContext" test \
    "$(dep '.spec.template.spec | [.securityContext.runAsNonRoot, .containers[0].securityContext.allowPrivilegeEscalation, .containers[0].securityContext.privileged, (.containers[0].securityContext.capabilities.drop | join(","))] | map(tostring) | join(" ")')" = "true false false ALL"
check "geen PVC" test -z "$(dep '.spec.template.spec.volumes[] | select(.persistentVolumeClaim) | .name')"
check "Service op 9980" test "$(sel 'select(.kind == "Service") | .spec.ports[0].port' "$WORK/on.yaml")" = "9980"
check "Ingress-host" test "$(sel 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "Ingress-TLS" test "$(sel 'select(.kind == "Ingress") | .spec.tls[0].hosts[0]' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "Ingress houdt een document bij één pod" test "$(sel 'select(.kind == "Ingress") | .metadata.annotations["nginx.ingress.kubernetes.io/upstream-hash-by"]' "$WORK/on.yaml")" = '$arg_WOPISrc'
check "ConfigMap richdocuments-wopi met de allowlist" test "$(sel 'select(.kind == "ConfigMap") | .metadata.name + " " + .data.wopi_allowlist' "$WORK/on.yaml")" = "richdocuments-wopi 100.96.0.0/11"
check "geen JWT of ExternalSecret meer" not grep -qiE 'jwt|ExternalSecret' "$WORK/on.yaml"
finish

start "chart: zonder wopiHosts vertrouwt de server niemand"
helm template t "$CHART" -n officeeu-prod --set documentServer.enabled=true --set tenant.name=officeeu-prod \
    --set documentServer.host=office.demo.commonground.nu "${CIDR[@]}" >"$WORK/none.yaml"
check "geen aliasgroup" test -z "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name | test("^aliasgroup")) | .name' "$WORK/none.yaml")"
check "wel mode groups" grep -qF -- '--o:storage.wopi.alias_groups[@mode]=groups' "$WORK/none.yaml"
finish

start "chart: losse tag of tag zonder digest rendert niet"
expect_fail 'geen vaste versie met digest' "${ON[@]}" --set documentServer.image.tag=latest
expect_fail 'geen vaste versie met digest' "${ON[@]}" --set documentServer.image.tag=26.04.7.1.1
finish

start "chart: wopiAllowlist leeg, elk adres of geen CIDR rendert niet"
ON_NOCIDR=("${ON[@]:0:8}")
expect_fail 'wopiAllowlist.cidrs is leeg' "${ON_NOCIDR[@]}"
expect_fail 'dat is elk adres' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["0.0.0.0/0"]'
expect_fail 'dat is elk adres' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["10.0.0.0/0"]'
expect_fail 'verwacht een IPv4-CIDR' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["100.96.0.0"]'
expect_fail 'verwacht een IPv4-CIDR' "${ON_NOCIDR[@]}" --set-json 'wopiAllowlist.cidrs=["fd00::/8"]'
finish

start "chart: values.yaml laat wopiAllowlist leeg (het platform vult hem in)"
check "cidrs leeg in git" test "$(yq -o=json -I=0 '.wopiAllowlist.cidrs' "$CHART/values.yaml")" = "[]"
finish

start "chart: ongeldige wopiHosts renderen niet"
expect_fail 'geen geldige hostnaam' "${ON[@]:0:6}" "${CIDR[@]}" --set-json 'documentServer.wopiHosts=[{"namespace":"officeeu-prod","host":"Office.EU"}]'
expect_fail 'geen geldige namespace' "${ON[@]:0:6}" "${CIDR[@]}" --set-json 'documentServer.wopiHosts=[{"namespace":"Officeeu_prod","host":"officeeu.commonground.nu"}]'
finish

start "chart: zonder server alleen de ConfigMap voor Nextcloud"
helm template t "$CHART" -n officeeu-prod --set documentServer.enabled=true --set tenant.name=officeeu-prod \
    --set documentServer.server=false "${CIDR[@]}" >"$WORK/shared.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/shared.yaml" >/dev/null
check "alleen een ConfigMap" test "$(grep -E '^kind:' "$WORK/shared.yaml" | tr '\n' ' ')" = "kind: ConfigMap "
check "in de eigen namespace" test "$(sel 'select(.kind == "ConfigMap") | .metadata.namespace' "$WORK/shared.yaml")" = "officeeu-prod"
finish

start "demo-Application: gedeelde server zonder ConfigMap, zonder allowlist"
yq -r '.spec.source.helm.values' "$DEMO_APP" >"$WORK/demo-values.yaml"
helm template demo-office "$CHART" -n "$(yq '.spec.destination.namespace' "$DEMO_APP")" -f "$WORK/demo-values.yaml" >"$WORK/demo.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/demo.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/demo.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: Deployment kind: Ingress kind: Service "
check "project staat de namespace toe (*-demo)" grep -qx -- '-demo' <<<"$(yq '.spec.destination.namespace' "$DEMO_APP" | grep -o -- '-demo$')"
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
have="$(yq -r '.documentServer.wopiHosts[] | .namespace + " " + .host' "$WORK/demo-values.yaml" | sort)"
check "wopiHosts = tenants met mode: shared (verwacht: '${want//$'\n'/, }', staat er: '${have//$'\n'/, }')" test "$want" = "$have"
n=0
while read -r ns h; do
    [ -n "$ns" ] || continue
    n=$((n + 1))
    check "aliasgroup$n voor $ns" test "$(sel "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].env[] | select(.name == \"aliasgroup$n\") | .value" "$WORK/demo.yaml")" = \
        "http://nextcloud.${ns}.svc.cluster.local:8080,https://${h//./\\.}:443"
    check "frame-ancestors noemt $h" grep -qF "https://$h" <(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "content_security_policy") | .value' "$WORK/demo.yaml")
done <<<"$have"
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

start "appset document server: minimaal blok, afgeleide host en eigen alias group"
ds_values "$WORK/min.yaml" >"$WORK/v-min.yaml"
check "host office.<tenant-host>" test "$(yq .documentServer.host "$WORK/v-min.yaml")" = "office.officeeu.commonground.nu"
check "wopiHosts = de eigen Nextcloud" test "$(yq -o=json -I=0 '.documentServer.wopiHosts' "$WORK/v-min.yaml")" = '[{"namespace":"officeeu-prod","host":"officeeu.commonground.nu"}]'
check "geen image-override" test "$(yq '.documentServer.image' "$WORK/v-min.yaml")" = "null"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-min.yaml" "${CIDR[@]}" >"$WORK/m-min.yaml"
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-min.yaml" >/dev/null
finish

start "appset document server: eigen host, tag en resources"
ds_values "$WORK/full.yaml" >"$WORK/v-full.yaml"
helm template t "$CHART" -n klant-prod -f "$WORK/v-full.yaml" "${CIDR[@]}" >"$WORK/m-full.yaml"
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-full.yaml" >/dev/null
check "host" test "$(sel 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/m-full.yaml")" = "docs.klant.nl"
check "server_name" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "server_name") | .value' "$WORK/m-full.yaml")" = "docs.klant.nl"
check "alias group met de eigen hostname" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "aliasgroup1") | .value' "$WORK/m-full.yaml")" = 'http://nextcloud.klant-prod.svc.cluster.local:8080,https://cloud\.klant\.nl:443'
check "tag" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$WORK/m-full.yaml")" = "docker.io/collabora/code:26.04.6.2.1@sha256:a2f5d4e88addd46033d8440f7a13b82f7e6fe444bf8c6b5a3eadc789f0b5342b"
check "limit uit tenant, request uit default" test \
    "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].resources | (.limits.memory + " " + .requests.memory)' "$WORK/m-full.yaml")" = "6Gi 512Mi"
finish

start "appset document server: zonder wopiAllowlist rendert de Application niet"
set +e
err="$(helm template t "$CHART" -n officeeu-prod -f "$WORK/v-min.yaml" 2>&1)"
rc=$?
set -e
check "exit niet 0" test "$rc" -ne 0
check "melding" grep -qF 'wopiAllowlist.cidrs is leeg' <<<"$err"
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

start "appset document server: shared levert alleen de ConfigMap"
ds_values "$WORK/shared-t.yaml" >"$WORK/v-shared.yaml"
check "server false" test "$(yq .documentServer.server "$WORK/v-shared.yaml")" = "false"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-shared.yaml" "${CIDR[@]}" >"$WORK/m-shared.yaml"
check "alleen een ConfigMap" test "$(grep -E '^kind:' "$WORK/m-shared.yaml" | tr '\n' ' ')" = "kind: ConfigMap "
finish

start "appset document server: selector matcht alleen enabled true"
check "selector-key" test "$(yq '.spec.generators[0].selector.matchExpressions[0].key' "$APPSET_DS")" = "tenant.components.documentServer.enabled"
check "selector-waarde" test "$(yq -o=json -I=0 '.spec.generators[0].selector.matchExpressions[0].values' "$APPSET_DS")" = '["true"]'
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
demo_host="$(yq '.documentServer.host' "$WORK/demo-values.yaml")"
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
    if grep -qE 'RICHDOCUMENTS|collabora|richdocuments-wopi' "$WORK/t.yaml"; then leak="$leak $(basename "$f")"; fi
done
check "geen Office-sporen:${leak:- geen}" test -z "$leak"
finish

if [ -n "${BASE_REF:-}" ]; then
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
fi

echo
echo "document-server-tests: $PASSED geslaagd, $FAILED gefaald"
[ "$FAILED" -eq 0 ]
