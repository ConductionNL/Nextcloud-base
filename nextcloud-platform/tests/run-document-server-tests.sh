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

ON=(--set documentServer.enabled=true --set tenant.name=officeeu-prod
    --set documentServer.host=office.officeeu.commonground.nu)

start "chart: uit rendert niets"
out="$(helm template t "$CHART" -n officeeu-prod)"
check "lege render" test -z "${out//[[:space:]]/}"
finish

start "chart: aan rendert server, Service, Ingress en JWT"
helm template t "$CHART" -n officeeu-prod "${ON[@]}" >"$WORK/on.yaml"
check "kubeconform -strict" kubeconform -strict -ignore-missing-schemas "$WORK/on.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/on.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ExternalSecret kind: Ingress kind: Service kind: StatefulSet "
sel() { yq "$1" "$2" | sed '/^$/d'; } # yq geeft per niet-gekozen document een lege regel
sts() { sel "select(.kind == \"StatefulSet\") | $1" "$WORK/on.yaml"; }
check "één replica" test "$(sts '.spec.replicas')" = "1"
check "image met v-tag" test "$(sts '.spec.template.spec.containers[0].image')" = "ghcr.io/euro-office/documentserver:v9.3.8"
check "JWT uit Secret" test "$(sts '.spec.template.spec.containers[0].env[] | select(.name == "JWT_SECRET") | .valueFrom.secretKeyRef.name')" = "eurooffice-jwt"
check "voorbeeld-app uit" test "$(sts '.spec.template.spec.containers[0].env[] | select(.name == "EXAMPLE_ENABLED") | .value')" = "false"
check "startupProbe op /healthcheck, >= 120 s" test "$(sts '.spec.template.spec.containers[0].startupProbe | (.httpGet.path + " " + ((.periodSeconds * .failureThreshold) >= 120 | tostring))')" = "/healthcheck true"
check "readiness en liveness op /healthcheck" test "$(sts '[.spec.template.spec.containers[0].readinessProbe.httpGet.path, .spec.template.spec.containers[0].livenessProbe.httpGet.path] | join(" ")')" = "/healthcheck /healthcheck"
check "preStop prepare4shutdown" grep -qF 'documentserver-prepare4shutdown.sh' "$WORK/on.yaml"
check "drie PVC's" test "$(sts '[.spec.volumeClaimTemplates[].metadata.name] | join(" ")')" = "data cache db"
check "mounts" test "$(sts '[.spec.template.spec.containers[0].volumeMounts[].mountPath] | join(" ")')" = \
    "/var/www/euro-office/Data /var/lib/euro-office/documentserver /var/lib/postgresql /var/log/euro-office/documentserver"
check "seed-initContainer" test "$(sts '.spec.template.spec.initContainers[0].name')" = "seed-volumes"
check "niet privileged" test "$(sts '.spec.template.spec.containers[0].securityContext.privileged')" = "false"
check "Ingress-host" test "$(yq 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "Ingress-TLS" test "$(yq 'select(.kind == "Ingress") | .spec.tls[0].hosts[0]' "$WORK/on.yaml")" = "office.officeeu.commonground.nu"
check "ExternalSecret genereert eenmalig" test "$(yq 'select(.kind == "ExternalSecret") | .spec.refreshInterval' "$WORK/on.yaml")" = "0"
finish

start "chart: losse tag of latest rendert niet"
set +e
err="$(helm template t "$CHART" -n officeeu-prod "${ON[@]}" --set documentServer.image.tag=latest 2>&1)"
rc=$?
set -e
check "exit niet 0" test "$rc" -ne 0
check "melding noemt de tag" grep -qF 'geen vaste versie' <<<"$err"
finish

start "chart: zonder server alleen de gedeelde JWT-kopie"
helm template t "$CHART" -n officeeu-prod --set documentServer.enabled=true --set tenant.name=officeeu-prod \
    --set documentServer.server=false --set documentServer.jwt.source=shared >"$WORK/shared.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/shared.yaml" >/dev/null
check "alleen een ExternalSecret" test "$(grep -E '^kind:' "$WORK/shared.yaml" | tr '\n' ' ')" = "kind: ExternalSecret "
check "kopie van office-demo-jwt" test "$(sel 'select(.kind == "ExternalSecret") | .spec.data[0].remoteRef.key' "$WORK/shared.yaml")" = "office-demo-jwt"
check "in de eigen namespace" test "$(sel 'select(.kind == "ExternalSecret") | .metadata.namespace' "$WORK/shared.yaml")" = "officeeu-prod"
finish

start "demo-Application: gedeelde server met bronsleutel in nextcloud-platform"
yq -r '.spec.source.helm.values' "$DEMO_APP" >"$WORK/demo-values.yaml"
helm template demo-office "$CHART" -n "$(yq '.spec.destination.namespace' "$DEMO_APP")" -f "$WORK/demo-values.yaml" >"$WORK/demo.yaml"
check "kubeconform" kubeconform -strict -ignore-missing-schemas "$WORK/demo.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/demo.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: ExternalSecret kind: ExternalSecret kind: Ingress kind: Service kind: StatefulSet "
check "bron in nextcloud-platform, gegenereerd" test \
    "$(sel 'select(.kind == "ExternalSecret" and .metadata.namespace == "nextcloud-platform") | .metadata.name + " " + .spec.dataFrom[0].sourceRef.generatorRef.kind' "$WORK/demo.yaml")" = "office-demo-jwt ClusterGenerator"
check "server leest de kopie" test "$(sel 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[] | select(.name == "JWT_SECRET") | .valueFrom.secretKeyRef.name' "$WORK/demo.yaml")" = "eurooffice-jwt"
check "project staat de namespace toe (*-demo)" grep -qx -- '-demo' <<<"$(yq '.spec.destination.namespace' "$DEMO_APP" | grep -o -- '-demo$')"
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
cat >"$WORK/full.yaml" <<'YAML'
tenant:
  name: klant-prod
  environment: prod
  hostname: cloud.klant.nl
  components:
    documentServer:
      enabled: true
      mode: dedicated
      host: docs.klant.nl
      imageTag: v9.3.9
      resources:
        limits:
          memory: 6Gi
      storage:
        cache: 10Gi
YAML

start "appset document server: minimaal blok, afgeleide host"
ds_values "$WORK/min.yaml" >"$WORK/v-min.yaml"
check "host office.<tenant-host>" test "$(yq .documentServer.host "$WORK/v-min.yaml")" = "office.officeeu.commonground.nu"
check "geen image-override" test "$(yq '.documentServer.image' "$WORK/v-min.yaml")" = "null"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-min.yaml" >"$WORK/m-min.yaml"
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-min.yaml" >/dev/null
finish

start "appset document server: eigen host, tag, resources en storage"
ds_values "$WORK/full.yaml" >"$WORK/v-full.yaml"
helm template t "$CHART" -n klant-prod -f "$WORK/v-full.yaml" >"$WORK/m-full.yaml"
check "chart rendert" kubeconform -strict -ignore-missing-schemas "$WORK/m-full.yaml" >/dev/null
check "host" test "$(yq 'select(.kind == "Ingress") | .spec.rules[0].host' "$WORK/m-full.yaml")" = "docs.klant.nl"
check "tag" test "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "$WORK/m-full.yaml")" = "ghcr.io/euro-office/documentserver:v9.3.9"
check "limit uit tenant, request uit default" test \
    "$(sel 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].resources | (.limits.memory + " " + .requests.memory)' "$WORK/m-full.yaml")" = "6Gi 2Gi"
check "cache 10Gi, db default" test \
    "$(sel 'select(.kind == "StatefulSet") | [.spec.volumeClaimTemplates[].spec.resources.requests.storage] | join(" ")' "$WORK/m-full.yaml")" = "1Gi 10Gi 2Gi"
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

start "appset document server: shared levert alleen de JWT-kopie"
ds_values "$WORK/shared-t.yaml" >"$WORK/v-shared.yaml"
check "server false" test "$(yq .documentServer.server "$WORK/v-shared.yaml")" = "false"
check "jwt shared" test "$(yq .documentServer.jwt.source "$WORK/v-shared.yaml")" = "shared"
helm template t "$CHART" -n officeeu-prod -f "$WORK/v-shared.yaml" >"$WORK/m-shared.yaml"
check "alleen een ExternalSecret" test "$(grep -E '^kind:' "$WORK/m-shared.yaml" | tr '\n' ' ')" = "kind: ExternalSecret "
finish

start "appset document server: selector matcht alleen enabled true"
check "selector-key" test "$(yq '.spec.generators[0].selector.matchExpressions[0].key' "$APPSET_DS")" = "tenant.components.documentServer.enabled"
check "selector-waarde" test "$(yq -o=json -I=0 '.spec.generators[0].selector.matchExpressions[0].values' "$APPSET_DS")" = '["true"]'
finish

# ---------------------------------------------------------------------------
# Deel 3: Nextcloud-kant in nextcloud-tenants
# ---------------------------------------------------------------------------

php_conf() { yq '.nextcloud.configs["eurooffice.config.php"]' "$1"; }

start "nextcloud-tenants: dedicated zet config, mount en trusted domain"
nc_values "$WORK/full.yaml" >"$WORK/nc-full.yaml"
check "DocumentServerUrl = Ingress-host" grep -qF "'DocumentServerUrl' => 'https://docs.klant.nl/'" <(php_conf "$WORK/nc-full.yaml")
check "DocumentServerInternalUrl in eigen namespace" grep -qF "'DocumentServerInternalUrl' => 'http://documentserver.klant-prod.svc.cluster.local/'" <(php_conf "$WORK/nc-full.yaml")
check "StorageUrl via interne Service" grep -qF "'StorageUrl' => 'http://nextcloud.klant-prod.svc.cluster.local:8080/'" <(php_conf "$WORK/nc-full.yaml")
check "JWT uit bestand, niet uit de ConfigMap" grep -qF "/run/secrets/eurooffice/jwt-secret" <(php_conf "$WORK/nc-full.yaml")
check "Secret optional gemount" test "$(yq '.nextcloud.extraVolumes[0].secret | (.secretName + " " + (.optional | tostring))' "$WORK/nc-full.yaml")" = "eurooffice-jwt true"
check "trusted domain" test "$(yq -o=json -I=0 '.nextcloud.trustedDomains' "$WORK/nc-full.yaml")" = '["cloud.klant.nl","nextcloud.klant-prod.svc.cluster.local"]'
finish

start "nextcloud-tenants: office-host gelijk in beide ApplicationSets (afgeleid)"
nc_values "$WORK/min.yaml" >"$WORK/nc-min.yaml"
check "DocumentServerUrl" grep -qF "'DocumentServerUrl' => 'https://$(yq .documentServer.host "$WORK/v-min.yaml")/'" <(php_conf "$WORK/nc-min.yaml")
finish

start "nextcloud-tenants: shared wijst naar de demo-server"
nc_values "$WORK/shared-t.yaml" >"$WORK/nc-shared.yaml"
demo_host="$(yq '.documentServer.host' "$WORK/demo-values.yaml")"
demo_ns="$(yq '.spec.destination.namespace' "$DEMO_APP")"
check "DocumentServerUrl = host van de demo-Application" grep -qF "'DocumentServerUrl' => 'https://${demo_host}/'" <(php_conf "$WORK/nc-shared.yaml")
check "DocumentServerInternalUrl in de demo-namespace" grep -qF "'DocumentServerInternalUrl' => 'http://documentserver.${demo_ns}.svc.cluster.local/'" <(php_conf "$WORK/nc-shared.yaml")
check "StorageUrl blijft de eigen Nextcloud" grep -qF "'StorageUrl' => 'http://nextcloud.officeeu-prod.svc.cluster.local:8080/'" <(php_conf "$WORK/nc-shared.yaml")
check "zelfde JWT-mount" test "$(yq '.nextcloud.extraVolumes[0].secret.secretName' "$WORK/nc-shared.yaml")" = "eurooffice-jwt"
finish

start "nextcloud-tenants: elk bestaand tenantbestand zonder documentServer krijgt niets"
leak=""
for f in "$TENANTS_DIR"/tenant-*.yaml; do
    [ "$(yq '.tenant.components.documentServer.enabled // false' "$f")" = "true" ] && continue
    nc_values "$f" >"$WORK/t.yaml"
    if grep -qE 'eurooffice|documentserver' "$WORK/t.yaml"; then leak="$leak $(basename "$f")"; fi
done
check "geen eurooffice-sporen:${leak:- geen}" test -z "$leak"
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
