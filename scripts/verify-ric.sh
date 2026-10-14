#!/usr/bin/env bash
# Gate: is the near-RT RIC chain able to carry an E2 node, and does it
#       corroborate the gNB's E2 claim?
#
# Two distinct questions, checked in this order:
#
#   A. INTERNAL HEALTH — is each RIC hop up, independent of any gNB?
#      e2term -> e2mgr -> dbaas/SDL -> submgr
#      These do NOT depend on the gNB being connected.
#
#   B. CORROBORATION — when the gNB claims E2 is connected, does the RIC agree?
#
# (B) is deliberately SKIPPED when the gNB is not claiming E2: a RIC whose
# registry is empty simply because no gNB ever attached is not broken, and
# reporting it as gate:e2mgr would send the remediator after the wrong layer.
#
# SIGNALS — the gating ones were verified against the live testbed:
#   verified   pod liveness (deployments named deployment-ricplt-*)
#   verified   redis-cli PONG in the dbaas pod
#   verified   SDL keys '{e2Manager},RAN:<id>' and '{submgr_e2SubsDb},<id>'
#   verified   `kubectl exec <e2mgr-pod> -- curl localhost:3800/v1/nodeb/states`
#
#   NOT verified, hence NOT used for gating: reaching the RIC REST APIs via a
#   Service ClusterIP. On this testbed that path was refused from every pod
#   tried, even though the Endpoints were populated. The SDL is the
#   authoritative source for what the xApp can see, so the gate uses that and
#   treats the REST API as a diagnostic. An unreachable API is ambiguous —
#   acting on it could mean restarting the RIC because of a detection bug.
#
# Verdict: healthy | gate:deps | gate:e2mgr | gate:sdl | unknown
#
# Standalone:  ./verify-ric.sh
#              PROBE=1 ./verify-ric.sh     # dump the raw API/SDL payloads
# Composable:  . ./verify-ric.sh && ric_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# NOTE: this script must NOT source verify-gnb.sh — verify-gnb.sh sources this
# one. The one predicate needed in both directions (does the gNB claim E2?) is
# gnb_claims_e2() in lib.sh.

# e2mgr_url — only used when the caller overrides it or via the fallback in
# e2mgr_node_states(). The in-pod localhost path is the one that works.
e2mgr_url() {
    [ -n "${E2MGR_URL:-}" ] && { printf '%s' "$E2MGR_URL"; return 0; }
    svc_url "$NS_RICPLT" "e2mgr" "$E2MGR_PORT"
}

# --- A. internal health ----------------------------------------------------

ric_deps_ok() {
    local sub missing=()
    for sub in e2term e2mgr submgr dbaas; do
        pod_is_running "$NS_RICPLT" "$sub" || missing+=("$sub")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        log_err "RIC pods not Running in $NS_RICPLT: ${missing[*]}"
        kubectl -n "$NS_RICPLT" get pods -o wide >&2 2>/dev/null
        return 1
    fi
    return 0
}

# e2mgr_node_states — the raw /v1/nodeb/states payload, or empty.
#
# Primary path: exec into the e2mgr pod and call localhost:3800 — this is the
# mechanism verified to work. Secondary: an explicit E2MGR_URL override (use
# this from a laptop via a port-forward).
e2mgr_node_states() {
    local out
    out=$(http_local_get "$NS_RICPLT" "e2mgr" "$E2MGR_PORT" "$E2MGR_API_PATH") \
        || out=$(http_get "$(e2mgr_url)${E2MGR_API_PATH}" "$NS_RICPLT" "e2mgr") \
        || return 1
    [ -n "$out" ] || return 1
    probe "GET ${E2MGR_API_PATH} -> ${out:0:400}"
    printf '%s' "$out"
}

# sdl_ok — Redis answers, and (if asked) holds E2 node state
sdl_ok() {
    local pod out
    pod=$(find_pod "$NS_RICPLT" "dbaas")
    [ -n "$pod" ] || { log_err "no dbaas pod found in $NS_RICPLT"; return 1; }

    out=$(kubectl -n "$NS_RICPLT" exec "$pod" -- redis-cli ping 2>/dev/null)
    if ! printf '%s' "$out" | grep -qi 'PONG'; then
        log_err "dbaas ($pod) did not answer PONG: ${out:-<empty>}"
        return 1
    fi
    probe "dbaas PING -> $out"
    return 0
}

# --- authoritative RIC-side signals (both verified on the live testbed) ----

# sdl_node_count() and sdl_subs_count() live in lib.sh, NOT here.
#
# verify-xapp.sh needs sdl_subs_count as well, and the workflow runs every gate
# as its OWN process. The file-level sourcing below only helps verify-gnb.sh and
# remediate.sh (which source this file); verify-xapp.sh sources lib.sh alone and
# therefore saw "command not found", got an empty count, and reported
# `gate:xapp-sub` — blaming the xApp for a defect in the gate. The bug stayed
# hidden while the xApp was absent, because the pod check returns `gate:deps`
# before the count is ever read.

# e2mgr_reports_connected — the REST API lists at least one CONNECTED node.
# Diagnostic only: an unreachable API is ambiguous and must not gate.
e2mgr_reports_connected() {
    local body
    body=$(e2mgr_node_states) || return 1
    printf '%s' "$body" | grep -qi 'CONNECTED'
}

# --- A. internal health ----------------------------------------------------
# Independent of any gNB: is each RIC hop up? verify-gnb.sh calls this when the
# gNB's E2 check fails, so that a broken RIC is not reported as a gNB fault.
#
# Gating signals are the verified ones: pod liveness and the SDL. The REST API
# is probed for diagnosis only — see the SIGNALS note at the top.

ric_internal_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_RICPLT"; then
        log_err "namespace '$NS_RICPLT' does not exist — the near-RT RIC is not deployed"
        echo "$V_UNKNOWN"
        return
    fi

    ric_deps_ok || { echo "$V_GATE_DEPS"; return; }

    if ! sdl_ok; then
        echo "gate:sdl"
        return
    fi
    log "dbaas/SDL: reachable"

    # Diagnostic only, never gates.
    if e2mgr_reports_connected; then
        log "e2mgr REST API: reachable and reports a CONNECTED node"
    else
        log_warn "e2mgr REST API: no CONNECTED node reported, or API unreachable"
    fi

    echo "$V_HEALTHY"
}

# --- B. full gate: internal health, plus corroboration of the gNB's claim ---

ric_gate() {
    local internal states prefix count missing=()
    internal=$(ric_internal_gate)
    if [ "$internal" != "$V_HEALTHY" ]; then
        echo "$internal"
        return
    fi

    # Corroboration is only meaningful once the gNB claims E2 is up.
    if ! gnb_claims_e2; then
        log_warn "gNB is not (yet) claiming an E2 connection — skipping corroboration."
        log_warn "An empty node registry is expected in this state, not a RIC fault."
        echo "$V_HEALTHY"
        return
    fi
    log "gNB claims E2 is up — corroborating from the RIC side..."

    # e2mgr reports each CU-CP, CU-UP, and DU E2 identity separately. A single
    # registered node is not enough for the split OCUDU deployment.
    if ! states=$(e2mgr_node_states); then
        log_err "cannot read e2mgr node states; cannot verify all OCUDU E2 nodes"
        echo "$V_UNKNOWN"
        return
    fi
    if ! printf '%s' "$states" | jq -e 'type == "array"' >/dev/null 2>&1; then
        log_err "e2mgr returned an invalid node-state payload"
        echo "$V_UNKNOWN"
        return
    fi
    for prefix in $GNB_E2_EXPECTED_NODE_PREFIXES; do
        count=$(printf '%s' "$states" | jq -r --arg prefix "$prefix" \
            '[.[] | select(.connectionStatus == "CONNECTED" and ((.inventoryName // "") | startswith($prefix)))] | length')
        if [ "$count" -lt 1 ]; then
            missing+=("$prefix (connected matches: $count)")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        log_err "expected a CONNECTED RIC node for each OCUDU function; incomplete: ${missing[*]}"
        if [ "$PROBE" = "1" ]; then
            printf '%s' "$states" | jq -r '.[] | [.inventoryName, .connectionStatus] | @tsv' >&2
        fi
        echo "gate:e2mgr"
        return
    fi
    log "e2mgr: all three OCUDU E2 nodes are CONNECTED"

    local nodes
    nodes=$(sdl_node_count)

    if [ "${nodes:-0}" -gt 0 ]; then
        log "SDL: ${nodes} E2 node(s) registered"
        if [ "$PROBE" = "1" ]; then
            redis_cli --scan --pattern "$SDL_NODE_PATTERN" >&2
        fi
        echo "$V_HEALTHY"
        return
    fi

    # No node in the SDL. Which side of the chain broke?
    if e2mgr_reports_connected; then
        log_err "e2mgr reports a CONNECTED node, but the SDL has none matching"
        log_err "'${SDL_NODE_PATTERN}'."
        log_err "The xApp reads node state from the SDL, not from e2mgr, so it will"
        log_err "never subscribe in this state. This is the e2mgr -> dbaas write path."
        echo "gate:sdl"
        return
    fi

    log_err "the gNB claims E2 connected, but the RIC has no node registered"
    log_err "(neither in the SDL nor via e2mgr's REST API)."
    log_err "Likely the e2term -> e2mgr RMR path, or a stale RMR route ConfigMap."
    echo "gate:e2mgr"
    return
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    ric_gate | { read -r v; verdict "$v"; }
fi
