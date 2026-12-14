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
#   ./remediate.sh --auto --verify            # ... and report whether it worked
#   ./remediate.sh --reset-budget ns:kind:name
#
# Environment:
#   DRY_RUN                 true (default) | false
#   MIN_RESTART_INTERVAL    seconds; refuse to restart a target restarted more
#                           recently than this (default 300). Flap protection.
#   MAX_ATTEMPTS            restarts of ONE target per window before giving up
#                           and handing over to a human (default 3). Persisted on
#                           the resource, so it survives across runs.
#   ATTEMPT_WINDOW          seconds; the budget window (default 3600)
#   ROLLOUT_TIMEOUT         kubectl rollout status timeout (default 300s)
#   ALLOW_LOCAL_APPLY=1     permit writing from outside the cluster (deliberate)
#
# Exit codes:
#   0  actioned (or, in dry-run, would have actioned) / nothing to do
#   1  a restart was attempted and failed
#   3  needs a human: no automated action for this gate, or the budget is spent

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# The gates, so that --auto can determine the verdict itself.
# verify-gnb.sh pulls in verify-core.sh and verify-ric.sh.
# shellcheck source=verify-gnb.sh
. "${SCRIPT_DIR}/verify-gnb.sh"
# The per-FUNCTION gNB gate: one Deployment per CU/DU split function, each with
# its own planes. Sourced alongside verify-gnb.sh, which remains the single
# monolithic gate and is still the fallback when the scenario names no function.
# shellcheck source=verify-gnb-function.sh
. "${SCRIPT_DIR}/verify-gnb-function.sh"
# shellcheck source=verify-influx.sh
. "${SCRIPT_DIR}/verify-influx.sh"
# shellcheck source=verify-xapp.sh
. "${SCRIPT_DIR}/verify-xapp.sh"
# shellcheck source=verify-ccc-xapp.sh
. "${SCRIPT_DIR}/verify-ccc-xapp.sh"
# shellcheck source=verify-ueransim.sh
. "${SCRIPT_DIR}/verify-ueransim.sh"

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
# Cross-run attempt budget.
#
# MIN_RESTART_INTERVAL stops *simultaneous* flapping but not a slow loop: a
# fault no restart can fix would still be restarted once per cooldown, forever.
# For unattended operation that is unacceptable, so each target carries a small
# durable budget in an annotation on the resource itself:
#
#   ka6g-testbed/restart-budget: "<first-attempt-epoch> <count> <fault>"
#
# After MAX_ATTEMPTS within ATTEMPT_WINDOW the remediator refuses and reports
# "needs a human" (exit 3). The window resets the budget by itself, so a fault
# that recurs next week starts clean rather than being blocked forever.
#
# The third field is the FAULT SIGNATURE (the gate verdict that caused the
# attempt). Without it, a target that spent its budget on one fault is blocked
# for the whole window even after the fault changes — which is exactly how the
# xApp ended up stuck at 3/3 for an InfluxDB problem it never owned. A
# different signature now starts a fresh budget; a missing signature (an
# annotation written by an older version) is adopted without spending a
# restart. That removes the manual `--reset-budget` step from the common case.
#
# Stored on the resource, not in a ConfigMap, for two reasons: it needs no extra
# RBAC (we already have `patch` on exactly these resources), and it cannot drift
# out of sync with the thing it describes.
# ---------------------------------------------------------------------------
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
ATTEMPT_WINDOW="${ATTEMPT_WINDOW:-3600}"
BUDGET_ANNOTATION="ka6g-testbed/restart-budget"

budget_read() {  # <ns> <kind> <name> -> "<first> <count>" or empty
    kubectl -n "$1" get "$2" "$3" \
        -o jsonpath="{.metadata.annotations['ka6g-testbed/restart-budget']}" 2>/dev/null
}

budget_write() {  # <ns> <kind> <name> <first> <count> <fault>
    kubectl -n "$1" annotate --overwrite "$2/$3" \
        "${BUDGET_ANNOTATION}=$4 $5 $6" >/dev/null 2>&1
}

# budget_check <ns> <kind> <name> <fault> — prints "<first> <next-count>";
# returns 1 when the budget is spent.
budget_check() {
    local ns="$1" kind="$2" name="$3" fault="$4" raw first=0 count=0 prev="" now
    now=$(date +%s)
    raw=$(budget_read "$ns" "$kind" "$name")
    if [ -n "$raw" ]; then
        # Format: "<first> <count> [<fault>]". `read` tolerates the missing
        # third field in annotations written by an older version.
        read -r first count prev _ <<< "$raw"
        case "$first" in ''|*[!0-9]*) first=0 ;; esac
        case "$count" in ''|*[!0-9]*) count=0 ;; esac
    fi
    if [ "$first" -eq 0 ] || [ $(( now - first )) -gt "$ATTEMPT_WINDOW" ]; then
        first=$now
        count=0
    fi

    # A different fault is a different problem: give it a fresh budget instead
    # of refusing to act because an unrelated fault already used the attempts.
    # An empty `prev` is an annotation from before this field existed; adopt
    # the new signature (once) so an upgrade cannot strand a target at N/N.
    if [ "${prev:-}" != "${fault:-}" ]; then
        if [ -n "${prev:-}" ]; then
            log_warn "$ns/$kind/$name: fault changed ('${prev}' -> '${fault}') — starting a fresh attempt budget"
        elif [ "$count" -gt 0 ]; then
            log_warn "$ns/$kind/$name: legacy budget without a fault signature — adopting '${fault}'"
        fi
        first=$now
        count=0
    fi

    if [ "$count" -ge "$MAX_ATTEMPTS" ]; then
        log_err "$ns/$kind/$name: attempt budget spent for '${fault}' (${count}/${MAX_ATTEMPTS} within $(( now - first ))s)"
        log_err "Restarting it has not fixed the fault ${count} times; a ${MAX_ATTEMPTS}th will not either."
        log_err "Fix the cause; the budget clears itself if the fault signature changes."
        log_err "To force a retry now: $0 --reset-budget $ns:$kind:$name"
        return 1
    fi
    printf '%s %s' "$first" "$(( count + 1 ))"
}

# reset_budget <ns:kind:name> — clear the annotation after a human has fixed the
# underlying cause, so the loop may try again.
reset_budget() {
    local spec="$1" resolved ns kind name
    resolved=$(resolve_target "$spec") || { log_err "--reset-budget: target '$spec' not found"; return 1; }
    ns="${resolved%%:*}"; resolved="${resolved#*:}"
    kind="${resolved%%:*}"; name="${resolved#*:}"

    if [ "$DRY_RUN" = "true" ]; then
        log "[DRY-RUN] would clear the attempt budget on $ns/$kind/$name"
        return 0
    fi
    if ! may_apply; then
        log_err "REFUSING to write outside the cluster (see may_apply)"
        return 1
    fi
    if kubectl -n "$ns" annotate "$kind/$name" "${BUDGET_ANNOTATION}-" >/dev/null 2>&1; then
        log "attempt budget cleared for $ns/$kind/$name"
    else
        log "no attempt budget was set on $ns/$kind/$name"
    fi
    return 0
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
    local spec="$1" resolved ns kind name jsonpath ts epoch now age budget bfirst bcount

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

    # --- attempt budget: has restarting this already been tried, and failed? -
    # Checked here rather than only at the cooldown, because the cooldown cannot
    # see ACROSS RUNS. It only stops flapping *within* one pass, and now that the
    # loop runs every 10 minutes every run clears a 5-minute cooldown anyway: with
    # no budget, a persistent fault would be restarted again on every single pass,
    # politely, forever. The budget is what makes "it did not work" a state the
    # system can reach.
    #
    # The current gate is the FAULT SIGNATURE: a different fault resets the
    # count, so one unrelated failure cannot block remediation forever.
    if ! budget=$(budget_check "$ns" "$kind" "$name" "${REMEDIATE_GATE:-unknown}"); then
        return 3
    fi
    read -r bfirst bcount <<< "$budget"

    if [ "$DRY_RUN" = "true" ]; then
        log "[DRY-RUN] would restart $ns/$kind/$name (attempt ${bcount}/${MAX_ATTEMPTS} in this window)"
        return 0
    fi

    if ! may_apply; then
        log_err "REFUSING to restart $ns/$kind/$name: not running inside the cluster."
        log_err "This is a deliberate guard — restart_target() is the only write in ops."
        log_err "  - to see what it would do: leave DRY_RUN=true (the default)"
        log_err "  - to really act from here: ALLOW_LOCAL_APPLY=1 DRY_RUN=false $0 ..."
        return 1
    fi

    log "restarting $ns/$kind/$name (attempt ${bcount}/${MAX_ATTEMPTS})"
    # Recorded BEFORE acting: if the restart hangs or the pod dies part-way
    # through, the attempt still counts, so a hanging restart cannot loop
    # forever either.
    budget_write "$ns" "$kind" "$name" "$bfirst" "$bcount" "${REMEDIATE_GATE:-unknown}"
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

# run <target>... — restart in order, stop the cascade on the first failure.
#
# Exit codes are propagated meaningfully: 3 means "a human is needed" (the
# budget is spent) and must not be reported as a plain restart failure, because
# the caller treats those very differently.
run() {
    local t rc
    for t in "$@"; do
        restart_target "$t"; rc=$?
        case "$rc" in
            0) ;;
            3) _rc=$EXIT_NEEDS_HUMAN
               log_err "budget spent at '$t' — stopping the cascade and handing over to a human"
               return 1 ;;
            *) _rc=$EXIT_FAILED
               log_err "cascade aborted at '$t'"
               return 1 ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------------------
# The matrix
# ---------------------------------------------------------------------------
remediate() {
    # Recorded on the attempt budget so that a target restarted to exhaustion
    # for one fault is not blocked when a DIFFERENT fault appears. It is also
    # the only state `run`/`restart_target` need, so it is passed implicitly
    # rather than threaded through every call site.
    REMEDIATE_GATE="$1"
    case "$1" in
        # --- RIC internals ---------------------------------------------------
        # e2term and e2mgr both own E2 state (SCTP associations / node registry).
        # Both invalidate the gNB's cached belief, so the gNB goes last.
        gate:e2term|gate:e2mgr)
            log "gate '$1': e2term/e2mgr own E2 state -> restart owner, then the gNB (cacher)"
            run "$NS_RICPLT:deploy:e2term" \
                "$NS_RICPLT:deploy:e2mgr" \
                "$NS_RAN:deploy:$GNB_DEPLOY"
            ;;

        # SDL is where the xApp reads node state from. dbaas owns it, e2mgr
        # writes it, the gNB's registration is gone with it.
        gate:sdl)
            log "gate '$1': dbaas owns the SDL -> restart dbaas, e2mgr, then the gNB"
            run "$NS_RICPLT:sts:dbaas" \
                "$NS_RICPLT:deploy:e2mgr" \
                "$NS_RAN:deploy:$GNB_DEPLOY"
            ;;

        gate:submgr)
            log "gate '$1': submgr holds the subscriptions -> restart submgr, then the xApp"
            run "$NS_RICPLT:deploy:submgr" \
                "$NS_RICXAPP:deploy:$XAPP_DEPLOY"
            ;;

        # --- leaves: never cascade -------------------------------------------
        #
        # One function per verdict. GNB_DEPLOY is set from GNB_FUNCTION by
        # verify-gnb-function.sh (or from the environment for the monolithic
        # release), so the restart lands on the funcion that owns the plane the
        # token names -- N2 on the CU-CP, E1 on the CU-UP, F1-C on the DU.
        gate:gnb|gate:gnb-n2|gate:gnb-e1|gate:gnb-f1c|gate:gnb-e2)
            log "gate '$1': the gNB function is a leaf (nobody caches its state) -> restart $GNB_DEPLOY only"
            run "$NS_RAN:deploy:$GNB_DEPLOY"
            ;;

        # The DU/CU-CP/CU-UP are healthy; the O-RU is not delivering uplink
        # User-Plane (missing OFH messages). Restarting a gNB function cannot
        # fix an unsynchronized/absent O-RU and would only drop the cell.
        gate:ru)
            log_err "gate 'ru': the O-RU is not delivering uplink User-Plane to the DU."
            log_err "  The DU/CU-CP/CU-UP are healthy — do NOT restart them for this."
            log_err "  Check the gNB node's local PTP synchroniser FIRST (./verify-ptp.sh):"
            log_err "    kubectl -n linuxptp get pods -o wide"
            log_err "  An unlocked linuxptp pod makes the O-RU lose sync and produces these OFH misses."
            log_err "  Then check the O-RU PTP sync and RF state:"
            log_err "    show oru-status    # expect Sync State: SYNCHRONIZED"
            log_err "    show sync-trace    # expect SYNCHRONIZED"
            log_err "  A gNB restart cannot fix an unsynchronized/absent O-RU."
            return $EXIT_NEEDS_HUMAN
            ;;

        # Host PTP is a radio-clock fault, not a gNB fault. Restarting the
        # gNB/DU/CU would only drop the cell and leave the clock unlocked.
        gate:ptp)
            log_err "gate 'ptp': the host linuxptp synchroniser is not healthy/locked."
            log_err "  Do NOT restart the gNB/CU/DU for this — fix linuxptp on the node first."
            log_err "  Check: kubectl -n ${PTP_NAMESPACE:-linuxptp} get pods -o wide"
            log_err "  Run:   ./verify-ptp.sh"
            log_err "  A CrashLoopBackOff is often a chart/image tag mismatch (chart 2.5.0 expects image v4.4_2.4.0)."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:ptp-deps)
            log_err "gate 'ptp-deps': the linuxptp namespace could not be read."
            log_err "That is an RBAC problem in the step pod, not a PTP runtime fault:"
            log_err "  kubectl auth can-i list daemonsets -n linuxptp --as=system:serviceaccount:argo:ka6g-ops"
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:xapp|gate:xapp-sub|gate:xapp-health)
            log "gate '$1': xApp is a leaf -> restart the xApp only"
            run "$NS_RICXAPP:deploy:$XAPP_DEPLOY"
            ;;

        # --- InfluxDB: a real dependency of the KPM xApp ---------------------
        #
        # The xApp gate reports `gate:xapp-influx` when the indication path
        # progressed but the points never landed. The write target owns that
        # state, so the DB is restarted and the xApp's budget is untouched.
        #
        # This arm must be reachable ONLY when the InfluxDB gate itself is
        # healthy: `--auto` evaluates influx_gate BEFORE xapp_gate, so a
        # DB-wide fault is attributed to gate:influx-write first. Reaching
        # gate:xapp-influx therefore means "InfluxDB answers normally but this
        # xApp's client cannot write" — a wedged client connection, which a
        # restart of the xApp does fix.
        gate:influx-write)
            log "gate '$1': InfluxDB owns the write path -> restart the DB (WAL is replayed)"
            run "$NS_DB:sts:$INFLUXDB_STS"
            ;;

        gate:influx-deps)
            log_err "gate 'influx-deps': the InfluxDB StatefulSet is not ready."
            log_err "If it is crash-looping a restart will not help — check its PVC and logs:"
            log_err "  kubectl -n $NS_DB describe pod -l app.kubernetes.io/name=$INFLUXDB_STS"
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:xapp-influx)
            log "gate '$1': InfluxDB is healthy but this xApp cannot write -> restart the xApp"
            run "$NS_RICXAPP:deploy:$XAPP_DEPLOY"
            ;;

        # --- simulated RAN (UERANSIM) ----------------------------------------
        #
        # The fleet has no state anybody else caches: a gNB StatefulSet holds
        # its own NGAP association, a UE StatefulSet its own registrations.  It
        # is a leaf of the core, so the only arm that ever restarts it is this
        # one, and only for the two verdicts a restart can change.
        #
        # The targets are RE-DERIVED here instead of being taken from the
        # verdict, so a member of the fleet that has recovered (or was never
        # broken) is not bounced along with the broken one.
        gate:ueransim-pod)
            local targets
            targets=$(ueransim_unready_targets)
            if [ -z "$targets" ]; then
                log "gate '$1': no simulated StatefulSet is unready any more — nothing to restart"
                return 0
            fi
            log "gate '$1': restarting the simulated StatefulSets that are not ready"
            # shellcheck disable=SC2086  # the targets are one per word, by design
            run $targets
            ;;

        gate:ueransim-ues)
            local targets
            targets=$(ueransim_detached_targets)
            if [ -z "$targets" ]; then
                log "gate '$1': every simulated UE has a session again — nothing to restart"
                return 0
            fi
            log "gate '$1': UEs are up but hold no PDU session -> restart their StatefulSets"
            # shellcheck disable=SC2086
            run $targets
            ;;

        gate:ueransim-missing)
            log_err "gate 'ueransim-missing': a simulated gNB/UE StatefulSet is not"
            log_err "deployed. A restart cannot create it — re-run 'python -m runner apply'"
            log_err "(or check that the UERANSIM release installed cleanly)."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:ueransim-deps)
            log_err "gate 'ueransim-deps': the simulated RAN's namespace could not be read."
            log_err "That is an RBAC problem in the step pod, not a runtime fault:"
            log_err "  kubectl auth can-i list statefulsets -n <sim ns> --as=system:serviceaccount:argo:ka6g-ops"
            return $EXIT_NEEDS_HUMAN
            ;;

        # --- CCC slicing xApp ------------------------------------------------
        # A second xApp, and a second leaf. It is judged only when the KPM gate
        # is healthy (verify-ccc-xapp.sh answers `skipped` otherwise), so a CCC
        # verdict here already means the layers above it are fine.
        gate:ccc|gate:ccc-control)
            log "gate '$1': CCC xApp is a leaf -> restart the CCC xApp only"
            run "$NS_RICXAPP:deploy:$CCC_XAPP_DEPLOY"
            ;;

        # Everything below means the request left the xApp and the gNB did not
        # honour it. Restarting CCC cannot change that answer, so it is reported
        # rather than acted on — the same rule as gate:gnb-crash.
        gate:ccc-deps)
            log_err "gate 'ccc-deps': the CCC xApp pod is not running."
            log_err "It is deployed with dms_cli, not by a plain Deployment:"
            log_err "  dms_cli install ccc-python 1.0.0 ricxapp --overridefile override-values.yaml"
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:ccc-discovery)
            log_err "gate 'ccc-discovery': the gNB does not advertise E2SM-CCC for the target node."
            log_err "Check that controls.ccc_slicing.inventoryName is a CONNECTED DU in the SDL"
            log_err "and that the OCUDU build carries E2SM-CCC (OID 1.3.6.1.4.1.53148.1.6.2.4)."
            return $EXIT_NEEDS_HUMAN
            ;;

        gate:ccc-ack|gate:ccc-failure)
            log_err "gate '$1': the gNB ignored or rejected E2SM-CCC control."
            log_err "The request left the xApp, so this is e2term or RAN side:"
            log_err "  kubectl -n $NS_RICPLT logs deploy/<e2term> --tail=50 | grep 'Successful Outcome 4'"
            log_err "Also verify cell.mcc/mnc/nrCellIdentity match the configured cell."
            return $EXIT_NEEDS_HUMAN
            ;;

        # --- core -------------------------------------------------------------
        # Restarting the AMF drops the NGAP association, so the gNB must redo
        # NG setup afterwards.
        gate:core-n2)
            log "gate '$1': core -> restart AMF and UPF, then the gNB (NGAP is gone)"
            run "$NS_CORE:deploy:$CORE_AMF" \
                "$NS_CORE:deploy:$CORE_UPF" \
                "$NS_RAN:deploy:$GNB_DEPLOY"
            ;;

        # Both of these are the SAME defect: a restarted NF comes back with a
        # new pod IP and the peer that discovered it keeps dialling the old one.
        # `run` restarts in the order given and waits for each rollout, so the
        # list IS the dependency order — never reorder these:
        #   UPF -> SMF -> AMF, because each one discovers the previous.
        gate:core-sbi)
            log "gate '$1': the AMF points at a dead SMF address -> restart SMF, then AMF"
            run "$NS_CORE:deploy:$CORE_SMF" \
                "$NS_CORE:deploy:$CORE_AMF"
            ;;

        gate:core-pfcp)
            log "gate '$1': the SMF points at a dead UPF address -> restart UPF, SMF, then AMF"
            run "$NS_CORE:deploy:$CORE_UPF" \
                "$NS_CORE:deploy:$CORE_SMF" \
                "$NS_CORE:deploy:$CORE_AMF"
            ;;

        # --- rApp / Non-Rt RIC ------------------------------------------------
        # The Deployment is created by ONAP ACM from the rApp chart, so a
        # pod-level restart is safe and is what clears a wedged container. The
        # Non-Rt RIC itself (rAppManager, PMS) belongs to another stack and is
        # never restarted by this loop.
        gate:rapp-pod)
            log "gate '$1': the ACM-created Deployment is the object to restart"
            run "$NS_NONRTRIC:deploy:$RAPP_DEPLOY_FIRST"
            ;;
        # A rejected PUT is not fixed by restarting the rApp: the PMS/ACM side
        # owns that state, and the rApp re-sends on its own timer anyway.
        gate:rapp-a1)
            log_err "gate:rapp-a1: the rApp runs but its A1 updates are failing."
            log_err "  Check the policy type and the RIC registration:"
            log_err "    kubectl -n $NS_NONRTRIC logs deploy/$RAPP_DEPLOY_FIRST --tail=50"
            log_err "    kubectl -n $NS_NONRTRIC logs $RAPP_PMS_STS-0 --tail=50"
            log_err "  Report-only: no restart (the rApp retries every 10 s)."
            ;;
        gate:rapp-deps|gate:rappmanager)
            log_err "gate '$1': the Non-Rt RIC is a prerequisite this loop does not own."
            log_err "  It is installed by the Non-Rt RIC install, not by the runner."
            ;;

        # --- transport network (Mininet + ONOS) ------------------------------
        #
        # Every one of these is report-only, deliberately. The Mininet topology
        # comes from the chart ConfigMap and the pod's namespaces are re-created
        # at pod start, so a blind restart can plausibly make things worse
        # instead of better.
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
#   ueransim — the simulated RAN: a leaf of the core, so it is judged after it
#            and never blames (or restarts) anything else
#   ric    — internal health + corroboration of the gNB's claim
#   influx — the KPM xApp's write target. BEFORE the xApp, so a DB-wide fault
#            is never misattributed to the xApp (which is what made the loop
#            restart the xApp three times for an InfluxDB stall on 2026-10-24)
#   xapp   — the KPM xApp, the last hop of the indication path
#   ccc    — downstream of KPM, so it is asked LAST and answers `skipped` while
#            KPM is unhealthy; without it here, --auto would report "nothing to
#            remediate" while the CCC gate is the one failing.
# ---------------------------------------------------------------------------
# gnb_function_verdicts — one verdict per gNB function, in order.
#
# A monolithic gNB is ONE function and a CU/DU split is three, and the loop
# names them in `gnbAssertions` (passed here as GNB_FUNCTIONS). Judging only the
# monolithic release — the behaviour before the split existed — made `--auto`
# report `deployment ran/ocudu-gnb not found` on a split testbed and never look
# at the function that was actually broken.
#
# `gnb_gate` stays the fallback: a hand run without GNB_FUNCTIONS behaves exactly
# as before.
gnb_function_verdicts() {
    local f list
    list=$(printf '%s' "${GNB_FUNCTIONS:-}" | tr -d '[]" ' | tr ',' ' ')
    if [ -z "${list// /}" ]; then
        gnb_gate
        return
    fi
    for f in $list; do
        GNB_FUNCTION="$f" gnb_function_gate
        printf '\n'
    done
}

auto_gate() {
    local v
    for v in "$(core_gate)" $(gnb_function_verdicts) "$(ueransim_gate)" "$(ric_gate)" "$(influx_gate)" "$(xapp_gate)" "$(ccc_gate)"; do
        if [ "$v" != "$V_HEALTHY" ] && [ "$v" != "$V_SKIPPED" ]; then
            printf '%s' "$v"
            return 0
        fi
    done
    printf '%s' "$V_HEALTHY"
}

usage() {
    cat >&2 <<'EOF'
ka6g remediate — apply the restart cascade for a gate verdict

Usage:
  ./remediate.sh <gate-token>...          act on the given verdicts
  ./remediate.sh --auto                   determine the verdict, then act
  ./remediate.sh --auto --verify          ... and report whether it was fixed
  ./remediate.sh --reset-budget <ns:kind:name>
  ./remediate.sh --help

Environment:
  DRY_RUN               true (default) | false
  MIN_RESTART_INTERVAL  s; do not restart a target restarted more recently (300)
  MAX_ATTEMPTS          restarts of one target per window before giving up (3)
  ATTEMPT_WINDOW        s; the budget window (3600)
  ROLLOUT_TIMEOUT       kubectl rollout status timeout (300s)
  ALLOW_LOCAL_APPLY=1   permit writing from outside the cluster (deliberate)

Exit codes: 0 ok | 1 a restart failed | 3 needs a human (no action, or budget spent)
EOF
}

main() {
    local do_verify=0
    local gates=()

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --auto)
                gates=(--auto); shift ;;
            --verify)
                do_verify=1; shift ;;
            --reset-budget)
                shift
                if [ "$#" -eq 0 ]; then
                    log_err "--reset-budget needs a target: ns:kind:name"
                    exit $EXIT_NEEDS_HUMAN
                fi
                reset_budget "$1"
                exit "$?" ;;
            --help|-h)
                usage; exit 0 ;;
            -*)
                log_err "unknown option '$1'"
                usage
                exit $EXIT_NEEDS_HUMAN ;;
            *)
                gates+=("$1"); shift ;;
        esac
    done

    if [ "${#gates[@]}" -eq 0 ]; then
        usage
        exit $EXIT_NEEDS_HUMAN
    fi

    log "=== ka6g remediate === DRY_RUN=$DRY_RUN MIN_RESTART_INTERVAL=${MIN_RESTART_INTERVAL}s MAX_ATTEMPTS=${MAX_ATTEMPTS}/${ATTEMPT_WINDOW}s"
    if [ "$DRY_RUN" = "true" ]; then
        log "report-only mode: nothing will be restarted. Set DRY_RUN=false to act."
    fi

    # Snapshot the verdict before acting, so --verify reports the transition
    # rather than only the final state (which cannot tell "it worked" from
    # "it was already fine").
    local before=""
    if [ "$do_verify" = "1" ]; then
        before=$(auto_gate)
        log "--verify: state before = $before"
    fi

    if [ "${gates[0]}" = "--auto" ]; then
        local v
        v=$(auto_gate)
        log "--auto verdict: $v"
        if [ "$v" = "$V_HEALTHY" ]; then
            log "everything is healthy — nothing to remediate"
            return $EXIT_OK
        fi
        gates=("$v")
    fi

    local gate rc
    for gate in "${gates[@]}"; do
        remediate "$gate"
        rc=$?
        [ "$rc" -gt "$_rc" ] && _rc=$rc
    done

    # --verify closes the loop. Acting without checking is exactly how a
    # "recovery" becomes a flap loop. The Argo workflow does this with separate
    # wait/assert steps; doing it here too means cron and manual use get it.
    if [ "$do_verify" = "1" ]; then
        local after
        after=$(auto_gate)
        log "--verify: state after  = $after (was ${before:-?})"
        if [ "$after" = "$V_HEALTHY" ]; then
            log "the fault is resolved."
        else
            log_err "the fault is NOT resolved — the action did not fix it."
            [ "$_rc" -lt "$EXIT_NEEDS_HUMAN" ] && _rc=$EXIT_NEEDS_HUMAN
        fi
    fi

    if [ "$_rc" -eq "$EXIT_NEEDS_HUMAN" ]; then
        log_err "needs a human: no automated action for this gate, or the attempt budget is spent"
    fi
    return "$_rc"
}

main "$@"
