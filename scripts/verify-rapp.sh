#!/usr/bin/env bash
# Gate: is the rApp deployed, and is its A1 control loop actually working?
#
# The rApp is not a Helm release this repository deploys. It is a TOSCA CSAR
# handed to the Non-Rt RIC rAppManager, which primes it and has ONAP ACM deploy
# its chart into `nonrtric`. That gives the check three layers, and the loop
# only cares about the last one:
#
#   1. the Non-Rt RIC components that deploy and feed it   -> dependency
#   2. the Deployment the ACM created (named after the rApp)
#   3. the A1 loop inside it: one PUT to the PMS every 10 s
#
# Layer 3 is the point. Every pod can be Ready, the CSAR uploaded and the rApp
# PRIMED, while not a single policy ever reaches the RIC — and nothing else in
# the loop looks at the A1 path at all. The rApp logs each successful update
# (`Updated policy <id> threshold now: <n>`) and each failure, so a bounded read
# of its own log is the evidence, with no HTTP client and no credentials.
#
# Verdict: healthy | skipped | gate:rapp-deps | gate:rappmanager
#          gate:rapp-pod | gate:rapp-a1 | unknown
#
#   skipped           the rApp pod is younger than RAPP_POLICY_MIN_AGE, so an
#                     empty window would measure its age rather than its health
#   gate:rapp-deps    the `nonrtric` namespace or the PMS is missing/unreadable
#   gate:rappmanager  the rAppManager is not ready: nothing can deploy the rApp
#   gate:rapp-pod     the ACM-created Deployment is absent or not available
#   gate:rapp-a1      running, but the A1 loop is not succeeding (PMS rejects)
#
# `remediate.sh` restarts the Deployment for gate:rapp-pod only. A rejected PUT
# is not fixed by restarting the rApp, so gate:rapp-a1 is report-only.
#
# Standalone:  ./verify-rapp.sh
# Composable:  . ./verify-rapp.sh && rapp_gate
#
# Configuration (all defaulted in lib.sh): NS_NONRTRIC, RAPP_MANAGER_STS,
# RAPP_PMS_STS, RAPP_DEPLOYS, RAPP_POLICY_WINDOW, RAPP_POLICY_MIN_AGE.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# rapp_loop_counts <pod> — print "<ok> <errors>" from the rApp's recent log.
rapp_loop_counts() {
    local pod="$1" output ok err
    if ! output=$(kubectl -n "$NS_NONRTRIC" logs "$pod" \
            --since="$RAPP_POLICY_WINDOW" --limit-bytes="$RAPP_LOG_BYTES" 2>/dev/null); then
        return 1
    fi
    ok=$(printf '%s\n' "$output" | grep -cE "$RAPP_POLICY_OK_REGEX")
    err=$(printf '%s\n' "$output" | grep -cE "$RAPP_POLICY_ERROR_REGEX")
    printf '%s %s\n' "${ok:-0}" "${err:-0}"
}

# rapp_loop_errors <pod> — the error lines themselves, for the failure detail.
rapp_loop_errors() {
    kubectl -n "$NS_NONRTRIC" logs "$1" \
        --since="$RAPP_POLICY_WINDOW" --limit-bytes="$RAPP_LOG_BYTES" 2>/dev/null \
        | grep -E "$RAPP_POLICY_ERROR_REGEX" | tail -n 5 >&2
}

rapp_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_NONRTRIC"; then
        log_err "namespace '$NS_NONRTRIC' does not exist — the Non-Rt RIC (and so the rApp) is not deployed"
        echo "$V_GATE_RAPP_DEPS"
        return
    fi

    # --- 1. the Non-Rt RIC pieces the rApp depends on ---------------------
    if ! sts_ready "$NS_NONRTRIC" "$RAPP_MANAGER_STS"; then
        log_err "$NS_NONRTRIC/$RAPP_MANAGER_STS is not ready — the rAppManager is what deploys and primes the rApp"
        kubectl -n "$NS_NONRTRIC" get sts "$RAPP_MANAGER_STS" -o wide >&2 2>/dev/null
        echo "$V_GATE_RAPPMANAGER"
        return
    fi
    log "Non-Rt RIC: $NS_NONRTRIC/$RAPP_MANAGER_STS ready"

    if ! sts_ready "$NS_NONRTRIC" "$RAPP_PMS_STS"; then
        # Not the rApp's fault, and not restartable from here: the A1 policy
        # management service is another stack's object.
        log_err "$NS_NONRTRIC/$RAPP_PMS_STS is not ready — the rApp publishes its policies through it"
        kubectl -n "$NS_NONRTRIC" get sts "$RAPP_PMS_STS" -o wide >&2 2>/dev/null
        echo "$V_GATE_RAPP_DEPS"
        return
    fi
    log "Non-Rt RIC: $NS_NONRTRIC/$RAPP_PMS_STS ready"

    # --- 2./3. each rApp: the ACM's Deployment, then its A1 loop ----------
    local deploy ready want pod started counts ok err skipped=0 rc=0
    for deploy in $RAPP_DEPLOYS; do
        if ! deploy_exists "$NS_NONRTRIC" "$deploy"; then
            log_err "no Deployment '$deploy' in $NS_NONRTRIC — the ACM has not deployed the rApp"
            log_err "  check the rAppManager and ACM: kubectl -n $NS_NONRTRIC logs $RAPP_MANAGER_STS-0 --tail=50"
            echo "$V_GATE_RAPP_POD"
            return
        fi
        want=$(kubectl -n "$NS_NONRTRIC" get deploy "$deploy" -o jsonpath='{.spec.replicas}' 2>/dev/null)
        ready=$(kubectl -n "$NS_NONRTRIC" get deploy "$deploy" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
        if [ "${ready:-0}" -lt "${want:-1}" ]; then
            log_err "$NS_NONRTRIC/$deploy: ${ready:-0}/${want:-1} replicas available"
            kubectl -n "$NS_NONRTRIC" get pods -o wide >&2 2>/dev/null
            echo "$V_GATE_RAPP_POD"
            return
        fi
        log "$NS_NONRTRIC/$deploy: ${ready}/${want} available"

        pod=$(find_pod "$NS_NONRTRIC" "$deploy")
        if [ -z "$pod" ]; then
            log_err "cannot find a pod of $deploy to read the A1 loop from"
            echo "$V_UNKNOWN"
            return
        fi

        started=$(kubectl -n "$NS_NONRTRIC" get pod "$pod" \
            -o jsonpath='{.status.startTime}' 2>/dev/null)
        if younger_than "$started" "$RAPP_POLICY_MIN_AGE"; then
            log_warn "$pod started at ${started}, younger than ${RAPP_POLICY_MIN_AGE}:"
            log_warn "  it cannot have completed an A1 update yet, so the loop is not judged"
            log_warn "  from an empty window (the pod and Deployment checks already passed)"
            skipped=1
            continue
        fi

        if ! counts=$(rapp_loop_counts "$pod"); then
            log_err "cannot read recent rApp logs from $pod"
            echo "$V_UNKNOWN"
            return
        fi
        ok="${counts%% *}"
        err="${counts##* }"
        log "$deploy: ${ok} policy update(s) and ${err} error(s) in the last ${RAPP_POLICY_WINDOW}"

        if [ "${ok:-0}" -lt "$RAPP_POLICY_MIN_OK" ]; then
            rapp_loop_errors "$pod"
            log_err "$deploy has not updated a policy in ${RAPP_POLICY_WINDOW}"
            log_err "  the A1 path is rApp -> nonrtricgateway:9090/a1-policy/v2 -> ${RAPP_PMS_STS}"
            echo "$V_GATE_RAPP_A1"
            return
        fi
        if [ "${err:-0}" -ge "$RAPP_POLICY_ERROR_THRESHOLD" ] && [ "${err:-0}" -gt "${ok:-0}" ]; then
            rapp_loop_errors "$pod"
            log_err "$deploy: ${err} A1 errors against ${ok} successful updates in ${RAPP_POLICY_WINDOW}"
            log_err "  the PMS is rejecting the policy: check policy type and RIC registration"
            echo "$V_GATE_RAPP_A1"
            return
        fi
        if [ "${err:-0}" -gt 0 ]; then
            # Transient rejections are expected while PMS/ACM settle; the next
            # iteration re-sends. Say so instead of hiding it.
            log_warn "$deploy logged ${err} error(s) and ${ok} update(s) in the window: recovering"
        fi
        rc=0
    done

    if [ "$skipped" -eq 1 ]; then
        echo "$V_SKIPPED"
        return
    fi
    log "rApp A1 loop is updating policies (${RAPP_DEPLOYS})"
    echo "$V_HEALTHY"
    return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    rapp_gate
fi
