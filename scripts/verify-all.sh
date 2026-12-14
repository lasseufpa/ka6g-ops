#!/usr/bin/env bash
# Run every gate locally, in dependency order, and print a summary.
#
# This is the "week 1" tool: run it by hand on a healthy testbed to confirm the
# gates agree with reality, and on a broken one to see whether the first failing
# gate matches what you would have concluded by reading logs.
#
# Usage:
#   ./verify-all.sh              # summary table, exit 1 if anything is unhealthy
#   PROBE=1 ./verify-all.sh      # also dump raw API responses and log matches
#   NORI_ENABLED=1 ./verify-all.sh   # include the optional ns-3 simulator
#   SIM_GATE=1 SIM_RELEASES='[...]' ./verify-all.sh   # include the simulated RAN
#   RAPP_GATE=1 ./verify-all.sh      # include the Non-Rt RIC rApp
#
# NORI is off by default here: it only exists when the scenario enables it, and
# a permanent `gate:nori-missing` row on a testbed without a simulator is the
# kind of noise that hides a real fault. The Argo loop makes the same choice
# from `noriGate`, which `runner apply` renders from testbed.yaml.
#
# Not used by the Workflow — the loop runs gates as separate steps so each one
# gets its own pod, logs and retry policy.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=verify-core.sh
. "${SCRIPT_DIR}/verify-core.sh"
# shellcheck source=verify-ptp.sh
. "${SCRIPT_DIR}/verify-ptp.sh"
# shellcheck source=verify-gnb.sh
. "${SCRIPT_DIR}/verify-gnb.sh"
# shellcheck source=verify-ric.sh
. "${SCRIPT_DIR}/verify-ric.sh"
# shellcheck source=verify-nori.sh
. "${SCRIPT_DIR}/verify-nori.sh"
# shellcheck source=verify-mininet.sh
. "${SCRIPT_DIR}/verify-mininet.sh"
# shellcheck source=verify-ueransim.sh
. "${SCRIPT_DIR}/verify-ueransim.sh"
# shellcheck source=verify-influx.sh
. "${SCRIPT_DIR}/verify-influx.sh"
# shellcheck source=verify-xapp.sh
. "${SCRIPT_DIR}/verify-xapp.sh"
# shellcheck source=verify-ccc-xapp.sh
. "${SCRIPT_DIR}/verify-ccc-xapp.sh"
# shellcheck source=verify-rapp.sh
. "${SCRIPT_DIR}/verify-rapp.sh"

rc=0
declare -a NAMES=() RESULTS=()

# "skipped" is neither a pass nor a failure: it means the check did not apply.
# It is shown explicitly so it can never be mistaken for a healthy result.
record() {
    NAMES+=("$1"); RESULTS+=("$2")
    case "$2" in
        "$V_HEALTHY"|"$V_SKIPPED") ;;
        *) rc=1 ;;
    esac
}

echo "=== ka6g-testbed gate summary ===" >&2
echo "namespaces: ran=$NS_RAN core=$NS_CORE tp-net=$NS_TP ricplt=$NS_RICPLT ricxapp=$NS_RICXAPP influx=$NS_DB" >&2
echo >&2

record "core"        "$(core_gate)"
# PTP is the clock the O-RU locks to; only meaningful when the scenario has
# PTP targets. Mirrors `ptpGate` in the WorkflowTemplate: enable it by hand
# with PTP_GATE=1 or by passing the rendered PTP_TARGETS JSON.
if [ "${PTP_GATE:-0}" = "1" ] || [ -n "${PTP_TARGETS:-}" ]; then
    record "ptp"     "$(ptp_gate)"
else
    record "ptp"     "$V_SKIPPED"
fi
record "gnb"         "$(gnb_gate)"
# After gnb: a simulated gNB that is not attached is usually a simulated gNB
# that is not running, and the real-RAN line says so first.
#
# Off unless the scenario actually deploys a simulator, mirroring `simGate` in
# the WorkflowTemplate: a permanent `skipped` row on a testbed with no
# simulator is noise. SIM_RELEASES carries the fleet exactly as `runner apply`
# renders it into the workflow parameters:
#   SIM_GATE=1 SIM_RELEASES='[{"ns":"sim","release":"ueransim-core1",
#                              "gnbs":[{"id":"sim-1","ues":10}]}]' \
#     ./verify-all.sh
if [ "${SIM_GATE:-0}" = "1" ]; then
    record "ueransim" "$(ueransim_gate)"
else
    record "ueransim" "$V_SKIPPED"
fi
record "ric"         "$(ric_gate)"
# After ric: a simulator that cannot reach E2Term is a secondary symptom of a
# RIC that is not there, so the RIC line is the one to act on.
if [ "${NORI_ENABLED:-0}" = "1" ]; then
    record "nori"    "$(nori_gate)"
else
    record "nori"    "$V_SKIPPED"
fi
record "mininet"     "$(mininet_gate)"
# Before xapp on purpose: it is the xApp's write target, so the first
# non-healthy line should name that layer rather than the xApp.
record "influx"      "$(influx_gate)"
record "xapp"        "$(xapp_gate)"
# After xapp on purpose: CCC defers to the KPM gate, so the KPM line above is
# the one to act on when both are unhappy.
record "ccc"         "$(ccc_gate)"
# The rApp sits on the other side of A1 from the xApps: it publishes the policy
# that CCC consumes, so it is judged after them. Off unless the scenario deploys
# one, mirroring `rappGate` in the WorkflowTemplate (a permanent row on a
# testbed without an rApp is noise):
#   RAPP_GATE=1 ./verify-all.sh
if [ "${RAPP_GATE:-0}" = "1" ]; then
    record "rapp"    "$(rapp_gate)"
else
    record "rapp"    "$V_SKIPPED"
fi

echo >&2
echo "gate      verdict" >&2
echo "--------  ----------------" >&2
for i in "${!NAMES[@]}"; do
    printf '%-8s  %s\n' "${NAMES[$i]}" "${RESULTS[$i]}" >&2
done
echo >&2
echo "(skipped = the check did not apply, e.g. no emulated transport in direct mode)" >&2
echo >&2

if [ "$rc" -ne 0 ]; then
    echo "first failing gate is the one to act on; see state-ownership.md" >&2
fi
exit "$rc"
