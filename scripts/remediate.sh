#!/usr/bin/env bash
# The disagreement matrix, as code. THIS FILE IS THE SOURCE OF TRUTH for the
# restart cascade — state-ownership.md is its documentation.
#
# The ordering rule: restart the component that OWNS the broken state first,
# then every component that CACHES it, in that order. Restarting an owner
# invalidates its cachers, so the cachers must come after (they re-read fresh
# state). See state-ownership.md.
#
# Usage:
#   ./remediate.sh gate:e2mgr                 # report only (DRY_RUN defaults to true)
#   DRY_RUN=false ./remediate.sh gate:sdl     # actually act
#   ./remediate.sh gate:e2mgr gate:submgr     # several gates in one call
#   ./remediate.sh --auto                     # determine the verdict, then act
#
# Environment:
#   DRY_RUN                 true (default) | false
#   MIN_RESTART_INTERVAL    seconds; refuse to restart a target restarted more
#                           recently than this (default 300). The circuit breaker.
#   ROLLOUT_TIMEOUT         kubectl rollout status timeout (default 300s)
#
# Exit codes:
#   0  actioned (or, in dry-run, would have actioned) / nothing to do
#   1  a restart was attempted and failed
#   3  no automated action exists for this gate — needs a human

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# The gates, so that --auto can determine the verdict itself.
# verify-gnb.sh pulls in verify-core.sh and verify-ric.sh.
# shellcheck source=verify-gnb.sh
. "${SCRIPT_DIR}/verify-gnb.sh"
# shellcheck source=verify-xapp.sh
. "${SCRIPT_DIR}/verify-xapp.sh"

DRY_RUN="${DRY_RUN:-true}"
MIN_RESTART_INTERVAL="${MIN_RESTART_INTERVAL:-300}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-300s}"

EXIT_OK=0
EXIT_FAILED=1
EXIT_NEEDS_HUMAN=3

_rc=0

# ---------------------------------------------------------------------------
# Safety interlock.
#
# restart_target() is the ONLY write in the whole ops tree, so it is worth
# making structurally hard to fire by accident.
#
# Acting requires DRY_RUN=false AND one of:
#   - running inside a pod (the Argo step — the intended execution context), or
#   - ALLOW_LOCAL_APPLY=1 set explicitly.
#
# Without this, a single `DRY_RUN=false` from a workstation with the wrong
# kubeconfig context restarts something in the testbed. That is too easy.
# ---------------------------------------------------------------------------
in_cluster() {
    [ -n "${KUBERNETES_SERVICE_HOST:-}" ] \
        && [ -f /var/run/secrets/kubernetes.io/serviceaccount/token ]
}

# may_apply — may this invocation perform a restart?
may_apply() {
    [ "$DRY_RUN" = "true" ] && return 0   # nothing is written anyway
    if in_cluster; then
        return 0
    fi
    if [ "${ALLOW_LOCAL_APPLY:-0}" = "1" ]; then
        log_warn "ALLOW_LOCAL_APPLY=1 — acting from outside the cluster on purpose"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Target resolution: "ns:kind:name" where name may be a substring.
# RIC deployment names are release-name dependent, so discovery is required.
# ---------------------------------------------------------------------------
resolve_target() {
    local spec="$1" ns kind name real

    ns="${spec%%:*}"; spec="${spec#*:}"
    kind="${spec%%:*}"; name="${spec#*:}"

    case "$kind" in
        deploy)
            if kubectl -n "$ns" get deploy "$name" >/dev/null 2>&1; then
                real="$name"
            else
                real=$(find_deploy "$ns" "$name")
            fi
            ;;
        sts)
            if kubectl -n "$ns" get sts "$name" >/dev/null 2>&1; then
                real="$name"
            else
                real=$(find_statefulset "$ns" "$name")
            fi
            ;;
        *)
            log_err "unsupported kind '$kind' in target '$spec'"
            return 1
            ;;
    esac

    if [ -z "$real" ]; then
        log_warn "target '$spec' not found in namespace '$ns' — skipping"
        return 1
    fi

    printf '%s:%s:%s' "$ns" "$kind" "$real"
}

# restart_target <ns:kind:name>
restart_target() {
    local spec="$1" resolved ns kind name jsonpath ts epoch now age

    resolved=$(resolve_target "$spec") || return 0   # absent target is not fatal
    ns="${resolved%%:*}"; resolved="${resolved#*:}"
    kind="${resolved%%:*}"; name="${resolved#*:}"

    # --- circuit breaker: has this been restarted very recently? -----------
    jsonpath='{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}'
    ts=$(kubectl -n "$ns" get "$kind" "$name" -o jsonpath="$jsonpath" 2>/dev/null)
    if [ -n "$ts" ]; then
        epoch=$(date -d "$ts" +%s 2>/dev/null || echo 0)
        now=$(date +%s)
        age=$(( now - epoch ))
        if [ "$epoch" -gt 0 ] && [ "$age" -lt "$MIN_RESTART_INTERVAL" ]; then
            log_warn "SKIP $ns/$kind/$name — restarted ${age}s ago (< ${MIN_RESTART_INTERVAL}s cooldown)."
            log_warn "     Not flapping it. A persistent fault needs a human."
            return 0
        fi
    fi

    if [ "$DRY_RUN" = "true" ]; then
        log "[DRY-RUN] would restart $ns/$kind/$name"
        return 0
    fi

    if ! may_apply; then
        log_err "REFUSING to restart $ns/$kind/$name: not running inside the cluster."
        log_err "This is a deliberate guard — restart_target() is the only write in ops."
        log_err "  - to see what it would do: leave DRY_RUN=true (the default)"
        log_err "  - to really act from here: ALLOW_LOCAL_APPLY=1 DRY_RUN=false $0 ..."
        return 1
    fi

    log "restarting $ns/$kind/$name"
    if ! kubectl -n "$ns" rollout restart "$kind/$name" >&2; then
        log_err "rollout restart failed for $ns/$kind/$name"
        return 1
    fi
    if ! wait_rollout "$ns" "$kind/$name" "$ROLLOUT_TIMEOUT"; then
        log_err "$ns/$kind/$name did not become ready within $ROLLOUT_TIMEOUT"
        return 1
    fi
    log "$ns/$kind/$name is ready again"
    return 0
}

# run <target>... — restart in order, stop the cascade on the first failure
run() {
    local t
    for t in "$@"; do
        if ! restart_target "$t"; then
            _rc=$EXIT_FAILED
            log_err "cascade aborted at '$t'"
            return 1
        fi
    done
    return 0
}

# ---------------------------------------------------------------------------
# The matrix
# ---------------------------------------------------------------------------
remediate() {
    case "$1" in
        # --- RIC internals ---------------------------------------------------
        # e2term and e2mgr both own E2 state (SCTP associations / node registry).
        # Both invalidate the gNB's cached belief, so the gNB goes last.
        gate:e2term|gate:e2mgr)
            log "gate '$1': e2term/e2mgr own E2 state -> restart owner, then the gNB (cacher)"
            run "$NS_RICPLT:deploy:e2term" \
                "$NS_RICPLT:deploy:e2mgr" \
                "$NS_TP:deploy:$GNB_DEPLOY"
            ;;

        # SDL is where the xApp reads node state from. dbaas owns it, e2mgr
        # writes it, the gNB's registration is gone with it.
        gate:sdl)
            log "gate '$1': dbaas owns the SDL -> restart dbaas, e2mgr, then the gNB"
            run "$NS_RICPLT:sts:dbaas" \
                "$NS_RICPLT:deploy:e2mgr" \
                "$NS_TP:deploy:$GNB_DEPLOY"
            ;;

        gate:submgr)
            log "gate '$1': submgr holds the subscriptions -> restart submgr, then the xApp"
            run "$NS_RICPLT:deploy:submgr" \
                "$NS_RICXAPP:deploy:$XAPP_DEPLOY"
            ;;

        # --- leaves: never cascade -------------------------------------------
        gate:gnb|gate:gnb-n2|gate:gnb-e2)
            log "gate '$1': gNB is a leaf (nobody caches its state) -> restart the gNB only"
            run "$NS_TP:deploy:$GNB_DEPLOY"
            ;;

        gate:xapp|gate:xapp-sub)
            log "gate '$1': xApp is a leaf -> restart the xApp only"
            run "$NS_RICXAPP:deploy:$XAPP_DEPLOY"
            ;;

        # --- core -------------------------------------------------------------
        # Restarting the AMF drops the NGAP association, so the gNB must redo
        # NG setup afterwards.
        gate:core-n2)
            log "gate '$1': core -> restart AMF and UPF, then the gNB (NGAP is gone)"
            run "$NS_TP:deploy:$CORE_AMF" \
                "$NS_TP:deploy:$CORE_UPF" \
                "$NS_TP:deploy:$GNB_DEPLOY"
            ;;

        # --- transport network (Mininet + ONOS) ------------------------------
        #
        # Every one of these is report-only, deliberately. The Mininet topology
        # is sourced from a hostPath tree on the worker (/opt/mininet/runtime)
        # and re-created at pod start, so a blind restart can plausibly make
        # things worse instead of better.
        #
        # The natural candidate to promote later is gate:mininet-path ->
        # restart mininet, then the gNB. Promote it only after you have watched
        # a restart fix it more than once.
        gate:mininet-mode)
            log_err "gate 'mininet-mode': the gNB and core NADs disagree about the topology."
            log_err "Fix = apply the matching NAD pair and recreate both pods. This service"
            log_err "account has no permission to create NADs, by design."
            log_err "See ran-helm-charts/README.md and core-helm-charts/README.md."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:mininet-onos)
            log_err "gate 'mininet-onos': ONOS sees no available switch, or a link is not ACTIVE."
            log_err "Check the ONOS pod and OpenFlow (onos-service:$NS_TP:6653)."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:mininet-path)
            log_err "gate 'mininet-path': the emulated fabric is not carrying packets."
            log_err "Candidates: the Mininet pod's topology/OVS state, or a mode mismatch."
            log_err "  kubectl -n $NS_TP exec deploy/$MININET_DEPLOY -- ovs-vsctl show"
            log_err "  kubectl -n $NS_TP exec deploy/$MININET_DEPLOY -- ovs-ofctl dump-flows br0"
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:mininet-vantage|gate:mininet-deps)
            log_err "gate '$1': the transport network could not be tested or reached."
            log_err "A restart is not the answer on this evidence — investigate first."
            return $EXIT_NEEDS_HUMAN
            ;;

        # --- deliberate non-actions ------------------------------------------
        gate:o1-adapter)
            log_err "gate 'o1-adapter': a sidecar in the OCUDU pod (the O1 adapter or"
            log_err "netconf-server) is failing to start. The gNB itself may be fine."
            log_err "A restart cannot fix this. While the O1 adaptation is in progress"
            log_err "this is an expected state, not a runtime fault."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:gnb-crash)
            log_err "gate 'gnb-crash': the gNB is failing to START (bad CLI argument,"
            log_err "bad config, or a crash on startup)."
            log_err "A restart cannot fix this — it will fail the same way, forever."
            log_err "Check the argument list the entrypoint renders against the OCUDU"
            log_err "commit in use (values_o1.yaml vs values.yaml differ)."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:deps)
            log_err "gate 'deps': a required pod is not running at all."
            log_err "This is a deployment problem, not a runtime hang — no automated action."
            return $EXIT_NEEDS_HUMAN
            ;;

        ""|unknown)
            log_err "no verdict to act on — nothing to do"
            return $EXIT_NEEDS_HUMAN
            ;;

        *)
            log_err "unknown gate '$1' — no action mapped."
            log_err "Add a case arm here AND a row in state-ownership.md."
            return $EXIT_NEEDS_HUMAN
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# --auto: determine the verdict ourselves, in dependency order, and act on the
# first failing gate. This is what the Workflow uses, so that the gate that
# triggered remediation is never stale by the time we act on it.
#
# Order is deliberate:
#   core   — a dead core starves the gNB; do not blame the RAN for it
#   gnb    — its own N2/E2 view; escalates to the RIC internally when the RIC
#            is the broken party (see verify-gnb.sh)
#   ric    — internal health + corroboration of the gNB's claim
#   xapp   — the last hop
# ---------------------------------------------------------------------------
auto_gate() {
    local v
    for v in "$(core_gate)" "$(gnb_gate)" "$(ric_gate)" "$(xapp_gate)"; do
        if [ "$v" != "$V_HEALTHY" ]; then
            printf '%s' "$v"
            return 0
        fi
    done
    printf '%s' "$V_HEALTHY"
}

main() {
    if [ "$#" -eq 0 ]; then
        log_err "usage: $0 <gate-token> [<gate-token>...]"
        log_err "       $0 --auto            # determine the verdict, then act"
        exit $EXIT_NEEDS_HUMAN
    fi

    log "=== ka6g remediate === DRY_RUN=$DRY_RUN MIN_RESTART_INTERVAL=${MIN_RESTART_INTERVAL}s"
    if [ "$DRY_RUN" = "true" ]; then
        log "report-only mode: nothing will be restarted. Set DRY_RUN=false to act."
    fi

    local gates=("$@")

    if [ "$1" = "--auto" ]; then
        local v
        v=$(auto_gate)
        log "--auto verdict: $v"
        if [ "$v" = "$V_HEALTHY" ]; then
            log "everything is healthy — nothing to remediate"
            return $EXIT_OK
        fi
        gates=("$v")
    fi

    local gate
    for gate in "${gates[@]}"; do
        remediate "$gate"
        local rc=$?
        [ "$rc" -gt "$_rc" ] && _rc=$rc
    done

    if [ "$_rc" -eq "$EXIT_NEEDS_HUMAN" ]; then
        log_err "one or more gates have no automated action — a human is needed"
    fi
    return "$_rc"
}

main "$@"
