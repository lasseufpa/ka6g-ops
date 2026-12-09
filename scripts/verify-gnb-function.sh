#!/usr/bin/env bash
# Gate: is ONE OCUDU gNB function really connected to the planes it owns?
#
# =============================================================================
# WHY A SECOND gNB GATE
#
# verify-gnb.sh answers "is the gNB attached and is its E2 claim real" for a
# MONOLITHIC gNB: one Deployment, one container, one log. A CU/DU split is three
# Deployments that each own a different set of planes:
#
#   CU-CP   N2  (to the AMF)      E1 listener, F1-C listener      own E2 agent
#   CU-UP   E1  (to the CU-CP)                 F1-U, N3           own E2 agent
#   DU      F1-C (to the CU-CP)   radio (OFH)                     own E2 agent
#
# Pointing verify-gnb.sh at that shape gives one wrong answer for three healthy
# processes, and remediating it restarts the CU-CP — the one function whose
# restart drops N2 for everybody. So each function gets its own gate, and the
# loop runs one per function (three for a split, one for a monolithic gNB —
# the monolithic case is role `monolithic` below).
#
# DESIGN RULE — a function is judged on the planes it INITIATES, plus its own E2
# agent. Associations it merely LISTENS for (the CU-CP's E1/F1-C) are reported as
# evidence, never as a verdict: if the DU cannot reach the CU-CP, both ends see a
# dead F1-C, but only the DU can fix it by reconnecting. Making that a verdict on
# the CU-CP would restart the CU-CP and take N2 down with it.
#
# LIVENESS COMES FROM THE KERNEL, NOT THE LOG. The OCUDU log grows without bound
# (see lib.sh), so a disconnect ten minutes ago leaves no trace in a bounded
# head+tail. The SCTP association table is current-state and has no blind spot.
# The log is used only for crash diagnostics and E2 corroboration.
#
# `ss` is NOT installed in the CU images (verified 2026-11-30: the CU-CP and
# CU-UP containers only have /proc; the DU image has `ss`). The probe reads
# whichever is available IN THE SAME EXEC, so a missing tool can never be
# mistaken for a missing association.
# =============================================================================
#
# Verdict: healthy | gate:deps | gate:o1-adapter | gate:gnb-crash
#          | gate:core-n2 | gate:gnb-n2 | gate:gnb-e1 | gate:gnb-f1c
#          | gate:gnb-e2 | unknown
#
# Standalone:
#   GNB_FUNCTION=gnb1-cu-cp:cu_cp ./verify-gnb-function.sh
# Composable:
#   . ./verify-gnb-function.sh && gnb_function_gate

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The function under test is "<deployment>:<role>". It has to be parsed BEFORE
# lib.sh is sourced, because lib.sh applies its own defaults with `:-` (and its
# GNB_DEPLOY default is the monolithic release name).
#
#   GNB_FUNCTION   "<deploy>:<role>"   the function to judge (set by the loop)
#   GNB_ROLE       role override when GNB_FUNCTION is not used
#   role names     monolithic | cu_cp | cu_up | du
#
#   GNB_FUNCTION_CONTAINER / GNB_FUNCTION_LOG override the per-role defaults.
#   The plain GNB_CONTAINER_NAME / GNB_LOG_FILE are deliberately NOT read here:
#   lib.sh defaults them to the monolithic release, so by the time this script
#   runs they always look "set", and every function would be probed through the
#   monolithic container name — which fails the exec and reports `unknown`.
GNB_FUNCTION="${GNB_FUNCTION:-}"
GNB_ROLE_GIVEN="${GNB_ROLE:-}"

# _gnb_function_select — resolve GNB_FUNCTION into the Deployment, container and
# log path this function has.
#
# Called at every gate run, not once at source time: remediate.sh --auto loops
# over the functions in one process, and the expectations (container name, log
# file, SCTP role) differ per function.
_gnb_function_select() {
    local role="${GNB_FUNCTION:-}"
    GNB_CONTAINER_NAME="${GNB_FUNCTION_CONTAINER:-}"
    GNB_LOG_FILE="${GNB_FUNCTION_LOG:-}"

    if [ -n "$role" ]; then
        GNB_DEPLOY="${role%%:*}"
        role="${role##*:}"
    fi
    GNB_ROLE="${role:-${GNB_ROLE_GIVEN:-monolithic}}"

    case "$GNB_ROLE" in
        monolithic)
            : "${GNB_CONTAINER_NAME:=ocudu-gnb}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/gnb.log}"
            ;;
        cu_cp|cu-cp)
            GNB_ROLE=cu_cp
            : "${GNB_CONTAINER_NAME:=ocudu-cu-cp}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/cu_cp.log}"
            ;;
        cu_up|cu-up)
            GNB_ROLE=cu_up
            : "${GNB_CONTAINER_NAME:=ocudu-cu-up}"
            : "${GNB_LOG_FILE:=/var/log/ocudu/cu_up.log}"
            ;;
        du)
            : "${GNB_CONTAINER_NAME:=ocudu-du}"
            # The DU starts a fresh directory per process start and keeps a
            # `current` symlink to it, so the path is resolved at run time.
            # "auto" is a sentinel, not a path: an EMPTY value would be replaced
            # by lib.sh's monolithic default (/var/log/ocudu/gnb.log), which does
            # not exist in a split DU image.
            : "${GNB_LOG_FILE:=auto}"
            ;;
        *)
            printf 'verify-gnb-function: unknown role "%s" in GNB_FUNCTION="%s" ' "$GNB_ROLE" "$GNB_FUNCTION" >&2
            printf '(monolithic|cu_cp|cu_up|du)\n' >&2
            return 1
            ;;
    esac
    : "${GNB_DEPLOY:=ocudu-gnb}"
    # Exported so lib.sh's helpers (find_pod, gnb_sctp_peers, pod_container_signals)
    # address THIS function rather than the monolithic release.
    export GNB_DEPLOY GNB_ROLE GNB_CONTAINER_NAME GNB_LOG_FILE
    return 0
}

# Resolve once before lib.sh is sourced: lib.sh applies its own defaults with
# `:-`, and its GNB_DEPLOY default is the monolithic release name.
_gnb_function_select || exit 2

# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# shellcheck source=verify-core.sh
. "${SCRIPT_DIR}/verify-core.sh"
# shellcheck source=verify-ric.sh
. "${SCRIPT_DIR}/verify-ric.sh"

# SCTP ports of the planes. Defaults come from the live deployment; every one is
# overridable because the charts expose them as (overridable) values.
GNB_E1_PORT="${GNB_E1_PORT:-38462}"
GNB_F1C_PORT="${GNB_F1C_PORT:-38472}"

# --- association probe ------------------------------------------------------

# _gnb_sctp_ports — print "<local-port> <peer-port>" for every SCTP association
# in the container's network namespace.
#
# Prints nothing when there are no associations; returns non-zero when no
# measurement could be taken at all (no pod, exec denied). Callers must keep the
# two apart: "no association" is a fault, "cannot look" is `unknown`.
_gnb_sctp_ports() {
    local pod
    pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
    [ -n "$pod" ] || return 1
    kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- sh -c '
        if command -v ss >/dev/null 2>&1; then
            ss -H -an -A sctp 2>/dev/null |
                awk "/ESTAB/ { n=split(\$4,a,\":\"); m=split(\$5,b,\":\"); print a[n], b[m] }"
        fi
        # /proc/net/sctp/assocs lists associations only (never listeners), and
        # the last two address fields are preceded by lport/rport. Field 12 is
        # the local port and field 13 the peer port on this kernel (verified
        # against the CU-CP: its E1 listener reads "38462 51334").
        awk "NR>1 { print \$12, \$13 }" /proc/net/sctp/assocs 2>/dev/null
    ' 2>/dev/null
}

# _gnb_log_file_for_role — the log file for THIS role.
#
# Every role has a fixed path except the DU, which starts a new
# /var/log/ocudu/<timestamp>/ directory per process start and maintains a
# `current` symlink to the newest one. That is resolved at run time, because
# predicting it is exactly the kind of guess that makes a gate green for the
# wrong reason. Prints nothing when the role has no readable log; the gate says
# so and then works from the SCTP table alone.
_gnb_log_file_for_role() {
    [ -n "${_GNB_LOG_FILE_CACHE+x}" ] && { printf '%s' "$_GNB_LOG_FILE_CACHE"; return 0; }
    local pod path=""
    case "$GNB_ROLE" in
        du)
            pod=$(find_pod "$NS_RAN" "$GNB_DEPLOY")
            if [ -n "$pod" ]; then
                path=$(kubectl -n "$NS_RAN" exec "$pod" -c "$GNB_CONTAINER_NAME" -- sh -c '
                    if [ -r /var/log/ocudu/current/gnb.log ]; then
                        printf "%s" /var/log/ocudu/current/gnb.log
                        exit 0
                    fi
                    d=$(ls -1dt /var/log/ocudu/2*/ 2>/dev/null | head -n1)
                    [ -n "$d" ] && [ -r "${d}gnb.log" ] && printf "%s" "${d}gnb.log"
                    exit 0
                ' 2>/dev/null | head -n1)
            fi
            ;;
        *)
            path="$GNB_LOG_FILE"
            [ "$path" = "auto" ] && path=""
            ;;
    esac
    _GNB_LOG_FILE_CACHE="$path"
    printf '%s' "$path"
}

# gnb_assoc_state <port> — "up" | "down" | "unknown" for ONE association.
#
# A port matches on EITHER endpoint: the CU-CP listens on 38462/38472 while the
# CU-UP/DU dial them, so the same plane appears as the local port on one side and
# the peer port on the other. Matching both keeps one expectation table valid for
# every function.
gnb_assoc_state() {
    local port="$1" ports
    ports=$(_gnb_sctp_ports) || { printf 'unknown'; return 0; }
    if printf '%s\n' "$ports" | awk -v p="$port" '$1 == p || $2 == p { found = 1 } END { exit(found ? 0 : 1) }'; then
        printf 'up'
    else
        printf 'down'
    fi
}

# _gnb_failing_function_container — "" when the pod is starting normally, else a
# verdict naming the failing container. Container state only (stable); the O1
# sidecars are separated from the application because they fail for different
# reasons and only one of them is the gNB function.
_gnb_failing_function_container() {
    local lines culprit
    lines=$(pod_container_signals "$NS_RAN" "$GNB_DEPLOY")
    log "container states:"
    while IFS= read -r _l; do
        [ -n "$_l" ] && log "  $_l"
    done <<< "$lines"

    culprit=$(failing_container "$lines")
    [ -n "$culprit" ] || return 0
    case "$culprit" in
        *o1*|*netconf*) printf 'gate:o1-adapter' ;;
        *)              printf 'gate:gnb-crash' ;;
    esac
}

# _gnb_still_starting — true while the application container has not reported
# ready. Restart counts are historical; a currently-ready process must never be
# classified as crashed because an earlier run exited badly.
_gnb_still_starting() {
    local ready
    ready=$(pod_container_signals "$NS_RAN" "$GNB_DEPLOY" | awk -v name="$GNB_CONTAINER_NAME" '
        $1 == name {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^ready=/) { sub(/^ready=/, "", $i); print $i; exit }
            }
        }
    ')
    [ "$ready" != "true" ]
}

# gnb_function_gate — print a verdict token for ONE function.
gnb_function_gate() {
    _gnb_function_select || { echo "$V_UNKNOWN"; return; }
    require_kubectl || { echo "$V_UNKNOWN"; return; }

    log "function: $NS_RAN/$GNB_DEPLOY (role=$GNB_ROLE, container=$GNB_CONTAINER_NAME)"

    if ! deploy_exists "$NS_RAN" "$GNB_DEPLOY"; then
        log_err "deployment $NS_RAN/$GNB_DEPLOY not found — the RAN is not deployed"
        echo "$V_GATE_DEPS"
        return
    fi
    if ! pod_is_running "$NS_RAN" "$GNB_DEPLOY"; then
        log_err "$GNB_DEPLOY has no Running pod in $NS_RAN"
        echo "$V_GATE_DEPS"
        return
    fi

    # --- 0. is the process starting at all? ---------------------------------
    #
    # A bad CLI argument or a rejected config is not fixed by a restart, so this
    # gets its own gate and must not fall through to a plane verdict that would
    # bounce the Deployment in a loop.
    local crash
    crash=$(_gnb_failing_function_container)
    if [ -n "$crash" ]; then
        # The sidecar case has a different owner and a different fix.
        if [ "$crash" = "gate:o1-adapter" ]; then
            log_err "an O1 sidecar is the failing container, not the gNB function"
            echo "$crash"
            return
        fi
        log_err "the '$GNB_CONTAINER_NAME' container is failing to start — a restart will not fix this"
        local logfile
        logfile=$(_gnb_log_file_for_role)
        if [ -n "$logfile" ]; then
            log_err "startup evidence from the log:"
            GNB_LOG_FILE="$logfile" gnb_log_grep "$GNB_CRASH_REGEX"
        fi
        echo "$crash"
        return
    fi

    # The log is optional here: a role may write a directory per run. Resolve it
    # once, then read it once — every later caller reuses the cache.
    GNB_LOG_FILE=$(_gnb_log_file_for_role)
    export GNB_LOG_FILE
    if [ -n "$GNB_LOG_FILE" ]; then
        GNB_LOG_CACHE=$(gnb_log_lines)
        log "gNB log: $(printf '%s\n' "$GNB_LOG_CACHE" | wc -l) line(s) from $GNB_LOG_FILE (bounded head+tail)"
    else
        log "no log file for role '$GNB_ROLE' — judging on the SCTP table only"
    fi

    # A startup signature is evidence only while the container has not become
    # ready; afterwards it may describe an old container run.
    if [ -n "$GNB_LOG_FILE" ] && _gnb_still_starting &&
        printf '%s\n' "${GNB_LOG_CACHE:-}" | grep -qEi -- "$GNB_CRASH_REGEX"; then
        log_err "startup failure signature in the log, and the container is not ready"
        echo "gate:gnb-crash"
        return
    fi

    # --- 1. the core, for the functions that talk to it ---------------------
    #
    # Only N2 reaches the core over SCTP (the CU-UP's N3 is GTP-U). A function
    # that does not own N2 must not be judged on the core's health.
    case "$GNB_ROLE" in
        monolithic|cu_cp)
            local core
            core=$(core_gate)
            if [ "$core" != "$V_HEALTHY" ]; then
                log_err "core is not ready ($core) — $GNB_DEPLOY cannot attach; do not blame the gNB"
                echo "$core"
                return
            fi
            ;;
    esac

    # --- 2. the planes this function INITIATES ------------------------------
    #
    # Port, verdict token and the sentence printed when it is down.
    local st
    if [ "$GNB_ROLE" = "monolithic" ] || [ "$GNB_ROLE" = "cu_cp" ]; then
        st=$(gnb_assoc_state "$GNB_N2_PEER_PORT")
        log "SCTP: N2(amf:$GNB_N2_PEER_PORT)=$st"
        if [ "$st" = "down" ]; then
            log_err "no N2 attach to the AMF (SCTP port $GNB_N2_PEER_PORT)"
            gnb_log_grep "$GNB_N2_OK_REGEX"
            gnb_log_grep "$GNB_N2_FAIL_REGEX"
            echo "gate:gnb-n2"
            return
        fi
        if [ "$st" = "unknown" ]; then
            log_err "cannot read the SCTP table in $NS_RAN/$GNB_DEPLOY — not judging N2"
            echo "$V_UNKNOWN"
            return
        fi

        # A kernel association proves a SOCKET, not an attachment (see
        # lib.sh gnb_n2_is_stale): the peer can vanish without an abort and the
        # local stack keeps the association ESTABLISHED indefinitely. The AMF
        # is asked, and only an AMF-side contradiction turns this red.
        if [ "$(gnb_n2_is_stale)" = "yes" ]; then
            log_err "the N2 association in $NS_RAN/$GNB_DEPLOY is STALE — the AMF does not"
            log_err "  have this gNB attached, so nothing is actually reaching the core."
            log_err "  Restarting the function recreates the network namespace and re-ARPs."
            gnb_log_grep "$GNB_N2_FAIL_REGEX"
            echo "gate:gnb-n2"
            return
        fi
    fi

    if [ "$GNB_ROLE" = "cu_up" ]; then
        st=$(gnb_assoc_state "$GNB_E1_PORT")
        log "SCTP: E1(cu-cp:$GNB_E1_PORT)=$st"
        if [ "$st" = "down" ]; then
            log_err "no E1 to the CU-CP (SCTP port $GNB_E1_PORT) — this function is not attached"
            echo "gate:gnb-e1"
            return
        fi
        if [ "$st" = "unknown" ]; then
            log_err "cannot read the SCTP table in $NS_RAN/$GNB_DEPLOY — not judging E1"
            echo "$V_UNKNOWN"
            return
        fi
    fi

    if [ "$GNB_ROLE" = "du" ]; then
        st=$(gnb_assoc_state "$GNB_F1C_PORT")
        log "SCTP: F1-C(cu-cp:$GNB_F1C_PORT)=$st"
        if [ "$st" = "down" ]; then
            log_err "no F1-C to the CU-CP (SCTP port $GNB_F1C_PORT) — the DU is not attached"
            echo "gate:gnb-f1c"
            return
        fi
        if [ "$st" = "unknown" ]; then
            log_err "cannot read the SCTP table in $NS_RAN/$GNB_DEPLOY — not judging F1-C"
            echo "$V_UNKNOWN"
            return
        fi
    fi

    # Listener-side evidence, reported and never judged (see the header): a
    # dead E1/F1-C association here means the PEER is not connected, and the
    # peer's own gate is the one that can act on it.
    if [ "$GNB_ROLE" = "cu_cp" ]; then
        log "SCTP (listeners, evidence only): E1=$GNB_E1_PORT $(gnb_assoc_state "$GNB_E1_PORT")  F1-C=$GNB_F1C_PORT $(gnb_assoc_state "$GNB_F1C_PORT")"
    fi

    # --- 3. the function's own E2 agent -------------------------------------
    st=$(gnb_assoc_state "$GNB_E2_PEER_PORT")
    log "SCTP: E2(e2term:$GNB_E2_PEER_PORT)=$st"
    if [ "$st" = "unknown" ]; then
        log_err "cannot read the SCTP table in $NS_RAN/$GNB_DEPLOY — not judging E2"
        echo "$V_UNKNOWN"
        return
    fi
    if [ "$st" = "down" ] || ! gnb_claims_e2; then
        log_err "no E2 from $GNB_DEPLOY to e2term (SCTP port $GNB_E2_PEER_PORT)"
        gnb_log_grep "$GNB_E2_SCTP_OK_REGEX"
        gnb_log_grep "$GNB_E2_OK_REGEX"
        gnb_log_grep "$GNB_E2_FAIL_REGEX"

        # The gNB is the victim, not the cause, when the RIC's own chain is
        # broken. Report the RIC's gate so remediation fixes the right layer.
        local ric
        ric=$(ric_internal_gate)
        if [ "$ric" != "$V_HEALTHY" ]; then
            log_err "the RIC's internal chain is not healthy ($ric) — $GNB_DEPLOY is the victim"
            echo "$ric"
            return
        fi
        echo "gate:gnb-e2"
        return
    fi
    if gnb_e2_log_ok; then
        log "E2: SCTP up and 'E2 Setup procedure successful' is in the log window"
    else
        log_warn "E2: SCTP up, but no 'E2 Setup procedure successful' in the log window."
        log_warn "    verify-ric.sh is the authority on whether the RIC accepted the node."
    fi

    echo "$V_HEALTHY"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    if [ -z "$GNB_FUNCTION" ] && [ -z "$GNB_ROLE_GIVEN" ]; then
        printf 'usage: GNB_FUNCTION=<deploy>:<role> %s\n' "$(basename "$0")" >&2
        printf '       roles: monolithic | cu_cp | cu_up | du\n' >&2
        printf '       (verify-gnb.sh remains the hand-run gate for the monolithic gNB)\n' >&2
        exit 2
    fi
    gnb_function_gate | { read -r v; verdict "$v"; }
fi
