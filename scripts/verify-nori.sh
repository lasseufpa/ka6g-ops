#!/usr/bin/env bash
# Gate: is the optional ns-3 simulator (NORI) present, up, and actually talking
#       E2 to the near-RT RIC?
#
# -----------------------------------------------------------------------------
# NORI is the SIMULATED radio: ns-3 runs `nori-testbed-scenario` and speaks
# E2SM-KPM / E2SM-RC to the same E2Term as the real gNB. It is deployed only
# when `nori.enabled` is true in testbed.yaml, which is why this gate is opt-in
# on BOTH sides:
#
#   * the workflow runs it only when `noriGate == true` (rendered from the
#     config by `runner apply`), so a scenario without NORI never sees a red
#     row for a component nobody deployed;
#   * `verify-all.sh` records it as `skipped` unless NORI_ENABLED=1.
#
# Invoked directly, it answers for the Deployment that is actually there, so
# `./verify-nori.sh` is meaningful on a node without any config in hand.
# -----------------------------------------------------------------------------
#
# WHAT IS CHECKED, IN ORDER (first failure wins, so the verdict names one layer):
#
#   1. the Deployment exists            -> gate:nori-missing
#      `apply` recreates it; there is nothing to restart, which is why the
#      workflow does not attempt remediation for this verdict.
#   2. it has an available replica and no container refusing to start
#                                       -> gate:nori-pod
#   3. its log shows E2 traffic         -> gate:nori-e2
#      The simulator prints E2AP messages in both directions: outgoing KPM
#      indications through the ASN.1 codec, incoming control requests prefixed
#      with the E2 agent's name. A pod that is Running with neither is a zombie:
#      ns-3 came up but never attached to the RIC, which no pod phase can show.
#
# A note on `sim_seconds`: with a FINITE value the ns-3 run ends, the container
# exits and Kubernetes restarts it, so the log window briefly holds no E2 lines
# and this gate reports gate:nori-e2 while the restart settles. Use
# `sim_seconds: 0` (continuous) for a deployment the loop is expected to check.
#
# Verdict: healthy | gate:nori-missing | gate:nori-pod | gate:nori-e2 | unknown
#
# Standalone:  ./verify-nori.sh
# Composable:  . ./verify-nori.sh && nori_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# NORI joins a radio namespace; it is the first gNB's unless told otherwise.
NS_NORI="${NS_NORI:-$NS_RAN}"
NORI_DEPLOY="${NORI_DEPLOY:-nori}"

# How much of the log to look at. The simulator is chatty (one block per KPM
# period per slice), so a small window is enough and keeps the step cheap.
NORI_LOG_TAIL="${NORI_LOG_TAIL:-400}"

#: E2 traffic markers, matching BOTH directions:
#:
#:   outgoing indications  `[E2AP ASN] Encoded succesfully` (the codec line)
#:   incoming messages     `[E2SimMod-gNB1] ...` (the agent's prefix)
#:
#: Matching only the incoming side was a real false negative (live, 2026-11-10):
#: the RIC sends control requests only occasionally, so a perfectly healthy
#: simulator that is streaming KPM indications every second shows no `E2SimMod`
#: line in a 60 s window and was reported as `gate:nori-e2`. Conversely, both
#: markers disappear together when the E2 association really drops, which is the
#: case this gate exists to catch.
NORI_E2_PATTERN="${NORI_E2_PATTERN:-E2AP ASN|E2SimMod}"

# nori_e2_ok — is there E2 traffic in the last NORI_LOG_TAIL lines?
nori_e2_ok() {
    local pod
    pod=$(find_pod "$NS_NORI" "$NORI_DEPLOY")
    if [ -z "$pod" ]; then
        log_err "no pod for deployment/$NORI_DEPLOY in $NS_NORI"
        return 1
    fi
    local out
    out=$(kubectl -n "$NS_NORI" logs "$pod" --tail="$NORI_LOG_TAIL" 2>/dev/null) || {
        log_err "cannot read the log of pod $pod"
        return 1
    }
    if [ -z "$out" ]; then
        # An empty log is a measurement problem, not proof of a broken E2 link.
        log_err "pod $pod produced no log output in the last $NORI_LOG_TAIL lines"
        return 1
    fi
    if grep -aE -q -- "$NORI_E2_PATTERN" <<< "$out"; then
        probe "E2 lines seen in $pod"
        return 0
    fi
    log_err "no E2 traffic ($NORI_E2_PATTERN) in the last $NORI_LOG_TAIL lines of $pod"
    return 1
}

nori_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_NORI"; then
        log_err "namespace '$NS_NORI' is not readable"
        echo "gate:nori-missing"
        return
    fi

    if ! deploy_exists "$NS_NORI" "$NORI_DEPLOY"; then
        log_err "deployment/$NORI_DEPLOY is not deployed in $NS_NORI"
        echo "gate:nori-missing"
        return
    fi

    if ! deploy_ready "$NS_NORI" "$NORI_DEPLOY"; then
        log_err "deployment/$NORI_DEPLOY has no available replica"
        echo "gate:nori-pod"
        return
    fi

    # A ready replica can still be a container that keeps failing to start
    # (back-off not yet visible as availableReplicas == 0).
    local signals failing
    signals=$(pod_container_signals "$NS_NORI" "$NORI_DEPLOY")
    failing=$(failing_container "$signals")
    if [ -n "$failing" ]; then
        log_err "container '$failing' of deployment/$NORI_DEPLOY is not starting"
        echo "gate:nori-pod"
        return
    fi

    log "checking the simulator's E2 evidence..."
    if ! nori_e2_ok; then
        echo "gate:nori-e2"
        return
    fi

    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    nori_gate | { read -r v; verdict "$v"; }
fi
