#!/usr/bin/env bash
# Gate: is the 5G core able to serve the RAN?
#
# Checks the AMF (N2/NGAP endpoint for the gNB) and UPF (N3). Deliberately
# shallow: this is a *precondition* check so that a gNB which cannot attach is
# not blamed when the core is the actual fault.
#
# Plus one depth check that the pod states cannot give: whether the NFs can
# still reach each other. Every NF gets a new pod IP when it is recreated, and a
# peer that already discovered it keeps dialling the old one, so "all pods
# Running" is not the same as "the core works".
#
# Verdict: healthy | gate:deps | gate:core-n2 | gate:core-sbi | gate:core-pfcp | unknown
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

    # --- can the NFs still reach each other? --------------------------------
    # Pod states cannot answer this: the failure mode is a *healthy* AMF
    # dialling a pod IP that no longer exists (see lib.sh amf_sbi_stale).
    local stale
    stale=$(amf_sbi_stale)
    if [ "$stale" = "yes" ]; then
        log_err "the AMF cannot reach the SMF: it keeps dialling an SBI peer that no"
        log_err "  longer exists, so every PDU-session setup is answered with"
        log_err "  'payload was not forwarded'. An NF was recreated and came back with a"
        log_err "  new pod IP; restarting the AMF makes it re-discover the SMF."
        echo "gate:core-sbi"
        return
    fi

    stale=$(smf_pfcp_stale)
    if [ "$stale" = "yes" ]; then
        log_err "the SMF cannot reach the UPF: it keeps dialling a PFCP peer that no"
        log_err "  longer exists, so sessions are created and then torn down."
        echo "gate:core-pfcp"
        return
    fi

    log "core looks usable: $CORE_AMF and $CORE_UPF Running in $NS_CORE"
    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    core_gate | { read -r v; verdict "$v"; }
fi
