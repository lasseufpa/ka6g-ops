#!/usr/bin/env bash
# Gate: is the KPM xApp running and actually subscribed to an E2 node?
#
# The last hop of the chain. A healthy RIC + gNB with an xApp that never
# subscribed looks identical at every other layer: all pods Ready, no metrics
# in InfluxDB. This gate is the only place that shows it.
#
# Verdict: healthy | gate:deps | gate:xapp-sub | unknown
#
# Standalone:  ./verify-xapp.sh
# Composable:  . ./verify-xapp.sh && xapp_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

xapp_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_RICXAPP"; then
        log_err "namespace '$NS_RICXAPP' does not exist — the xApp is not deployed"
        echo "$V_UNKNOWN"
        return
    fi

    # Pods are named ricxapp-<xapp>-<hash>-<hash> and are managed by the RIC's
    # dms_cli, not by a plain Deployment — so match by substring.
    if ! pod_is_running "$NS_RICXAPP" "$XAPP_DEPLOY"; then
        log_err "no Running pod matching '$XAPP_DEPLOY' in $NS_RICXAPP"
        kubectl -n "$NS_RICXAPP" get pods -o wide >&2 2>/dev/null
        echo "$V_GATE_DEPS"
        return
    fi
    log "xApp pod: Running"

    # The authoritative signal is the RIC's own record of subscriptions.
    #
    # We deliberately do NOT ask submgr's REST API: its port could not be
    # confirmed on this testbed, and the SDL key '{submgr_e2SubsDb},<id>' is
    # written precisely when a subscription is created. It proves the outcome
    # rather than the transport.
    local subs
    subs=$(sdl_subs_count)
    if [ "${subs:-0}" -gt 0 ]; then
        log "SDL: ${subs} E2 subscription(s) recorded — xApp is subscribed"
        echo "$V_HEALTHY"
        return
    fi

    log_err "the SDL records no E2 subscription (pattern '${SDL_SUBS_PATTERN}')"

    # Corroborate with the xApp's own log before blaming it.
    local v
    v=$(log_verdict "$NS_RICXAPP" "$XAPP_DEPLOY" "$XAPP_SUB_OK_REGEX" "$XAPP_SUB_FAIL_REGEX")
    case "$v" in
        ok)
            log_warn "the xApp log claims a successful subscription, but nothing was"
            log_warn "recorded in the SDL. The write path to submgr may be broken —"
            log_warn "see state-ownership.md before restarting the xApp."
            log_grep "$NS_RICXAPP" "$XAPP_DEPLOY" "$XAPP_SUB_OK_REGEX"
            echo "gate:xapp-sub"
            ;;
        absent)
            log_err "and the xApp log could not be read (no matching pod or empty log)"
            echo "$V_UNKNOWN"
            ;;
        *)
            log_err "no successful E2 subscription in the xApp log window either"
            log_err "the xApp's reconciliation loop reads E2 nodes from the SDL;"
            log_err "if verify-ric.sh passed, the fault is inside the xApp."
            log_grep "$NS_RICXAPP" "$XAPP_DEPLOY" "$XAPP_SUB_OK_REGEX"
            log_grep "$NS_RICXAPP" "$XAPP_DEPLOY" "$XAPP_SUB_FAIL_REGEX"
            echo "gate:xapp-sub"
            ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    xapp_gate | { read -r v; verdict "$v"; }
fi
