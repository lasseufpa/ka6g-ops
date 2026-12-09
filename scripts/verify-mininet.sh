#!/usr/bin/env bash
# Gate: is the Mininet transport network (Open vSwitch + its ONOS controller)
#       actually carrying traffic bidirectionally between the gNB and the core?
#
# =============================================================================
# THIS GATE RUNS ONLY WHEN THE EVIDENCE POINTS AT THE TRANSPORT.
#
# A transport fault is a plausible explanation for a gNB that cannot attach
# while the core is healthy, and for no other reason. So the check is
# deliberately conditional, and the conditionality lives HERE rather than in an
# Argo `when` expression, so that it is testable by hand:
#
#   skipped                     not in mininet mode, or the other gates own the
#                               failure (core down / gNB crash-looping)
#   gate:mininet-mode           gNB and core disagree about the topology —
#                               definitive, needs no traffic to detect
#   gate:mininet-deps           the mininet or ONOS pods are not running
#   gate:mininet-onos           ONOS sees no switch, or a link is not ACTIVE
#   gate:mininet-path           a tested direction loses packets
#   gate:mininet-vantage        no measurement could be made at all — neither
#                               the gNB-originated probe nor the round trip that
#                               stands in for it. A broken MEASUREMENT, never
#                               reported as packet loss.
#
# The gNB->core direction deserves a note: the OCUDU image has no `ping`, so it
# is normally probed only indirectly. That is sound, because an ICMP echo is a
# ROUND TRIP — the core->gNB request is answered by a reply that crosses
# gNB->core through the gNB's own routing table. A passing round trip therefore
# covers both ways, and FORCE=1 on a healthy fabric reports `healthy`, not
# `gate:mininet-vantage`.
#   healthy                     applicable, tested, and passing
#
# Force the full check regardless of the trigger:
#   FORCE=1 ./verify-mininet.sh
#
# Verdicts: see above. Standalone: ./verify-mininet.sh
# Composable: . ./verify-mininet.sh && mininet_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FORCE="${FORCE:-0}"

# Switching the gNB-derived trigger off leaves only the definitive signals
# (mode mismatch, forced runs), for use while the gNB log vocabulary is still
# in flux.
MININET_TRIGGER_ON_GNB="${MININET_TRIGGER_ON_GNB:-1}"

# NOTE the namespaces: NADs are namespace-scoped and follow their pods, so the
# gNB's are in `ran` and the core's are in `core`. The transport's own NADs stay
# in `tp-net`.
n2_ip() { printf '%s' "${GNB_N2_IP:-$(first_addr_from_nad "$NS_RAN" "$NAD_GNB_N2")}"; }
n3_ip() { printf '%s' "${GNB_N3_IP:-$(first_addr_from_nad "$NS_RAN" "$NAD_GNB_N3")}"; }
amf_ip() { printf '%s' "${AMF_N2_IP:-$(first_addr_from_nad "$NS_CORE" "$NAD_AMF_N2")}"; }
upf_ip() { printf '%s' "${UPF_N3_IP:-$(first_addr_from_nad "$NS_CORE" "$NAD_UPF_N3")}"; }

# --- does the evidence point at the transport? -----------------------------

# gnb_is_crashlooping — true when the OCUDU pod has a container that will not
# start. In that case the gNB gate owns the problem, not this one.
gnb_is_crashlooping() {
    local lines culprit
    lines=$(pod_container_signals "$NS_RAN" "$GNB_DEPLOY")
    culprit=$(failing_container "$lines")
    [ -n "$culprit" ]
}

transport_suspect() {
    [ "$FORCE" = "1" ] && { log "FORCE=1 — running the transport check regardless"; return 0; }

    # The core gate owns a core that is not running.
    if ! pod_is_running "$NS_CORE" "$CORE_AMF"; then
        log "core AMF is not Running — that is the core gate's problem, not the transport's"
        return 1
    fi
    if ! pod_is_running "$NS_RAN" "$GNB_DEPLOY"; then
        log "the gNB pod is not Running — not a transport question"
        return 1
    fi

    # A gNB that cannot start has its own gate and a different fix.
    if gnb_is_crashlooping; then
        log "a container in the OCUDU pod is failing to start — that is the gNB/O1 gate's problem"
        return 1
    fi

    if [ "$MININET_TRIGGER_ON_GNB" = "1" ]; then
        local n2
        # SCTP state first (current state, no blind spot); the log only when
        # the socket table cannot be read.
        n2=$(gnb_sctp_peer_state "$GNB_N2_PEER_PORT")
        [ "$n2" = "unknown" ] && n2=$(gnb_log_verdict "$GNB_N2_OK_REGEX" "$GNB_N2_FAIL_REGEX")
        case "$n2" in
            down|fail)
                log "the gNB has no N2 attach while its container is"
                log "healthy and the core is Running — the transport network is the"
                log "prime suspect, so the check is warranted."
                return 0
                ;;
            up|ok)
                log "the gNB has a satisfactory N2 attach — no transport suspicion"
                return 1
                ;;
            *)
                log "N2 state could not be determined, so there is no evidence to act on"
                return 1
                ;;
        esac
    fi

    log "no transport-suspicious evidence (MININET_TRIGGER_ON_GNB=0)"
    return 1
}

# --- the checks ------------------------------------------------------------

mininet_deps_ok() {
    local sub missing=()
    for sub in "$MININET_DEPLOY" "$ONOS_DEPLOY"; do
        pod_is_running "$NS_TP" "$sub" || missing+=("$sub")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        log_err "transport pods not Running in $NS_TP: ${missing[*]}"
        kubectl -n "$NS_TP" get pods -o wide >&2 2>/dev/null
        return 1
    fi
    return 0
}

onos_fabric_ok() {
    local sw summary links_bad links_total
    sw=$(onos_devices_available)
    if [ -z "$sw" ]; then
        log_err "ONOS REST API did not answer (${ONOS_URL})"
        return 1
    fi
    if [ "${sw:-0}" -eq 0 ]; then
        log_err "ONOS reports no available switches — the OpenFlow fabric is down"
        return 1
    fi
    log "ONOS: ${sw} switch(es) available"

    summary=$(onos_links_summary)
    links_bad="${summary%%/*}"
    links_total="${summary##*/}"
    log "ONOS: ${links_total} link(s), ${links_bad} not ACTIVE"

    # Switches but no links at all means the fabric is partitioned. A single
    # switch legitimately has no links, hence the >1 guard.
    if [ "${links_total:-0}" -eq 0 ] && [ "${sw:-0}" -gt 1 ]; then
        log_err "ONOS sees ${sw} switches but no links between them"
        return 1
    fi
    if [ "${links_bad:-0}" -gt 0 ]; then
        log_err "ONOS reports ${links_bad} of ${links_total} link(s) not ACTIVE"
        return 1
    fi
    log "ONOS: all links ACTIVE"
    return 0
}

# ping_gnb_from <ns-target-description> <ns> <pod-selector> <container|-> <target>
# Tries the named container, then the O1 adapter container (same network
# namespace, so a valid vantage point for the pod's interfaces).
gnb_side_ping() {
    local target="$1" res
    res=$(pod_ping "$NS_RAN" "$GNB_DEPLOY" "$GNB_CONTAINER_NAME" "$target")
    if [ "$res" = "notest" ]; then
        # The OCUDU image ships `ip` and `ss` but NOT `ping`, so this vantage
        # point is normally unavailable. The O1-adapter fallback is kept for the
        # case where ENABLE_OCUDU_O1=true adds that container (same netns, so a
        # valid vantage point). With it disabled — the current state — the result
        # stays "notest", and path_check relies on the round trip instead: a
        # successful core->gNB echo already carried its REPLY gNB->core through
        # the gNB's routing table, so the direction is covered, not unverified.
        log_warn "cannot ping from '$GNB_CONTAINER_NAME' (no ping binary); trying '$O1_CONTAINER_NAME'"
        res=$(pod_ping "$NS_RAN" "$GNB_DEPLOY" "$O1_CONTAINER_NAME" "$target")
    fi
    printf '%s' "$res"
}

path_check() {
    local a_n2 u_n3 g_n2 g_n3 failures=0 untested=0 result
    local rt_n2_ok=0 rt_n3_ok=0

    a_n2=$(amf_ip); u_n3=$(upf_ip); g_n2=$(n2_ip); g_n3=$(n3_ip)

    if [ -z "$g_n2" ] || [ -z "$g_n3" ] || [ -z "$a_n2" ] || [ -z "$u_n3" ]; then
        log_err "could not resolve all endpoints from the NADs"
        log_err "  gNB n2=${g_n2:-?} n3=${g_n3:-?} AMF n2=${a_n2:-?} UPF n3=${u_n3:-?}"
        return 2
    fi
    log "endpoints: gNB ${g_n2} / ${g_n3}  <->  AMF ${a_n2} / UPF ${u_n3}"

    # --- core -> gNB (vantage: the stable core pods) -----------------------
    #
    # Classification is deliberately pessimistic: only an explicit "ok" counts
    # as a pass. Anything else — "fail", "notest", or an unexpected/empty
    # result from a crashed probe — is a failure or an untested direction. An
    # earlier version matched only "fail"/"notest" and therefore reported a
    # crashed probe as a healthy path.
    #
    # These two probes are ROUND TRIPS, and that is what makes the section below
    # possible: the request crosses core->gNB and the reply crosses gNB->core,
    # so a pass here already proves that pair of addresses BOTH ways.
    log "direction core -> gNB:"
    result=$(pod_ping "$NS_CORE" "$CORE_AMF" - "$g_n2")
    log "  AMF -> gNB n2 ${g_n2}: ${result:-<no result>}"
    case "$result" in
        ok*) ;;
        fail) failures=$((failures+1)) ;;
        *)    untested=$((untested+1)) ;;
    esac
    case "$result" in ok*) rt_n2_ok=1 ;; esac

    result=$(pod_ping "$NS_CORE" "$CORE_UPF" - "$g_n3")
    log "  UPF -> gNB n3 ${g_n3}: ${result:-<no result>}"
    case "$result" in
        ok*) ;;
        fail) failures=$((failures+1)) ;;
        *)    untested=$((untested+1)) ;;
    esac
    case "$result" in ok*) rt_n3_ok=1 ;; esac

    # --- gNB -> core (vantage: the gNB pod, which may be unexecutable) -----
    #
    # The OCUDU image ships no `ping`, so this vantage point usually cannot
    # measure anything. That is a limitation of the TOOL, not evidence about the
    # path, and it must not be reported as an unverified fabric.
    #
    # It is not assumed away either. An ICMP echo is a ROUND TRIP: the probe
    # above already sent its request core->gNB and received the reply gNB->core,
    # through the gNB's own routing table and via the same egress interface a
    # gNB-originated packet would use. A pass there therefore already covers this
    # direction, and a gNB-originated echo would only repeat it from a second
    # source address on that same interface.
    #
    # So: use this probe when it works (it is the better evidence), accept the
    # round trip as covering the direction when the binary is missing, and keep
    # the direction UNTESTED when the round trip did not pass — the pessimism
    # stays where it actually protects us.
    log "direction gNB -> core:"
    result=$(gnb_side_ping "$a_n2")
    log "  gNB -> AMF n2 ${a_n2}: ${result:-<no result>}"
    case "$result" in
        ok*) ;;
        fail) failures=$((failures+1)) ;;
        notest)
            if [ "$rt_n2_ok" = "1" ]; then
                log "    no ping in the gNB image; covered by the AMF -> gNB round trip above"
            else
                untested=$((untested+1))
            fi
            ;;
        *) untested=$((untested+1)) ;;
    esac

    result=$(gnb_side_ping "$u_n3")
    log "  gNB -> UPF n3 ${u_n3}: ${result:-<no result>}"
    case "$result" in
        ok*) ;;
        fail) failures=$((failures+1)) ;;
        notest)
            if [ "$rt_n3_ok" = "1" ]; then
                log "    no ping in the gNB image; covered by the UPF -> gNB round trip above"
            else
                untested=$((untested+1))
            fi
            ;;
        *) untested=$((untested+1)) ;;
    esac

    if [ "$failures" -gt 0 ]; then
        log_err "${failures} direction(s) lost packets — the emulated path is not carrying traffic"
        return 1
    fi
    if [ "$untested" -gt 0 ]; then
        log_err "${untested} direction(s) could not be tested at all."
        log_err "This is a broken MEASUREMENT, not proven packet loss — verify by hand:"
        log_err "  kubectl -n $NS_CORE exec deploy/$CORE_AMF -- ping -c2 ${g_n2:-<gnb-n2>}"
        return 3
    fi
    log "the emulated path carries traffic both ways on N2 and N3"
    return 0
}

# --- the gate --------------------------------------------------------------

mininet_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    if ! ns_exists "$NS_TP"; then
        log_err "namespace '$NS_TP' does not exist — the testbed is not deployed"
        echo "$V_UNKNOWN"
        return
    fi

    # --- mode detection (declarative; no pod needs to be executable) --------
    local gnb_mode core_mode unreadable=0
    # The pod-network plane has no NADs to read, so it is detected first and is
    # not a fault: nothing about N2/N3 traffic crosses the emulated transport.
    local plane
    plane=$(core_uses_pod_net)
    if [ "$plane" = "yes" ]; then
        log "the radios reach the core over the pod network (service/$CORE_N2_SVC) —"
        log "  no macvlan NADs and nothing on the emulated transport to check"
        echo "$V_SKIPPED"
        return
    fi
    gnb_mode=$(mininet_mode "$NS_RAN" "$NAD_GNB_N2")  || unreadable=1
    core_mode=$(mininet_mode "$NS_CORE" "$NAD_AMF_N2") || unreadable=1
    log "topology mode: gNB='${gnb_mode:-unknown}' core='${core_mode:-unknown}'"

    if [ "$unreadable" = "1" ] || [ -z "$gnb_mode" ] || [ -z "$core_mode" ]; then
        # NOT `skipped`. skipped means "this check does not apply", and
        # assert-healthy tolerates it — reporting it here is exactly how the
        # fabric stayed unverified while the loop looked green. If the topology
        # cannot be read we cannot tell whether a transport fault is present,
        # and that is `unknown`.
        log_err "cannot determine the topology mode from the NADs"
        log_err "  (looked for $NAD_GNB_N2 in $NS_RAN and $NAD_AMF_N2 in $NS_CORE)"
        log_err "  if the plane is on the pod network instead, service/$CORE_N2_SVC in"
        log_err "  $NS_CORE must exist — without it the NAD list is simply unreadable;"
        log_err "  see the net-attach-def rule in argo/rbac.yaml"
        echo "$V_UNKNOWN"
        return
    fi

    # A mismatch is deterministic and needs no traffic to detect: the gNB would
    # be addressing a subnet the core has no route to, or vice versa.
    if [ "$gnb_mode" != "$core_mode" ]; then
        log_err "topology mismatch: the gNB NADs are in '${gnb_mode}' mode but the core NADs"
        log_err "are in '${core_mode}' mode. Apply the matching pair of NAD files and"
        log_err "recreate both pods (ran-helm-charts/README.md, core-helm-charts/README.md)."
        echo "gate:mininet-mode"
        return
    fi

    if [ "$gnb_mode" != "mininet" ]; then
        log "both sides are in 'direct' mode — there is no emulated transport to check"
        echo "$V_SKIPPED"
        return
    fi

    # --- is a transport fault even plausible? -------------------------------
    if ! transport_suspect; then
        echo "$V_SKIPPED"
        return
    fi

    # --- the transport is in play; check it ---------------------------------
    mininet_deps_ok || { echo "gate:mininet-deps"; return; }

    log "checking the ONOS-controlled OpenFlow fabric..."
    onos_fabric_ok || { echo "gate:mininet-onos"; return; }

    log "testing bidirectional reachability through the emulated fabric..."
    path_check
    case "$?" in
        0) echo "$V_HEALTHY" ;;
        # 2 = the endpoints could not be resolved from the NADs; 3 = a
        # direction could not be tested (the pod was not exec-able). Both are
        # broken MEASUREMENTS: the fabric was never asked to carry a packet.
        # Mapping 2 to gate:mininet-path would accuse the transport of dropping
        # traffic that was never sent — the exact failure mode this gate is
        # supposed to rule out.
        2|3) echo "gate:mininet-vantage" ;;
        *) echo "gate:mininet-path" ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    mininet_gate | { read -r v; verdict "$v"; }
fi
