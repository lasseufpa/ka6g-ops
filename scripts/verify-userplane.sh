#!/usr/bin/env bash
# Gate: does the 5G USER plane carry a packet end to end, and bring it back?
#
# -----------------------------------------------------------------------------
# WHY THIS GATE EXISTS
#
# Every other gate in this tree judges a CONTROL-plane or a wiring fact: N2/E2
# are SCTP associations, E1/F1-C are SCTP associations, `uesimtun*` only proves
# the SMF created a session. None of them proves that an IP packet actually
# crosses the RAN, the emulated transport and the core and comes back — which is
# exactly what a user asks when the gNB is split into CU-CP + CU-UP + DU:
#
#     "would a UE be able to ping the internet and see the packet returning?"
#
# The split moves the user plane to a different place than the control plane:
#
#   UE --radio--> DU --F1-U (UDP/GTP-U)--> CU-UP --N3 (GTP-U)--> UPF --NAT--> internet
#
# so the pieces that can break without any control-plane symptom are:
#   * the DU's F1-U listener (UDP/2152) and the CU-UP's F1-U bearer to it,
#   * the CU-UP's N3 address on the emulated fabric and its route to the UPF,
#   * the GTP-U tunnel between CU-UP and UPF (the CU-UP logs its peer address),
#   * the UE's own PDU-session interface (`uesimtun*`), which is where an
#     application has to bind for its packets to leave through the gNB instead
#     of the pod's default route on eth0.
#
# WHAT IS CHECKED, IN ORDER (first failure wins, so the verdict names one layer):
#
#   1. the core and RAN namespaces are readable and the UPF is running
#                                              -> gate:userplane-deps
#   2. split only: the DU has an F1-U listener and the CU-UP carries the N3 NAD
#                                              -> gate:userplane-wiring
#   3. split only: the UPF can reach the CU-UP's N3 address (a ROUND TRIP, so
#      the reply crosses the fabric in the other direction too)
#                                              -> gate:userplane-n3
#   4. a simulated UE holds a PDU session (`uesimtun*`)
#                                              -> gate:userplane-pdu
#      (only when a simulated fleet is configured; see SIM_RELEASES)
#   5. a real packet from that UE reaches the target and a reply comes back.
#      The probe BINDS THE SOCKET TO THE PDU-SESSION DEVICE: without that the
#      kernel picks the pod's default route on eth0 and the test would silently
#      measure the cluster network instead of the 5G user plane.
#                                              -> gate:userplane-egress
#   6. the UPF's N3 interface counters move in BOTH directions during step 5 —
#      independent proof that the packet crossed the emulated fabric and came
#      back, not just that some socket opened somewhere
#                                              -> gate:userplane-transport
#   7. split only: a UE with a LIVE PDU session on the split gNB is probed from
#      the UPF (echo request downlink, echo reply uplink). The CU-UP's N3
#      counters attribute the result: request seen but no reply = the loss is
#      between CU-UP and the UE (F1-U/DU/radio); request not seen = the UPF had
#      no tunnel for that address (a stale address, not a data-path fault).
#                                              -> gate:userplane-downlink
#
# WHY STEP 7 MAY END AS `skipped` AND NOT AS A FAILURE:
#
# A real UE that never completes RRC setup has no PDU session at all, so the
# split data path CANNOT be exercised. That is a radio/RRC problem, not a
# user-plane defect, and reporting it as gate:userplane-downlink would send a
# remediator after the wrong component. So: no live session on the split gNB
# -> `skipped`, with the CU-CP's RRC outcome printed as the reason. The
# simulated-UE layers (4-6) still run and are reported in the detail, so a
# broken core or fabric is still visible.
#
# REACH: every simulated gNB member is probed, not just the first. Each
# `count:` member is a separate release with its own gNB process and its own
# N2/N3 attachment, so a fleet where only the first member works must not pass.
# `USERPLANE_UE_SAMPLES` raises the number of PDU interfaces probed per member.
#
# ATTRIBUTION: when a UE probe fails, the UPF's N3 receive counter says whether
# the request reached the core at all — `gate:userplane-ran` (it did not: UE/gNB
# or transport) versus `gate:userplane-core` (it did: NAT, upstream or the far
# end). Set USERPLANE_CONTROL_NS to a namespace with an equivalent path and NO
# fabric (this site: `sim-direct`) and the same probe runs there first: if the
# control passes, the fabric is at fault; if it also fails, the fault is
# core-wide.
#
# READ-ONLY WITH RESPECT TO CONFIGURATION. The only writes are ICMP/TCP test
# traffic: a handful of echo requests to USERPLANE_TARGET and, when a live
# session exists, to a UE address. Nothing is applied, patched, scaled,
# restarted or annotated.
#
# Verdict: healthy | skipped | gate:userplane-deps | gate:userplane-wiring |
#          gate:userplane-n3 | gate:userplane-pdu | gate:userplane-egress |
#          gate:userplane-transport | gate:userplane-downlink |
#          gate:userplane-ran | gate:userplane-core | unknown
#
# Standalone:  SIM_RELEASES='[...]' ./verify-userplane.sh
# Composable:  . ./verify-userplane.sh && userplane_gate
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# --- verdict tokens --------------------------------------------------------
# Declared here rather than in lib.sh: this gate is not wired into the reconcile
# loop yet, and adding tokens to lib.sh would make the live scripts ConfigMap
# drift (preflight byte-diffs it) for a gate nobody runs yet. Move them to
# lib.sh together with the workflow wiring.
V_GATE_USERPLANE_DEPS="gate:userplane-deps"
V_GATE_USERPLANE_WIRING="gate:userplane-wiring"
V_GATE_USERPLANE_N3="gate:userplane-n3"
V_GATE_USERPLANE_PDU="gate:userplane-pdu"
V_GATE_USERPLANE_EGRESS="gate:userplane-egress"
V_GATE_USERPLANE_TRANSPORT="gate:userplane-transport"
V_GATE_USERPLANE_DOWNLINK="gate:userplane-downlink"
#: Attribution verdicts: the UE got no reply, and the UPF's N3 counter says
#: whether the request reached the core at all. Blaming "the user plane" for a
#: core-side fault (or the reverse) sends the operator to the wrong layer.
V_GATE_USERPLANE_RAN="gate:userplane-ran"
V_GATE_USERPLANE_CORE="gate:userplane-core"

# --- tunables --------------------------------------------------------------
#
# USERPLANE_GNB: the split release's base name (`gnb1` for gnb1-cu-up/...).
# Empty = discover the first Deployment ending in `-cu-up`. A monolithic gNB
# (no `-cu-up`) is also handled: it has no F1/E1, but its N3 leg is still the
# same user plane.
USERPLANE_GNB="${USERPLANE_GNB:-}"

# The far end the UE has to reach. 8.8.8.8:53 is a TCP-capable public resolver,
# so the probe can fall back to a TCP handshake when ICMP is not permitted.
USERPLANE_TARGET="${USERPLANE_TARGET:-8.8.8.8}"
USERPLANE_TARGET_PORT="${USERPLANE_TARGET_PORT:-53}"
USERPLANE_TIMEOUT="${USERPLANE_TIMEOUT:-6}"
USERPLANE_MODE="${USERPLANE_MODE:-auto}"       # auto | icmp | tcp
USERPLANE_COUNT="${USERPLANE_COUNT:-5}"        # echoes per burst
USERPLANE_PAYLOAD="${USERPLANE_PAYLOAD:-256}"  # bytes per echo
#: The UE PDU address pool. A probe whose SOURCE is outside this prefix did not
#: actually use the PDU session (it used eth0), which is a broken measurement,
#: not a pass. 10.45. is the `oai-1` DNN pool on this testbed.
USERPLANE_UE_POOL_PREFIX="${USERPLANE_UE_POOL_PREFIX:-10.45.}"

#: Optional: space-separated fabric switches for an extra OVS byte delta.
#: Empty = use the UPF's own N3 counters (always available, no OVS needed).
USERPLANE_SWITCHES="${USERPLANE_SWITCHES:-}"

#: How many (pod, PDU-interface) pairs to probe PER simulated gNB. The default
#: covers every simulated gNB once; raise it to sweep the whole fleet.
USERPLANE_UE_SAMPLES="${USERPLANE_UE_SAMPLES:-1}"
#: Optional namespace holding an equivalent UE path with NO fabric (this site:
#: `sim-direct`). Running the same probe there first separates a transport fault
#: from a core-wide one without moving a cable. Empty = no control.
USERPLANE_CONTROL_NS="${USERPLANE_CONTROL_NS:-}"
#: Minimum uplink bytes the UPF's N3 counter must show before a failed probe is
#: blamed on the core: below it, background traffic cannot be told from the
#: probe, so the verdict stays unattributed (gate:userplane-egress).
USERPLANE_ATTRIB_MIN_BYTES="${USERPLANE_ATTRIB_MIN_BYTES:-400}"

#: Optional: probe this UE address for the split path instead of guessing from
#: the SMF log. Set it when you know which UE is attached to the split gNB.
USERPLANE_UE_IP="${USERPLANE_UE_IP:-}"
#: How far back an SMF address assignment may be to be considered a candidate.
USERPLANE_UE_MAX_AGE="${USERPLANE_UE_MAX_AGE:-600}"
#: Seconds to watch the UE's own traffic before judging the split leg.  The
#: UPF's NAT counter and the CU-UP's NG-U counters are sampled at both ends of
#: this window; a UE that is passing no traffic at all leaves it at 0 and the
#: gate falls back to an inbound probe (or reports `skipped`).
USERPLANE_TRAFFIC_WINDOW="${USERPLANE_TRAFFIC_WINDOW:-12}"
#: 0 = skip the internet probe (a lab without egress); steps 1-3 still run.
USERPLANE_SKIP_EGRESS="${USERPLANE_SKIP_EGRESS:-0}"

#: The simulated fleet, rendered by the runner (same contract as
#: verify-ueransim.sh). Empty = no controllable UE in this scenario.
SIM_RELEASES="${SIM_RELEASES:-[]}"

# --- small pure helpers (unit-tested in tests/test_userplane_gate.py) ------
#: Is this address inside the UE PDU pool? Two independent strings are
#: compared, so a probe that escaped to eth0 is caught.
userplane_in_pool() {
    case "${1:-}" in
        "${USERPLANE_UE_POOL_PREFIX}"*) return 0 ;;
        *) return 1 ;;
    esac
}

#: Did the probe report success? `ok=1` must be a whole field, so `ok=10`
#: cannot pass.
userplane_probe_ok() {
    case " ${1:-} " in
        *" ok=1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

#: Pull one `key=value` field out of the probe's single result line.
userplane_probe_field() {
    printf '%s\n' "${1:-}" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n1
}

# --- cluster helpers -------------------------------------------------------

#: One IP from the pod's Multus network-status, for the NAD matching <substr>.
#: The annotation is a JSON *string*; `fromjson` is mandatory.
_pod_net_status_ip() {
    kubectl -n "$1" get pod "$2" -o json 2>/dev/null \
        | jq -r --arg nad "$3" '
            (.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] // "[]")
            | fromjson
            | map(select((.name // "") | test($nad)))
            | .[0].ips[0] // empty' 2>/dev/null
}

#: "rx_bytes tx_bytes" for an interface, read from /proc/net/dev. The CU-UP and
#: DU images have no `ip` binary, so /proc is the only portable vantage point.
#: Usage: _iface_bytes <ns> <pod> <container|-> <iface>
_iface_bytes() {
    local ns="$1" pod="$2" ctr="$3" ifc="$4"
    local args=(-n "$ns" exec "$pod")
    [ -n "$ctr" ] && [ "$ctr" != "-" ] && args+=(-c "$ctr")
    args+=(-- cat /proc/net/dev)
    kubectl "${args[@]}" 2>/dev/null \
        | awk -v i="$ifc" '$1 == i ":" { print $2, $10; exit }'
}

#: Sum of all byte counters of one emulated switch. -O OpenFlow13 is NOT
#: optional: the switches are managed by ONOS at OF1.3 and ofctl's default
#: (1.0) fails with "version negotiation failed ... Broken pipe".
_ovs_bytes() {
    local sw="$1"
    kubectl -n "$NS_TP" exec "deploy/${MININET_DEPLOY}" -- \
        ovs-ofctl -O OpenFlow13 dump-ports "$sw" 2>/dev/null \
        | grep -o 'bytes=[0-9]*' | cut -d= -f2 | awk '{ s += $1 } END { print s + 0 }'
}

#: Every simulated gNB that actually has UEs: ns TAB release TAB id TAB ues.
#: ALL of them are probed, because each is a separate release with its own gNB
#: process; a fleet where only the first member works must not pass.
_sim_fleets() {
    have jq || return 0
    jq -r '.[] | .ns as $ns | .release as $rel
           | (.gnbs // [])[] | select((.ues // 0) > 0)
           | [$ns, $rel, (.id | tostring), ((.ues // 0) | tostring)] | @tsv' \
        <<< "$SIM_RELEASES" 2>/dev/null
}

#: The same rows, restricted to one namespace (for the no-fabric control).
_sim_fleets_in_ns() {
    _sim_fleets | awk -F'\t' -v ns="$1" '$1 == ns'
}

#: The PDU-session interfaces of a UE pod, deduplicated.
_ue_devices() {
    kubectl -n "$1" exec "$2" -- ip -o link show 2>/dev/null \
        | grep -oE 'uesimtun[0-9]+' | awk '!seen[$0]++'
}

#: Bytes the UPF has NATed through its POSTROUTING MASQUERADE rules. This is
#: the core's own witness: if the UE packet reached the internet, this counter
#: moved, and if it did not, the loss is not in the RAN.
_nat_bytes() {
    kubectl -n "$NS_CORE" exec "$_UPF_POD" -- \
        iptables -t nat -L POSTROUTING -v -n 2>/dev/null \
        | awk '$3 == "MASQUERADE" { s += $2 } END { print s + 0 }'
}

#: A running summary for stderr, so a `skipped` verdict (the split radio leg
#: could not be exercised) still says which layers WERE proven.
_UP_SUMMARY=""
_up_note() { _UP_SUMMARY="${_UP_SUMMARY:+$_UP_SUMMARY | }$*"; }
_up_end() {
    [ -n "$_UP_SUMMARY" ] && log "summary: $_UP_SUMMARY"
    echo "$1"
}

#: Live PDU sessions on the split CU-UP, as the E1 UE identity.
#:
#: The CU-UP does not expose a session table, but its E1 log does: a
#: BearerContextSetupRequest opens a UE context and a BearerContextReleaseComplete
#: closes it.  The identity is the E1 `cu_cp_ue=N` field, NOT `ue=N`: the E1
#: lines read `Rx PDU cu_cp_ue=87 BearerContextSetupRequest`, while `ue=N` only
#: appears on the internal `[CU-UP]` lines (and with a trailing colon).  Matching
#: `ue=` missed every setup and the gate always reported "no live session".
_cuup_live_ues() {
    local ns="$1" pod="$2" ctr="$3"
    kubectl -n "$ns" exec "$pod" -c "$ctr" -- \
        sh -c 'tail -n 50000 /var/log/ocudu/cu_up.log' 2>/dev/null \
        | awk '
            /BearerContextSetupRequest/ {
                u = ""
                for (i = 1; i <= NF; i++) if ($i ~ /^cu_cp_ue=[0-9]+$/) { u = $i; break }
                if (u != "") act[u] = 1
            }
            /BearerContextReleaseComplete/ {
                u = ""
                for (i = 1; i <= NF; i++) if ($i ~ /^cu_cp_ue=[0-9]+$/) { u = $i; break }
                if (u != "") act[u] = 0
            }
            END { for (u in act) if (act[u] == 1) print u }'
}

#: Candidate UE addresses: the most recent IPv4 assignments the SMF logged.
#: Only used when USERPLANE_UE_IP is not set; every candidate is pinged and a
#: silent one proves nothing (a released session looks the same as a stale log
#: line), so the caller must not turn "no reply" into a failure by itself.
_recent_ue_ips() {
    kubectl -n "$NS_CORE" logs "deploy/open5gs-smf" \
            --since="${2}s" --tail=20000 2>/dev/null \
        | grep -oE 'IPv4\[10\.[0-9]+\.[0-9]+\.[0-9]+\]' \
        | sed 's/^IPv4\[//; s/\]$//' \
        | awk '!seen[$0]++' \
        | head -n "${1:-5}"
}

#: The last user-plane bearer the CU-UP actually configured: the E1 setup, the
#: F1-U bearer to the DU and the GTP-U tunnel towards the UPF. This is the
#: evidence that survives after a session ends, and it names the exact peer
#: addresses involved, so "no live UE" is not confused with "the split never
#: carried a user-plane bearer".
_cuup_last_bearer() {
    local ns="$1" pod="$2" ctr="$3"
    kubectl -n "$ns" exec "$pod" -c "$ctr" -- \
        sh -c 'tail -n 50000 /var/log/ocudu/cu_up.log' 2>/dev/null \
        | grep -aE 'BearerContextSetupRequest|Connected CU bearer to DU bearer|lif=NG-U .*GTPU PSUP TX configured' \
        | tail -n 3 || true
}

#: Why the split data path cannot be exercised, when it cannot. Reads the CU-CP
#: log only; prints counts, never a verdict.
_rrc_outcome() {
    local ns="$1" pod="$2" ctr="$3" body
    body=$(kubectl -n "$ns" exec "$pod" -c "$ctr" -- \
            sh -c 'tail -n 4000 /var/log/ocudu/cu_cp.log' 2>/dev/null \
        | grep -aE '"RRC Setup Procedure" (timed out|finished successfully)')
    local ok timed
    ok=$(printf '%s\n' "$body" | grep -c 'finished successfully' || true)
    timed=$(printf '%s\n' "$body" | grep -c 'timed out' || true)
    printf '%s ok, %s timed out' "${ok:-0}" "${timed:-0}"
}

#: Run the probe INSIDE the UE pod. The script arrives on stdin so the ops
#: image needs no Python: only the pod that runs the measurement does.
#: Prints the probe's single `RESULT ...` line.
_run_ue_probe() {
    local ns="$1" pod="$2" dev="$3"
    kubectl -n "$ns" exec -i "$pod" -- python3 - \
        --dev "$dev" \
        --dst "$USERPLANE_TARGET" \
        --port "$USERPLANE_TARGET_PORT" \
        --mode "$USERPLANE_MODE" \
        --count "$USERPLANE_COUNT" \
        --payload "$USERPLANE_PAYLOAD" \
        --timeout "$USERPLANE_TIMEOUT" 2>&1 <<'PY'
import argparse
import os
import socket
import struct
import sys
import time

# Linux SO_BINDTODEVICE. Without it the kernel routes by the routing table and
# a request to the internet leaves through eth0 (the pod/CNI network), so the
# measurement would never touch the gNB or the core.
SO_BINDTODEVICE = 25


def checksum(data):
    if len(data) % 2:
        data += b"\x00"
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    total = (total >> 16) + (total & 0xFFFF)
    total += total >> 16
    return (~total) & 0xFFFF


def bind_device(sock, dev):
    if dev:
        sock.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, dev.encode())


def source_for(dev, dst):
    """The address the kernel would use when the socket is bound to `dev`."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        bind_device(s, dev)
        s.connect((dst, 9))          # UDP connect sends nothing
        return s.getsockname()[0]
    except OSError:
        return None
    finally:
        s.close()


def icmp_burst(dev, dst, count, payload_len, timeout):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
    bind_device(s, dev)
    s.settimeout(timeout)
    ident = os.getpid() & 0xFFFF
    payload = (b"ka6g-userplane-probe" * 64)[:max(payload_len, 0)]
    got = 0
    rtts = []
    for seq in range(1, count + 1):
        pkt = struct.pack("!BBHHH", 8, 0, 0, ident, seq) + payload
        pkt = struct.pack("!BBHHH", 8, 0, checksum(pkt), ident, seq) + payload
        t0 = time.time()
        s.sendto(pkt, (dst, 0))
        deadline = t0 + timeout
        while time.time() < deadline:
            try:
                data, _ = s.recvfrom(4096)
            except socket.timeout:
                break
            ihl = (data[0] & 0x0F) * 4
            if len(data) < ihl + 8:
                continue
            typ, _code, _csum, rid, rseq = struct.unpack("!BBHHH", data[ihl:ihl + 8])
            if typ == 0 and rid == ident and rseq == seq:
                got += 1
                rtts.append((time.time() - t0) * 1000.0)
                break
    s.close()
    return got, rtts


def tcp_once(dev, dst, port, timeout):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    bind_device(s, dev)
    s.settimeout(timeout)
    t0 = time.time()
    try:
        s.connect((dst, port))
    except OSError as exc:
        s.close()
        return False, str(exc), (time.time() - t0) * 1000.0
    rtt = (time.time() - t0) * 1000.0
    s.close()
    return True, "", rtt


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dev", default="")
    ap.add_argument("--dst", required=True)
    ap.add_argument("--port", type=int, default=53)
    ap.add_argument("--mode", choices=("auto", "icmp", "tcp"), default="auto")
    ap.add_argument("--count", type=int, default=3)
    ap.add_argument("--payload", type=int, default=256)
    ap.add_argument("--timeout", type=float, default=6.0)
    a = ap.parse_args()

    src = source_for(a.dev, a.dst) or "?"
    errors = []

    if a.mode in ("auto", "icmp"):
        try:
            got, rtts = icmp_burst(a.dev, a.dst, a.count, a.payload, a.timeout)
            if got:
                print(f"RESULT ok=1 mode=icmp src={src} got={got}/{a.count} "
                      f"rtt_ms={(sum(rtts) / len(rtts)):.1f}")
                return 0
            errors.append("icmp:0-replies")
        except OSError as exc:
            errors.append(f"icmp:{exc.__class__.__name__}")

    if a.mode in ("auto", "tcp"):
        ok, err, rtt = tcp_once(a.dev, a.dst, a.port, a.timeout)
        if ok:
            print(f"RESULT ok=1 mode=tcp src={src} got=1/1 rtt_ms={rtt:.1f}")
            return 0
        errors.append(f"tcp:{err}")

    print(f"RESULT ok=0 src={src} errors={'; '.join(errors)}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
PY
}

#: Ping a UE address from the UPF. Five 512-byte echoes, because a single echo
#: is too small to attribute to a counter delta. Returns ok|fail|notest.
_upf_ping() {
    local target="$1" out
    out=$(kubectl -n "$NS_CORE" exec "$_UPF_POD" -- \
            ping -c 5 -s 512 -W 2 "$target" 2>&1)
    case "$out" in
        *"not found"*|*"failed to exec"*|*"unable to upgrade connection"*)
            printf 'notest'; return 0 ;;
    esac
    case "$out" in
        *"packet loss"*)
            if printf '%s' "$out" | grep -qE '[^0-9]0% packet loss'; then
                printf 'ok'
            else
                printf 'fail'
            fi
            ;;
        *) printf 'notest' ;;
    esac
}

# --- the gate --------------------------------------------------------------

userplane_gate() {
    require_kubectl || { echo "$V_UNKNOWN"; return; }
    _UP_SUMMARY=""

    if ! ns_exists "$NS_CORE"; then
        log_err "cannot read namespace '$NS_CORE' — the core is not deployed"
        echo "$V_GATE_USERPLANE_DEPS"; return
    fi
    if ! ns_exists "$NS_RAN"; then
        log_err "cannot read namespace '$NS_RAN' — the RAN is not deployed"
        echo "$V_GATE_USERPLANE_DEPS"; return
    fi

    _UPF_POD=$(find_pod "$NS_CORE" "$CORE_UPF")
    if [ -z "$_UPF_POD" ]; then
        log_err "no '$CORE_UPF' pod in '$NS_CORE'"
        echo "$V_GATE_USERPLANE_DEPS"; return
    fi

    # --- 1. is this a split gNB, and which release? -----------------------
    local gnb="$USERPLANE_GNB" split=0
    if [ -z "$gnb" ]; then
        gnb=$(kubectl -n "$NS_RAN" get deploy -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | sed -n 's/^\(.*\)-cu-up$/\1/p' | head -n1)
    fi
    [ -n "$gnb" ] && split=1
    if [ "$split" = 1 ]; then
        log "split gNB detected: release '$gnb' (cu-cp / cu-up / du)"
    else
        log "no '-cu-up' Deployment in '$NS_RAN' — judging a monolithic gNB"
    fi

    # --- 2. split wiring: F1-U listener + N3 NAD on the CU-UP -------------
    local cuup_pod="" cuup_ctr="ocudu-cu-up" du_pod="" du_ctr="ocudu-du" n3ip=""
    if [ "$split" = 1 ]; then
        cuup_pod=$(find_pod "$NS_RAN" "${gnb}-cu-up")
        du_pod=$(find_pod "$NS_RAN" "${gnb}-du")
        if [ -z "$cuup_pod" ]; then
            log_err "no pod for '${gnb}-cu-up' — the split gNB is not fully deployed"
            echo "$V_GATE_USERPLANE_WIRING"; return
        fi
        if [ -z "$du_pod" ]; then
            log_err "no pod for '${gnb}-du' — the split gNB is not fully deployed"
            echo "$V_GATE_USERPLANE_WIRING"; return
        fi
        if ! kubectl -n "$NS_RAN" exec "$du_pod" -c "$du_ctr" -- \
                ss -H -uan 2>/dev/null | grep -q ':2152'; then
            log_err "DU '$du_pod' has no F1-U listener on UDP/2152"
            echo "$V_GATE_USERPLANE_WIRING"; return
        fi
        log "DU F1-U listener present (UDP/2152)"
        n3ip=$(_pod_net_status_ip "$NS_RAN" "$cuup_pod" 'ocudu-gnb-n3')
        if [ -z "$n3ip" ]; then
            log_err "CU-UP '$cuup_pod' carries no 'ocudu-gnb-n3' address"
            echo "$V_GATE_USERPLANE_WIRING"; return
        fi
        log "CU-UP N3 address on the fabric: $n3ip"
    fi

    # --- 3. the N3 leg, measured as a round trip --------------------------
    if [ -n "$n3ip" ]; then
        local n3res
        n3res=$(pod_ping "$NS_CORE" "$CORE_UPF" - "$n3ip")
        case "$n3res" in
            ok*)
                log "UPF -> CU-UP N3 ${n3ip}: $n3res (the reply crossed the fabric back)"
                ;;
            fail)
                log_err "UPF -> CU-UP N3 ${n3ip}: no reply — the user-plane N3 leg is down"
                echo "$V_GATE_USERPLANE_N3"; return
                ;;
            *)
                log_warn "UPF -> CU-UP N3 ${n3ip}: no measurement (broken probe, not proven loss)"
                ;;
        esac
    fi

    # --- 4/5/6. every simulated gNB: one real packet each, then the counters
    #            that prove WHICH half of the path carried it ----------------
    #
    # Why every gNB and not just the first: each `count:` member is its own
    # release with its own gNB process and its own N2/N3 attachment. A fleet
    # where only the first member works must not pass. USERPLANE_UE_SAMPLES
    # raises the number of PDU interfaces probed per member (1 = one UE).
    [ -n "$n3ip" ] && _up_note "split wiring ok (F1-U/2152, N3 ${n3ip})"

    local rows ue_ns ue_rel ue_id ues
    rows=$(_sim_fleets)
    #: 1 once a real user packet round trip has been measured. Without it the
    #: gate would answer `healthy` from the N3 wiring alone, which is exactly the
    #: false positive this gate exists to prevent.
    local measured=0 samples=0 tot_rx=0 tot_tx=0
    local nat0="" nat1=""
    local -A ovs0=() ovs1=()
    local sw

    # The no-fabric control runs FIRST. If the fabric probe later fails, this
    # result is what separates "the transport dropped it" from "the core is
    # broken for every path", without moving a cable.
    local ctrl=-1
    if [ -n "$USERPLANE_CONTROL_NS" ]; then
        local crow cns crel cid cues cpod cdev cout
        crow=$(_sim_fleets_in_ns "$USERPLANE_CONTROL_NS" | head -n1)
        if [ -n "$crow" ]; then
            IFS=$'\t' read -r cns crel cid cues <<< "$crow"
            cpod=$(sts_pods "$cns" "${crel}-ue-${cid}" | head -n1)
            cdev=$(_ue_devices "$cns" "$cpod" 2>/dev/null | head -n1)
            if [ -n "$cpod" ] && [ -n "$cdev" ]; then
                cout=$(_run_ue_probe "$cns" "$cpod" "$cdev")
                if userplane_probe_ok "$cout"; then
                    ctrl=1
                    log "control (${cns}, no fabric): $cout"
                    _up_note "control ${cns} ok"
                else
                    ctrl=0
                    log_warn "control (${cns}, no fabric): $cout"
                    _up_note "control ${cns} FAILED"
                fi
            else
                log_warn "control namespace '$USERPLANE_CONTROL_NS' has no probe-able UE — skipped"
            fi
        else
            log_warn "no fleet in control namespace '$USERPLANE_CONTROL_NS' — skipped"
        fi
    fi

    if [ "$USERPLANE_SKIP_EGRESS" = "1" ]; then
        log_warn "USERPLANE_SKIP_EGRESS=1 — the UE packet test is disabled by configuration"
        _up_note "UE packet test disabled"
    elif [ -z "$rows" ]; then
        log_warn "no simulated fleet with UEs in SIM_RELEASES — nothing to send a UE packet from"
        _up_note "no simulated UE to probe"
    else
        for sw in $USERPLANE_SWITCHES; do ovs0[$sw]=$(_ovs_bytes "$sw"); done
        nat0=$(_nat_bytes)

        local have_ctr d_rx d_tx b a rx0 tx0 rx1 tx1 out src pod dev
        while IFS=$'\t' read -r ue_ns ue_rel ue_id ues; do
            [ -n "$ue_ns" ] || continue
            local per_gnb=0
            while IFS= read -r pod; do
                [ -n "$pod" ] || continue
                [ "$per_gnb" -lt "$USERPLANE_UE_SAMPLES" ] || break
                # `command` is a shell builtin: `kubectl exec -- command ...`
                # fails with "exec: command: not found" and looks like a
                # missing python3.
                if ! kubectl -n "$ue_ns" exec "$pod" -- sh -c 'command -v python3 >/dev/null 2>&1'; then
                    log_err "UE pod '$pod' has no python3 — cannot run the probe"
                    _up_end "$V_UNKNOWN"; return
                fi
                local devs
                devs=$(_ue_devices "$ue_ns" "$pod")
                if [ -z "$devs" ]; then
                    log_err "UE pod '$pod' has no uesimtun interface — no PDU session"
                    log_err "  (registration/PDU-session layer: subscriber range, DNN, slice)"
                    _up_end "$V_GATE_USERPLANE_PDU"; return
                fi

                for dev in $devs; do
                    [ "$per_gnb" -lt "$USERPLANE_UE_SAMPLES" ] || break

                    b=$(_iface_bytes "$NS_CORE" "$_UPF_POD" - n3)
                    out=$(_run_ue_probe "$ue_ns" "$pod" "$dev")
                    a=$(_iface_bytes "$NS_CORE" "$_UPF_POD" - n3)
                    have_ctr=0 d_rx=0 d_tx=0
                    if [ -n "$b" ] && [ -n "$a" ]; then
                        read -r rx0 tx0 <<< "$b"
                        read -r rx1 tx1 <<< "$a"
                        d_rx=$((rx1 - rx0))
                        d_tx=$((tx1 - tx0))
                        have_ctr=1
                    fi
                    log "UE ${ue_ns}/${pod} ${dev} (gNB ${ue_id}): $out"

                    if ! userplane_probe_ok "$out"; then
                        log_err "  no reply from ${USERPLANE_TARGET}:${USERPLANE_TARGET_PORT} via $dev"
                        if [ "$have_ctr" = 1 ] && [ "$d_rx" -ge "$USERPLANE_ATTRIB_MIN_BYTES" ]; then
                            log_err "  the request DID reach the core (UPF n3 rx +${d_rx} B, tx +${d_tx} B)"
                            log_err "  so the loss is at or after the UPF: NAT, upstream or the far end"
                            [ "$ctrl" = 1 ] && log_err "  control (no fabric) PASSED -> the core/upstream is at fault, not the fabric"
                            [ "$ctrl" = 0 ] && log_err "  control (no fabric) ALSO FAILED -> core-wide"
                            _up_end "$V_GATE_USERPLANE_CORE"; return
                        fi
                        if [ "$have_ctr" = 1 ]; then
                            log_err "  the request never reached the core (UPF n3 rx +${d_rx} B, under ${USERPLANE_ATTRIB_MIN_BYTES} B)"
                            log_err "  so the loss is in the RAN (UE/gNB) or in the transport"
                            [ "$ctrl" = 1 ] && log_err "  control (no fabric) PASSED -> the transport is at fault"
                            [ "$ctrl" = 0 ] && log_err "  control (no fabric) ALSO FAILED -> core-wide"
                            _up_end "$V_GATE_USERPLANE_RAN"; return
                        fi
                        _up_end "$V_GATE_USERPLANE_EGRESS"; return
                    fi

                    src=$(userplane_probe_field "$out" src)
                    if ! userplane_in_pool "$src"; then
                        log_err "  the probe reported source '${src}', outside the PDU pool '${USERPLANE_UE_POOL_PREFIX}'"
                        log_err "  it did NOT use $dev (broken measurement, not a network fault)"
                        _up_end "$V_UNKNOWN"; return
                    fi
                    if [ "$have_ctr" = 1 ]; then
                        if [ "$d_rx" -le 0 ] || [ "$d_tx" -le 0 ]; then
                            log_err "  the UE got a reply but the UPF N3 counters did not move both ways (+${d_rx}/+${d_tx} B)"
                            log_err "  that reply did not come back through the emulated fabric"
                            _up_end "$V_GATE_USERPLANE_TRANSPORT"; return
                        fi
                        log "  UPF n3: rx +${d_rx} B, tx +${d_tx} B — uplink and downlink crossed the N3 leg into the core"
                        tot_rx=$((tot_rx + d_rx))
                        tot_tx=$((tot_tx + d_tx))
                    else
                        log_warn "  could not read /proc/net/dev in the UPF — transport not double-checked"
                    fi
                    measured=1
                    samples=$((samples + 1))
                    per_gnb=$((per_gnb + 1))
                done
            done < <(sts_pods "$ue_ns" "${ue_rel}-ue-${ue_id}")
            [ "$per_gnb" -gt 0 ] || log_warn "gNB '${ue_id}' has UEs configured but no live UE pod"
        done <<< "$rows"

        nat1=$(_nat_bytes)
        log "UPF NAT (POSTROUTING MASQUERADE): ${nat0} -> ${nat1} B (+$((nat1 - nat0)) B)"
        for sw in $USERPLANE_SWITCHES; do
            ovs1[$sw]=$(_ovs_bytes "$sw")
            log "switch $sw byte counters: ${ovs0[$sw]} -> ${ovs1[$sw]} (+$(( ${ovs1[$sw]} - ${ovs0[$sw]} )) B)"
        done

        if [ "$measured" = 1 ]; then
            _up_note "transport+core ok: ${samples} UE probe(s), UPF n3 +${tot_rx}/+${tot_tx} B, NAT +$((nat1 - nat0)) B"
        fi
    fi

    # --- 7. split data path: a live UE session, probed from the UPF -------
    if [ "$split" = 1 ]; then
        local live
        live=$(_cuup_live_ues "$NS_RAN" "$cuup_pod" "$cuup_ctr")
        if [ -z "$live" ]; then
            log_warn "no live PDU session on '${gnb}-cu-up' — the split data path cannot be exercised"
            log_warn "  CU-CP RRC outcome (last 4000 log lines): $(_rrc_outcome "$NS_RAN" "$(find_pod "$NS_RAN" "${gnb}-cu-cp")" "ocudu-cu-cp")"
            log_warn "  that is a radio/RRC blocker, not a user-plane fault: a UE without RRC has no session"
            _up_note "split radio leg NOT exercised (no live UE; RRC blocker)"
            # The last bearer the CU-UP built is still evidence that the split
            # plumbs the user plane at all: E1 setup, F1-U to the DU, GTP-U to
            # the UPF. Print it so the reader can see both peer addresses.
            local bearer
            bearer=$(_cuup_last_bearer "$NS_RAN" "$cuup_pod" "$cuup_ctr")
            if [ -n "$bearer" ]; then
                log "  last user-plane bearer configured by the CU-UP:"
                printf '%s\n' "$bearer" | while IFS= read -r line; do log "    $line"; done
            else
                log_warn "  the CU-UP log holds no bearer setup at all (never reached a PDU session)"
            fi
            log "  layers above are still verified: N3 leg + simulated-UE internet round trip"
            _up_end "$V_SKIPPED"; return
        fi
        log "live PDU session(s) on '${gnb}-cu-up': ${live//$'\n'/, }"

        # Judge the split leg from the UE's OWN traffic, not from an inbound
        # ping.  The UPF's NAT counter proves the uplink left through the core,
        # the CU-UP's NG-U tx proves it forwarded it, and rx proves the reply
        # came back.  The first version assumed the UE answers inbound ICMP; the
        # live UE (2026-12-02) does not, and the gate reported a downlink fault
        # while the UE was passing traffic normally.
        local nat0 nat1 cu0 cu1 crx0 ctx0 crx1 ctx1
        cu0=$(_iface_bytes "$NS_RAN" "$cuup_pod" "$cuup_ctr" "n3")
        nat0=$(_nat_bytes)
        sleep "$USERPLANE_TRAFFIC_WINDOW"
        cu1=$(_iface_bytes "$NS_RAN" "$cuup_pod" "$cuup_ctr" "n3")
        nat1=$(_nat_bytes)
        read -r crx0 ctx0 <<< "$cu0"
        read -r crx1 ctx1 <<< "$cu1"
        local dnat=$((nat1 - nat0)) drx=$((crx1 - crx0)) dtx=$((ctx1 - ctx0))
        log "UE traffic window (${USERPLANE_TRAFFIC_WINDOW}s): UPF NAT +${dnat} B, CU-UP n3 tx +${dtx} B, rx +${drx} B"
        if [ "$dtx" -gt 0 ] && [ "$drx" -gt 0 ] && [ "$dnat" -gt 0 ]; then
            log "  the UE's uplink was NATed and the replies came back through the split gNB"
            _up_note "split radio leg ok (UE traffic: NAT +${dnat} B, n3 +${dtx}/+${drx} B)"
            _up_end "$V_HEALTHY"; return
        fi
        if [ "$dtx" -gt 0 ] && [ "$dnat" -le 0 ]; then
            log_err "the UE's uplink reached the CU-UP but the UPF NATed nothing — the core dropped it"
            _up_end "$V_GATE_USERPLANE_CORE"; return
        fi
        if [ "$dtx" -gt 0 ] && [ "$drx" -le 0 ]; then
            log_err "the UE's uplink was NATed but no reply came back to the CU-UP"
            log_err "  (upstream/internet, or the UPF -> CU-UP leg)"
            _up_end "$V_GATE_USERPLANE_DOWNLINK"; return
        fi
        log_warn "no UE traffic during the window — falling back to an inbound probe"
        local candidates="$USERPLANE_UE_IP"
        [ -n "$candidates" ] || candidates=$(_recent_ue_ips 5 "$USERPLANE_UE_MAX_AGE")

        local tried=""
        for ip in $candidates; do
            [ -n "$ip" ] || continue
            tried="$tried $ip"
            read -r r0 t0 <<< "$(_iface_bytes "$NS_RAN" "$cuup_pod" "$cuup_ctr" "n3")"
            res=$(_upf_ping "$ip")
            read -r r1 t1 <<< "$(_iface_bytes "$NS_RAN" "$cuup_pod" "$cuup_ctr" "n3")"
            case "$res" in
                ok)
                    if [ -n "$r0" ] && [ -n "$r1" ] \
                       && { [ $((r1 - r0)) -gt 0 ] || [ $((t1 - t0)) -gt 0 ]; }; then
                        log "UPF -> UE ${ip}: reply, and the CU-UP N3 counters moved (+$((r1 - r0)) B rx, +$((t1 - t0)) B tx)"
                        log "  the packet went down the split gNB (DU <= F1-U <= CU-UP <= N3) and came back"
                        _up_note "split radio leg ok (UE ${ip})"
                        _up_end "$V_HEALTHY"; return
                    fi
                    log_warn "UPF -> UE ${ip}: reply, but the CU-UP N3 counters did not move — that UE is not on the split gNB"
                    ;;
                fail)
                    if [ -n "$r0" ] && [ -n "$r1" ] && [ $((r1 - r0)) -gt 0 ]; then
                        # The request reached the CU-UP, but the UE is not
                        # replying.  Without UE-originated traffic this cannot
                        # be told apart from a board that drops inbound ICMP
                        # (the live UE does), so it is NOT a gate.
                        log_warn "UPF -> UE ${ip}: the request reached the CU-UP (N3 rx +$((r1 - r0)) B) but the UE did not answer"
                        log_warn "  a board that drops inbound ICMP looks identical; the UE's own uplink is the evidence"
                    else
                        log_warn "UPF -> UE ${ip}: no reply and the CU-UP saw nothing — stale address, not a proven fault"
                    fi
                    ;;
                *)
                    log_warn "UPF -> UE ${ip}: no measurement (broken probe)"
                    ;;
            esac
        done
        log_warn "none of the candidate addresses ($tried ) produced a provable split-path round trip"
        _up_note "split radio leg NOT exercised (no provable round trip)"
        _up_end "$V_SKIPPED"; return
    fi

    # --- monolithic gNB: no F1/E1 to exercise, but the UE test above was real
    if [ "$measured" != "1" ]; then
        log_warn "no user packet was measured — a wiring fact is not a working user plane"
        _up_end "$V_SKIPPED"; return
    fi

    log "user plane verified end to end"
    _up_end "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    userplane_gate | { read -r v; verdict "$v"; }
fi
