#!/usr/bin/env bash
# Gate: is the gNB actually attached (N2) and is its E2 claim real (E2)?
#
# =============================================================================
# VALIDATED AGAINST THE LIVE TESTBED (2026-09-18).
#
# The patterns are no longer guesses: they were read from a healthy gNB's log
# and cross-checked against the kernel's SCTP table. Two properties of this pod
# forced a rethink:
#
#   1. The gNB does NOT log to stdout. `log.filename: /var/log/ocudu/gnb.log`
#      means `kubectl logs` returns only a periodic metrics table, containing no
#      N2 or E2 text at all. The real log must be read from the file via exec.
#   2. That file grows without bound (~74 GB/day, flooded by "[OFH] missed
#      incoming User-Plane uplink messages" warnings), so it can never be read
#      whole. A bounded head+tail cannot see its middle, so N2/E2 LIVENESS comes
#      from the SCTP association state (current state, no blind spot) and the
#      log is corroboration only.
# =============================================================================
#
# IMPORTANT: "E2 connected" in the gNB log is a *locally scoped* claim — SCTP up
# and an E2 Setup Request sent. It does NOT mean the RIC registered the node.
# verify-ric.sh corroborates this claim from the RIC side; this script only
# reports what the gNB itself claims.
#
# The core is checked first on purpose: a gNB that cannot attach because the
# core is down must not be reported as a gNB fault.
#
# Verdict: healthy | gate:deps | gate:o1-adapter | gate:gnb-crash
#          | gate:core-n2 | gate:gnb-n2 | gate:gnb-e2 | gate:ru | unknown
#
# Standalone:  ./verify-gnb.sh
# Composable:  . ./verify-gnb.sh && gnb_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# shellcheck source=verify-core.sh
. "${SCRIPT_DIR}/verify-core.sh"
# shellcheck source=verify-ric.sh
. "${SCRIPT_DIR}/verify-ric.sh"

# gnb_n2_ok — is N2 up RIGHT NOW?
#
# Primary signal is the SCTP association to the AMF's NGAP port, read from the
# kernel: current state, and cheap. The log is consulted only when the socket
# table cannot be read, because the bounded head+tail view cannot see the middle
# of a 74 GB file — a disconnect an hour ago leaves no trace in either window.
gnb_n2_ok() {
    local st
    st=$(gnb_sctp_peer_state "$GNB_N2_PEER_PORT")
    case "$st" in
        up)   return 0 ;;
        down) return 1 ;;
        *)    gnb_n2_log_ok ;;
    esac
}

# gnb_e2_ok — the gNB's own E2 claim. Definition lives in lib.sh
# (gnb_claims_e2) so that verify-ric.sh can share it without a dependency
# cycle; kept as an alias for readability at the call sites below.
gnb_e2_ok() { gnb_claims_e2; }

# gnb_crash_evidence — the gNB is failing to START rather than misbehaving at
# runtime. A restart cannot fix this, so it must not be auto-remediated.
#
# Uses container state first (stable) and the log only as a second opinion
# (unstable — see the note on pod_signals in lib.sh).
# crash_verdict — "" when the pod is starting normally, else a gate token that
# names the failing component. The gNB and the O1 adapter are distinguished on
# purpose: they have different causes and different fixes, and during O1
# adaptation work the adapter's crash-loop is an expected development state.
#
# Uses container state (stable) before the log (unstable — see pod_container_signals).
crash_verdict() {
    local lines culprit gnb_ready
    lines=$(pod_container_signals "$NS_RAN" "$GNB_DEPLOY")

    log "container states:"
    while IFS= read -r _l; do
        [ -n "$_l" ] && log "  $_l"
    done <<< "$lines"

    culprit=$(failing_container "$lines")
    if [ -n "$culprit" ]; then
        case "$culprit" in
            *o1*|*netconf*)
                log_err "the '${culprit}' container is failing to start (not the gNB)"
                printf 'gate:o1-adapter'
                ;;
            *)
                log_err "the '${culprit}' container is failing to start"
                printf 'gate:gnb-crash'
                ;;
        esac
        return 0
    fi

    # Startup messages and restart counts are historical. Do not classify a
    # currently-ready gNB as crashed because an earlier process exited badly.
    gnb_ready=$(printf '%s\n' "$lines" | awk -v name="$GNB_CONTAINER_NAME" '
        $1 == name {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^ready=/) {
                    sub(/^ready=/, "", $i)
                    print $i
                    exit
                }
            }
        }
    ')
    [ "$gnb_ready" = "true" ] && return 0

    # A startup log signature is useful only while the current gNB container
    # has not become ready; otherwise it may describe an old container run.
    if gnb_log_lines | grep -qEi -- "$GNB_CRASH_REGEX"; then
        printf 'gate:gnb-crash'
    fi
}

# gnb_gate — print a verdict token
gnb_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! deploy_exists "$NS_RAN" "$GNB_DEPLOY"; then
        log_err "deployment $NS_RAN/$GNB_DEPLOY not found — the RAN is not deployed"
        echo "$V_GATE_DEPS"
        return
    fi
    if ! pod_is_running "$NS_RAN" "$GNB_DEPLOY"; then
        log_err "$GNB_DEPLOY has no Running pod in $NS_RAN"
        echo "$V_GATE_DEPS"
        return
    fi

    # --- 0. is the pod even starting? -------------------------------------
    #
    # Checked before anything else, and given its own gate: a bad CLI argument
    # or config error is not fixed by a restart, so this must not fall through
    # to gate:gnb-n2 / gate:gnb-e2 and trigger a pointless bounce.
    local crash
    crash=$(crash_verdict)
    if [ -n "$crash" ]; then
        log_err "a container is failing to start — a restart will not fix this."
        log_err "Recent startup evidence:"
        gnb_log_grep "$GNB_CRASH_REGEX"
        echo "$crash"
        return
    fi

    # Read the gNB log ONCE and cache it. gnb_log_lines() consults the cache
    # when it is set, so every later caller (N2, E2, crash diagnostics) reuses
    # this read instead of pulling 16k lines over exec again.
    GNB_LOG_CACHE=$(gnb_log_lines)

    # If neither the log nor the socket table can be read we cannot judge, which
    # is different from judging badly: report unknown rather than a gate that
    # would trigger remediation.
    if [ -z "$GNB_LOG_CACHE" ] && [ "$(gnb_sctp_peer_state "$GNB_N2_PEER_PORT")" = "unknown" ]; then
        log_err "neither $GNB_LOG_FILE nor the SCTP table is readable in $NS_RAN/$GNB_DEPLOY"
        log_err "cannot determine N2/E2 state"
        echo "$V_UNKNOWN"
        return
    fi
    local gnb_log_src gnb_log_count
    gnb_log_src=$(gnb_log_source)
    gnb_log_count=$(printf '%s\n' "$GNB_LOG_CACHE" | wc -l)
    if [ "$gnb_log_src" = "stdout" ]; then
        # Say it out loud: a fallback read that silently looks like the normal
        # one is how a missing log file gets investigated as an E2 fault.
        log_warn "gNB log: $gnb_log_count line(s) read from the container's stdout"
        log_warn "    ($GNB_LOG_FILE is missing or unreadable in the pod, and"
        log_warn "    the kubelet rotates stdout — startup lines may be gone)"
    else
        log "gNB log: $gnb_log_count line(s) read from $GNB_LOG_FILE (bounded head+tail)"
    fi

    # --- 1. precondition: the core must be able to serve us -----------------
    local core
    core=$(core_gate)
    if [ "$core" != "$V_HEALTHY" ]; then
        log_err "core is not ready ($core) — the gNB cannot attach; do not blame the gNB"
        echo "$core"
        return
    fi

    # --- 2. N2 / NGAP -------------------------------------------------------
    local n2st e2st
    n2st=$(gnb_sctp_peer_state "$GNB_N2_PEER_PORT")
    e2st=$(gnb_sctp_peer_state "$GNB_E2_PEER_PORT")
    log "SCTP: N2(amf:$GNB_N2_PEER_PORT)=$n2st  E2(e2term:$GNB_E2_PEER_PORT)=$e2st"

    if ! gnb_n2_ok; then
        log_err "no N2 attach to the AMF (SCTP peer port $GNB_N2_PEER_PORT)"
        log_err "log evidence from $GNB_LOG_FILE:"
        gnb_log_grep "$GNB_N2_OK_REGEX"
        gnb_log_grep "$GNB_N2_FAIL_REGEX"
        echo "gate:gnb-n2"
        return
    fi
    # A live SCTP association is not proof of attachment (lib.sh
    # gnb_n2_is_stale): after the peer vanishes without an abort the socket
    # stays ESTABLISHED while the AMF holds no gNB for us.
    if [ "$(gnb_n2_is_stale)" = "yes" ]; then
        log_err "the N2 association is STALE — the AMF does not have this gNB attached"
        log_err "  (restarting the gNB recreates the network namespace and re-ARPs)"
        gnb_log_grep "$GNB_N2_FAIL_REGEX"
        echo "gate:gnb-n2"
        return
    fi
    log "N2 attach: ok"

    # --- 3. E2 (this is only the gNB's own claim — see header) --------------
    if ! gnb_e2_ok; then
        log_err "no E2 connectivity from the gNB to e2term (SCTP peer port $GNB_E2_PEER_PORT)"
        log_err "log evidence from $GNB_LOG_FILE:"
        gnb_log_grep "$GNB_E2_SCTP_OK_REGEX"
        gnb_log_grep "$GNB_E2_OK_REGEX"
        gnb_log_grep "$GNB_E2_FAIL_REGEX"

        # Before blaming the gNB: if the RIC's internal chain is broken, the gNB
        # is the victim, not the cause. Report the RIC's gate instead so the
        # remediator fixes the right layer (and so we do not bounce the gNB
        # pointlessly).
        local ric
        ric=$(ric_internal_gate)
        if [ "$ric" != "$V_HEALTHY" ]; then
            log_err "the RIC's internal chain is not healthy ($ric) — the gNB is the victim"
            echo "$ric"
            return
        fi

        echo "gate:gnb-e2"
        return
    fi
    # The claim is necessary but NOT sufficient: "E2 connected" means SCTP up +
    # E2 Setup Request sent. Whether the RIC ACCEPTED the node is decided by
    # verify-ric.sh from the SDL. Say so explicitly, so a green gNB gate is
    # never mistaken for a working E2 chain.
    if gnb_e2_log_ok; then
        log "E2: SCTP up, and 'E2 Setup procedure successful' is in the log window"
    else
        log_warn "E2: SCTP up, but no 'E2 Setup procedure successful' in the bounded"
        log_warn "    log window. The RIC may have accepted an earlier setup —"
        log_warn "    verify-ric.sh is the authority on acceptance."
    fi

    # --- 4. the O-RU's uplink -----------------------------------------------
    # The gNB can be healthy on N2/E2 while its O-RU stops delivering uplink
    # User-Plane (OFH missing uplink warnings). Name the RU as the faulty party
    # so this is not auto-remediated as a gNB restart.
    local ru_misses
    ru_misses=$(gnb_ru_ofh_miss_count)
    if [ "${ru_misses:-0}" -gt 0 ]; then
        log "OFH: $ru_misses missed incoming User-Plane message(s) in the recent log window"
    fi
    if gnb_ru_ofh_fault; then
        gnb_ru_ofh_report
        echo "$V_GATE_RU"
        return
    fi

    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    gnb_gate | { read -r v; verdict "$v"; }
fi
