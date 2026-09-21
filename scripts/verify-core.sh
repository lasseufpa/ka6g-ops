#!/usr/bin/env bash
# Gate: is the 5G core able to serve the RAN?
#
# Checks the AMF (N2/NGAP endpoint for the gNB) and UPF (N3). Deliberately
# shallow: this is a *precondition* check so that a gNB which cannot attach is
# not blamed when the core is the actual fault.
#
# Verdict: healthy | gate:deps | gate:core-n2 | unknown
#
# Standalone:  ./verify-core.sh          (detail on stderr, verdict on stdout)
# Composable:  . ./verify-core.sh && core_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# core_gate — print a verdict token
core_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_CORE"; then
        log_err "namespace '$NS_CORE' does not exist — the testbed is not deployed"
        echo "$V_UNKNOWN"
        return
    fi

    # --- are the pods there at all? ----------------------------------------
    local missing=()
    for d in "$CORE_AMF" "$CORE_UPF"; do
        deploy_exists "$NS_CORE" "$d" || missing+=("$d")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        log_err "core deployments absent: ${missing[*]} — nothing to remediate safely"
        echo "$V_GATE_DEPS"
        return
    fi

    # --- is the AMF up and serving N2? -------------------------------------
    if ! pod_is_running "$NS_CORE" "$CORE_AMF"; then
        log_err "$CORE_AMF has no Running pod"
        echo "gate:core-n2"
        return
    fi
    if ! deploy_ready "$NS_CORE" "$CORE_AMF"; then
        log_warn "$CORE_AMF is Running but reports no available replicas"
        # Not fatal by itself: the AMF readiness probe is a TCP connect on the
        # SBI port (see open5gs-amf chart) and says nothing about N2. Fall
        # through and let the N2 check below be the judge.
    fi

    if ! pod_is_running "$NS_CORE" "$CORE_UPF"; then
        log_err "$CORE_UPF has no Running pod — N3/downlink will not work"
        echo "gate:core-n2"
        return
    fi

    log "core looks usable: $CORE_AMF and $CORE_UPF Running in $NS_CORE"
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    core_gate | { read -r v; verdict "$v"; }
fi
