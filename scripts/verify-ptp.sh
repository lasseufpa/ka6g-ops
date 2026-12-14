#!/usr/bin/env bash
# Gate: is the host linuxptp synchroniser locked for every radio node?
#
# An O-RU needs its gNB node's PHC aligned with the network grandmaster. When
# the linuxptp pod is unhealthy or unlocked, the DU still shows healthy F1-C
# and E2 while the O-RU loses sync and the DU logs OFH missing uplink
# User-Plane. That is the same signature as a faulty O-RU (gate:ru), and it
# cannot be fixed by restarting the gNB/CU/DU.
#
# Expected targets come from PTP_TARGETS, rendered by `runner render` from the
# `nodes.<node>.nics.<iface>.ptp` blocks:
#
#   [{"node":"ka6g-dev-wk05","release":"ptp-ka6g-dev-wk05"}]
#
# With PTP_TARGETS empty the gate falls back to discovering `ptp-*` DaemonSets
# in the linuxptp namespace, which keeps it usable by hand.
#
# Verdict: healthy | gate:ptp | gate:ptp-deps | unknown
#
# Standalone:  PTP_TARGETS='[...]' ./verify-ptp.sh
# Composable:  . ./verify-ptp.sh && ptp_gate
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

PTP_NAMESPACE="${PTP_NAMESPACE:-linuxptp}"
PTP4L_CONTAINER="${PTP4L_CONTAINER:-linuxptp-ptp4l}"
PHC2SYS_CONTAINER="${PHC2SYS_CONTAINER:-linuxptp-phc2sys}"
PTP_TARGETS="${PTP_TARGETS:-[]}"

# _ptp_target_rows — print one `node<TAB>release` line per expected synchroniser.
# Empty PTP_TARGETS means discovery; exit 2 means the JSON/tooling is unusable.
_ptp_target_rows() {
    if [ -n "$PTP_TARGETS" ] && [ "$PTP_TARGETS" != "[]" ]; then
        if ! have jq; then
            log_err "jq is required to read PTP_TARGETS"
            return 2
        fi
        if ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$PTP_TARGETS"; then
            log_err "PTP_TARGETS is not a JSON array"
            return 2
        fi
        jq -r '
            .[] |
            (.node // "") as $node |
            (.release // .name // (if $node != "" then "ptp-" + $node else "" end)) as $release |
            [$node, $release] | @tsv
        ' <<< "$PTP_TARGETS" 2>/dev/null
        return 0
    fi

    kubectl -n "$PTP_NAMESPACE" get daemonsets \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null |
        grep '^ptp-' || true
}

# _ptp_container_value <pod> <pattern> — read ready=.../restart=... states.
_ptp_pod_container_states() {
    local pod="$1"
    kubectl -n "$PTP_NAMESPACE" get pod "$pod" -o jsonpath='{range .status.containerStatuses[*]}{.name}={.ready}:{.restartCount} {end}' 2>/dev/null
}

# ptp_gate — check the linuxptp DaemonSet/pod and the live PTP lock state.
ptp_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    local err
    if ! err=$(kubectl -n "$PTP_NAMESPACE" get daemonsets -o name 2>&1 1>/dev/null); then
        case "$err" in
            *forbidden*|*Forbidden*|*Unauthorized*|*cannot*)
                log_err "cannot read linuxptp DaemonSets in '$PTP_NAMESPACE': ${err%%$'\n'*}"
                echo "$V_GATE_PTP_DEPS"
                return
                ;;
            *)
                log_err "PTP namespace '$PTP_NAMESPACE' is not deployed/readable for this O-RU scenario"
                log_err "  ${err%%$'\n'*}"
                echo "$V_GATE_PTP"
                return
                ;;
        esac
    fi

    local rows
    if ! rows=$(_ptp_target_rows); then
        echo "$V_GATE_PTP_DEPS"
        return
    fi
    if [ -z "$rows" ]; then
        log_err "no PTP targets supplied and no ptp-* DaemonSet found in namespace '$PTP_NAMESPACE'"
        echo "$V_GATE_PTP"
        return
    fi

    local bad=0 node release ds pod pods desired ready avail phase del containers diag
    while IFS=$'\t' read -r node release; do
        [ -n "$release" ] || release="ptp-$node"
        ds="$release"

        if ! desired=$(kubectl -n "$PTP_NAMESPACE" get daemonset "$ds" \
            -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null); then
            log_err "PTP DaemonSet $PTP_NAMESPACE/$ds is missing (node ${node:-unknown})"
            log_err "  an O-RU scenario needs the linuxptp release deployed on the gNB node"
            bad=1
            continue
        fi
        ready=$(kubectl -n "$PTP_NAMESPACE" get daemonset "$ds" \
            -o jsonpath='{.status.numberReady}' 2>/dev/null)
        avail=$(kubectl -n "$PTP_NAMESPACE" get daemonset "$ds" \
            -o jsonpath='{.status.numberAvailable}' 2>/dev/null)
        desired="${desired:-0}"
        ready="${ready:-0}"
        avail="${avail:-0}"
        if [ "$desired" -eq 0 ] || [ "$ready" -lt "$desired" ]; then
            log_err "PTP DaemonSet $PTP_NAMESPACE/$ds is not ready ($ready/$desired ready, $avail available; node ${node:-unknown})"
            log_err "  kubectl -n $PTP_NAMESPACE get pods -o wide"
            log_err "  kubectl -n $PTP_NAMESPACE describe daemonset $ds"
            bad=1
            continue
        fi

        pods=$(kubectl -n "$PTP_NAMESPACE" get pods -o name 2>/dev/null |
            sed 's#^pod/##' | grep "^${ds}-" || true)
        if [ -z "$pods" ]; then
            log_err "PTP DaemonSet $PTP_NAMESPACE/$ds is ready but has no pod"
            bad=1
            continue
        fi

        local seen=0
        for pod in $pods; do
            del=$(kubectl -n "$PTP_NAMESPACE" get pod "$pod" \
                -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)
            [ -n "$del" ] && continue
            seen=$((seen + 1))

            phase=$(kubectl -n "$PTP_NAMESPACE" get pod "$pod" \
                -o jsonpath='{.status.phase}' 2>/dev/null)
            containers=$(_ptp_pod_container_states "$pod")
            if [ "$phase" != "Running" ]; then
                log_err "PTP pod $PTP_NAMESPACE/$pod is $phase (node ${node:-unknown})"
                log_err "  containers: $containers"
                bad=1
                continue
            fi
            case "$containers" in
                *"${PTP4L_CONTAINER}=true:"*)
                    ;;
                *)
                    log_err "PTP pod $pod: container $PTP4L_CONTAINER is not ready"
                    log_err "  containers: $containers"
                    bad=1
                    continue
                    ;;
            esac
            case "$containers" in
                *"${PHC2SYS_CONTAINER}=true:"*)
                    ;;
                *)
                    log_err "PTP pod $pod: container $PHC2SYS_CONTAINER is not ready"
                    log_err "  containers: $containers"
                    bad=1
                    continue
                    ;;
            esac

            if ! diag=$(kubectl -n "$PTP_NAMESPACE" exec "$pod" -c "$PTP4L_CONTAINER" -- sh -c '
                cfg=/etc/config/linuxptp.cfg
                role=receiver
                if grep -Eq "^[[:space:]]*serverOnly[[:space:]]+1([[:space:]]|$)" "$cfg" 2>/dev/null; then
                    role=transmitter
                fi
                out=$(pmc -u -b 0 -f "$cfg" "GET PORT_DATA_SET" "GET CURRENT_DATA_SET" 2>/dev/null || true)
                states=$(printf "%s\n" "$out" | sed -n "s/^[[:space:]]*portState[[:space:]]*//p" | tr "\n" "," | sed "s/,$//")
                offsets=$(printf "%s\n" "$out" | sed -n "s/^[[:space:]]*offsetFromMaster[[:space:]]*//p" | tr "\n" "," | sed "s/,$//")
                limit=${PTP4L_OFFSET_LIMIT:-25}
                health=no
                [ -f /tmp/ptp4l-healthy ] && health=yes
                printf "role=%s|states=%s|offsets=%s|limit=%s|health=%s\n" "$role" "$states" "$offsets" "$limit" "$health"
            ' 2>/dev/null); then
                log_err "PTP pod $pod: cannot query pmc in $PTP4L_CONTAINER"
                bad=1
                continue
            fi

            local f_role f_states f_offsets f_limit f_health role states offsets limit health
            IFS='|' read -r f_role f_states f_offsets f_limit f_health <<< "$diag"
            role="${f_role#role=}"
            states="${f_states#states=}"
            offsets="${f_offsets#offsets=}"
            limit="${f_limit#limit=}"
            health="${f_health#health=}"
            limit="${limit:-25}"

            local want="SLAVE"
            [ "$role" = "transmitter" ] && want="MASTER"
            if [ -z "$states" ]; then
                log_err "PTP pod $pod ($role): pmc returned no portState"
                log_err "  the PTP daemon may still be starting; check: kubectl -n $PTP_NAMESPACE logs $pod -c $PTP4L_CONTAINER --tail=30"
                bad=1
                continue
            fi

            local st state_ok=1
            for st in ${states//,/ }; do
                [ "$st" = "$want" ] || state_ok=0
            done
            if [ "$state_ok" -ne 1 ]; then
                log_err "PTP pod $pod (node ${node:-unknown}): portState='$states', expected $want for role '$role'"
                log_err "  check: kubectl -n $PTP_NAMESPACE logs $pod -c $PTP4L_CONTAINER --tail=30"
                bad=1
                continue
            fi

            if [ "$role" = "receiver" ]; then
                if [ "$health" != "yes" ]; then
                    log_err "PTP pod $pod: ptp4l has not converged (/tmp/ptp4l-healthy missing)"
                    log_err "  portState=$states offsetFromMaster=${offsets:-n/a} ns"
                    bad=1
                    continue
                fi
                if [ -z "$offsets" ]; then
                    log_err "PTP pod $pod: pmc returned no offsetFromMaster"
                    bad=1
                    continue
                fi
                if ! awk -v limit="$limit" -v offs="$offsets" 'BEGIN {
                    n = split(offs, a, ",");
                    if (n == 0) exit 1;
                    for (i = 1; i <= n; i++) {
                        v = a[i] + 0;
                        if (v < 0) v = -v;
                        if (v > limit) exit 1;
                    }
                    exit 0;
                }'; then
                    log_err "PTP pod $pod: offsetFromMaster=$offsets ns exceeds the ${limit} ns lock limit"
                    log_err "  portState=$states; the gNB node clock is not locked to the grandmaster"
                    bad=1
                    continue
                fi
                if ! kubectl -n "$PTP_NAMESPACE" exec "$pod" -c "$PHC2SYS_CONTAINER" -- test -f /tmp/phc2sys-healthy >/dev/null 2>&1; then
                    log_err "PTP pod $pod: phc2sys has not converged (/tmp/phc2sys-healthy missing)"
                    bad=1
                    continue
                fi
            fi

            log "PTP $PTP_NAMESPACE/$ds pod $pod (node ${node:-unknown}): role=$role portState=$states offsetFromMaster=${offsets:-n/a} ns (limit $limit ns)"
        done

        if [ "$seen" -eq 0 ]; then
            log_err "PTP DaemonSet $PTP_NAMESPACE/$ds has no active pod"
            bad=1
        fi
    done <<< "$rows"

    if [ "$bad" -ne 0 ]; then
        log_err "PTP synchronisation is not healthy on at least one radio node"
        log_err "  This is host-level linuxptp, not the gNB/DU/CU: do not restart them for this."
        log_err "  A crashed linuxptp pod is often a chart/image tag mismatch (chart 2.5.0 expects image v4.4_2.4.0)."
        echo "$V_GATE_PTP"
        return
    fi
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    ptp_gate | { read -r v; verdict "$v"; }
fi
