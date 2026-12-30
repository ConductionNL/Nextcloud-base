#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# check-tenant-params.sh: weigert in tenantbestanden wat in een matrix van een
# ApplicationSet een param van een ander kind kan overschrijven.
#
# Een ApplicationSet die tenantbestanden in een matrix met een andere generator
# combineert, voegt de params van beide kinderen samen met mergo (WithOverride;
# geneste maps worden diep samengevoegd). Elke top-level sleutel van het
# tenantbestand is zo'n param. Heet hij als een param van een
# clusters-generator (`metadata`, `name`, `nameNormalized`, `server`,
# `project`, `values`) of van de lijst van demo-tenants (`demoTenant`,
# `reason`, de padparams `path` en `allowlist`), dan kan hij die overschrijven
# of aanvullen. Een adres dat in een annotatie op de cluster-Secret hoort, kan
# dan alsnog uit git komen. Daarom weigeren we die sleutels in elk
# tenantbestand, ook als geen ApplicationSet ze vandaag leest.
#
# Eén definitie, twee plekken: validate-values.sh roept dit script aan op de
# PR, en promote-tenant-changes.yaml en scheduled-merge.yaml draaien het vlak
# voor elke push naar `release` en `release-accept` op de commit die ze
# promoveren. De check op de PR is te omzeilen (bypass bij een merge); de
# promotie niet.
#
# Faalt dicht: kan yq of git iets niet lezen, dan is dat een fout. Alleen yq en
# git, geen helm.
#
# Writes: read-only (alleen een eigen mktemp-map bij --commit)
# Idempotent: ja
# Requires: bash, yq (v4, met de operator `kind`), git (alleen bij --commit)
#
# Usage:
#   ./check-tenant-params.sh <tenantbestand>...   # losse bestanden
#   ./check-tenant-params.sh --commit <sha>       # alle tenantbestanden op die commit
#
# Uitvoer: per fout één regel `ERROR: <bestand>: <melding>` op stderr.
# Exitstatus 0 als alles goed is, 1 bij een fout, 2 bij verkeerd gebruik.

set -euo pipefail

readonly PLATFORM_DIR="nextcloud-platform"
readonly TENANT_DIR_IN_GIT="${PLATFORM_DIR}/values/tenants"

TENANT_RESERVED_TOP_LEVEL_KEYS=(metadata name nameNormalized server project values demoTenant reason path allowlist)

ERRORS=0
err() {
    echo "ERROR: $1" >&2
    ERRORS=$((ERRORS + 1))
}

# check_tenant_file <pad> <naam in de meldingen>
#
# De keys komen na explode(.), zodat een merge key (`<<: *anker`) niets kan
# verbergen, uit elk document en uit elke map in een lijst: de git-generator
# leest een lijst als een rij param-sets. Ook zonder explode(.), en een merge key
# zelf (`<<`) op dat niveau is geweigerd: yq laat bij explode(.) een merge key
# met een inline map (`<<: {metadata: ...}`) vallen, terwijl een YAML-parser als
# die van Argo hem wel samenvoegt. De niveaus kiezen we op soort (kind), niet op
# tag: een tag op de root-map (`--- !x`) verandert de tag, maar Argo (go-yaml)
# leest de map toch. Een tag buiten de kern-tags (`!!map`, `!!str` enzovoort)
# weigeren we ook, in het hele bestand.
check_tenant_file() {
    local path="$1" label="$2" keys raw_keys custom_tags key reserved
    local levels='(select(kind == "map"), (select(kind == "seq") | .[] | select(kind == "map"))) | keys | .[]'
    if ! keys="$(yq eval "explode(.) | $levels" "$path" 2>/dev/null)" \
        || ! raw_keys="$(yq eval "$levels" "$path" 2>/dev/null)" \
        || ! custom_tags="$(yq eval '.. | tag | select(test("^!!") | not)' "$path" 2>/dev/null | sort -u)"; then
        err "$label: kan de sleutels niet lezen (yq kan het bestand niet lezen), dus is niet uit te sluiten dat er een gereserveerde top-level sleutel in staat."
        return 0
    fi
    while IFS= read -r key; do
        if [ -n "$key" ]; then
            err "$label: tag \`$key\` is niet toegestaan, alleen de kern-tags van YAML (\`!!map\`, \`!!str\` enzovoort). yq en Argo lezen een eigen tag niet gelijk, dus kan hij een gereserveerde sleutel verbergen."
        fi
    done <<<"$custom_tags"
    while IFS= read -r key; do
        if [ "$key" = "<<" ]; then
            err "$label: een merge key (\`<<\`) op het hoogste niveau is niet toegestaan. yq en Argo lezen hem niet altijd gelijk, dus kan hij een gereserveerde sleutel verbergen. Zet tenantinstellingen onder \`tenant:\`."
        fi
        for reserved in "${TENANT_RESERVED_TOP_LEVEL_KEYS[@]}"; do
            if [ "$key" = "$reserved" ]; then
                err "$label: sleutel \`$key\` op het hoogste niveau is niet toegestaan. Een ApplicationSet voegt het tenantbestand samen met de params van de cluster-Secret en andere generators, en deze sleutel kan die overschrijven (bijvoorbeeld de annotaties met adressen). Zet tenantinstellingen onder \`tenant:\`."
            fi
        done
    done < <(printf '%s\n%s\n' "$keys" "$raw_keys" | sort -u)
}

# check_commit <sha>: elk tenantbestand onder values/tenants/ op die commit,
# gelezen uit git en niet uit de werkboom. Geen enkel tenantbestand vinden is
# een fout: dan klopt het pad of de commit niet.
check_commit() {
    local sha="$1" work path n=0
    if ! git rev-parse --verify --quiet "${sha}^{commit}" >/dev/null; then
        err "$sha: geen commit in deze repo."
        return 0
    fi
    work="$(mktemp -d)"
    # shellcheck disable=SC2064 # het pad staat nu vast
    trap "rm -rf '$work'" EXIT
    local listing
    if ! listing="$(git ls-tree -r --name-only --full-tree "$sha" -- "$TENANT_DIR_IN_GIT/")"; then
        err "$sha: kan $TENANT_DIR_IN_GIT/ niet lezen."
        return 0
    fi
    while IFS= read -r path; do
        case "${path##*/}" in
            tenant-*.yaml) ;;
            *) continue ;;
        esac
        n=$((n + 1))
        if ! git show "${sha}:${path}" >"$work/$n.yaml" 2>/dev/null; then
            err "$sha:$path: kan het bestand niet uit git lezen."
            continue
        fi
        check_tenant_file "$work/$n.yaml" "$sha:$path"
    done <<<"$listing"
    if [ "$n" -eq 0 ]; then
        err "$sha: geen tenantbestanden onder $TENANT_DIR_IN_GIT/."
    fi
}

usage() {
    echo "Usage: $0 <tenantbestand>... | --commit <sha>" >&2
    exit 2
}

[ $# -gt 0 ] || usage
command -v yq >/dev/null 2>&1 || { err "yq ontbreekt."; exit 1; }

if [ "$1" = "--commit" ]; then
    [ $# -eq 2 ] || usage
    check_commit "$2"
else
    for f in "$@"; do
        if [ ! -r "$f" ]; then
            err "$f: bestand bestaat niet of is niet leesbaar."
            continue
        fi
        check_tenant_file "$f" "$f"
    done
fi

if [ "$ERRORS" -gt 0 ]; then
    exit 1
fi
echo "check-tenant-params: OK"
