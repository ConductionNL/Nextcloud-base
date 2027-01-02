#!/usr/bin/env bash
# SPDX-License-Identifier: EUPL-1.2
#
# demo-rebuild.sh: herbouw een demo-tenant als verse installatie.
#
# Draait als CronJob in de namespace van de tenant (charts/tenant-demo-rebuild).
# Het script maakt zelf niets aan. Het wist de twee volumes en laat de rest aan
# de bestaande machinerie over:
#
#   1. controles; faalt er een, dan is er niets gewist
#   2. beide PVC's op verwijderen zetten, dan Nextcloud en Postgres naar 0
#   3. wachten tot de oude PVC's echt weg zijn
#   4. replica's terug (als Argo dat nog niet deed)
#   5. Argo maakt de Nextcloud-PVC opnieuw (selfHeal), de StatefulSet die van
#      Postgres; Postgres draait initdb, Nextcloud installeert met de app-hook
#      en de demo-data, zoals bij een nieuwe tenant
#   6. wachten tot Postgres en Nextcloud weer Ready zijn
#
# Waarom eerst de PVC's en dan pas schalen: een sync van de tenant-Application
# (selfHeal) zet de replica's uit git terug, ook die van de Deployment
# (ignoreDifferences geldt alleen voor de diff, niet voor wat een sync
# toepast). Komt een pod terug terwijl zijn PVC al op verwijderen staat, dan
# plant de scheduler hem niet in ("persistentvolumeclaim is being deleted"), en
# een niet-ingeplande pod houdt de PVC niet vast. Zo kan geen enkele pod meer op
# een oud volume starten, wat Argo ook doet en wanneer.
#
# Writes: de PVC's en replica's van deze tenant, via de API-server
# Requires: bash, kubectl

set -Eeuo pipefail

KUBECTL="${KUBECTL:-kubectl}"
POLL="${POLL:-10}"
GONE_TIMEOUT="${GONE_TIMEOUT:-300}"
PG_READY_TIMEOUT="${PG_READY_TIMEOUT:-600}"
NC_READY_TIMEOUT="${NC_READY_TIMEOUT:-3600}"

NC_REPLICAS=""
PG_REPLICAS=""
SCALED=0
WIPED=0

# De log gaat naar fd 3, een kopie van de oorspronkelijke stdout: een trap die
# afgaat tijdens `k ... >/dev/null` erft die omleiding, en dan zou de melding
# na een SIGTERM verdwijnen.
exec 3>&1
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&3; }
die() {
    log "FOUT: $*"
    exit 1
}
k() { "$KUBECTL" -n "$POD_NAMESPACE" "$@"; }
# sleep op de achtergrond, zodat een SIGTERM niet op het einde van sleep wacht.
pause() {
    sleep "$POLL" &
    wait $!
}

replicas_of() { k get "$1" -o 'jsonpath={.spec.replicas}'; }
# UID van een PVC, leeg als hij niet bestaat. Een API-fout geeft exit 1.
pvc_uid() { k get pvc "$1" --ignore-not-found -o 'jsonpath={.metadata.uid}'; }

# Zet een workload die dit script op 0 zette terug naar zijn oude aantal.
restore_one() { # <resource> <aantal>
    local current
    [ -n "$2" ] || return 0
    if ! current="$(replicas_of "$1")"; then
        log "WAARSCHUWING: $1 niet te lezen; replica's niet gecontroleerd."
        return 0
    fi
    if [ "$current" = "0" ]; then
        k scale "$1" --replicas="$2" >/dev/null || log "WAARSCHUWING: $1 niet teruggezet naar $2 replica's."
    fi
}
restore_replicas() {
    [ "$SCALED" = 1 ] || return 0
    restore_one "statefulset/$PG_STATEFULSET" "$PG_REPLICAS"
    restore_one "deployment/$NC_DEPLOYMENT" "$NC_REPLICAS"
}

on_exit() {
    local rc=$?
    # Tijdens het opruimen geen tweede afbreking; na de grace period stuurt de
    # kubelet SIGKILL.
    trap '' TERM INT
    trap - EXIT
    if [ "$rc" -ne 0 ]; then
        restore_replicas
        if [ "$WIPED" = 1 ]; then
            log "AFGEBROKEN na het wissen (exit $rc). De PVC's staan op verwijderen of zijn weg; de replica's staan weer aan. Start de Job opnieuw om af te maken: kubectl create job -n $POD_NAMESPACE --from=cronjob/demo-rebuild demo-rebuild-handmatig-\$(date +%s)"
        else
            log "Er is niets gewist."
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# Wacht tot <test> slaagt of <timeout> seconden voorbij zijn.
wait_until() { # <timeout> <omschrijving> <commando...>
    local timeout="$1" what="$2" start
    shift 2
    start="$(date +%s)"
    until "$@"; do
        if [ $(($(date +%s) - start)) -ge "$timeout" ]; then
            return 1
        fi
        pause
    done
    log "$what"
}

# ---------------------------------------------------------------------------
# 1. Controles. Elke fout hier eindigt op "Er is niets gewist." (on_exit).
# ---------------------------------------------------------------------------
for v in TENANT_NAME CONFIRM_WIPE DEMO_ALLOWLISTED POD_NAMESPACE NC_DEPLOYMENT NC_PVC PG_STATEFULSET PG_PVC PG_POD; do
    [ -n "${!v:-}" ] || die "$v is leeg."
done
[ "$CONFIRM_WIPE" = "$TENANT_NAME" ] || die "CONFIRM_WIPE ('$CONFIRM_WIPE') is niet de tenantnaam '$TENANT_NAME'."
[ "$DEMO_ALLOWLISTED" = "$TENANT_NAME" ] || die "Tenant '$TENANT_NAME' staat niet op de lijst van demo-tenants (DEMO_ALLOWLISTED is '$DEMO_ALLOWLISTED')."
[ "$POD_NAMESPACE" = "$TENANT_NAME" ] || die "Deze Job draait in namespace '$POD_NAMESPACE', niet in die van tenant '$TENANT_NAME'."

NC_REPLICAS="$(replicas_of "deployment/$NC_DEPLOYMENT")" || die "deployment/$NC_DEPLOYMENT niet gevonden."
PG_REPLICAS="$(replicas_of "statefulset/$PG_STATEFULSET")" || die "statefulset/$PG_STATEFULSET niet gevonden."
# Op 0 betekent: een mens zette de tenant stil, of een vorige run kon hem niet
# terugzetten. Dat besluit is niet aan deze Job.
[ "${NC_REPLICAS:-0}" -ge 1 ] || die "deployment/$NC_DEPLOYMENT staat op 0 replica's; zet hem eerst zelf aan."
[ "${PG_REPLICAS:-0}" -ge 1 ] || die "statefulset/$PG_STATEFULSET staat op 0 replica's; zet hem eerst zelf aan."

NC_OLD_UID="$(pvc_uid "$NC_PVC")" || die "pvc/$NC_PVC niet te lezen."
PG_OLD_UID="$(pvc_uid "$PG_PVC")" || die "pvc/$PG_PVC niet te lezen."
[ -n "$NC_OLD_UID" ] || die "pvc/$NC_PVC bestaat niet; de tenant is niet in een staat die deze Job kent."
[ -n "$PG_OLD_UID" ] || die "pvc/$PG_PVC bestaat niet; de tenant is niet in een staat die deze Job kent."

# Een volume met reclaimPolicy Retain blijft na het verwijderen van de PVC als
# Released PV staan: elke nacht twee volumes erbij, met de demo-data van die
# dag erop. Deze Job mag geen PV's verwijderen (die hebben geen vaste naam),
# dus hij weigert. Een PV die niet te lezen is, telt ook als weigeren.
check_reclaim() { # <pvc>
    local pv policy
    pv="$(k get pvc "$1" -o 'jsonpath={.spec.volumeName}')" || die "pvc/$1 niet te lezen."
    [ -n "$pv" ] || die "pvc/$1 is niet aan een volume gebonden."
    policy="$(k get pv "$pv" -o 'jsonpath={.spec.persistentVolumeReclaimPolicy}')" \
        || die "pv/$pv (van pvc/$1) niet te lezen; de reclaimPolicy is onbekend."
    [ "$policy" = "Delete" ] \
        || die "pv/$pv (van pvc/$1) heeft reclaimPolicy '$policy', niet Delete. Na het wissen bleef dat volume als Released PV staan, met de demo-data erop; elke nacht twee erbij. Zet de StorageClass of het PV op Delete, of ruim op het platform op."
}
check_reclaim "$NC_PVC"
check_reclaim "$PG_PVC"

log "Herbouw van $TENANT_NAME: Nextcloud $NC_REPLICAS, Postgres $PG_REPLICAS replica's; pvc/$NC_PVC ($NC_OLD_UID), pvc/$PG_PVC ($PG_OLD_UID)."

# ---------------------------------------------------------------------------
# 2. Wissen. Vanaf hier is de demo-data weg.
# ---------------------------------------------------------------------------
WIPED=1
k delete pvc "$NC_PVC" "$PG_PVC" --wait=false >/dev/null
log "PVC's op verwijderen gezet."
SCALED=1
k scale "deployment/$NC_DEPLOYMENT" --replicas=0 >/dev/null
k scale "statefulset/$PG_STATEFULSET" --replicas=0 >/dev/null
log "Nextcloud en Postgres naar 0 replica's."

# ---------------------------------------------------------------------------
# 3. Wachten tot de oude PVC's weg zijn (dus ook de pods die ze vasthielden).
# ---------------------------------------------------------------------------
old_gone() { # <pvc> <oude uid>
    local uid
    uid="$(pvc_uid "$1")" || return 1
    [ "$uid" != "$2" ]
}
wait_until "$GONE_TIMEOUT" "Oude pvc/$PG_PVC is weg." old_gone "$PG_PVC" "$PG_OLD_UID" \
    || die "pvc/$PG_PVC is na ${GONE_TIMEOUT}s nog niet weg; kijk met kubectl describe pvc welke pod hem vasthoudt."
wait_until "$GONE_TIMEOUT" "Oude pvc/$NC_PVC is weg." old_gone "$NC_PVC" "$NC_OLD_UID" \
    || die "pvc/$NC_PVC is na ${GONE_TIMEOUT}s nog niet weg; kijk met kubectl describe pvc welke pod hem vasthoudt."

# ---------------------------------------------------------------------------
# 4. Replica's terug. Argo zet ze bij een sync zelf terug; dit dekt het geval
#    dat er geen sync kwam.
# ---------------------------------------------------------------------------
restore_replicas
SCALED=0
log "Replica's staan weer aan."

# ---------------------------------------------------------------------------
# 5 en 6. Postgres: de StatefulSet maakt pod en PVC. Een pod die al bestond
#    terwijl de oude PVC nog wegging, blijft Pending zonder PVC; die krijgt
#    één keer een duw, dan maakt de StatefulSet pod en PVC samen opnieuw.
# ---------------------------------------------------------------------------
NUDGED=0
pg_ready() {
    local uid phase ready
    uid="$(pvc_uid "$PG_PVC")" || return 1
    phase="$(k get pod "$PG_POD" --ignore-not-found -o 'jsonpath={.status.phase}')" || return 1
    if [ -z "$uid" ] && [ "$phase" = "Pending" ] && [ "$NUDGED" = 0 ]; then
        log "pod/$PG_POD wacht zonder PVC; opnieuw laten maken."
        k delete pod "$PG_POD" --wait=false >/dev/null || return 1
        NUDGED=1
        return 1
    fi
    [ -n "$uid" ] && [ "$uid" != "$PG_OLD_UID" ] || return 1
    ready="$(k get pod "$PG_POD" --ignore-not-found -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}')" || return 1
    [ "$ready" = "True" ]
}
wait_until "$PG_READY_TIMEOUT" "Postgres is Ready op een nieuw volume." pg_ready \
    || die "Postgres is na ${PG_READY_TIMEOUT}s niet Ready op een nieuw volume."

nc_ready() {
    local uid ready
    uid="$(pvc_uid "$NC_PVC")" || return 1
    [ -n "$uid" ] && [ "$uid" != "$NC_OLD_UID" ] || return 1
    ready="$(k get "deployment/$NC_DEPLOYMENT" -o 'jsonpath={.status.readyReplicas}')" || return 1
    [ "${ready:-0}" -ge "$NC_REPLICAS" ]
}
wait_until "$NC_READY_TIMEOUT" "Nextcloud is Ready op een nieuw volume." nc_ready \
    || die "Nextcloud is na ${NC_READY_TIMEOUT}s niet Ready. Bestaat pvc/$NC_PVC niet, dan heeft Argo hem niet teruggezet: sync nc-$TENANT_NAME. Anders loopt de installatie nog of faalde hij: kubectl logs deployment/$NC_DEPLOYMENT -c nextcloud."

log "Klaar: $TENANT_NAME is opnieuw geïnstalleerd."
