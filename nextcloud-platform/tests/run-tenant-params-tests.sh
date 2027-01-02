#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/run-tenant-params-tests.sh: tests voor
# check-tenant-params.sh en voor de plek waar de promotie-workflows hem
# aanroepen.
#
# Drie delen:
#
#   bestanden  het script op losse tenantbestanden: elke gereserveerde
#              sleutel, een merge key, een eigen tag, een onleesbaar bestand.
#   commit     --commit <sha> in een eigen git-repo: leest de commit, niet de
#              werkboom, en faalt dicht zonder tenantbestanden of commit.
#   workflows  het stuk shell uit promote-tenant-changes.yaml en
#              scheduled-merge.yaml dat de check doet, letterlijk uit de YAML
#              gehaald en gedraaid met een nep-`git push`, `gh` en `escalate`:
#              een geweigerde commit geeft geen push en wel een issue.
#
# Wat dit niet bewijst: dat de workflows op GitHub zo lopen (runner, yq-versie,
# rechten om een issue te openen). Dat laat alleen een echte run zien.
#
# Writes: alleen in een eigen mktemp-map
# Idempotent: ja
# Requires: bash, yq (v4), git
#
# Usage:
#   ./run-tenant-params-tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
readonly REPO_ROOT
readonly CHECK="${REPO_ROOT}/nextcloud-platform/scripts/check-tenant-params.sh"
readonly BASE="${SCRIPT_DIR}/cases/tenant-baseline-geen-frontend.yaml"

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

for tool in yq git; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool ontbreekt" >&2; exit 1; }
done

start() { CASE="$1"; CASE_OK=1; }
check() { # <omschrijving> <commando...>
    local what="$1"; shift
    if "$@"; then :; else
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

# run_check <args...>: uitvoer in $WORK/out, exitstatus in $WORK/rc
run_check() {
    local rc=0
    bash "$CHECK" "$@" >"$WORK/out" 2>&1 || rc=$?
    echo "$rc" >"$WORK/rc"
}
rc_is() { test "$(cat "$WORK/rc")" = "$1"; }
says() { grep -qF -- "$1" "$WORK/out"; }
errors_are() { test "$(grep -c '^ERROR: ' "$WORK/out" || true)" = "$1"; }

with_base() { # <uitvoerbestand> <extra YAML>: het baseline-tenantbestand plus extra regels
    { cat "$BASE"; printf '%s' "$2"; } >"$1"
}

# ---------------------------------------------------------------------------
# Deel 1: losse bestanden
# ---------------------------------------------------------------------------

start "bestanden: een tenantbestand met alleen tenant: komt erdoor"
run_check "$BASE"
check "exit 0" rc_is 0
check "geen fouten" errors_are 0
finish

start "bestanden: elke gereserveerde sleutel is geweigerd, met precies één fout"
for key in metadata name nameNormalized server project values demoTenant reason path allowlist; do
    with_base "$WORK/t.yaml" "$key: x"$'\n'
    run_check "$WORK/t.yaml"
    check "$key: exit 1" rc_is 1
    # shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
    check "$key: melding" says "sleutel \`$key\` op het hoogste niveau is niet toegestaan"
    check "$key: één fout" errors_are 1
done
finish

start "bestanden: verstopt via een merge key, een tweede document of een lijst"
with_base "$WORK/anker.yaml" $'x-anker: &a\n  metadata:\n    annotations: {}\n<<: *a\n'
run_check "$WORK/anker.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "merge key naar een anker" says 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
with_base "$WORK/inline.yaml" $'<<: {metadata: {annotations: {}}}\n'
run_check "$WORK/inline.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "merge key met een inline map" says 'een merge key (`<<`) op het hoogste niveau is niet toegestaan'
with_base "$WORK/document.yaml" $'---\nmetadata:\n  annotations: {}\n'
run_check "$WORK/document.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "tweede document" says 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
printf -- '- metadata:\n    annotations: {}\n' >"$WORK/lijst.yaml"
run_check "$WORK/lijst.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "lijst" says 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
finish

start "bestanden: een eigen tag op de root-map verbergt niets"
{ printf -- '--- !x\n'; cat "$BASE"; printf 'metadata:\n  annotations:\n    k: v\n'; } >"$WORK/tag.yaml"
run_check "$WORK/tag.yaml"
check "exit 1" rc_is 1
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "metadata gevonden ondanks de tag" says 'sleutel `metadata` op het hoogste niveau is niet toegestaan'
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "de tag zelf geweigerd" says 'tag `!x` is niet toegestaan'
with_base "$WORK/tag-diep.yaml" $'  wave: !geheim "0"\n'
run_check "$WORK/tag-diep.yaml"
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "ook een eigen tag dieper in het bestand" says 'tag `!geheim` is niet toegestaan'
finish

start "bestanden: faalt dicht"
{ cat "$BASE"; printf 'x-anker: &a tekst\n<<: *a\n'; } >"$WORK/onleesbaar.yaml"
run_check "$WORK/onleesbaar.yaml"
check "yq faalt: exit 1" rc_is 1
check "yq faalt: melding" says 'kan de sleutels niet lezen (yq kan het bestand niet lezen)'
run_check "$WORK/bestaat-niet.yaml"
check "bestand ontbreekt: exit 1" rc_is 1
run_check "$BASE" "$WORK/tag.yaml"
check "één fout bestand tussen goede: exit 1" rc_is 1
run_check
check "zonder argumenten: exit 2" rc_is 2
finish

start "bestanden: tags op sleutels en waarden, alleen een korte lijst mag"
# go-yaml decodeert een !!binary-sleutel naar de tekst erachter: voor Argo is
# dit `metadata`, voor yq `bWV0YWRhdGE=`.
with_base "$WORK/binary.yaml" $'!!binary bWV0YWRhdGE=: {annotations: {nextcloud.platform/apiserver-cidrs: "192.0.2.1/32"}}\n'
run_check "$WORK/binary.yaml"
check "binary-sleutel: exit 1" rc_is 1
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "binary-sleutel: melding" says 'tag `!!binary` is niet toegestaan'
for t in omap set timestamp; do
    case "$t" in
        omap) v='!!omap [{a: 1}]' ;;
        set) v='!!set {a}' ;;
        timestamp) v='!!timestamp 2001-12-14' ;;
    esac
    with_base "$WORK/tag-$t.yaml" "x-$t: $v"$'\n'
    run_check "$WORK/tag-$t.yaml"
    check "!!$t: exit 1" rc_is 1
    # shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
    check "!!$t: melding" says "tag \`!!$t\` is niet toegestaan"
done
with_base "$WORK/tag-kern.yaml" $'x-kern: {a: !!str b, c: !!int 1, d: !!float 1.5, e: !!bool true, f: !!null null, g: !!seq [1]}\n'
run_check "$WORK/tag-kern.yaml"
check "de kern-tags mogen: exit 0" rc_is 0
finish

start "bestanden en map: geen symlinks en geen submappen"
D="$WORK/tenants"
mkdir -p "$D" "$WORK/elders"
cp "$BASE" "$D/tenant-a-accept.yaml"
run_check --dir "$D"
check "schone map: exit 0" rc_is 0
{ cat "$BASE"; printf 'metadata:\n  annotations: {}\n'; } >"$WORK/elders/doel.yaml"
ln -s ../elders/doel.yaml "$D/tenant-link-accept.yaml"
run_check "$D/tenant-link-accept.yaml"
check "symlink als bestand: exit 1" rc_is 1
check "symlink als bestand: melding" says 'een symlink als tenantbestand is niet toegestaan'
run_check --dir "$D"
check "symlink in de map: exit 1" rc_is 1
check "symlink in de map: melding" says 'een symlink in de tenantmap is niet toegestaan'
rm "$D/tenant-link-accept.yaml"
mkdir -p "$D/tenant-x"
cp "$BASE" "$D/tenant-x/values.yaml"
run_check --dir "$D"
check "submap: exit 1" rc_is 1
check "submap: melding" says 'een submap onder de tenantmap is niet toegestaan'
finish

start "validate-values.sh zonder argumenten: weigert een submap en een symlink in de tenantmap"
VS="$WORK/vs"
mkdir -p "$VS"
cp -r "$REPO_ROOT/nextcloud-platform/scripts" "$REPO_ROOT/nextcloud-platform/policy" "$VS/"
cp -r "$REPO_ROOT/nextcloud-platform/values" "$VS/"
rm -rf "$VS/values/tenants" && mkdir -p "$VS/values/tenants"
cp "$BASE" "$VS/values/tenants/tenant-a-accept.yaml"
vs_run() { local rc=0; bash "$VS/scripts/validate-values.sh" >"$WORK/out" 2>&1 || rc=$?; sed -i 's/\x1b\[[0-9;]*m//g' "$WORK/out"; echo "$rc" >"$WORK/rc"; }
vs_run
check "schoon: exit 0" rc_is 0
mkdir -p "$VS/values/tenants/tenant-x"
cp "$BASE" "$VS/values/tenants/tenant-x/values.yaml"
vs_run
check "submap: exit 1" rc_is 1
check "submap: melding" says 'een submap onder de tenantmap is niet toegestaan'
rm -rf "$VS/values/tenants/tenant-x"
ln -s ../../../elders/doel.yaml "$VS/values/tenants/tenant-link-accept.yaml"
vs_run
check "symlink: exit 1" rc_is 1
check "symlink: melding" says 'symlink'
finish

# ---------------------------------------------------------------------------
# Deel 2: --commit
# ---------------------------------------------------------------------------

G="$WORK/repo"
mkdir -p "$G/nextcloud-platform/scripts" "$G/nextcloud-platform/values/tenants"
cp "$CHECK" "$G/nextcloud-platform/scripts/"
git -C "$G" init -q
gcommit() { git -C "$G" add -A && git -C "$G" -c user.name=t -c user.email=t@t commit -qm "$1" && git -C "$G" rev-parse HEAD; }
# Zoals in de workflow: vanuit de root van de checkout.
commit_check() { # <sha>
    local rc=0
    (cd "$G" && bash nextcloud-platform/scripts/check-tenant-params.sh --commit "$1") >"$WORK/out" 2>&1 || rc=$?
    echo "$rc" >"$WORK/rc"
}

start "commit: zonder tenantbestanden faalt hij, een onbekende commit ook"
printf 'x\n' >"$G/README"
c_leeg="$(gcommit leeg)"
commit_check "$c_leeg"
check "geen tenantbestanden: exit 1" rc_is 1
check "geen tenantbestanden: melding" says 'geen tenantbestanden onder nextcloud-platform/values/tenants/'
commit_check 0123456789abcdef0123456789abcdef01234567
check "onbekende commit: exit 1" rc_is 1
finish

start "commit: geen submap en geen symlink onder tenants/"
# Een eigen repo, zodat de andere cases hun staat houden. De legacy glob van
# Argo leest tenants/tenant-*.yaml ook als tenants/tenant-x/values.yaml; git
# show geeft van een symlink het pad, Argo leest de inhoud.
G2="$WORK/repo2"
mkdir -p "$G2/nextcloud-platform/scripts" "$G2/nextcloud-platform/values/tenants" "$G2/docs"
cp "$CHECK" "$G2/nextcloud-platform/scripts/"
cp "$BASE" "$G2/nextcloud-platform/values/tenants/tenant-a-accept.yaml"
git -C "$G2" init -q
g2commit() { git -C "$G2" add -A && git -C "$G2" -c user.name=t -c user.email=t@t commit -qm "$1" && git -C "$G2" rev-parse HEAD; }
g2check() { local rc=0; (cd "$G2" && bash nextcloud-platform/scripts/check-tenant-params.sh --commit "$1") >"$WORK/out" 2>&1 || rc=$?; echo "$rc" >"$WORK/rc"; }
mkdir -p "$G2/nextcloud-platform/values/tenants/tenant-x"
{ cat "$BASE"; printf 'metadata:\n  annotations: {}\n'; } >"$G2/nextcloud-platform/values/tenants/tenant-x/values.yaml"
c_sub="$(g2commit submap)"
g2check "$c_sub"
check "submap: exit 1" rc_is 1
check "submap: melding" says "$c_sub:nextcloud-platform/values/tenants/tenant-x/values.yaml: een submap onder"
git -C "$G2" rm -rq nextcloud-platform/values/tenants/tenant-x
{ cat "$BASE"; printf 'metadata:\n  annotations: {}\n'; } >"$G2/docs/x.yaml"
ln -s ../../../docs/x.yaml "$G2/nextcloud-platform/values/tenants/tenant-link-accept.yaml"
c_link="$(g2commit symlink)"
g2check "$c_link"
check "symlink: exit 1" rc_is 1
check "symlink: melding" says "$c_link:nextcloud-platform/values/tenants/tenant-link-accept.yaml: geen gewoon bestand (mode 120000"
git -C "$G2" rm -q nextcloud-platform/values/tenants/tenant-link-accept.yaml
cp "$BASE" "$G2/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
chmod +x "$G2/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
c_exec="$(g2commit uitvoerbaar)"
g2check "$c_exec"
check "100755 is een gewoon bestand: exit 0" rc_is 0
finish

start "commit: leest de commit, niet de werkboom"
cp "$BASE" "$G/nextcloud-platform/values/tenants/tenant-a-accept.yaml"
cp "$BASE" "$G/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
c_goed="$(gcommit goed)"
commit_check "$c_goed"
check "goede commit: exit 0" rc_is 0
printf 'metadata:\n  annotations:\n    nextcloud.platform/apiserver-cidrs: "198.51.100.9/32"\n' \
    >>"$G/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
cp "$BASE" "$G/nextcloud-platform/values/tenants/notitie.yaml"
printf 'metadata: {}\n' >>"$G/nextcloud-platform/values/tenants/notitie.yaml"
c_fout="$(gcommit fout)"
commit_check "$c_fout"
check "foute commit: exit 1" rc_is 1
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "melding noemt commit en pad" says "$c_fout:nextcloud-platform/values/tenants/tenant-b-accept.yaml: sleutel \`metadata\`"
check "alleen tenant-*.yaml telt (de notitie niet)" errors_are 1
cp "$BASE" "$G/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
commit_check "$c_fout"
check "werkboom hersteld, commit nog fout: exit 1" rc_is 1
git -C "$G" checkout -q -- .
commit_check "$c_goed"
check "de oudere goede commit: exit 0" rc_is 0
finish

start "commit: de lijst van demo-tenants op die commit"
cp "$BASE" "$G/nextcloud-platform/values/tenants/tenant-b-accept.yaml"
printf -- '- demoTenant: a-accept\n  reason: publieke demo\n' >"$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
c_lijst_goed="$(gcommit lijst-goed)"
commit_check "$c_lijst_goed"
check "goede lijst: exit 0" rc_is 0
printf -- '- demoTenant: a-accept\n  reason: publieke demo\n  tenant: {components: {demoRebuild: {enabled: true}}}\n' \
    >"$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
c_lijst_fout="$(gcommit lijst-fout)"
commit_check "$c_lijst_fout"
check "element met tenant: exit 1" rc_is 1
# shellcheck disable=SC2016 # de backticks staan letterlijk in de melding
check "melding noemt commit, lijst en sleutel" says "$c_lijst_fout:nextcloud-platform/values/demo-rebuild-tenants.yaml: element 1: sleutel \`tenant\` is niet toegestaan"
run_check --allowlist "$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
check "--allowlist op het bestand: exit 1" rc_is 1
printf -- '- demoTenant: a-accept\n  reason: publieke demo\n  metadata: {}\n' >"$G/doel-lijst.yaml"
rm "$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
ln -s ../../doel-lijst.yaml "$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
c_lijst_link="$(gcommit lijst-symlink)"
commit_check "$c_lijst_link"
check "lijst als symlink: exit 1" rc_is 1
check "lijst als symlink: melding" says "$c_lijst_link:nextcloud-platform/values/demo-rebuild-tenants.yaml: geen gewoon bestand (mode 120000"
run_check --allowlist "$G/nextcloud-platform/values/demo-rebuild-tenants.yaml"
check "--allowlist op een symlink: exit 1" rc_is 1
check "--allowlist op een symlink: melding" says 'een symlink als lijst van demo-tenants is niet toegestaan'
git -C "$G" rm -q nextcloud-platform/values/demo-rebuild-tenants.yaml doel-lijst.yaml
c_lijst_weg="$(gcommit lijst-weg)"
commit_check "$c_lijst_weg"
check "zonder lijst: exit 0" rc_is 0
finish

# ---------------------------------------------------------------------------
# Deel 3: de workflows
# ---------------------------------------------------------------------------
#
# Het stuk shell komt letterlijk uit de YAML (yq leest het `run:`-blok), zodat
# een wijziging in de workflow hier meteen meetelt. Nep-commando's: `git push`
# schrijft naar pushes.log, `gh` en `escalate` naar issues.log; de rest van git
# is echt.

PTC="$REPO_ROOT/.github/workflows/promote-tenant-changes.yaml"
SM="$REPO_ROOT/.github/workflows/scheduled-merge.yaml"
yq '.jobs.promote.steps[] | select(.name == "Promoveer en verifieer") | .run' "$PTC" >"$WORK/ptc.sh"
yq '.jobs[].steps[] | select(.name == "Merge, valideer en promoveer") | .run' "$SM" >"$WORK/sm.sh"

# Het blok uit promote-tenant-changes.yaml: van `if ! params_out=` tot de
# eerste `fi` op dezelfde inspringing.
awk '/^if ! params_out=/{on=1} on{print} on && /^fi$/{exit}' "$WORK/ptc.sh" >"$WORK/ptc-gate.sh"
# promote_to uit scheduled-merge.yaml.
awk '/^promote_to\(\) \{/{on=1} on{print} on && /^\}$/{exit}' "$WORK/sm.sh" >"$WORK/sm-promote.sh"

fakes() {
    cat <<'EOF'
git() { if [ "$1" = push ]; then echo "$*" >>"$LOGS/pushes.log"; else command git "$@"; fi; }
gh() { echo "gh $*" >>"$LOGS/issues.log"; }
escalate() { printf 'escalate %s\n%s\n' "$1" "$2" >>"$LOGS/issues.log"; }
EOF
}
run_ptc() { # <sha>
    local rc=0
    rm -f "$WORK/pushes.log" "$WORK/issues.log"
    (cd "$G" && LOGS="$WORK" GITHUB_SHA="$1" GITHUB_REPOSITORY=o/r GITHUB_SERVER_URL=https://example.org GITHUB_RUN_ID=1 \
        release_before=r0 accept_before=a0 bash -c "set -euo pipefail; $(fakes); $(cat "$WORK/ptc-gate.sh"); git push origin \"\$GITHUB_SHA:refs/heads/release-accept\"") \
        >"$WORK/out" 2>&1 || rc=$?
    echo "$rc" >"$WORK/rc"
}
run_sm() { # <sha>
    local rc=0
    rm -f "$WORK/pushes.log" "$WORK/issues.log"
    (cd "$G" && LOGS="$WORK" pr=42 bash -c "set -euo pipefail; $(fakes); $(cat "$WORK/sm-promote.sh"); promote_to release-accept \"$1\"; promote_to release \"$1\"") \
        >"$WORK/out" 2>&1 || rc=$?
    echo "$rc" >"$WORK/rc"
}
no_push() { test ! -s "$WORK/pushes.log"; }
pushes() { test "$(wc -l <"$WORK/pushes.log")" = "$1"; }
issue() { grep -qF -- "$1" "$WORK/issues.log"; }

start "workflows: het blok is gevonden en roept het script aan op de gepromoveerde commit"
check "promote-tenant-changes: blok gevonden" grep -qF 'check-tenant-params.sh' "$WORK/ptc-gate.sh"
# shellcheck disable=SC2016 # letterlijk uit de workflow
check "promote-tenant-changes: op GITHUB_SHA" grep -qF -- '--commit "${GITHUB_SHA}"' "$WORK/ptc-gate.sh"
check "scheduled-merge: promote_to gevonden" grep -qF 'check-tenant-params.sh' "$WORK/sm-promote.sh"
# shellcheck disable=SC2016 # letterlijk uit de workflow
check "scheduled-merge: op de sha van promote_to" grep -qF -- '--commit "${sha}"' "$WORK/sm-promote.sh"
# De check staat vóór elke push naar een release-ref.
first_push() { grep -n 'git push origin' "$1" | head -1 | cut -d: -f1; }
first_check() { grep -n 'check-tenant-params.sh' "$1" | head -1 | cut -d: -f1; }
check "promote-tenant-changes: check vóór de eerste push" test "$(first_check "$WORK/ptc.sh")" -lt "$(first_push "$WORK/ptc.sh")"
check "scheduled-merge: check vóór de push in promote_to" test "$(first_check "$WORK/sm-promote.sh")" -lt "$(first_push "$WORK/sm-promote.sh")"
# In scheduled-merge schuift alleen promote_to een release-ref vooruit; de
# andere pushes zijn demote_to (terug) en de revert op main.
check "scheduled-merge: geen andere push vooruit naar een release-ref" test \
    "$(grep -c 'git push origin "[^"]*:refs/heads/' "$WORK/sm.sh")" = "1"
finish

start "workflows: promote-tenant-changes promoveert een geweigerde commit niet"
run_ptc "$c_fout"
check "exit 1" rc_is 1
check "geen push" no_push
check "wel een issue" issue 'gh issue create'
check "de melding van het script in de uitvoer" says 'tenant-b-accept.yaml: sleutel'
run_ptc "$c_goed"
check "goede commit: exit 0" rc_is 0
check "goede commit: push" pushes 1
finish

start "workflows: scheduled-merge promoveert een geweigerde commit niet"
run_sm "$c_fout"
check "exit 1" rc_is 1
check "geen push" no_push
check "wel een issue, met de PR" issue 'escalate Scheduled merge: PR #42 niet gepromoveerd naar release-accept'
check "het issue zegt dat de PR op main en canary blijft" issue 'hij blijft op main en dus op canary staan'
run_sm "$c_goed"
check "goede commit: exit 0" rc_is 0
check "goede commit: twee pushes" pushes 2
finish

start "workflows: beide promotiejobs installeren dezelfde gepinde yq als governance-check.yaml, vóór de check"
GOV_YQ="$(yq '.env.YQ_VERSION' "$REPO_ROOT/.github/workflows/governance-check.yaml")"
check "governance-check pint yq" test -n "$GOV_YQ" -a "$GOV_YQ" != null
# yq_step_index <workflow> <job>: index van de installatiestap; check_step_index: van de stap die het script draait
yq_step_index() { yq ".jobs.$2.steps | to_entries | .[] | select(.value.name == \"yq installeren (gepind)\") | .key" "$1"; }
check_step_index() { yq ".jobs.$2.steps | to_entries | .[] | select(.value.run // \"\" | test(\"check-tenant-params.sh\")) | .key" "$1" | head -1; }
for wf in "$PTC promote" "$SM merge-queue"; do
    read -r file job <<<"$wf"
    name="$(basename "$file")"
    check "$name: dezelfde YQ_VERSION" test \
        "$(yq ".jobs.$job.steps[] | select(.name == \"yq installeren (gepind)\") | .env.YQ_VERSION" "$file")" = "$GOV_YQ"
    check "$name: installatie vóór de check" test "$(yq_step_index "$file" "$job")" -lt "$(check_step_index "$file" "$job")"
done
finish

echo ""
echo "tenant-params-tests: ${PASSED} geslaagd, ${FAILED} gefaald"
[ "$FAILED" -eq 0 ]
