#!/usr/bin/env bash
# Gate: is the gNB actually attached (N2) and is its E2 claim real (E2)?
#
# =============================================================================
# PROVISIONAL — NOT SAFE TO DRIVE AUTOMATION YET.
#
# The log patterns this script relies on (N2 attach, E2 setup, startup failure)
# were written while the O1-adapter adaptation was still in progress, i.e.
# against a gNB that does not work yet. They are useful as a DIAGNOSTIC — they
# already surfaced the VFIO permission error, the PUSCH/SRS pool-thread
# mismatch, and the fact that the O1 adapter (not the gNB) was crash-looping —
# but they are not a reliable basis for automated restarts.
#
# For that reason the Argo Workflow disables these steps by default
# (gnbGate=false). Re-enable it once a known-good baseline exists, and re-derive
# the regexes in lib.sh from that baseline's logs.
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
#          | gate:core-n2 | gate:gnb-n2 | gate:gnb-e2 | unknown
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

# gnb_n2_ok — true when the latest N2 event in the gNB log is a success
gnb_n2_ok() { [ "$(log_verdict "$NS_TP" "$GNB_DEPLOY" "$GNB_N2_OK_REGEX" "$GNB_FAIL_REGEX")" = "ok" ]; }

# gnb_e2_ok — definition lives in lib.sh (gnb_claims_e2); kept as an alias for
# readability at the call sites below.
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
    local lines culprit
    lines=$(pod_container_signals "$NS_TP" "$GNB_DEPLOY")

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

    # Fall back to the log, which may or may not still hold the error.
    if log_lines "$NS_TP" "$GNB_DEPLOY" | grep -qEi -- "$GNB_CRASH_REGEX"; then
        printf 'gate:gnb-crash'
    fi
}

# gnb_gate — print a verdict token
gnb_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! deploy_exists "$NS_TP" "$GNB_DEPLOY"; then
        log_err "deployment $NS_TP/$GNB_DEPLOY not found — the RAN is not deployed"
        echo "$V_GATE_DEPS"
        return
    fi
    if ! pod_is_running "$NS_TP" "$GNB_DEPLOY"; then
        log_err "$GNB_DEPLOY has no Running pod"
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
        log_grep "$NS_TP" "$GNB_DEPLOY" "$GNB_CRASH_REGEX"
        echo "$crash"
        return
    fi

    # An unreadable log means we cannot judge, which is different from judging
    # badly: report unknown rather than a gate that would trigger remediation.
    local nlines
    nlines=$(log_lines "$NS_TP" "$GNB_DEPLOY" | wc -l)
    if [ "${nlines:-0}" -eq 0 ]; then
        log_err "no log output from $GNB_DEPLOY — cannot determine N2/E2 state"
        log_err "(the pod may write logs to files via PRESERVE_OLD_LOGS, or be too new)"
        echo "$V_UNKNOWN"
        return
    fi
    log "readable log: ${nlines} line(s)"

    # --- 1. precondition: the core must be able to serve us -----------------
    local core
    core=$(core_gate)
    if [ "$core" != "$V_HEALTHY" ]; then
        log_err "core is not ready ($core) — the gNB cannot attach; do not blame the gNB"
        echo "$core"
        return
    fi

    # --- 1. N2 / NGAP -------------------------------------------------------
    log "scanning last $LOG_TAIL log lines of $GNB_DEPLOY for N2..."
    if ! gnb_n2_ok; then
        log_err "no satisfactory N2 attach to the AMF in the current log window"
        log_grep "$NS_TP" "$GNB_DEPLOY" "$GNB_N2_OK_REGEX"
        log_grep "$NS_TP" "$GNB_DEPLOY" "$GNB_FAIL_REGEX"
        echo "gate:gnb-n2"
        return
    fi
    log "N2 attach: ok"

    # --- 2. E2 (this is only the gNB's own claim — see header) --------------
    log "scanning for the gNB's E2 view (claim only, corroborated by verify-ric.sh)..."
    if ! gnb_e2_ok; then
        log_err "the gNB does not report an accepted E2 setup"
        log_grep "$NS_TP" "$GNB_DEPLOY" "$GNB_E2_OK_REGEX"
        log_grep "$NS_TP" "$GNB_DEPLOY" "$GNB_FAIL_REGEX"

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
    log "E2 setup: the gNB claims ok (RIC corroboration is a separate gate)"

    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    gnb_gate | { read -r v; verdict "$v"; }
fi
