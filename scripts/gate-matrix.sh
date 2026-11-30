#!/usr/bin/env bash
# gate-matrix.sh — one line per gate, in a format that can be diffed.
#
#   <label><TAB><verdict><TAB><rc>
#
# WHY THIS EXISTS. A gate can pass when run by hand and answer something
# different inside a step pod, because the pod has no kubeconfig — only the
# mounted ServiceAccount token — and less RBAC than you do. This stack has
# already produced three such divergences and every one of them was SILENT:
#
#   1. ns_exists used a CLUSTER-scoped `get namespace`. Run as a cluster-admin
#      it worked; inside a step pod it was "forbidden", so every gate answered
#      `unknown` while the same gate answered `healthy` from a shell.
#   2. `--request-timeout=<non-zero>` makes kubectl forget the API server
#      in-cluster and dial http://localhost:8080, while being completely
#      harmless with a kubeconfig on the host.
#   3. An unreadable NetworkAttachmentDefinition was reported as `skipped` —
#      a verdict assert-healthy TOLERATES — so the emulated fabric went
#      unchecked while the reconcile loop stayed green.
#
# So the question that matters is not "does this gate work", it is "does this
# gate answer the SAME thing where it will actually run". `preflight.sh --smoke`
# answers it by diffing this output from your shell against this same script
# run inside a step pod. Both sides run THIS file, so the list below cannot
# drift between them.
#
# Usage:
#   ./gate-matrix.sh              # in the current environment
#   DETAIL=1 ./gate-matrix.sh     # also print why, after the matrix
#
# Inside a step pod the script arrives through the ka6g-ops-scripts ConfigMap:
#   kubectl -n argo logs <step-pod> | grep -P '^[^\t]+\t'
#
# Exit status is always 0. This reports; it does not judge.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# <script>|<extra environment for that run>
RUNS=(
    "verify-core.sh|"
    "verify-gnb.sh|"
    "verify-ric.sh|"
    # InfluxDB is the KPM xApp's write target. Its line must appear BEFORE the
    # xApp line so a DB fault is visibly attributed here, not to the xApp.
    "verify-influx.sh|"
    "verify-xapp.sh|"
    # CCC is a second xApp with its own gate, and it runs the KPM gate first.
    # Its line is therefore also a second, independent reading of the KPM
    # verdict — if the two disagree inside a pod, the matrix shows it twice.
    "verify-ccc-xapp.sh|"
    "verify-mininet.sh|"
    # The transport gate skips itself unless the evidence points at the fabric,
    # so force one run. It is the only way to exercise the NAD reads and the
    # path checks at all — without this line a broken NAD read and a healthy
    # fabric look identical, which is exactly how divergence 3 hid.
    "verify-mininet.sh|FORCE=1"
    # The simulated RAN is scenario-dependent: with SIM_RELEASES unset the gate
    # answers `skipped` in BOTH environments, which agrees and proves nothing.
    # Export a fleet to exercise the StatefulSet and `exec` paths, which is
    # where a pod's narrower RBAC shows up:
    #   SIM_RELEASES='[{"ns":"sim","release":"ueransim-core1","gnbs":[{"id":"sim-1","ues":10}]}]' \
    #     ./gate-matrix.sh
    "verify-ueransim.sh|"
    # The rApp is scenario-dependent too: it is a CSAR the Non-Rt RIC deploys,
    # so a testbed without one answers `gate:rapp-deps`. Set RAPP_GATE=1 when the
    # scenario has one; the gate's own configuration (NS_NONRTRIC, RAPP_DEPLOYS)
    # defaults in lib.sh.
    "verify-rapp.sh|"
)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for spec in "${RUNS[@]}"; do
    s="${spec%%|*}"
    e="${spec#*|}"
    label="$s"
    [ -n "$e" ] && label="${s}[${e}]"

    if [ -n "$e" ]; then
        v=$(env "$e" bash "${SCRIPT_DIR}/${s}" 2>"${tmp}/${label}.err")
    else
        v=$(bash "${SCRIPT_DIR}/${s}" 2>"${tmp}/${label}.err")
    fi
    rc=$?

    # The contract is one verdict token on stdout. Normalise anyway: a gate that
    # printed an extra line must not break the column format the diff relies on.
    v=$(printf '%s' "$v" | grep -E '^[^[:space:]]+$' | tail -n1)

    # A gate that calls a function which does not exist still prints a verdict —
    # just the wrong one, and a very confident one. verify-xapp.sh did exactly
    # that: sdl_subs_count() lived in verify-ric.sh, so running standalone the
    # call was "command not found", the count came back empty, and the gate
    # reported gate:xapp-sub — blaming the xApp for a defect in the gate. Report
    # it as what it is so the comparison below rejects it instead of "agreeing".
    if grep -q "command not found" "${tmp}/${label}.err" 2>/dev/null; then
        v="HARNESS"
    fi

    printf '%s\t%s\t%s\n' "$label" "${v:-<none>}" "$rc"
done

[ "${DETAIL:-0}" = "1" ] || exit 0

# Anything that is not a matrix line is ignored by the comparison, so the
# detail below is free to be as verbose as it needs to be.
for f in "${tmp}"/*.err; do
    [ -s "$f" ] || continue
    printf '\n##### %s\n' "$(basename "$f")"
    tail -n 12 "$f"
done
