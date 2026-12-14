#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-mail-catcher-tests.sh: tests voor de gedeelde
# mail catcher van demo-tenants (charts/demo-mail-catcher,
# argo/apps/platform-demo-mail.yaml en tenant.mail.catcher in het values-blok
# van nextcloud-tenants). Rendert met Helm, net als
# run-document-server-tests.sh; zie daar waarom de invoer lege tussenmaps
# krijgt.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, helm, kubeconform, yq
#
# Usage:
#   ./run-mail-catcher-tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly CHART="${SCRIPT_DIR}/../../charts/demo-mail-catcher"
readonly APP="${SCRIPT_DIR}/../argo/apps/platform-demo-mail.yaml"
readonly APPSET_NC="${SCRIPT_DIR}/../argo/applicationsets/nextcloud-tenants.yaml"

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
check() {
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
sel() { yq "$1" "$2" | sed '/^$/d'; }

nc_values() { # <tenantbestand> -> values-blok van nextcloud-tenants
    local c="$WORK/appset-chart"
    rm -rf "$c" && mkdir -p "$c/templates"
    printf 'apiVersion: v2\nname: appset-values\nversion: 0.0.0\n' >"$c/Chart.yaml"
    { printf '{{- with .Values }}\n'; yq -r '.spec.template.spec.sources[0].helm.values' "$APPSET_NC"; printf '{{- end }}\n'; } >"$c/templates/values.yaml"
    yq '.tenant.features = (.tenant.features // {})
        | .tenant.appapi = (.tenant.appapi // {})
        | .tenant.apps = (.tenant.apps // {})
        | .tenant.apps.versions = (.tenant.apps.versions // {})
        | .tenant.secrets = (.tenant.secrets // {})
        | .tenant.mail = (.tenant.mail // {})
        | .tenant.components = (.tenant.components // {})
        | .tenant.components.documentServer = (.tenant.components.documentServer // {})' "$1" >"$WORK/padded.yaml"
    helm template a "$c" -f "$WORK/padded.yaml" --show-only templates/values.yaml | sed '1,/^# Source:/d'
}
env_of() { yq ".nextcloud.extraEnv[] | select(.name == \"$2\") | $3" "$1"; }

yq -r '.spec.source.helm.values' "$APP" >"$WORK/app-values.yaml"
NS="$(yq '.spec.destination.namespace' "$APP")"

start "chart: Mailpit, Service, Ingress, NetworkPolicy en UI-wachtwoord"
helm template demo-mail "$CHART" -n "$NS" -f "$WORK/app-values.yaml" >"$WORK/m.yaml"
check "kubeconform -strict" kubeconform -strict -ignore-missing-schemas "$WORK/m.yaml" >/dev/null
kinds="$(grep -E '^kind:' "$WORK/m.yaml" | sort | tr '\n' ' ')"
check "kinds ($kinds)" test "$kinds" = "kind: Deployment kind: ExternalSecret kind: Ingress kind: NetworkPolicy kind: Service "
check "vaste image-tag" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$WORK/m.yaml")" = "axllent/mailpit:v1.34.1"
check "UI-auth uit Secret" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "MP_UI_AUTH") | .valueFrom.secretKeyRef.name' "$WORK/m.yaml")" = "mailpit-ui-auth"
check "niet als root" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.securityContext.runAsNonRoot' "$WORK/m.yaml")" = "true"
check "requests en limits" test "$(sel 'select(.kind == "Deployment") | .spec.template.spec.containers[0].resources | keys | join(",")' "$WORK/m.yaml")" = "limits,requests"
check "SMTP alleen uit tenant-namespaces" test \
    "$(sel 'select(.kind == "NetworkPolicy") | .spec.ingress[0].from[0].namespaceSelector.matchLabels["app.kubernetes.io/part-of"]' "$WORK/m.yaml")" = "nextcloud-platform"
check "Ingress met TLS" test "$(sel 'select(.kind == "Ingress") | .spec.tls[0].hosts[0]' "$WORK/m.yaml")" = "$(yq .host "$WORK/app-values.yaml")"
finish

start "chart: zonder host geen Ingress"
helm template demo-mail "$CHART" -n "$NS" >"$WORK/n.yaml"
check "geen Ingress" test -z "$(grep -E '^kind: Ingress' "$WORK/n.yaml" || true)"
finish

cat >"$WORK/catcher.yaml" <<'YAML'
tenant:
  name: officeeu-prod
  environment: prod
  mail:
    enabled: true
    fromAddress: noreply
    domain: officeeu.commonground.nu
    catcher: true
YAML
cat >"$WORK/smtp.yaml" <<'YAML'
tenant:
  name: zuiddrecht-prod
  environment: prod
  mail:
    enabled: true
    fromAddress: noreply
    domain: zuiddrecht.nl
YAML

start "nextcloud-tenants: catcher stuurt naar de Mailpit-Service, zonder login"
nc_values "$WORK/catcher.yaml" >"$WORK/v-c.yaml"
check "SMTP_HOST = mailpit in $NS" test "$(env_of "$WORK/v-c.yaml" SMTP_HOST .value)" = "mailpit.${NS}.svc.cluster.local"
check "poort 1025" test "$(env_of "$WORK/v-c.yaml" SMTP_PORT .value)" = "1025"
check "geen TLS" test "$(env_of "$WORK/v-c.yaml" SMTP_SECURE .value)" = ""
check "geen SMTP_NAME" test -z "$(env_of "$WORK/v-c.yaml" SMTP_NAME .name)"
check "smtp.config.php aan" test "$(yq '.nextcloud.defaultConfigs["smtp.config.php"]' "$WORK/v-c.yaml")" = "true"
finish

start "nextcloud-tenants: zonder catcher blijft SMTP uit nextcloud-secrets"
nc_values "$WORK/smtp.yaml" >"$WORK/v-s.yaml"
check "SMTP_HOST uit Secret" test "$(env_of "$WORK/v-s.yaml" SMTP_HOST .valueFrom.secretKeyRef.key)" = "smtp-host"
check "SMTP_SECURE ssl" test "$(env_of "$WORK/v-s.yaml" SMTP_SECURE .value)" = "ssl"
finish

echo
echo "mail-catcher-tests: $PASSED geslaagd, $FAILED gefaald"
[ "$FAILED" -eq 0 ]
