#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
# role: tool
#
# nextcloud-platform/tests/manual/measure-collabora.sh: herhaalt de metingen
# uit docs/DOCUMENT-SERVER.md, "Gemeten", met Docker op een werkplek. Geen
# cluster, geen CI: met de hand draaien na een nieuwe image-tag.
#
# Wat het doet, in deze volgorde:
#   1. coolwsd.xml uit het (distroless) image lezen met docker create + cp:
#      de sectie <lok_allow> en de <host>-entries onder storage.wopi.
#   2. coolwsd starten zoals de chart, zonder alias groups: de startlog
#      ("all WOPI hosts will be denied"), een document openen over de
#      websocket, en de probes (/, /livez, /readyz, /hosting/discovery).
#   3. Een Docker-netwerk met een nep-WOPI-host (fake-wopi.php) onder de namen
#      wopi.host, wopihost, cloud.example.org, cloudxexample.org,
#      other.example.org en otherxexample.org, en coolwsd met
#      aliasgroup1=http://wopi.host:18080,http://cloud\.example\.org:18080,http://other.example.org:18080.
#      Per WOPISrc-host: geopend of geweigerd, plus een rij met de goede host
#      op een verkeerde poort (18081).
#   4. coolwsd onder een seccomp-profiel dat landlock_* weigert (ENOSYS): het
#      exitcode en de regels over de jail.
#
# Het seccomp-profiel van stap 4 is een allow-profiel dat alleen unshare
# (EPERM) en landlock_* (ENOSYS) weigert. De oorspronkelijke meting voegde de
# landlock-regel toe aan de Docker-default; met SECCOMP_BASE=<json> neem je een
# eigen basisprofiel, en dan voegt het script de landlock-regel daaraan toe.
#
# Writes: Docker-containers en een netwerk met het voorvoegsel nb-cool-meting,
#         een werkmap van mktemp. Alles weg bij het einde (ook bij een fout);
#         de images blijven, tenzij CLEANUP_IMAGES=1.
# Idempotent: ja
# Requires: docker, python3, curl, yq
#
# Usage:
#   ./measure-collabora.sh
#   IMAGE=docker.io/collabora/code:<tag>@sha256:<digest> ./measure-collabora.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly CHART_VALUES="${SCRIPT_DIR}/../../../charts/tenant-document-server/values.yaml"
IMAGE="${IMAGE:-$(yq '.documentServer.image.repository + ":" + .documentServer.image.tag' "$CHART_VALUES")}"
readonly IMAGE
readonly PHP_IMAGE="${PHP_IMAGE:-docker.io/library/php:8.3-cli}"
readonly PREFIX="nb-cool-meting"
readonly NET="${PREFIX}-net"
readonly PORT_EMPTY=19980
readonly PORT_GROUPS=19981
# De opties van de chart (templates/deployment.yaml).
readonly CHART_ARGS=(--o:ssl.enable=false --o:ssl.termination=true --o:admin_console.enable=false
    '--o:storage.wopi.alias_groups[@mode]=groups')
readonly SECURITY=(--user 1001 --cap-drop ALL --security-opt no-new-privileges)

WORK="$(mktemp -d)"
readonly WORK
cleanup() {
    local id
    for id in $(docker ps -aq --filter "name=^${PREFIX}-"); do docker rm -f "$id" >/dev/null 2>&1 || true; done
    docker network rm "$NET" >/dev/null 2>&1 || true
    if [ "${CLEANUP_IMAGES:-0}" = 1 ]; then docker image rm "$IMAGE" "$PHP_IMAGE" >/dev/null 2>&1 || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

wait_ready() { # <poort>: wacht tot coolwsd op / antwoordt (max 120 s)
    local _
    for _ in $(seq 1 120); do
        [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/" || true)" = 200 ] && return 0
        sleep 1
    done
    echo "coolwsd op poort $1 werd niet gereed" >&2
    return 1
}

echo "== image: $IMAGE"
docker pull -q "$IMAGE" >/dev/null
docker image inspect "$IMAGE" --format 'Entrypoint: {{json .Config.Entrypoint}}  User: {{.Config.User}}'

echo
echo "== 1. coolwsd.xml uit het image"
cid="$(docker create --name "${PREFIX}-xml" "$IMAGE")"
docker cp "$cid:/etc/coolwsd/coolwsd.xml" "$WORK/coolwsd.xml" >/dev/null
docker rm "$cid" >/dev/null
python3 -I - "$WORK/coolwsd.xml" <<'PY'
import re, sys
xml = open(sys.argv[1], encoding='utf-8').read()
lok = re.search(r'<lok_allow[^>]*>(.*?)</lok_allow>', xml, re.S)
body = re.sub(r'<!--.*?-->', '', lok.group(1), flags=re.S).strip() if lok else None
print('lok_allow aanwezig:', lok is not None, '| entries buiten commentaar:', repr(body))
wopi = re.search(r'<wopi\b[^>]*>(.*?)</wopi>', xml, re.S)
hosts = re.findall(r'<host\b[^>]*>[^<]*</host>', re.sub(r'<!--.*?-->', '', wopi.group(1), flags=re.S)) if wopi else []
print('storage.wopi <host>-entries buiten commentaar:', hosts)
PY

echo
echo "== 2. zoals de chart, zonder alias groups"
docker run -d --name "${PREFIX}-empty" -p "127.0.0.1:${PORT_EMPTY}:9980" "${SECURITY[@]}" \
    -e server_name=office.example.org "$IMAGE" "${CHART_ARGS[@]}" >/dev/null
wait_ready "$PORT_EMPTY"
docker logs "${PREFIX}-empty" 2>&1 | grep -F "alias_groups mode is 'groups'" || echo "(geen waarschuwing over alias_groups gevonden)"
echo "-- document openen met WOPISrc http://wopihost:18080/wopi/files/1"
python3 -I "$SCRIPT_DIR/ws-load.py" 127.0.0.1 "$PORT_EMPTY" http://wopihost:18080/wopi/files/1 10
docker logs "${PREFIX}-empty" 2>&1 | grep -F "No authorized hosts found" | tail -1 || true
echo "-- probes"
for p in / /livez /readyz /hosting/discovery; do
    printf '%-20s %s\n' "$p" "$(curl -s -o "$WORK/probe" -w '%{http_code}' "http://127.0.0.1:${PORT_EMPTY}$p") $(head -c 20 "$WORK/probe" | tr -d '\n')"
done
printf '%-20s %s\n' "/browser/…/cool.html" "$(curl -s -o /dev/null -w '%{http_code}' \
    "http://127.0.0.1:${PORT_EMPTY}/browser/dist/cool.html?WOPISrc=http%3A%2F%2Fwopihost%3A18080%2Fwopi%2Ffiles%2F1")"
docker rm -f "${PREFIX}-empty" >/dev/null

echo
echo "== 3. met een alias group en een nep-WOPI-host"
docker network create "$NET" >/dev/null
docker pull -q "$PHP_IMAGE" >/dev/null
docker run -d --name "${PREFIX}-wopi" --network "$NET" \
    --network-alias wopi.host --network-alias wopihost \
    --network-alias cloud.example.org --network-alias cloudxexample.org \
    --network-alias other.example.org --network-alias otherxexample.org \
    -v "$SCRIPT_DIR/fake-wopi.php:/srv/router.php:ro" \
    "$PHP_IMAGE" php -S 0.0.0.0:18080 /srv/router.php >/dev/null
docker run -d --name "${PREFIX}-groups" --network "$NET" -p "127.0.0.1:${PORT_GROUPS}:9980" "${SECURITY[@]}" \
    -e server_name=office.example.org \
    -e 'aliasgroup1=http://wopi.host:18080,http://cloud\.example\.org:18080,http://other.example.org:18080' \
    "$IMAGE" "${CHART_ARGS[@]}" >/dev/null
wait_ready "$PORT_GROUPS"
docker logs "${PREFIX}-groups" 2>&1 | grep -F -e "Adding trusted WOPI host" -e "Adding trusted LOK_ALLOW" || true
printf '\n| WOPISrc | Uitkomst |\n|---|---|\n'
for src in wopi.host:18080 wopihost:18080 other.example.org:18080 otherxexample.org:18080 \
    cloud.example.org:18080 cloudxexample.org:18080 wopi.host:18081; do
    before="$(docker logs "${PREFIX}-wopi" 2>&1 | grep -c 'WOPI-REQUEST' || true)"
    out="$(python3 -I "$SCRIPT_DIR/ws-load.py" 127.0.0.1 "$PORT_GROUPS" "http://$src/wopi/files/1" 10 2>&1 || true)"
    after="$(docker logs "${PREFIX}-wopi" 2>&1 | grep -c 'WOPI-REQUEST' || true)"
    if grep -q 'kind=unauthorized' <<<"$out"; then
        verdict="geweigerd (unauthorized), nep-host kreeg $((after - before)) verzoeken"
    elif [ "$after" -gt "$before" ]; then
        verdict="geopend: nep-host kreeg $((after - before)) verzoeken"
    else
        verdict="onduidelijk, zie hieronder"
    fi
    # shellcheck disable=SC2016 # de backticks zijn Markdown
    printf '| `%s` | %s |\n' "$src" "$verdict"
    [ "$verdict" = "onduidelijk, zie hieronder" ] && printf '%s\n' "$out" | sed 's/^/    /'
done
echo
docker logs "${PREFIX}-wopi" 2>&1 | grep 'WOPI-REQUEST' | sort | uniq -c || true
docker rm -f "${PREFIX}-groups" "${PREFIX}-wopi" >/dev/null

echo
echo "== 4. isolatie: de jail-regels, en een seccomp-profiel dat landlock_* weigert"
docker run -d --name "${PREFIX}-jail" "${SECURITY[@]}" -e server_name=office.example.org \
    "$IMAGE" "${CHART_ARGS[@]}" >/dev/null
sleep 20
docker logs "${PREFIX}-jail" 2>&1 | grep -v ' DBG ' | grep -E 'unshare failed|coolforkit-caps|Landlock|without chroot' || true
docker rm -f "${PREFIX}-jail" >/dev/null
python3 -I - "$WORK/seccomp.json" "${SECCOMP_BASE:-}" <<'PY'
import json, sys
out, base = sys.argv[1], sys.argv[2]
landlock = {"names": ["landlock_create_ruleset", "landlock_add_rule", "landlock_restrict_self"],
            "action": "SCMP_ACT_ERRNO", "errnoRet": 38}
if base:
    prof = json.load(open(base))
    prof.setdefault("syscalls", []).append(landlock)
else:
    prof = {"defaultAction": "SCMP_ACT_ALLOW",
            "syscalls": [landlock, {"names": ["unshare"], "action": "SCMP_ACT_ERRNO", "errnoRet": 1}]}
json.dump(prof, open(out, "w"))
PY
set +e
docker run --name "${PREFIX}-nolandlock" "${SECURITY[@]}" --security-opt "seccomp=$WORK/seccomp.json" \
    -e server_name=office.example.org "$IMAGE" "${CHART_ARGS[@]}" >"$WORK/nolandlock.log" 2>&1 &
run_pid=$!
for _ in $(seq 1 60); do
    kill -0 "$run_pid" 2>/dev/null || break
    sleep 1
done
if kill -0 "$run_pid" 2>/dev/null; then
    echo "coolwsd draait na 60 s nog (geen exit); container wordt gestopt"
    docker rm -f "${PREFIX}-nolandlock" >/dev/null 2>&1
    wait "$run_pid"
else
    wait "$run_pid"
    echo "exitcode: $(docker inspect -f '{{.State.ExitCode}}' "${PREFIX}-nolandlock")"
fi
set -e
grep -E 'Landlock available|Failed to spawn|Forced Exit' "$WORK/nolandlock.log" || true

echo
echo "klaar; containers en netwerk worden opgeruimd"
