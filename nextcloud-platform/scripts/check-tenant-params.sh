#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# check-tenant-params.sh: weigert in tenantbestanden en in de lijst van
# demo-tenants wat in een matrix van een ApplicationSet een param van een ander
# kind kan overschrijven.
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
#   ./check-tenant-params.sh --allowlist <lijst>  # de lijst van demo-tenants
#   ./check-tenant-params.sh --commit <sha>       # alle tenantbestanden en de lijst op die commit
#
# Uitvoer: per fout één regel `ERROR: <bestand>: <melding>` op stderr.
# Exitstatus 0 als alles goed is, 1 bij een fout, 2 bij verkeerd gebruik.

set -euo pipefail

readonly PLATFORM_DIR="nextcloud-platform"
readonly TENANT_DIR_IN_GIT="${PLATFORM_DIR}/values/tenants"
readonly ALLOWLIST_IN_GIT="${PLATFORM_DIR}/values/demo-rebuild-tenants.yaml"

TENANT_RESERVED_TOP_LEVEL_KEYS=(metadata name nameNormalized server project values demoTenant reason path allowlist)
TENANT_ALLOWED_TAGS=('!!map' '!!seq' '!!str' '!!int' '!!float' '!!bool' '!!null' '!!merge')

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
# leest de map toch. Een tag buiten een korte lijst (TENANT_ALLOWED_TAGS)
# weigeren we ook, in het hele bestand en op sleutels net zo goed als op
# waarden: go-yaml decodeert bijvoorbeeld een `!!binary`-sleutel naar de tekst
# erachter, zodat `!!binary bWV0YWRhdGE=` voor Argo `metadata` is en voor yq niet.
check_tenant_file() {
    local path="$1" label="$2" keys raw_keys tags tag key reserved
    local levels='(select(kind == "map"), (select(kind == "seq") | .[] | select(kind == "map"))) | keys | .[]'
    if ! keys="$(yq eval "explode(.) | $levels" "$path" 2>/dev/null)" \
        || ! raw_keys="$(yq eval "$levels" "$path" 2>/dev/null)" \
        || ! tags="$(yq eval '(.. | tag), (.. | select(kind == "map") | keys | .[] | tag)' "$path" 2>/dev/null | sort -u)"; then
        err "$label: kan de sleutels niet lezen (yq kan het bestand niet lezen), dus is niet uit te sluiten dat er een gereserveerde top-level sleutel in staat."
        return 0
    fi
    while IFS= read -r tag; do
        case " ${TENANT_ALLOWED_TAGS[*]} " in
            *" $tag "*) ;;
            *)
                err "$label: tag \`$tag\` is niet toegestaan, alleen ${TENANT_ALLOWED_TAGS[*]}. yq en Argo lezen andere tags niet gelijk, dus kan zo'n tag een gereserveerde sleutel verbergen."
                ;;
        esac
    done <<<"$tags"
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

# check_allowlist <pad> <naam in de meldingen>: de lijst van demo-tenants. Hij
# moet leesbare YAML zijn en een lijst van maps met alleen demoTenant en
# reason; elke demoTenant is een tenantnaam als string (hij komt letterlijk in
# het globpad van de git-generator), staat er één keer op en heeft een
# niet-lege reason. Een element is, net als het tenantbestand, een param-set
# van het eerste kind van de matrix en wint dus van de cluster-Secret.
check_allowlist() {
    local list="$1" label="$2"
    local kind n i item_type item_keys item_key tenant tenant_type reason_type reason_len names=""
    if ! kind="$(yq eval 'type' "$list" 2>&1)"; then
        err "$label: geen geldige YAML: $kind"
        return 0
    fi
    if [ "$kind" != "!!seq" ]; then
        err "$label: moet een lijst zijn (\`- demoTenant: <tenant>\` met \`reason\`, of \`[]\`), maar is $kind."
        return 0
    fi
    n="$(yq eval 'length' "$list")"
    for i in $(seq 0 $((n - 1))); do
        item_type="$(yq eval ".[$i] | type" "$list")"
        if [ "$item_type" != "!!map" ]; then
            err "$label: element $((i + 1)) moet een map zijn met demoTenant en reason, maar is $item_type."
            continue
        fi
        # Alleen demoTenant en reason. De binnenste matrix is het eerste kind en
        # wint; elke andere sleutel van een element (`metadata`, `tenant`)
        # overschrijft het tenantbestand en de cluster-Secret. De sleutels na
        # explode(.), zodat een merge key naar een anker niets verbergt, en
        # zonder, zodat een merge key zelf (`<<`) ook geweigerd is: yq laat
        # bij explode(.) een merge key met een inline map vallen, terwijl een
        # YAML-parser als die van Argo hem wel samenvoegt.
        if ! item_keys="$(yq eval "(.[$i] | keys | .[]), (explode(.) | .[$i] | keys | .[])" "$list" 2>/dev/null | sort -u)"; then
            err "$label: element $((i + 1)): kan de sleutels niet lezen."
            continue
        fi
        while IFS= read -r item_key; do
            case "$item_key" in
                demoTenant | reason | "") ;;
                *)
                    err "$label: element $((i + 1)): sleutel \`$item_key\` is niet toegestaan, alleen demoTenant en reason. Een andere sleutel overschrijft in de matrix het tenantbestand en de cluster-Secret."
                            ;;
            esac
        done <<<"$item_keys"
        tenant_type="$(yq eval ".[$i].demoTenant | type" "$list")"
        # De ruwe waarde voor de melding: `//` zou ook `false` vervangen. Een
        # ontbrekende sleutel geeft `null`.
        tenant="$(yq eval ".[$i].demoTenant" "$list")"
        if [ "$tenant_type" != "!!str" ] || ! [[ "$tenant" =~ ^[a-z][a-z0-9-]*$ ]]; then
            err "$label: element $((i + 1)): demoTenant moet een tenantnaam zijn (kleine letters, cijfers, streepjes), niet: $tenant ($tenant_type)."
        else
            names+="$tenant"$'\n'
        fi
        reason_type="$(yq eval ".[$i].reason | type" "$list")"
        reason_len=0
        [ "$reason_type" = "!!str" ] && reason_len="$(yq eval ".[$i].reason | trim | length" "$list")"
        if [ "$reason_len" -eq 0 ]; then
            err "$label: element $((i + 1)) ($tenant): reason ontbreekt of is leeg. Zet erbij waarom dit een publieke demo zonder echte gegevens is."
        fi
    done
    local dup
    dup="$(printf '%s' "$names" | sort | uniq -d)"
    if [ -n "$dup" ]; then
        err "$label: demoTenant staat dubbel op de lijst: $(echo "$dup" | tr '\n' ' ')"
    fi
}

# check_commit <sha>: elk tenantbestand onder values/tenants/ en de lijst van
# demo-tenants op die commit, gelezen uit git en niet uit de werkboom. Geen enkel tenantbestand vinden is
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
    local listing meta mode rel
    if ! listing="$(git ls-tree -r --full-tree "$sha" -- "$TENANT_DIR_IN_GIT/")"; then
        err "$sha: kan $TENANT_DIR_IN_GIT/ niet lezen."
        return 0
    fi
    # Geen submappen: de git-generator leest `tenants/tenant-*.yaml` met
    # legacy globbing, waarin `*` over `/` heen loopt, zodat ook
    # `tenants/tenant-x/values.yaml` een tenantbestand is. Elke submap weigeren
    # is eenvoudiger en geldt voor beide manieren van globben. Alleen gewone
    # bestanden (100644, 100755): een symlink leest git als het pad waar hij
    # naar wijst, Argo als de inhoud daarvan.
    while IFS=$'\t' read -r meta path; do
        [ -n "$path" ] || continue
        mode="${meta%% *}"
        rel="${path#"$TENANT_DIR_IN_GIT"/}"
        if [[ "$rel" == */* ]]; then
            err "$sha:$path: een submap onder $TENANT_DIR_IN_GIT/ is niet toegestaan. Argo leest \`tenant-*.yaml\` ook in submappen; zet tenantbestanden direct in $TENANT_DIR_IN_GIT/."
            continue
        fi
        case "$rel" in
            tenant-*.yaml) ;;
            *) continue ;;
        esac
        n=$((n + 1))
        if [ "$mode" != 100644 ] && [ "$mode" != 100755 ]; then
            err "$sha:$path: geen gewoon bestand (mode $mode, bijvoorbeeld een symlink). Git en Argo lezen dat niet gelijk; zet de inhoud zelf in het tenantbestand."
            continue
        fi
        if ! git show "${sha}:${path}" >"$work/$n.yaml" 2>/dev/null; then
            err "$sha:$path: kan het bestand niet uit git lezen."
            continue
        fi
        check_tenant_file "$work/$n.yaml" "$sha:$path"
    done <<<"$listing"
    if [ "$n" -eq 0 ]; then
        err "$sha: geen tenantbestanden onder $TENANT_DIR_IN_GIT/."
    fi
    # De lijst van demo-tenants is optioneel: zonder lijst maakt de
    # ApplicationSet van de herbouw niets.
    if git cat-file -e "${sha}:${ALLOWLIST_IN_GIT}" 2>/dev/null; then
        mode="$(git ls-tree --full-tree "$sha" -- "$ALLOWLIST_IN_GIT" | cut -d' ' -f1)"
        if [ "$mode" != 100644 ] && [ "$mode" != 100755 ]; then
            err "$sha:$ALLOWLIST_IN_GIT: geen gewoon bestand (mode $mode, bijvoorbeeld een symlink). Git en Argo lezen dat niet gelijk; zet de lijst zelf in dit bestand."
        elif git show "${sha}:${ALLOWLIST_IN_GIT}" >"$work/allowlist.yaml" 2>/dev/null; then
            check_allowlist "$work/allowlist.yaml" "$sha:$ALLOWLIST_IN_GIT"
        else
            err "$sha:$ALLOWLIST_IN_GIT: kan het bestand niet uit git lezen."
        fi
    fi
}

# check_dir <map>: de tenantmap in de werkboom (validate-values.sh zonder
# argumenten). Dezelfde regels als bij --commit: geen submappen en geen
# symlinks.
check_dir() {
    local dir="$1" entry
    if [ ! -d "$dir" ]; then
        err "$dir: geen map."
        return 0
    fi
    while IFS= read -r -d '' entry; do
        err "$entry: een submap onder de tenantmap is niet toegestaan. Argo leest \`tenant-*.yaml\` ook in submappen; zet tenantbestanden direct in de tenantmap."
    done < <(find "$dir" -mindepth 1 -type d -print0)
    while IFS= read -r -d '' entry; do
        err "$entry: een symlink in de tenantmap is niet toegestaan. Git en Argo lezen hem niet gelijk; zet de inhoud zelf in het tenantbestand."
    done < <(find "$dir" -mindepth 1 -type l -print0)
}

# --dir <map> controleert de tenantmap zelf (submappen, symlinks).
usage() {
    echo "Usage: $0 <tenantbestand>... | --allowlist <lijst> | --commit <sha>" >&2
    exit 2
}

[ $# -gt 0 ] || usage
command -v yq >/dev/null 2>&1 || { err "yq ontbreekt."; exit 1; }

if [ "$1" = "--dir" ]; then
    [ $# -eq 2 ] || usage
    check_dir "$2"
elif [ "$1" = "--commit" ]; then
    [ $# -eq 2 ] || usage
    check_commit "$2"
elif [ "$1" = "--allowlist" ]; then
    [ $# -eq 2 ] || usage
    if [ -L "$2" ]; then
        err "$2: een symlink als lijst van demo-tenants is niet toegestaan. Zet de lijst zelf in dit bestand."
    elif [ -r "$2" ]; then
        check_allowlist "$2" "$2"
    else
        err "$2: bestand bestaat niet of is niet leesbaar."
    fi
else
    for f in "$@"; do
        if [ -L "$f" ]; then
            err "$f: een symlink als tenantbestand is niet toegestaan. Zet de inhoud zelf in het tenantbestand."
            continue
        fi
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
