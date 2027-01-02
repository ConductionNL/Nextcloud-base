#!/usr/bin/env bash
#
# validate-values.sh - Validate tenant YAML files
#
# This script validates:
# 1. YAML syntax
# 2. Required fields are present
# 3. No disallowed fields are present
# 4. Field values match expected patterns
#
# Usage:
#   ./scripts/validate-values.sh [tenant-file.yaml ...]
#   ./scripts/validate-values.sh  # validates all tenants

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TENANT_DIR="${VALIDATE_TENANT_DIR:-${REPO_ROOT}/values/tenants}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Counters
ERRORS=0
WARNINGS=0

# NB: tel op met $((...)) en niet met ((...)). Een post-increment vanaf 0 levert
# de waarde 0 op, dus exitstatus 1 — en met `set -euo pipefail` breekt een kale
# aanroep van deze functie dan de hele run af.
log_error() {
    echo -e "${RED}ERROR:${NC} $1" >&2
    ERRORS=$((ERRORS + 1))
}

log_warning() {
    echo -e "${YELLOW}WARNING:${NC} $1" >&2
    WARNINGS=$((WARNINGS + 1))
}

log_success() {
    echo -e "${GREEN}OK:${NC} $1"
}

# Check if required tools are installed
check_dependencies() {
    local missing=()
    
    if ! command -v yq &> /dev/null; then
        missing+=("yq")
    fi
    
    if ! command -v yamllint &> /dev/null; then
        missing+=("yamllint")
    fi
    
    if [ ${#missing[@]} -gt 0 ]; then
        echo "Missing required tools: ${missing[*]}"
        echo "Install with:"
        echo "  pip install yamllint"
        echo "  # For yq: https://github.com/mikefarah/yq#install"
        exit 1
    fi
}

# Validate YAML syntax
validate_yaml_syntax() {
    local file="$1"
    
    if ! yamllint -d "{extends: relaxed, rules: {line-length: {max: 200}}}" "$file" 2>/dev/null; then
        log_error "$file: YAML syntax error"
        return 1
    fi
    
    return 0
}

# Required fields for tenant files
REQUIRED_FIELDS=(
    ".tenant.name"
    ".tenant.environment"
    ".tenant.dbType"
    ".tenant.apps.enabled"
)

# Validate required fields
validate_required_fields() {
    local file="$1"
    local has_error=0
    
    for field in "${REQUIRED_FIELDS[@]}"; do
        local value
        value=$(yq eval "$field" "$file" 2>/dev/null)
        
        if [ "$value" = "null" ] || [ -z "$value" ]; then
            log_error "$file: Missing required field: $field"
            has_error=1
        fi
    done
    
    return $has_error
}

# Disallowed fields (these should not be in tenant files)
DISALLOWED_FIELDS=(
    ".secrets"
    ".adminPassword"
    ".s3AccessKey"
    ".s3SecretKey"
    ".dbPassword"
)

# Validate no disallowed fields
validate_no_disallowed_fields() {
    local file="$1"
    local has_error=0
    
    for field in "${DISALLOWED_FIELDS[@]}"; do
        local value
        value=$(yq eval "$field" "$file" 2>/dev/null)
        
        if [ "$value" != "null" ] && [ -n "$value" ]; then
            log_error "$file: Disallowed field found (potential secret): $field"
            has_error=1
        fi
    done
    
    return $has_error
}

# Top-level sleutels, merge keys, tags, submappen en symlinks waarmee een
# tenantbestand in een matrix van een ApplicationSet een param van een ander
# kind kan overschrijven. De check zelf staat in check-tenant-params.sh, dat de
# promotie-workflows ook draaien; hier tellen we elke melding ervan als fout.
run_tenant_params_check() { # <naam voor de melding> <argumenten van check-tenant-params.sh...>
    local label="$1" out line has_error=0
    shift
    if out="$(bash "${SCRIPT_DIR}/check-tenant-params.sh" "$@" 2>&1)"; then
        return 0
    fi
    while IFS= read -r line; do
        case "$line" in
            "ERROR: "*)
                log_error "${line#ERROR: }"
                has_error=1
                ;;
        esac
    done <<<"$out"
    if [ "$has_error" -eq 0 ]; then
        log_error "$label: check-tenant-params.sh faalde zonder melding: $out"
    fi
    return 1
}

validate_tenant_reserved_top_level_keys() {
    run_tenant_params_check "$1" "$1"
}

# Validate tenant name format
validate_tenant_name() {
    local file="$1"
    local name
    name=$(yq eval '.tenant.name' "$file" 2>/dev/null)
    
    # Tenant name should be lowercase alphanumeric with hyphens
    if ! [[ "$name" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] && ! [[ "$name" =~ ^[a-z]$ ]]; then
        log_error "$file: Invalid tenant name '$name'. Must be lowercase alphanumeric with hyphens, start with letter."
        return 1
    fi
    
    # Check length (Kubernetes namespace limit)
    if [ ${#name} -gt 63 ]; then
        log_error "$file: Tenant name '$name' too long (max 63 chars)"
        return 1
    fi
    
    return 0
}

# Validate tenant naming convention: <org>-<env>
# env suffix must be one of: accept, test, demo, prod
# Note: 'demo' tenants use accept env values (same as 'test') — the suffix communicates
# intent (long-lived demo / sandbox), while runtime config is identical to accept.
validate_tenant_name_convention() {
    local file="$1"
    local name env suffix org
    name=$(yq eval '.tenant.name' "$file" 2>/dev/null)
    env=$(yq eval '.tenant.environment' "$file" 2>/dev/null)

    if ! [[ "$name" =~ ^(.+)-(accept|test|demo|prod)$ ]]; then
        log_error "$file: tenant.name '$name' must follow convention '<org>-<accept|test|demo|prod>' (e.g. 'alkmaar-accept')"
        return 1
    fi

    org="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[2]}"

    case "$suffix" in
        prod)
            if [ "$env" != "prod" ]; then
                log_error "$file: tenant.environment must be 'prod' when tenant.name ends with '-prod' (got '$env')"
                return 1
            fi
            ;;
        accept|test|demo)
            if [ "$env" != "accept" ]; then
                log_error "$file: tenant.environment must be 'accept' when tenant.name ends with '-$suffix' (got '$env')"
                return 1
            fi
            ;;
    esac

    # org must still be a valid k8s-style name segment
    if ! [[ "$org" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] && ! [[ "$org" =~ ^[a-z]$ ]]; then
        log_error "$file: organization part '$org' (from tenant.name '$name') is invalid"
        return 1
    fi

    return 0
}

# Validate namespace convention: tenant.namespace (if set) must equal tenant.name
validate_namespace_convention() {
    local file="$1"
    local name namespace
    name=$(yq eval '.tenant.name' "$file" 2>/dev/null)
    namespace=$(yq eval '.tenant.namespace' "$file" 2>/dev/null)

    if [ "$namespace" = "null" ] || [ -z "$namespace" ]; then
        # optional; defaulted by ArgoCD ApplicationSet to tenant.name
        return 0
    fi

    if [ "$namespace" != "$name" ]; then
        log_error "$file: tenant.namespace '$namespace' must equal tenant.name '$name' (namespace per env)"
        return 1
    fi

    return 0
}

# Validate environment
validate_environment() {
    local file="$1"
    local env
    env=$(yq eval '.tenant.environment' "$file" 2>/dev/null)
    
    case "$env" in
        accept|prod)
            return 0
            ;;
        *)
            log_error "$file: Invalid environment '$env'. Must be 'accept' or 'prod'."
            return 1
            ;;
    esac
}

# Validate database profile (optional)
validate_db_type() {
    local file="$1"
    local db
    db=$(yq eval '.tenant.dbType' "$file" 2>/dev/null)

    if [ "$db" = "null" ] || [ -z "$db" ]; then
        return 0
    fi

    case "$db" in
        mariadb|postgres|external)
            return 0
            ;;
        *)
            log_error "$file: Invalid tenant.dbType '$db'. Must be 'mariadb', 'postgres' or 'external'."
            return 1
            ;;
    esac
}

# Validate tenant apps model
validate_apps_enabled() {
    local file="$1"
    local count
    count=$(yq eval '.tenant.apps.enabled | length' "$file" 2>/dev/null)

    if [ "$count" = "null" ] || [ -z "$count" ]; then
        log_error "$file: tenant.apps.enabled must be a non-empty list"
        return 1
    fi

    if ! [[ "$count" =~ ^[0-9]+$ ]] || [ "$count" -lt 1 ]; then
        log_error "$file: tenant.apps.enabled must be a non-empty list"
        return 1
    fi

    return 0
}

validate_app_versions_format() {
    local file="$1"
    local keys key ver

    keys=$(yq eval -o=json '.tenant.apps.versions | keys // []' "$file" 2>/dev/null || echo "[]")
    # keys is JSON array of strings; extract with yq again for portability
    local key_count
    key_count=$(echo "$keys" | yq eval 'length' - 2>/dev/null || echo "0")

    if ! [[ "$key_count" =~ ^[0-9]+$ ]] || [ "$key_count" -eq 0 ]; then
        return 0
    fi

    # Version format: without leading 'v', e.g. 0.7.7 or 0.2.10-beta.20260410072957
    local ver_re='^[0-9]+[.][0-9]+[.][0-9]+([-.][0-9A-Za-z][0-9A-Za-z.-]*)?$'

    for i in $(seq 0 $((key_count-1))); do
        key=$(echo "$keys" | yq eval ".[$i]" - 2>/dev/null)
        ver=$(yq eval ".tenant.apps.versions.\"$key\"" "$file" 2>/dev/null)

        if [ "$ver" = "null" ] || [ -z "$ver" ]; then
            continue
        fi

        if [[ "$ver" =~ ^v ]]; then
            log_error "$file: tenant.apps.versions.$key must NOT start with 'v' (got '$ver')"
            return 1
        fi

        if ! [[ "$ver" =~ $ver_re ]]; then
            log_error "$file: tenant.apps.versions.$key has invalid version '$ver' (expected e.g. '0.7.7' or '0.2.10-unstable.4')"
            return 1
        fi
    done

    return 0
}

# Every key in tenant.apps.versions is an app id that the install hook pins
# (argo/applicationsets/nextcloud-tenants.yaml -> CONDUCTION_APP_VERSIONS).
# A pin for an app that is not enabled would never be installed, so it is an
# error instead of a silent no-op. The key also ends up in a download URL and
# a shell word, so it must look like a Nextcloud app id.
validate_app_versions_enabled() {
    local file="$1"
    local key key_count enabled errors=0
    local id_re='^[a-z][a-z0-9_]*$'

    key_count=$(yq eval '.tenant.apps.versions | select(tag == "!!map") | keys | length' "$file" 2>/dev/null)
    if ! [[ "$key_count" =~ ^[0-9]+$ ]] || [ "$key_count" -eq 0 ]; then
        return 0
    fi

    enabled=" $(yq eval '.tenant.apps.enabled // [] | .[]' "$file" 2>/dev/null | tr '\n' ' ') "

    while IFS= read -r key; do
        [ -z "$key" ] && continue
        if ! [[ "$key" =~ $id_re ]]; then
            log_error "$file: tenant.apps.versions.$key is not a valid app id (expected lowercase, e.g. 'portaliq')"
            errors=1
            continue
        fi
        if [[ "$enabled" != *" $key "* ]]; then
            log_error "$file: tenant.apps.versions.$key pins an app that is not in tenant.apps.enabled"
            errors=1
        fi
    done < <(yq eval '.tenant.apps.versions | keys | .[]' "$file" 2>/dev/null)

    return $errors
}

validate_chart_version_format() {
    local file="$1"
    local ver
    ver=$(yq eval '.tenant.chartVersion' "$file" 2>/dev/null)

    if [ "$ver" = "null" ] || [ -z "$ver" ]; then
        return 0
    fi

    if [[ "$ver" =~ ^v ]]; then
        log_error "$file: tenant.chartVersion must NOT start with 'v' (got '$ver')"
        return 1
    fi

    if ! [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log_error "$file: tenant.chartVersion '$ver' is invalid (expected e.g. '8.9.0')"
        return 1
    fi

    return 0
}

# Validate hostname format
validate_hostname() {
    local file="$1"
    local hostname
    hostname=$(yq eval '.tenant.hostname' "$file" 2>/dev/null)

    # Optional: if not set, hostname will be derived by ArgoCD ApplicationSet
    if [ "$hostname" = "null" ] || [ -z "$hostname" ]; then
        return 0
    fi
    
    # Basic hostname validation (RFC 1123)
    if ! [[ "$hostname" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]; then
        log_error "$file: Invalid hostname '$hostname'. Must be a valid DNS name."
        return 1
    fi
    
    return 0
}

# Validate hostname matches commonground.nu convention derived from tenant.name
validate_hostname_convention() {
    local file="$1"
    local name hostname override org suffix expected
    name=$(yq eval '.tenant.name' "$file" 2>/dev/null)
    hostname=$(yq eval '.tenant.hostname' "$file" 2>/dev/null)
    override=$(yq eval '.tenant.hostnameOverride' "$file" 2>/dev/null)

    # Optional: if not set, hostname is derived from tenant.name by convention
    if [ "$hostname" = "null" ] || [ -z "$hostname" ]; then
        return 0
    fi

    # Explicit opt-out: tenant deliberately uses a non-canonical hostname (e.g. external domain)
    if [ "$override" = "true" ]; then
        log_warning "$file: tenant.hostname '$hostname' bypasses commonground.nu convention (tenant.hostnameOverride: true)"
        return 0
    fi

    if ! [[ "$name" =~ ^(.+)-(accept|test|demo|prod)$ ]]; then
        # validate_tenant_name_convention will report this
        return 0
    fi

    org="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[2]}"

    case "$suffix" in
        prod)
            expected="${org}.commonground.nu"
            migrate="${org}.migrate.commonground.nu"
            if [ "$hostname" = "$expected" ]; then
                return 0
            elif [ "$hostname" = "$migrate" ]; then
                log_warning "$file: tenant.hostname '$hostname' is a temporary migration domain — remember to cut over to '$expected'"
                return 0
            else
                log_error "$file: tenant.hostname '$hostname' does not match expected '$expected' or migration domain '$migrate' (derived from tenant.name '$name')"
                return 1
            fi
            ;;
        accept|test|demo)
            expected="${org}.${suffix}.commonground.nu"
            ;;
    esac

    if [ "$hostname" != "$expected" ]; then
        log_error "$file: tenant.hostname '$hostname' does not match expected '$expected' (derived from tenant.name '$name')"
        return 1
    fi

    return 0
}

# Validate wave number
validate_wave() {
    local file="$1"
    local wave
    wave=$(yq eval '.tenant.wave // 1' "$file" 2>/dev/null)
    
    if ! [[ "$wave" =~ ^[0-9]+$ ]]; then
        log_error "$file: Invalid wave '$wave'. Must be a non-negative integer."
        return 1
    fi
    
    if [ "$wave" -gt 10 ]; then
        log_warning "$file: Wave '$wave' is unusually high. Are you sure?"
    fi
    
    return 0
}

# Validate bucket name
validate_bucket() {
    local file="$1"
    local bucket
    bucket=$(yq eval '.tenant.s3.bucket' "$file" 2>/dev/null)

    # Optional: bucket is typically global (env/common) and not per-tenant
    if [ "$bucket" = "null" ] || [ -z "$bucket" ]; then
        return 0
    fi
    
    # S3 bucket naming rules
    if ! [[ "$bucket" =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] && ! [[ "$bucket" =~ ^[a-z0-9]$ ]]; then
        log_error "$file: Invalid bucket name '$bucket'. Must be lowercase alphanumeric with dots/hyphens."
        return 1
    fi
    
    if [ ${#bucket} -lt 3 ] || [ ${#bucket} -gt 63 ]; then
        log_error "$file: Bucket name '$bucket' must be 3-63 characters."
        return 1
    fi
    
    return 0
}

# Validate frontend image reference (tenant.frontend.registry/repository/tag)
#
# De WOO PWA image wordt door de React-base ApplicationSet samengesteld als
# "<registry>/<repository>:<tag>". Elk deel heeft dus zijn eigen veld. Een
# provisioningportal dat een volledige reference in één veld propt levert een
# ongeldige image op (bv. tag "woo-website-v2:V1.0.260422-development" rendert
# als "…/woo-website-v2:woo-website-v2:V1.0.260422-development"). Dat is op
# 2026-08-11 op epe-accept gebeurd; deze functie vangt het af.
validate_frontend_image() {
    local file="$1"
    local registry repository tag
    registry=$(yq eval '.tenant.frontend.registry' "$file" 2>/dev/null)
    repository=$(yq eval '.tenant.frontend.repository' "$file" 2>/dev/null)
    tag=$(yq eval '.tenant.frontend.tag' "$file" 2>/dev/null)

    local has_error=0

    # Tag: alleen het tag-deel. Geen '/' (repository) en geen ':' (scheidingsteken).
    if [ "$tag" != "null" ] && [ -n "$tag" ]; then
        if [[ "$tag" == *[/:]* ]]; then
            log_error "$file: tenant.frontend.tag '$tag' bevat '/' of ':'. Alleen het tag-deel hoort hier; gebruik tenant.frontend.repository en tenant.frontend.registry voor de rest."
            has_error=1
        elif ! [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
            log_error "$file: Invalid tenant.frontend.tag '$tag'. Must match ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}\$."
            has_error=1
        fi
    fi

    # Repository: pad zonder registry-host en zonder tag.
    if [ "$repository" != "null" ] && [ -n "$repository" ]; then
        if [[ "$repository" == *:* ]]; then
            log_error "$file: tenant.frontend.repository '$repository' bevat ':'. De tag hoort in tenant.frontend.tag."
            has_error=1
        elif ! [[ "$repository" =~ ^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*$ ]]; then
            log_error "$file: Invalid tenant.frontend.repository '$repository'. Lowercase pad zonder leidende/afsluitende '/' (bv. 'conduction2022/woo-website-v2')."
            has_error=1
        fi
    fi

    # Registry: alleen een host met optionele poort, geen pad.
    if [ "$registry" != "null" ] && [ -n "$registry" ]; then
        if [[ "$registry" == */* ]]; then
            log_error "$file: tenant.frontend.registry '$registry' bevat '/'. Alleen de host hoort hier (bv. 'docker.io'); het pad hoort in tenant.frontend.repository."
            has_error=1
        elif ! [[ "$registry" =~ ^[a-z0-9]+([.-][a-z0-9]+)*(:[0-9]+)?$ ]]; then
            log_error "$file: Invalid tenant.frontend.registry '$registry'. Verwacht een host met optionele poort (bv. 'ghcr.io' of 'registry.local:5000')."
            has_error=1
        fi

        # Een registry zonder repository is betekenisloos: de ApplicationSet stelt
        # de reference alleen samen als er een repository is, dus de registry zou
        # stil genegeerd worden.
        if [ "$repository" = "null" ] || [ -z "$repository" ]; then
            log_error "$file: tenant.frontend.registry is gezet zonder tenant.frontend.repository. Zet beide, of geen van beide."
            has_error=1
        fi
    fi

    return $has_error
}

# Sleutels die de React-base ApplicationSet daadwerkelijk leest. Alles daarbuiten
# wordt stil genegeerd: een tenant met `thema:` i.p.v. `themeClassname:` valt
# terug op het basisthema zonder dat iemand het merkt. Bron:
# React-base/react-platform/argo/applicationsets/react-tenants.yaml — houd deze
# lijsten gelijk als daar een veld bijkomt.
FRONTEND_KEYS=(
    "enabled" "tag" "registry" "repository" "host" "upstreamHost"
    "apiBaseUrl" "tls" "extraHosts" "branding" "env" "wellKnown" "proxied"
)
FRONTEND_BRANDING_KEYS=(
    "organisationName" "themeClassname" "jumbotronImageUrl" "faviconUrl"
    "footerHideLogo"
)
FRONTEND_TLS_KEYS=("secretName" "issuer")

# Weiger onbekende sleutels onder tenant.frontend
validate_frontend_keys() {
    local file="$1"
    local has_error=0

    _check_keys() {
        local path="$1" label="$2"
        shift 2
        local allowed=("$@")
        local key
        while IFS= read -r key; do
            [ -z "$key" ] && continue
            local found=0
            for a in "${allowed[@]}"; do
                if [ "$key" = "$a" ]; then
                    found=1
                    break
                fi
            done
            if [ $found -eq 0 ]; then
                log_error "$file: Onbekende sleutel '$key' onder $label. Niets leest hem, dus hij wordt stil genegeerd. Toegestaan: ${allowed[*]}"
                has_error=1
            fi
        done < <(yq eval "$path // {} | keys | .[]" "$file" 2>/dev/null)
    }

    _check_keys '.tenant.frontend' 'tenant.frontend' "${FRONTEND_KEYS[@]}"
    _check_keys '.tenant.frontend.branding' 'tenant.frontend.branding' "${FRONTEND_BRANDING_KEYS[@]}"
    _check_keys '.tenant.frontend.tls' 'tenant.frontend.tls' "${FRONTEND_TLS_KEYS[@]}"

    return $has_error
}

# Validate branding: themeClassname-vorm
#
# De geldige thema's staan in ConductionNL/conduction-theme (map per thema,
# `<naam>-design-tokens` → klasse `<naam>-theme`) en worden in het image
# gebundeld. Die lijst wijzigt vaak en het image loopt erop achter, dus toetsen
# we hier alleen de VORM — een lijst in deze repo zou rood slaan op een thema dat
# net is toegevoegd. Voor de inhoudelijke toets: scripts/check-themes.sh.
#
# Vangt de praktijkfout: `-thema` i.p.v. `-theme` (noordwijk, dinkelland,
# 2026-08-11). De waarde gaat ongewijzigd door naar
# GATSBY_NL_DESIGN_THEME_CLASSNAME; een klasse die niet bestaat levert stilzwijgend
# geen thema op.
validate_frontend_branding() {
    local file="$1"
    local theme
    theme=$(yq eval '.tenant.frontend.branding.themeClassname // ""' "$file" 2>/dev/null)

    [ -z "$theme" ] && return 0

    if ! [[ "$theme" =~ ^[a-z0-9]+(-[a-z0-9]+)*-theme$ ]]; then
        log_error "$file: Invalid themeClassname '$theme'. Verwacht '<naam>-theme' (kleine letters, koppeltekens). Let op '-thema' i.p.v. '-theme'."
        return 1
    fi

    return 0
}

# Een top-level `ingress` in een tenantbestand gaat als values naar de
# Nextcloud-chart en wordt gelezen door de ApplicationSet
# nextcloud-tenant-document-server (ingress.className). Iets anders dan een
# map is in de chart een fout en zou in een template een renderfout geven.
validate_ingress_shape() {
    local file="$1" type
    type=$(yq eval '.ingress | type' "$file" 2>/dev/null)
    if [ "$type" != "!!null" ] && [ "$type" != "!!map" ]; then
        log_error "$file: ingress moet een map zijn (bv. ingress: {className: nginx}), niet $type."
        return 1
    fi
    return 0
}

# Optionele componenten per tenant (tenant.components.*). Elke sleutel hier
# heeft een eigen ApplicationSet die hem leest; een sleutel die niemand leest
# wordt stil genegeerd, dus die weigeren we.
COMPONENT_KEYS=("demoRebuild" "documentServer")
DEMO_REBUILD_KEYS=("enabled" "confirmWipe" "schedule")
# Minimaal opstartbudget van de Nextcloud-pod (startupProbe) voor een tenant
# die elke nacht als verse installatie opkomt. Gemeten 22 december 2026: een
# eerste installatie met 16 apps duurt ongeveer 45 minuten op zuiddrecht-prod.
DEMO_REBUILD_MIN_STARTUP_SECONDS=3600
# Laatste startminuut na 02:00; gelijk aan job.maxStartMinute in
# charts/tenant-demo-rebuild/values.yaml.
DEMO_REBUILD_MAX_START_MINUTE=42
# De lijst van demo-tenants van het platform. Een tenant die daar niet op
# staat, mag de herbouw niet aanzetten (de ApplicationSet maakt dan ook niets).
DEMO_REBUILD_ALLOWLIST="${REPO_ROOT}/values/demo-rebuild-tenants.yaml"
DOCUMENT_SERVER_KEYS=("enabled" "mode" "host" "imageTag" "resources")
DOCUMENT_SERVER_MODES=("dedicated" "shared")
DOCUMENT_SERVER_RESOURCE_KEYS=("requests" "limits")
DOCUMENT_SERVER_QUANTITY_KEYS=("cpu" "memory" "ephemeral-storage")
# De host van de gedeelde demo-server (charts/tenant-document-server/
# values-demo-office.yaml). Geen tenant mag hem als eigen office-host claimen.
DOCUMENT_SERVER_SHARED_HOST="office.demo.commonground.nu"
# richdocuments heeft in de app store een release voor Nextcloud 31 t/m 35
# (12.0.4 voor 35, 9.2.5 voor 32; gecontroleerd op 2026-12-28) en nog geen
# voor 36. De hook installeert de release die bij de draaiende Nextcloud past.
DOCUMENT_SERVER_NC_MIN=31
DOCUMENT_SERVER_NC_MAX=35

# De lijst van demo-tenants. De check zelf staat in check-tenant-params.sh
# (--allowlist), dat de promotie-workflows ook draaien; hier tellen we elke
# melding ervan als fout van de hele run.
validate_demo_rebuild_allowlist() {
    local list="$DEMO_REBUILD_ALLOWLIST" out line has_error=0
    [ -f "$list" ] || return 0
    if out="$(bash "${SCRIPT_DIR}/check-tenant-params.sh" --allowlist "$list" 2>&1)"; then
        return 0
    fi
    while IFS= read -r line; do
        case "$line" in
            "ERROR: "*)
                log_error "${line#ERROR: }"
                has_error=1
                ;;
        esac
    done <<<"$out"
    if [ "$has_error" -eq 0 ]; then
        log_error "$list: check-tenant-params.sh faalde zonder melding: $out"
    fi
    return 1
}

# Sleutels onder een pad toetsen aan een allowlist.
check_allowed_keys() {
    local file="$1" path="$2" label="$3"
    shift 3
    local allowed=("$@") key a found has_error=0
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        found=0
        for a in "${allowed[@]}"; do
            if [ "$key" = "$a" ]; then
                found=1
                break
            fi
        done
        if [ $found -eq 0 ]; then
            log_error "$file: Onbekende sleutel '$key' onder $label. Niets leest hem, dus hij wordt stil genegeerd. Toegestaan: ${allowed[*]}"
            has_error=1
        fi
    done < <(yq eval "$path // {} | keys | .[]" "$file" 2>/dev/null)
    return $has_error
}

# Effectieve waarde van een probe-veld: tenantbestand, dan env, dan common.
effective_value() {
    local file="$1" path="$2" env v f
    env=$(yq eval '.tenant.environment // ""' "$file" 2>/dev/null)
    for f in "$file" "${REPO_ROOT}/values/env/${env}.yaml" "${REPO_ROOT}/values/common.yaml"; do
        [ -f "$f" ] || continue
        v=$(yq eval "$path // \"\"" "$f" 2>/dev/null)
        if [ -n "$v" ]; then
            printf '%s\n' "$v"
            return 0
        fi
    done
    printf '\n'
}

# Validate tenant.components.demoRebuild (charts/tenant-demo-rebuild)
#
# Deze component WIST elke nacht de database en de datamap van de tenant en
# laat hem als verse installatie terugkomen. Een fout hier kost geen render
# maar een gemeente. Daarom: `enabled` moet een echte boolean zijn (de
# ApplicationSet-selector matcht de string "true"), en `confirmWipe` moet
# letterlijk de tenantnaam herhalen, zodat een blok dat van een ander
# tenantbestand is overgenomen niet stil meegaat. Zie docs/DEMO-REBUILD.md.
validate_demo_rebuild() {
    local file="$1"
    local base='.tenant.components.demoRebuild'
    local has_error=0

    # Een scalar of lijst laat `keys` falen, en dan zag check_allowed_keys
    # niets: stil geaccepteerd terwijl niets het leest.
    local comp_type dr_type
    comp_type=$(yq eval '.tenant.components | type' "$file" 2>/dev/null)
    if [ "$comp_type" = "!!null" ]; then
        return 0
    fi
    if [ "$comp_type" != "!!map" ]; then
        log_error "$file: tenant.components moet een map zijn (bv. 'demoRebuild: {...}'), niet $comp_type."
        return 1
    fi
    check_allowed_keys "$file" '.tenant.components' 'tenant.components' "${COMPONENT_KEYS[@]}" || has_error=1

    dr_type=$(yq eval "$base | type" "$file" 2>/dev/null)
    if [ "$dr_type" = "!!null" ]; then
        return $has_error
    fi
    if [ "$dr_type" != "!!map" ]; then
        log_error "$file: tenant.components.demoRebuild moet een map zijn met minstens 'enabled', niet $dr_type."
        return 1
    fi
    check_allowed_keys "$file" "$base" 'tenant.components.demoRebuild' "${DEMO_REBUILD_KEYS[@]}" || has_error=1

    # yq typeert `True` en `TRUE` als !!bool maar drukt de brontekst af; Argo
    # leest ze als true en de selector matcht. Daarom kleine letters vóór de
    # vergelijking. `yes`, `"true"` en `~` zijn geen boolean en worden geweigerd.
    local enabled_type enabled
    enabled_type=$(yq eval "$base.enabled | type" "$file" 2>/dev/null)
    enabled=$(yq eval "$base.enabled" "$file" 2>/dev/null)
    if [ "$enabled_type" != "!!bool" ]; then
        log_error "$file: tenant.components.demoRebuild.enabled moet true of false zijn (een YAML-boolean, zonder aanhalingstekens), niet '$enabled'."
        has_error=1
    fi

    # Demo-omgevingen worden herbouwd tussen 02:00 en 04:00 Europe/Amsterdam
    # (besluit Ruben, 23 december 2026). Het schema heeft vijf velden, uur 2 en
    # een minuut die één getal is. De deadline van de Job volgt uit die minuut
    # (charts/tenant-demo-rebuild/values.yaml, job): 7140 - 60 x minuut, zodat
    # de run om 04:00 klaar is. Nextcloud houdt dan minstens een uur voor de
    # eerste installatie tot en met minuut DEMO_REBUILD_MAX_START_MINUTE.
    local schedule_type schedule
    schedule_type=$(yq eval "$base.schedule | type" "$file" 2>/dev/null)
    schedule=$(yq eval "$base.schedule // \"\"" "$file" 2>/dev/null)
    if [ "$schedule_type" != "!!null" ] && [ "$schedule_type" != "!!str" ]; then
        log_error "$file: tenant.components.demoRebuild.schedule moet tekst zijn, bv. \"0 2 * * *\"."
        has_error=1
    elif [ -n "$schedule" ]; then
        if ! [[ "$schedule" =~ ^([0-9]{1,2})\ 2(\ [0-9*/,-]+){3}$ ]] \
            || [ $((10#${BASH_REMATCH[1]})) -gt $DEMO_REBUILD_MAX_START_MINUTE ]; then
            log_error "$file: tenant.components.demoRebuild.schedule '$schedule' valt buiten het herbouwvenster. Demo-omgevingen worden herbouwd tussen 02:00 en 04:00 (Europe/Amsterdam): vijf velden, uur 2, start tussen 02:00 en 02:${DEMO_REBUILD_MAX_START_MINUTE} (bv. \"0 2 * * *\"), zodat de herinstallatie (minstens een uur) om 04:00 klaar is."
            has_error=1
        fi
    fi

    if [ "$enabled_type" = "!!bool" ] && [ "${enabled,,}" = "true" ]; then
        local name confirm db canary ns
        name=$(yq eval '.tenant.name' "$file" 2>/dev/null)
        confirm=$(yq eval "$base.confirmWipe // \"\"" "$file" 2>/dev/null)
        if [ "$confirm" != "$name" ]; then
            log_error "$file: tenant.components.demoRebuild.confirmWipe moet letterlijk de tenantnaam '$name' zijn (nu: '$confirm'). Deze component wist elke nacht de database en de datamap."
            has_error=1
        fi

        if [ ! -f "$DEMO_REBUILD_ALLOWLIST" ] \
            || ! yq eval '.[].demoTenant' "$DEMO_REBUILD_ALLOWLIST" 2>/dev/null | grep -qxF -- "$name"; then
            log_error "$file: tenant.components.demoRebuild staat aan, maar '$name' staat niet op de lijst van demo-tenants (nextcloud-platform/values/demo-rebuild-tenants.yaml). Die lijst is van het platform: alleen een platform-PR zet een tenant erop, en alleen een publieke demo zonder echte gegevens."
            has_error=1
        fi

        ns=$(yq eval '.tenant.namespace // ""' "$file" 2>/dev/null)
        if [ -n "$ns" ] && [ "$ns" != "$name" ]; then
            log_error "$file: tenant.components.demoRebuild kan niet met tenant.namespace '$ns' (anders dan de tenantnaam). De herbouw draait alleen in de namespace met de naam van de tenant."
            has_error=1
        fi

        db=$(yq eval '.tenant.dbType' "$file" 2>/dev/null)
        if [ "$db" != "postgres" ]; then
            log_error "$file: tenant.components.demoRebuild werkt alleen met dbType postgres (een eigen Postgres-pod met een eigen volume); deze tenant heeft '$db'. Een gedeelde database (external) wissen valt erbuiten."
            has_error=1
        fi

        # Primaire opslag in S3 overleeft het wissen van het volume. De canary-
        # overrides zetten die aan; een tenant kan hem ook zelf configureren.
        canary=$(yq eval '.tenant.canary // false' "$file" 2>/dev/null)
        if [ "${canary,,}" = "true" ] \
            || [ "$(yq eval '.nextcloud.objectStore.s3.enabled // false' "$file" 2>/dev/null)" = "true" ] \
            || yq eval '.nextcloud.configs // {} | to_entries | .[].value' "$file" 2>/dev/null | grep -qi 'objectstore'; then
            log_error "$file: tenant.components.demoRebuild kan niet op een tenant met primaire opslag in S3 (tenant.canary of een objectstore-config). De bestanden staan dan niet op het volume dat de herbouw wist."
            has_error=1
        fi

        if [ "$(yq eval '.persistence.nextcloudData.enabled // false' "$file" 2>/dev/null)" = "true" ]; then
            log_error "$file: tenant.components.demoRebuild kan niet met persistence.nextcloudData.enabled: de herbouw wist alleen pvc/nextcloud-nextcloud, niet een aparte data-PVC."
            has_error=1
        fi

        # Elke nacht een eerste installatie: het opstartbudget moet die dragen.
        local init period threshold budget
        init=$(effective_value "$file" '.startupProbe.initialDelaySeconds')
        period=$(effective_value "$file" '.startupProbe.periodSeconds')
        threshold=$(effective_value "$file" '.startupProbe.failureThreshold')
        if [[ "$init" =~ ^[0-9]+$ ]] && [[ "$period" =~ ^[0-9]+$ ]] && [[ "$threshold" =~ ^[0-9]+$ ]]; then
            budget=$((init + period * threshold))
            if [ $budget -lt $DEMO_REBUILD_MIN_STARTUP_SECONDS ]; then
                log_error "$file: tenant.components.demoRebuild vraagt een opstartbudget van minstens ${DEMO_REBUILD_MIN_STARTUP_SECONDS}s (elke nacht een eerste installatie, gemeten ongeveer 45 minuten); de startupProbe geeft ${budget}s (${init} + ${period} x ${threshold}). Zet startupProbe.failureThreshold op minstens $(((DEMO_REBUILD_MIN_STARTUP_SECONDS - init + period - 1) / period))."
                has_error=1
            fi
        else
            log_error "$file: tenant.components.demoRebuild: de startupProbe is niet te lezen (initialDelaySeconds '$init', periodSeconds '$period', failureThreshold '$threshold')."
            has_error=1
        fi
    fi

    return $has_error
}

# De publieke Nextcloud-host van een tenant, afgeleid zoals in de
# ApplicationSets nextcloud-tenants en nextcloud-tenant-document-server:
# tenant.hostname, anders <org>.commonground.nu (prod) of
# <org>.<omgeving>.commonground.nu, met de omgeving uit de naam of uit
# tenant.environment. Argumenten: naam, environment, hostname.
derive_nc_host() {
    local name="$1" env="$2" hostname="$3" suffix org omgeving
    if [ -n "$hostname" ]; then
        echo "$hostname"
        return 0
    fi
    suffix="$(grep -oE '(accept|test|prod)$' <<<"$name" || true)"
    org="$(sed -E 's/-(accept|test|prod)$//' <<<"$name")"
    omgeving="${suffix:-$env}"
    if [ "$omgeving" = "prod" ]; then
        echo "${org}.commonground.nu"
    else
        echo "${org}.${omgeving}.commonground.nu"
    fi
}

# Per tenantbestand één regel "naam|nextcloud-host|office-host". De
# office-host is alleen gevuld bij enabled: true en mode: dedicated
# (documentServer.host, anders office.<tenant-host>). Eén yq-aanroep voor
# alle bestanden.
document_server_host_rows() {
    local line name env hostname enabled mode host nc
    while IFS='|' read -r name env hostname enabled mode host; do
        [ -n "$name" ] || continue
        nc="$(derive_nc_host "$name" "$env" "$hostname")"
        if [ "$enabled" = "true" ] && [ "$mode" = "dedicated" ]; then
            echo "$name|$nc|${host:-office.$nc}"
        else
            echo "$name|$nc|"
        fi
    done < <(yq eval '[.tenant.name // "", .tenant.environment // "", .tenant.hostname // "",
        (.tenant.components.documentServer.enabled // false | tostring),
        .tenant.components.documentServer.mode // "", .tenant.components.documentServer.host // ""] | join("|")' "$@" 2>/dev/null)
}

# De regels voor values/tenants, één keer per run uitgerekend.
DOCUMENT_SERVER_FLEET_ROWS=""
DOCUMENT_SERVER_FLEET_ROWS_DONE=0

# De velden van documentServer op vorm toetsen. Draait ook bij
# enabled: false, zodat een fout veld niet pas opvalt bij het weer aanzetten.
validate_document_server_fields() {
    local file="$1" base='.tenant.components.documentServer' has_error=0

    local mode m found=0
    mode=$(yq eval "$base.mode // \"\"" "$file" 2>/dev/null)
    if [ -n "$mode" ]; then
        for m in "${DOCUMENT_SERVER_MODES[@]}"; do
            [ "$mode" = "$m" ] && found=1
        done
        if [ $found -eq 0 ]; then
            log_error "$file: tenant.components.documentServer.mode is '$mode'. Kies expliciet: ${DOCUMENT_SERVER_MODES[*]}."
            has_error=1
        fi
    fi

    # shared = de gedeelde demo-server (argo/apps/demo-office.yaml). Die heeft
    # één host, één image en één set resources voor alle demo-tenants; per
    # tenant valt er niets aan te zetten.
    if [ "$mode" = "shared" ]; then
        local k
        for k in host imageTag resources; do
            if [ "$(yq eval "$base.$k | type" "$file" 2>/dev/null)" != "!!null" ]; then
                log_error "$file: tenant.components.documentServer.$k geldt alleen voor mode: dedicated. De gedeelde demo-server wordt in charts/tenant-document-server/values-demo-office.yaml ingesteld."
                has_error=1
            fi
        done
        # De Application demo-office leest wopiHosts van `release`. Volgt
        # de tenant een andere revisie (wave 0: HEAD, environment accept:
        # release-accept), dan wijst zijn Nextcloud een promotie eerder naar
        # de demo-server dan zijn alias group er staat, en bij verwijderen
        # vertrouwt de server hem een promotie te lang. Dezelfde regel als
        # targetRevision in de ApplicationSets.
        local wave env
        wave=$(yq eval '.tenant.wave // "" | tostring' "$file" 2>/dev/null)
        env=$(yq eval '.tenant.environment // ""' "$file" 2>/dev/null)
        if [ "$wave" = "0" ] || [ "$env" = "accept" ]; then
            log_error "$file: tenant.components.documentServer.mode: shared kan alleen voor een tenant op \`release\` (niet wave 0, niet environment: accept). De gedeelde demo-server leest wopiHosts van \`release\`, dus deze tenant zou een promotie eerder of later live gaan dan zijn regel daar. Gebruik mode: dedicated."
            has_error=1
        fi
    fi

    local host
    host=$(yq eval "$base.host // \"\"" "$file" 2>/dev/null)
    if [ -n "$host" ] && ! [[ "$host" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
        log_error "$file: tenant.components.documentServer.host '$host' is geen geldige hostnaam (kleine letters, bv. office.gemeente.nl)."
        has_error=1
    fi

    local image_tag
    image_tag=$(yq eval "$base.imageTag // \"\"" "$file" 2>/dev/null)
    if [ -n "$image_tag" ] && ! [[ "$image_tag" =~ ^[0-9]+(\.[0-9]+){4}@sha256:[0-9a-f]{64}$ ]]; then
        log_error "$file: tenant.components.documentServer.imageTag '$image_tag' is geen vaste versie met digest. Gebruik de tag van collabora/code plus de digest van de manifest list, bv. 26.04.7.1.1@sha256:<64 hex>."
        has_error=1
    fi

    local type section q value
    type=$(yq eval "$base.resources | type" "$file" 2>/dev/null)
    if [ "$type" != "!!null" ]; then
        if [ "$type" != "!!map" ]; then
            log_error "$file: tenant.components.documentServer.resources moet een map zijn."
            has_error=1
        else
            check_allowed_keys "$file" "$base.resources" 'tenant.components.documentServer.resources' "${DOCUMENT_SERVER_RESOURCE_KEYS[@]}" || has_error=1
            for section in "${DOCUMENT_SERVER_RESOURCE_KEYS[@]}"; do
                type=$(yq eval "$base.resources.$section | type" "$file" 2>/dev/null)
                [ "$type" = "!!null" ] && continue
                if [ "$type" != "!!map" ]; then
                    log_error "$file: tenant.components.documentServer.resources.$section moet een map zijn."
                    has_error=1
                    continue
                fi
                check_allowed_keys "$file" "$base.resources.$section" "tenant.components.documentServer.resources.$section" "${DOCUMENT_SERVER_QUANTITY_KEYS[@]}" || has_error=1
                for q in "${DOCUMENT_SERVER_QUANTITY_KEYS[@]}"; do
                    value=$(yq eval "$base.resources.$section.\"$q\" // \"\"" "$file" 2>/dev/null)
                    [ -z "$value" ] && continue
                    case "$q" in
                        cpu)
                            if ! [[ "$value" =~ ^([1-9][0-9]*m|[0-9]+(\.[0-9]+)?)$ ]]; then
                                log_error "$file: tenant.components.documentServer.resources.$section.cpu '$value' moet in millicores of cores (bv. 500m of 2)."
                                has_error=1
                            fi
                            ;;
                        *)
                            if ! [[ "$value" =~ ^[1-9][0-9]*(Mi|Gi)$ ]]; then
                                log_error "$file: tenant.components.documentServer.resources.$section.$q '$value' moet in Mi of Gi (bv. 2Gi)."
                                has_error=1
                            fi
                            ;;
                    esac
                done
            done
        fi
    fi

    return $has_error
}

# Een office-host mag maar één Ingress hebben: niet de gedeelde demo-host,
# niet de Nextcloud-host van een tenant en niet de office-host van een andere
# tenant. Twee Ingresses voor één host voegt ingress-nginx samen, en
# cert-manager vecht dan om het certificaat. Vergeleken met alle
# tenantbestanden in values/tenants (VALIDATE_TENANT_DIR in de tests).
validate_document_server_host_collisions() {
    local file="$1" own name nc office other_name other_nc other_office has_error=0
    own="$(document_server_host_rows "$file")"
    IFS='|' read -r name nc office <<<"$own"
    [ -n "$office" ] || return 0

    if [ "$DOCUMENT_SERVER_FLEET_ROWS_DONE" -eq 0 ]; then
        local fleet=("$TENANT_DIR"/tenant-*.yaml)
        if [ -e "${fleet[0]}" ]; then
            DOCUMENT_SERVER_FLEET_ROWS="$(document_server_host_rows "${fleet[@]}")"
        fi
        DOCUMENT_SERVER_FLEET_ROWS_DONE=1
    fi

    if [ "$office" = "$DOCUMENT_SERVER_SHARED_HOST" ]; then
        log_error "$file: de office-host '$office' is die van de gedeelde demo-server. Kies een eigen host, of mode: shared voor een demo-tenant."
        has_error=1
    fi
    while IFS='|' read -r other_name other_nc other_office; do
        [ -n "$other_name" ] || continue
        if [ "$office" = "$other_nc" ]; then
            log_error "$file: de office-host '$office' is de Nextcloud-host van tenant '$other_name'. Kies een andere host."
            has_error=1
            break
        fi
        if [ "$other_name" != "$name" ] && [ "$office" = "$other_office" ]; then
            log_error "$file: de office-host '$office' is ook de office-host van tenant '$other_name'. Elke tenant met mode: dedicated heeft een eigen host."
            has_error=1
            break
        fi
    done <<<"$own
$DOCUMENT_SERVER_FLEET_ROWS"
    return $has_error
}

# Validate tenant.components.documentServer (Nextcloud Office, Collabora Online)
#
# Twee kanten lezen deze sleutel: de ApplicationSet
# nextcloud-tenant-document-server (de server zelf, de ConfigMap met de
# allowlist en de Ingress die het publieke WOPI-pad dichtzet) en
# nextcloud-tenants (de env voor de hook, die richdocuments instelt, en een
# trusted domain). Zie docs/DOCUMENT-SERVER.md.
validate_document_server() {
    local file="$1"
    local base='.tenant.components.documentServer'
    local has_error=0 rd_enabled=0

    if yq eval '.tenant.apps.enabled[]' "$file" 2>/dev/null | grep -qx 'richdocuments'; then
        rd_enabled=1
    fi

    if [ "$(yq eval '.tenant.apps.versions.richdocuments | type' "$file" 2>/dev/null)" != "!!null" ]; then
        log_error "$file: tenant.apps.versions.richdocuments: richdocuments komt uit de app store. Een pin haalt een release van ConductionNL/richdocuments, en die bestaat niet."
        has_error=1
    fi

    local components_type
    components_type=$(yq eval '.tenant.components | type' "$file" 2>/dev/null)
    if [ "$components_type" = "!!null" ]; then
        if [ $rd_enabled -eq 1 ]; then
            log_warning "$file: richdocuments staat in tenant.apps.enabled zonder tenant.components.documentServer. De app krijgt dan geen Collabora-server en geen instellingen."
        fi
        return $has_error
    fi
    if [ "$components_type" != "!!map" ]; then
        log_error "$file: tenant.components moet een map zijn, met per component een sleutel (bv. documentServer)."
        return 1
    fi
    check_allowed_keys "$file" '.tenant.components' 'tenant.components' "${COMPONENT_KEYS[@]}" || has_error=1

    if [ "$(yq eval "$base | type" "$file" 2>/dev/null)" = "!!null" ]; then
        if [ $rd_enabled -eq 1 ]; then
            log_warning "$file: richdocuments staat in tenant.apps.enabled zonder tenant.components.documentServer. De app krijgt dan geen Collabora-server en geen instellingen."
        fi
        return $has_error
    fi
    check_allowed_keys "$file" "$base" 'tenant.components.documentServer' "${DOCUMENT_SERVER_KEYS[@]}" || has_error=1

    # De selector van de ApplicationSet matcht de string "true"; `yes` of
    # `"true"` gedraagt zich anders dan het leest.
    local enabled_type enabled
    enabled_type=$(yq eval "$base.enabled | type" "$file" 2>/dev/null)
    enabled=$(yq eval "$base.enabled" "$file" 2>/dev/null)
    if [ "$enabled_type" != "!!bool" ]; then
        log_error "$file: tenant.components.documentServer.enabled moet true of false zijn (een YAML-boolean, zonder aanhalingstekens), niet '$enabled'."
        return 1
    fi

    validate_document_server_fields "$file" || has_error=1

    if [ "$enabled" = "false" ]; then
        if [ $rd_enabled -eq 1 ]; then
            log_warning "$file: tenant.components.documentServer staat uit, maar richdocuments staat nog in tenant.apps.enabled. De hook haalt de instellingen weg; de app blijft aan zonder server. Haal hem uit de lijst, dan zet de hook hem uit (docs/DOCUMENT-SERVER.md, \"Uitzetten\")."
        fi
        return $has_error
    fi

    local mode
    mode=$(yq eval "$base.mode // \"\"" "$file" 2>/dev/null)
    if [ -z "$mode" ]; then
        log_error "$file: tenant.components.documentServer.mode is ''. Kies expliciet: ${DOCUMENT_SERVER_MODES[*]}."
        has_error=1
    fi

    if [ $rd_enabled -eq 0 ]; then
        log_error "$file: tenant.components.documentServer staat aan, maar richdocuments staat niet in tenant.apps.enabled. Zonder de app gebruikt Nextcloud de server niet."
        has_error=1
    fi
    if yq eval '.tenant.apps.enabled[]' "$file" 2>/dev/null | grep -qx 'eurooffice'; then
        log_error "$file: eurooffice staat in tenant.apps.enabled naast tenant.components.documentServer. Nextcloud Office is hier Collabora (richdocuments); twee office-apps openen dezelfde bestandstypen."
        has_error=1
    fi

    # De chart zet het publieke WOPI-pad alleen op de Ingress dicht. Een
    # tenant achter de Gateway API-route (tenant-httproute) zou het open laten.
    if [ "$(yq eval '.tenant.gateway.nextcloud // false' "$file" 2>/dev/null)" = "true" ]; then
        log_error "$file: tenant.components.documentServer en tenant.gateway.nextcloud samen: het publieke WOPI-pad wordt alleen op de Ingress dichtgezet, niet op de Gateway API-route."
        has_error=1
    fi

    # De WOPI-Ingress zet het pad dicht met een Service zonder endpoints. Dat
    # is alleen getest op ingress-nginx (503). Traefik slaat zo'n backend over
    # (zonder allowEmptyServices), en dan valt het pad door naar Nextcloud.
    # De ApplicationSet geeft ingress.className door; de chart weigert ook.
    local ingress_class
    ingress_class=$(yq eval '.ingress.className // ""' "$file" 2>/dev/null)
    if [ -n "$ingress_class" ] && [ "$ingress_class" != "nginx" ]; then
        log_error "$file: ingress.className '$ingress_class' samen met tenant.components.documentServer: de WOPI-Ingress zet het publieke WOPI-pad alleen op ingress-nginx dicht. Op een andere controller (bv. Traefik, die een backend zonder endpoints overslaat) staat het pad open. Alleen nginx, tot er een geteste deny voor die controller is (docs/DOCUMENT-SERVER.md, \"Het publieke WOPI-pad\")."
        has_error=1
    fi

    # Zonder image.tag geldt de vloot-default uit values/common.yaml. Argo
    # legt daar nog values/env/<omgeving>.yaml, values/db/<type>.yaml en de
    # canary-overrides tussen; die zetten nu geen image.tag. Gaat een van die
    # lagen dat wel doen, dan moet hij hier mee.
    local tag major
    tag=$(yq eval '.image.tag // ""' "$file" 2>/dev/null)
    [ -z "$tag" ] && tag=$(yq eval '.image.tag // ""' "${REPO_ROOT}/values/common.yaml" 2>/dev/null)
    major="${tag%%.*}"
    if ! [[ "$major" =~ ^[0-9]+$ ]] || [ "$major" -lt "$DOCUMENT_SERVER_NC_MIN" ] || [ "$major" -gt "$DOCUMENT_SERVER_NC_MAX" ]; then
        log_error "$file: tenant.components.documentServer vraagt Nextcloud ${DOCUMENT_SERVER_NC_MIN} t/m ${DOCUMENT_SERVER_NC_MAX} (daarvoor heeft richdocuments een release in de app store), maar image.tag is '${tag:-niet te lezen}'."
        has_error=1
    fi

    if [ "$mode" = "dedicated" ]; then
        # office.<eigen domein> vraagt een DNS-record en een CAA-record dat
        # Let's Encrypt toelaat bij de klant; dat moet een bewuste keuze zijn.
        local nc_host
        nc_host="$(document_server_host_rows "$file" | cut -d'|' -f2)"
        if [[ "$nc_host" != *.commonground.nu ]] && [ -z "$(yq eval "$base.host // \"\"" "$file" 2>/dev/null)" ]; then
            log_error "$file: de tenant draait op een eigen domein ('$nc_host'). Geef tenant.components.documentServer.host expliciet: die host heeft een DNS-record en een CAA-record voor Let's Encrypt nodig bij de eigenaar van het domein."
            has_error=1
        fi
        validate_document_server_host_collisions "$file" || has_error=1
    fi

    return $has_error
}

# Check for potential secrets in file content
check_for_secrets() {
    local file="$1"
    local has_warning=0
    
    # Patterns that might indicate secrets
    local patterns=(
        "password.*:"
        "secret.*:"
        "apikey.*:"
        "api_key.*:"
        "access_key.*:"
        "secret_key.*:"
        "token.*:"
    )
    
    for pattern in "${patterns[@]}"; do
        # Check if pattern exists with a value (not just a reference)
        if grep -iE "^\s*${pattern}\s*['\"]?[^{}$]" "$file" | grep -v "secretKeyRef" | grep -v "secretName" | grep -qv "Key:" ; then
            log_warning "$file: Potential hardcoded secret detected (pattern: $pattern)"
            has_warning=1
        fi
    done
    
    return $has_warning
}

# Validate a single tenant file
validate_tenant_file() {
    local file="$1"
    local filename
    filename=$(basename "$file")
    
    echo "Validating: $filename"
    
    # Check file naming convention
    if ! [[ "$filename" =~ ^tenant-[a-z][a-z0-9-]*\.yaml$ ]]; then
        log_warning "$file: Filename should match pattern 'tenant-<name>.yaml'"
    fi
    
    # Run all validations
    local file_errors=0
    
    validate_yaml_syntax "$file" || ((file_errors++))
    validate_required_fields "$file" || ((file_errors++))
    validate_no_disallowed_fields "$file" || ((file_errors++))
    validate_tenant_reserved_top_level_keys "$file" || file_errors=$((file_errors + 1))
    validate_tenant_name "$file" || ((file_errors++))
    validate_tenant_name_convention "$file" || ((file_errors++))
    validate_namespace_convention "$file" || ((file_errors++))
    validate_environment "$file" || ((file_errors++))
    validate_db_type "$file" || ((file_errors++))
    validate_apps_enabled "$file" || ((file_errors++))
    validate_app_versions_format "$file" || ((file_errors++))
    validate_app_versions_enabled "$file" || ((file_errors++))
    validate_chart_version_format "$file" || ((file_errors++))
    validate_hostname "$file" || ((file_errors++))
    validate_hostname_convention "$file" || ((file_errors++))
    validate_wave "$file" || ((file_errors++))
    validate_bucket "$file" || ((file_errors++))
    validate_frontend_image "$file" || ((file_errors++))
    validate_frontend_keys "$file" || ((file_errors++))
    validate_frontend_branding "$file" || ((file_errors++))
    validate_demo_rebuild "$file" || file_errors=$((file_errors + 1))
    validate_ingress_shape "$file" || ((file_errors++))
    validate_document_server "$file" || ((file_errors++))
    check_for_secrets "$file" || true  # Warnings only
    
    if [ $file_errors -eq 0 ]; then
        log_success "$filename passed all validations"
    fi
    
    return $file_errors
}

# Main
main() {
    check_dependencies
    
    local files=()
    
    if [ $# -gt 0 ]; then
        files=("$@")
    else
        # Find all tenant files
        while IFS= read -r -d '' file; do
            files+=("$file")
        done < <(find "$TENANT_DIR" -name "tenant-*.yaml" -print0 2>/dev/null)
        # Geen submappen en geen symlinks in de tenantmap, net als bij de
        # promotie (check-tenant-params.sh --commit).
        run_tenant_params_check "$TENANT_DIR" --dir "$TENANT_DIR" || true
    fi
    
    if [ ${#files[@]} -eq 0 ]; then
        echo "No tenant files found in $TENANT_DIR"
        exit 0
    fi
    
    echo "=========================================="
    echo "Validating ${#files[@]} tenant file(s)"
    echo "=========================================="
    echo ""
    
    for file in "${files[@]}"; do
        # `|| true`: validate_tenant_file geeft het aantal fouten terug, en een
        # kale aanroep zou met `set -e` de lus afbreken bij het eerste bestand
        # met een fout — de rest van de vloot bleef dan ongevalideerd en de
        # samenvatting verscheen nooit. De telling loopt via de globale ERRORS.
        validate_tenant_file "$file" || true
        echo ""
    done

    # Fouten tellen via log_error in ERRORS; de exitstatus is hier geen crash.
    validate_demo_rebuild_allowlist || true

    # Check shared values files for canary-only settings (guardrail)
    if command -v conftest &>/dev/null; then
        echo "=========================================="
        echo "Shared Values Guardrails (conftest)"
        echo "=========================================="
        local shared_files=()
        for f in \
            "${REPO_ROOT}/values/common.yaml" \
            "${REPO_ROOT}/values/env/prod.yaml" \
            "${REPO_ROOT}/values/env/accept.yaml"; do
            [ -f "$f" ] && shared_files+=("$f")
        done
        if [ ${#shared_files[@]} -gt 0 ]; then
            if conftest test "${shared_files[@]}" \
                --policy "${REPO_ROOT}/policy/" \
                --namespace values 2>&1; then
                log_success "Shared values guardrails passed"
            else
                log_error "Shared values guardrails FAILED — dangerous settings found in shared files"
            fi
        fi
        echo ""
    else
        echo -e "${YELLOW}⚠${NC}  conftest not installed — skipping shared values guardrails (install: https://www.conftest.dev)"
    fi
    
    echo "=========================================="
    echo "Validation Summary"
    echo "=========================================="
    echo "Files validated: ${#files[@]}"
    echo "Errors: $ERRORS"
    echo "Warnings: $WARNINGS"
    
    if [ $ERRORS -gt 0 ]; then
        echo ""
        echo -e "${RED}FAILED: $ERRORS error(s) found${NC}"
        exit 1
    elif [ $WARNINGS -gt 0 ]; then
        echo ""
        echo -e "${YELLOW}PASSED with warnings${NC}"
        exit 0
    else
        echo ""
        echo -e "${GREEN}PASSED: All validations successful${NC}"
        exit 0
    fi
}

main "$@"

