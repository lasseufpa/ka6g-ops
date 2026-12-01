#!/usr/bin/env bash
# Gate: is the CCC (E2SM-CCC) slicing xApp actually controlling the RAN?
#
# This is the last hop of the *control* path, and it has a different shape from
# the KPM gate next door. CCC does not subscribe to E2: it sends
# RICcontrolRequest (RMR 12040) either on a timer (test mode) or when a KPM
# threshold is crossed (dynamic mode), and the gNB answers
# RICcontrolAcknowledge (12041) or RICcontrolFailure (12042). So "pod Running"
# proves nothing here, and neither does "no subscription failures" — there are
# no subscriptions to fail.
#
# Dependency: CCC is downstream of KPM, in both modes. The KPM xApp is its data
# source in dynamic mode, and the KPM gate is the evidence that the E2 node is
# registered and indications are flowing in either mode. So this gate runs the
# KPM gate first and answers `skipped` when that is not healthy. skipped is
# neither a pass (assert-healthy prints it) nor a failure (it never triggers
# remediation), which keeps the FIRST failing gate pointing at the broken layer.
#
# Verdict: healthy | skipped | unknown
#          gate:ccc-deps       the CCC pod is not Running
#          gate:ccc-discovery  the gNB does not advertise E2SM-CCC for the target
#          gate:ccc-control    sends failing, or enabled but no control activity
#          gate:ccc-ack        accepted locally, and neither this xApp nor the
#                              gNB log shows an acknowledgement
#          gate:ccc-failure    RICcontrolFailure, or an ACK with rejected policies
#
# NOTE: an ACK that the platform routed to a DIFFERENT xApp is NOT a failure.
# rtmgr adds a 12041 route for every xApp (see lib.sh gnb_control_ack_window),
# so the gate falls back to the gNB's own 'Sending E2 RIC Control Acknowledge'
# log line before reporting gate:ccc-ack.
#
# Standalone:  ./verify-ccc-xapp.sh
# Composable:  . ./verify-ccc-xapp.sh && ccc_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# The KPM gate, for the dependency check. Transitive sourcing is deliberate and
# the same pattern verify-gnb.sh uses for verify-ric.sh.
#
# Deliberately NOT XAPP_NAME/XAPP_DEPLOY: remediate.sh still uses $XAPP_DEPLOY
# for gate:xapp and gate:submgr, so overwriting it here would make the CCC gate
# restart the KPM xApp.
# shellcheck source=verify-xapp.sh
. "${SCRIPT_DIR}/verify-xapp.sh"

CCC_XAPP_DEPLOY="${CCC_XAPP_DEPLOY:-ricxapp-ccc-python}"
# CCC controls the DU E2 function only (config-file.json inventoryName is a
# gnbd_* node); the CU-CP/CU-UP agents (gnb_/gnbc_) never receive CCC control.
CCC_TARGET_PREFIX="${CCC_TARGET_PREFIX:-gnbd_}"
# Where to look for the gNB-side acknowledgement of a CCC control.
#
# The witness reads the log of the function that OWNS the controlled E2 node.
# On a monolithic gNB that is the default ($GNB_DEPLOY). On a CU/DU split it is
# not: the controlled node is a gnbd_* (the DU), the monolithic release does not
# exist, so the witness found no pod, answered "unreadable", and the gate fell
# through to gate:ccc-ack although the RAN HAD acknowledged. Measured
# 2026-12-01: that turned every split pass into a second full assertion attempt
# (~150 s) and pushed runs into their deadline. The mapping follows
# CCC_TARGET_PREFIX, so pointing the xApp at another function's agent moves the
# witness with it.
ccc_witness_point_at_target() {
    local suffix container log deploy
    case "$CCC_TARGET_PREFIX" in
        gnbd_*)  suffix='-du$';    container=ocudu-du;    log=/var/log/ocudu/current/gnb.log ;;
        gnbc_*)  suffix='-cu-up$'; container=ocudu-cu-up; log=/var/log/ocudu/cu_up.log ;;
        gnb_*)   suffix='-cu-cp$'; container=ocudu-cu-cp; log=/var/log/ocudu/cu_cp.log ;;
        *)       return 0 ;;
    esac
    deploy=$(kubectl -n "$NS_RAN" get deploy -o name 2>/dev/null \
        | sed 's|.*/||' | grep -E -- "$suffix" | head -n1)
    # A monolithic release has none of those names: keep the defaults.
    [ -n "$deploy" ] || return 0
    [ "$deploy" = "$GNB_DEPLOY" ] && return 0
    GNB_DEPLOY="$deploy"
    GNB_CONTAINER_NAME="$container"
    GNB_LOG_FILE="$log"
    export GNB_DEPLOY GNB_CONTAINER_NAME GNB_LOG_FILE
    log "gNB-log witness -> $NS_RAN/$GNB_DEPLOY (the function that owns the controlled node)"
}
# The activity window. Test mode sends every test_interval_seconds (10 s), so
# 5 minutes holds dozens of send/ACK pairs.
CCC_WINDOW="${CCC_WINDOW:-5m}"
# Only consulted when there is NO activity at all, to separate "enabled but
# stuck" from "deliberately disabled". The lifecycle lines are startup-only, so
# they are read over a much wider window.
CCC_STARTUP_WINDOW="${CCC_STARTUP_WINDOW:-6h}"
CCC_REQUIRE_KPM="${CCC_REQUIRE_KPM:-1}"
# A single failed send is tolerated while the loop retries; a repeated one is not.
CCC_SEND_FAIL_THRESHOLD="${CCC_SEND_FAIL_THRESHOLD:-3}"
# When no RICcontrolAcknowledge reaches this xApp, check whether the gNB
# acknowledged it anyway. rtmgr gives EVERY xApp a 12041 route (see lib.sh,
# gnb_control_ack_window), so the ACK can be delivered to another xApp on a
# multi-xApp RIC. Same window as the send/ACK scan by default.
CCC_GNB_ACK_WINDOW="${CCC_GNB_ACK_WINDOW:-$CCC_WINDOW}"

# has <ERE> <text> — does <text> contain a line matching <ERE>?
#
# NOT `printf '%s\n' "$text" | grep -qE ...`, which is wrong here in a way that
# fails silently. lib.sh sets `pipefail`; `grep -q` exits at the FIRST match,
# printf then takes SIGPIPE (141), and the pipeline's status is 141 — so a
# MATCH is read as a miss. That is exactly how an earlier revision of this gate
# reported a healthy, fully-acknowledged control stream as gate:ccc-ack. A
# here-string has no writer process, so grep's own status is the only status.
has() { grep -qE -- "$1" <<< "$2"; }

ccc_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    # --- 0. the dependency: do not judge CCC while KPM is unhealthy ---------
    # The KPM gate is re-run here rather than cached from the workflow's earlier
    # check-xapp step: the dependency is judged from live state at the moment
    # CCC is judged, which is the same reason remediate.sh uses --auto.
    if [ "$CCC_REQUIRE_KPM" = "1" ]; then
        local kpm
        kpm=$(xapp_gate)
        if [ "$kpm" != "$V_HEALTHY" ]; then
            log_err "KPM gate is '$kpm' — CCC is downstream of it; not judging CCC"
            echo "$V_SKIPPED"
            return
        fi
        log "KPM gate is healthy — evaluating CCC"
    fi

    if ! ns_exists "$NS_RICXAPP"; then
        log_err "namespace '$NS_RICXAPP' does not exist — the CCC xApp is not deployed"
        echo "$V_GATE_DEPS"
        return
    fi

    # Pods are ricxapp-ccc-python-<hash>-<hash>, managed by dms_cli rather than
    # a plain Deployment, so match by substring (same rule as verify-xapp.sh).
    if ! pod_is_running "$NS_RICXAPP" "$CCC_XAPP_DEPLOY"; then
        log_err "no Running pod matching '$CCC_XAPP_DEPLOY' in $NS_RICXAPP"
        kubectl -n "$NS_RICXAPP" get pods -o wide >&2 2>/dev/null
        echo "$V_GATE_DEPS"
        return
    fi
    log "CCC xApp pod: Running"

    local pod out
    pod=$(find_pod "$NS_RICXAPP" "$CCC_XAPP_DEPLOY")
    if [ -z "$pod" ]; then
        log_err "cannot find the CCC xApp pod to read its logs"
        echo "$V_UNKNOWN"
        return
    fi
    if ! out=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$CCC_WINDOW" 2>/dev/null); then
        log_err "cannot read recent CCC logs from $pod"
        echo "$V_UNKNOWN"
        return
    fi
    if [ "$PROBE" = "1" ]; then
        printf '%s\n' "$out" \
            | grep -E 'CCC|SlicingDecisionEngine|RIC Control|KpmMetricsHandler' >&2 || true
    fi

    # --- 1. the gNB has to advertise E2SM-CCC ------------------------------
    # SdlManager.discover_ran_function_id() falls back to a hardcoded id and
    # hwxapp then logs "dynamically discovered ... ranFunctionId=N" either way,
    # so THAT line proves nothing. The warning below is the honest signal, and
    # the control loop re-queries every poll_interval_seconds (~5 s), so it is
    # present in any window when the function is really missing.
    #
    # Judge only the node(s) this gate is about (CCC_TARGET_PREFIX). The xApp
    # polls EVERY entry of controls.ccc_slicing.targets, and a second E2 node
    # may advertise E2SM-CCC under a non-standard ran_function_oid (observed
    # 2026-11-02: gnb_268_341_00000001 reports 1.3.6.1.4.1.53148.1.3.2.2 with a
    # hex-encoded definition while answering CCC control on ranFuncId 4). A
    # blanket grep turned that one foreign node into a red gate for the whole
    # testbed even though every configured target was sending and acking.
    local discovery_nodes target_missing off_target
    discovery_nodes=$(printf '%s\n' "$out" \
        | grep -oE "no matching RAN function found for '[^']+'" \
        | sed -E "s/.*for '([^']+)'.*/\1/" | sort -u)
    if [ -n "$discovery_nodes" ]; then
        target_missing=$(printf '%s\n' "$discovery_nodes" | grep -E "^${CCC_TARGET_PREFIX}" || true)
        if [ -n "$target_missing" ]; then
            log_err "the gNB does not advertise the E2SM-CCC RAN function for the target E2 node(s):"
            log_err "  $(printf '%s\n' "$target_missing" | tr '\n' ' ')"
            log_err "  check that controls.ccc_slicing.targets[].inventoryName matches a CONNECTED"
            log_err "  DU in the SDL, and that the OCUDU build includes E2SM-CCC"
            log_err "  (OID 1.3.6.1.4.1.53148.1.6.2.4)"
            echo "gate:ccc-discovery"
            return
        fi
        off_target=$(printf '%s\n' "$discovery_nodes" | grep -vE "^${CCC_TARGET_PREFIX}" | tr '\n' ' ')
        log "non-target E2 node(s) without a discoverable E2SM-CCC function: ${off_target}"
        log "  the xApp uses its fallback ranFunctionId for them; only '${CCC_TARGET_PREFIX}*' is judged here"
    fi

    # --- 2. sends that fail locally are CCC's own fault --------------------
    local send_failures
    send_failures=$(printf '%s\n' "$out" | grep -cE \
        'RMR send failed for RIC Control Request|failed to send control to|Failed to APER-encode RICcontrolRequest')
    if [ "${send_failures:-0}" -ge "$CCC_SEND_FAIL_THRESHOLD" ]; then
        log_err "CCC failed to send ${send_failures} control request(s) within $CCC_WINDOW"
        echo "gate:ccc-control"
        return
    fi

    # --- 3. is the control path actuating? --------------------------------
    local target sent test_mode metrics_in
    target=$(printf '%s\n' "$out" \
        | grep -oE "control sent successfully to ${CCC_TARGET_PREFIX}[^ ;]+" \
        | awk '{print $NF}' | sort -u | head -n1)
    sent=$(printf '%s\n' "$out" | grep -c 'control sent successfully to')
    test_mode=$(printf '%s\n' "$out" | grep -c 'SlicingDecisionEngine TEST:')
    metrics_in=$(printf '%s\n' "$out" | grep -c 'KpmMetricsHandler: received KPM metrics report')

    if [ -z "$target" ]; then
        # Test mode FIRST. The KPM 30001 handler is registered in BOTH modes, so
        # `metrics_in > 0` is true in test mode as well — checking it first would
        # let a stalled test-mode send loop report healthy just because KPM
        # metrics are still arriving. Only the absence of the TEST marker means
        # this really is dynamic mode.
        if [ "${test_mode:-0}" -gt 0 ]; then
            log_err "test mode is running but no control request was sent successfully in $CCC_WINDOW"
            echo "gate:ccc-control"
            return
        fi
        if [ "${metrics_in:-0}" -gt 0 ]; then
            # Dynamic mode: KPM reports are arriving from the KPM xApp and no
            # threshold was crossed, so there is nothing to actuate. That is a
            # healthy state, not a fault — the data path is proven above.
            log "dynamic mode (no TEST marker): ${metrics_in} KPM metric report(s) received, no control action required"
            echo "$V_HEALTHY"
            return
        fi
        # No activity at all. First exclude the case where the xApp process is
        # not actually running: ricxappframe keeps the container alive after the
        # Python side dies, so every signal above is absent for the same reason
        # and the pod phase cannot tell us. Actionable, because a restart is the
        # only way to get a fresh process (the attempt budget bounds it).
        local init_failure
        if init_failure=$(xapp_init_failure "$NS_RICXAPP" "$pod") && [ -n "$init_failure" ]; then
            log_err "the CCC xApp process died during framework init — the container only"
            log_err "  looks alive because the RMR thread keeps logging:"
            printf '%s\n' "$init_failure" | sed 's/^/    /' >&2
            log_err "  restarting the xApp is the only way to get a fresh process; if this"
            log_err "  recurs the host is out of fs.inotify.max_user_instances"
            echo "gate:ccc-control"
            return
        fi

        # Decide whether the silence is a choice or a fault; the lifecycle lines
        # are startup-only, hence the wider read.
        local startup
        startup=$(kubectl -n "$NS_RICXAPP" logs "$pod" --since="$CCC_STARTUP_WINDOW" 2>/dev/null)
        if has 'SlicingDecisionEngine DISABLED' "$startup"; then
            log_err "ccc_slicing.enabled=false in config — CCC is deliberately idle"
            echo "$V_SKIPPED"
            return
        fi
        if has 'SlicingDecisionEngine ENABLED' "$startup"; then
            log_err "slicing engine is ENABLED but produced no control activity in $CCC_WINDOW"
            log_err "  no periodic test allocation, no KPM metric intake, no send"
            echo "gate:ccc-control"
            return
        fi
        log_err "no lifecycle marker in the last $CCC_STARTUP_WINDOW either, so a disabled"
        log_err "  engine cannot be told from a stuck one. Reporting 'unknown', not a fault."
        echo "$V_UNKNOWN"
        return
    fi
    log "CCC is sending control to $target (${sent} successful send(s) in $CCC_WINDOW)"

    # --- 4. did the gNB answer? ------------------------------------------
    # The MEID in these handler logs is not decoded before formatting, so it
    # appears as b'gnbd_...' rather than gnbd_... — accept both shapes.
    #
    # Two different ACK lines exist and only the first is guaranteed:
    #   CCC Control ACK received from b'<meid>'      (on arrival — always logged)
    #   CCC Control ACK from <meid> (reqId=...)      (after decoding, newer builds)
    # Gate on arrival, not on the decode, so a logging refactor cannot silently
    # turn this check into a no-op.
    if has "CCC Control FAILURE received from (b')?${CCC_TARGET_PREFIX}" "$out"; then
        log_err "the gNB returned RICcontrolFailure for a ${CCC_TARGET_PREFIX}* node"
        printf '%s\n' "$out" | grep 'CCC Control FAILURE' | tail -n 3 >&2 || true
        echo "gate:ccc-failure"
        return
    fi

    # An acknowledgement we cannot decode is a failure, not a success.
    if has 'Failed to decode E2AP CCC Control response|Could not parse control outcome JSON' "$out"; then
        log_err "the gNB answered, but the CCC xApp could not decode the control outcome"
        printf '%s\n' "$out" | grep -E 'Failed to decode E2AP CCC Control|Could not parse control outcome' \
            | tail -n 3 >&2 || true
        echo "gate:ccc-failure"
        return
    fi

    if ! has "CCC Control ACK( received)? from (b')?${target}" "$out"; then
        # Before blaming the control path, ask the RAN. On a RIC with more than
        # one xApp, rtmgr's generated table gives EVERY xApp a 12041 route, so
        # RMR may hand the ACK to another xApp (observed live: the KPM xApp's
        # default_handler logged msg type 12041 about 6x/min while the CCC xApp
        # saw none). The gNB's own log settles whether the control was applied.
        local gnb_ack coverage acked
        ccc_witness_point_at_target
        if gnb_ack=$(gnb_control_ack_window "$CCC_GNB_ACK_WINDOW"); then
            read -r coverage acked <<< "$gnb_ack"
            if [ "${acked:-0}" -gt 0 ]; then
                log_warn "${target}: no ACK reached THIS xApp in $CCC_WINDOW, but the gNB acknowledged ${acked} control request(s) in the last ${CCC_GNB_ACK_WINDOW}"
                log_warn "  rtmgr gives every xApp a 12041 route, so RMR can deliver the ACK to another xApp;"
                log_warn "  the RAN accepted the control, so this is a platform routing artefact, not a CCC fault."
                echo "$V_HEALTHY"
                return
            fi
            if [ "${coverage:-partial}" != "full" ]; then
                log_err "${target}: no RICcontrolAcknowledge reached this xApp and the gNB log tail"
                log_err "  covers less than ${CCC_GNB_ACK_WINDOW}s, so a gNB ACK cannot be ruled in or out."
                echo "$V_UNKNOWN"
                return
            fi
        else
            log_warn "cannot read the gNB log to corroborate the control acknowledgement"
        fi

        # No ACK here AND (the gNB did not acknowledge, or the gNB log showed
        # none over full coverage). This is a real gap: e2term -> gNB side.
        log_err "${target}: control requests were sent but no RICcontrolAcknowledge arrived in $CCC_WINDOW"
        log_err "  the request left the xApp, so the gap is e2term/gNB side:"
        log_err "  kubectl -n $NS_RICPLT logs deploy/<e2term> --tail=50 | grep 'Successful Outcome 4'"
        echo "gate:ccc-ack"
        return
    fi
    log "RICcontrolAcknowledge received for $target"

    # An ACK can still report per-cell rejections: the control was accepted but
    # the configuration inside it was not applied. The line is wrapped in the
    # JSON log record, so the number is matched without anchoring to end-of-line.
    local rejected
    rejected=$(printf '%s\n' "$out" \
        | grep -E 'CCC Control ACK from' \
        | grep -oE 'failed=[0-9]+' \
        | cut -d= -f2 \
        | awk '$1 > 0' | wc -l | tr -d ' ')
    if [ "${rejected:-0}" -gt 0 ]; then
        log_err "${target}: ${rejected} ACK(s) reported rejected configuration structures (failed>0)"
        echo "gate:ccc-failure"
        return
    fi

    log "CCC control loop is healthy: ${sent} send(s) acknowledged by $target"
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    ccc_gate | { read -r v; verdict "$v"; }
fi
