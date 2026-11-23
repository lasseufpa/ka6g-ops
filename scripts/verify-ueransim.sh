#!/usr/bin/env bash
# Gate: is the SIMULATED RAN (UERANSIM gNBs + UEs) deployed, ready and attached?
#
# -----------------------------------------------------------------------------
# UERANSIM is the other kind of radio a scenario may deploy: `kind: ueransim`
# entries in testbed.yaml become one Helm release per (namespace, core), with N
# simulated gNBs and their UE pods.  It has no E2 and no radio hardware, so the
# OCUDU gate cannot judge it; and its pods are StatefulSets, not Deployments,
# so `verify-gnb.sh` does not even find them.
#
# This gate is opt-in on purpose, and on BOTH sides:
#
#   * the workflow runs it only when `simGate == true`, which `runner render`
#     writes from "does this scenario have any simulated gNB at all";
#   * `verify-all.sh` records it as `skipped` unless SIM_GATE=1.
#
# WHAT IT CHECKS, IN ORDER (first failure wins, so the verdict names one layer):
#
#   1. every release is readable and its StatefulSets exist
#                                        -> gate:ueransim-missing
#      (`apply` recreates them; a restart cannot create an object)
#   2. every gNB StatefulSet and every UE StatefulSet has ALL its replicas
#      ready                              -> gate:ueransim-pod
#      A UERANSIM gNB's readiness probe already checks NGAP-up *and* the SCTP
#      association with the AMF, and a UE pod's probe checks that every `nr-ue`
#      process it owns is running.  So "ready" is real evidence, not a phase.
#   3. for each simulated gNB, at least one of its UEs carries a PDU-session
#      TUN interface                       -> gate:ueransim-ues
#      A ready UE pod means the processes are alive; it says nothing about the
#      UE having registered and got a session.  `uesimtun*` exists only after
#      the SMF created the session, so it is the one signal that distinguishes
#      "simulator running" from "simulator serving".  Without it a fleet whose
#      subscribers were never provisioned (wrong IMSI block, no subscriber Job)
#      looks perfectly healthy.
#
# WHERE THE EXPECTED FLEET COMES FROM: SIM_RELEASES, a JSON array rendered by
# `runner render` from testbed.yaml:
#
#   [{"ns":"sim","release":"ueransim-core1",
#     "gnbs":[{"id":"sim-1","ues":10},{"id":"sim-2","ues":10}]}]
#
# `ues` is the number of UEs PER simulated gNB; 0 means "gNB only" and skips
# the UE checks for that gNB.  Nothing is discovered by label, so a fleet that
# the config no longer describes is not silently ignored.
#
# Verdict: healthy | skipped | gate:ueransim-deps | gate:ueransim-missing |
#          gate:ueransim-pod | gate:ueransim-ues | unknown
#
# Standalone:  SIM_RELEASES='[...]' ./verify-ueransim.sh
# Composable:  . ./verify-ueransim.sh && ueransim_gate
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

#: The fleet, as rendered by the runner.  Empty = nothing to check.
#:
#:   [{"ns":"sim","release":"ueransim-core1",
#:     "gnbs":[{"id":"sim-1","ues":10},{"id":"sim-2","ues":10}]}]
#:
#: `ues` is per gNB: two groups in one release may serve different fleet sizes.
SIM_RELEASES="${SIM_RELEASES:-[]}"

# _ueransim_rows — one line per (release, simulated gNB):
#   <ns> TAB <release> TAB <gnb id> TAB <ues per gNB>
_ueransim_rows() {
    if ! have jq; then
        log_err "jq is required to read SIM_RELEASES"
        return 1
    fi
    jq -r '.[] | .ns as $ns | .release as $rel
           | (.gnbs // [])[] | [$ns, $rel, (.id|tostring), ((.ues // 0)|tostring)] | @tsv' \
        <<< "$SIM_RELEASES" 2>/dev/null
}

# ueransim_sts <release> <kind> <id> — the object name the chart creates.
# `<release>` is also the chart's nameOverride, so the suffix is unambiguous.
ueransim_sts() {
    printf '%s-%s-%s' "$1" "$2" "$3"
}

# _ueransim_ns_readable <ns> — can this ServiceAccount list StatefulSets there?
#
# Deliberately not `ns_exists`: on the kubectl/API pair in use, listing a
# resource type in a namespace that does not exist returns an EMPTY list with
# exit 0, so "not permitted" and "not deployed" would be indistinguishable.
# A permission error is a different verdict (deps) from an absent release
# (missing), and they need different fixes.
_ueransim_ns_readable() {
    local err
    err=$(kubectl -n "$1" get sts -o name 2>&1 1>/dev/null) && return 0
    case "$err" in
        *forbidden*|*Forbidden*|*Unauthorized*|*"cannot"*)
            log_err "cannot read statefulsets in '$1': ${err%%$'\n'*}"
            return 1
            ;;
        *) return 0 ;;   # not found = nothing deployed here, reported as missing
    esac
}

# ueransim_attached <ns> <ue-sts> — does any live UE pod of that StatefulSet
# carry a PDU-session TUN interface?  `ip` is part of the UERANSIM image (the
# UE pod's own entrypoint reads the TUN address with it), so a failure here is
# a real answer, not a missing tool.
ueransim_attached() {
    local ns="$1" sts="$2" pod out
    for pod in $(sts_pods "$ns" "$sts"); do
        out=$(kubectl -n "$ns" exec "$pod" -- ip -o link show 2>/dev/null) || continue
        if grep -q 'uesimtun' <<< "$out"; then
            probe "pod $pod has a uesimtun interface"
            return 0
        fi
    done
    return 1
}

ueransim_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    local rows ns rel id ues
    if ! rows=$(_ueransim_rows) || [ -z "$rows" ]; then
        log_warn "SIM_RELEASES is empty or unreadable — no simulated RAN to check"
        echo "$V_SKIPPED"
        return
    fi

    local missing=() unready=() detached=()
    local checked_ns=" "
    while IFS=$'\t' read -r ns rel id ues; do
        # One readability probe per namespace, not per object.
        case "$checked_ns" in
            *" $ns "*) ;;
            *)
                if ! _ueransim_ns_readable "$ns"; then
                    echo "gate:ueransim-deps"
                    return
                fi
                checked_ns="$checked_ns$ns "
                ;;
        esac

        local gnb_sts ue_sts
        gnb_sts=$(ueransim_sts "$rel" gnb "$id")
        ue_sts=$(ueransim_sts "$rel" ue "$id")

        if ! sts_exists "$ns" "$gnb_sts"; then
            log_err "statefulset/$gnb_sts is not deployed in $ns"
            missing+=("$ns/$gnb_sts")
            continue
        fi
        if [ "$ues" -gt 0 ] && ! sts_exists "$ns" "$ue_sts"; then
            log_err "statefulset/$ue_sts is not deployed in $ns (the gNB expects $ues UEs)"
            missing+=("$ns/$ue_sts")
            continue
        fi

        if ! sts_ready "$ns" "$gnb_sts"; then
            log_err "statefulset/$gnb_sts has no ready replica (NGAP/AMF not established?)"
            unready+=("$ns/$gnb_sts")
            continue
        fi
        if [ "$ues" -gt 0 ] && ! sts_ready "$ns" "$ue_sts"; then
            log_err "statefulset/$ue_sts has pods that are not ready"
            unready+=("$ns/$ue_sts")
            continue
        fi

        if [ "$ues" -gt 0 ] && ! ueransim_attached "$ns" "$ue_sts"; then
            log_err "no UE pod of $ue_sts in $ns has a uesimtun interface"
            log_err "  (the gNB is up, so this is registration/PDU-session: subscriber range, DNN, slice)"
            detached+=("$ns/$ue_sts")
        fi
    done <<< "$rows"

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "gate:ueransim-missing"
        return
    fi
    if [ "${#unready[@]}" -gt 0 ]; then
        echo "gate:ueransim-pod"
        return
    fi
    if [ "${#detached[@]}" -gt 0 ]; then
        echo "gate:ueransim-ues"
        return
    fi

    probe "every simulated gNB is ready and has attached UEs"
    echo "$V_HEALTHY"
}

# ueransim_unready_targets — `ns:sts:name` for the objects that are missing or
# not ready RIGHT NOW.  Re-derived rather than remembered: by the time the
# remediate step runs, the verdict the gate produced may be stale, and this is
# also what keeps a healthy member of the fleet from being restarted.
ueransim_unready_targets() {
    local rows ns rel id ues gnb_sts ue_sts
    rows=$(_ueransim_rows) || return 0
    [ -n "$rows" ] || return 0
    while IFS=$'\t' read -r ns rel id ues; do
        gnb_sts=$(ueransim_sts "$rel" gnb "$id")
        ue_sts=$(ueransim_sts "$rel" ue "$id")
        sts_exists "$ns" "$gnb_sts" || continue   # absent: nothing to restart
        sts_ready "$ns" "$gnb_sts" || printf '%s:sts:%s\n' "$ns" "$gnb_sts"
        if [ "$ues" -gt 0 ] && sts_exists "$ns" "$ue_sts"; then
            sts_ready "$ns" "$ue_sts" || printf '%s:sts:%s\n' "$ns" "$ue_sts"
        fi
    done <<< "$rows"
}

# ueransim_detached_targets — the UE StatefulSets whose UEs have no session.
# Restarting the UE pods is the targeted fix: the gNB is ready (otherwise the
# gate would have said gate:ueransim-pod) and the UEs are the side holding the
# stale registration.
ueransim_detached_targets() {
    local rows ns rel id ues ue_sts
    rows=$(_ueransim_rows) || return 0
    [ -n "$rows" ] || return 0
    while IFS=$'\t' read -r ns rel id ues; do
        [ "$ues" -gt 0 ] || continue
        ue_sts=$(ueransim_sts "$rel" ue "$id")
        sts_exists "$ns" "$ue_sts" || continue
        sts_ready "$ns" "$ue_sts" || continue
        ueransim_attached "$ns" "$ue_sts" || printf '%s:sts:%s\n' "$ns" "$ue_sts"
    done <<< "$rows"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    ueransim_gate | { read -r v; verdict "$v"; }
fi
