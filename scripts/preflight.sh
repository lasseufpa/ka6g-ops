#!/usr/bin/env bash
# Preflight: can this ops stack actually APPLY ACTIONS?
#
# Answers that question *before* anyone flips DRY_RUN, instead of discovering
# the answer at 3am in a half-applied cascade. It exists because of a failure
# mode this testbed has already produced once:
#
#   The gNB and core gates worked when run by hand as cluster-admin, and failed
#   inside Argo with "forbidden" — the step ServiceAccount had no Roles for the
#   new `ran` and `core` namespaces. A permission gap is invisible until the
#   moment it matters.
#
# It also catches staleness, which fails *silently*: the step pods run the
# scripts from the ka6g-ops-scripts ConfigMap, so a ConfigMap that was never
# refreshed makes the loop execute old code that looks perfectly healthy.
#
# THIS SCRIPT IS READ-ONLY BY DEFAULT. It uses kubectl get, `auth can-i`, and
# registry GETs. It writes nothing, anywhere.
#
# The single exception is --smoke, which creates one short-lived Pod in the argo
# namespace, reads its log, and deletes it. That is the only way to learn
# whether a STEP POD answers what your shell answers, and three silent
# divergences in this stack came from exactly that gap — see gate-matrix.sh.
#
# Usage:
#   ./preflight.sh              # everything except the smoke test
#   ./preflight.sh --smoke      # ...plus run the gates inside a step pod and
#                               #    diff every verdict against your shell
#   ./preflight.sh --quiet      # only print failures
#
# Exit codes: 0 = ready to act, 1 = blockers found, 2 = could not run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

QUIET=0
SMOKE=0
for arg in "$@"; do
    case "$arg" in
        --quiet) QUIET=1 ;;
        --smoke) SMOKE=1 ;;
        *) printf 'unknown argument: %s (accepted: --quiet --smoke)\n' "$arg" >&2; exit 2 ;;
    esac
done

NS_OPS="${NS_OPS:-argo}"
SA="${SA:-ka6g-ops}"
SA_FULL="system:serviceaccount:${NS_OPS}:${SA}"
CM_NAME="${CM_NAME:-ka6g-ops-scripts}"

FAILURES=()
WARNINGS=()
CHECKS=0

ok()   { CHECKS=$((CHECKS+1)); [ "$QUIET" = "1" ] || printf '  \033[32mOK\033[0m    %s\n' "$*"; }
bad()  { CHECKS=$((CHECKS+1)); FAILURES+=("$*"); printf '  \033[31mFAIL\033[0m  %s\n' "$*"; }
warn() { WARNINGS+=("$*"); printf '  \033[33mWARN\033[0m  %s\n' "$*"; }

# Named `section`, NOT `head`. The obvious name shadows /bin/head for the whole
# script, so any later `... | head -n1` silently runs this function instead,
# printing a banner into whatever was being captured. That is exactly what it
# did to argo_deploy() below, and it reported the Argo controller as missing
# while the controller was Running.
section() { [ "$QUIET" = "1" ] || printf '\n== %s ==\n' "$*"; }

# ---------------------------------------------------------------------------
# A. cluster and namespaces
# ---------------------------------------------------------------------------
section "cluster"
if ! kubectl version >/dev/null 2>&1; then
    printf 'cannot reach the cluster — nothing else can be checked\n' >&2
    exit 2
fi
ok "kubectl can reach the cluster"

for ns in "$NS_RAN" "$NS_CORE" "$NS_TP" "$NS_RICPLT" "$NS_RICXAPP" "$NS_DB" "$NS_NONRTRIC" "$NS_OPS"; do
    if ns_exists "$ns"; then
        ok "namespace $ns exists"
    else
        bad "namespace $ns does not exist"
    fi
done

# ---------------------------------------------------------------------------
# B. the step image
#
# Scripts reach the step pods through the ConfigMap, but the image supplies
# bash/kubectl/curl/jq. If it is not pullable, every step fails at pod start.
# ---------------------------------------------------------------------------
section "step image"

WT="${OPS_DIR}/argo/workflowtemplate-ops.yaml"
IMAGE=$(python3 -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for p in d["spec"]["arguments"]["parameters"]:
    if p["name"] == "image":
        print(p["value"]); break
' "$WT" 2>/dev/null)

if [ -z "$IMAGE" ]; then
    bad "could not read the image reference from argo/workflowtemplate-ops.yaml"
else
    # registry.example:port/name:tag
    IMAGE_REGISTRY="${IMAGE%%/*}"
    IMAGE_REST="${IMAGE#*/}"
    IMAGE_REPO="${IMAGE_REST%%:*}"
    IMAGE_TAG="${IMAGE_REST##*:}"
    ok "workflow expects ${IMAGE}"

    TAGS_URL="http://${IMAGE_REGISTRY}/v2/${IMAGE_REPO}/tags/list"
    if TAGS=$(curl -s --max-time 8 "$TAGS_URL" 2>/dev/null) && printf '%s' "$TAGS" | grep -q "\"${IMAGE_TAG}\""; then
        ok "the registry has ${IMAGE_REPO}:${IMAGE_TAG}"
    else
        bad "the registry does NOT have ${IMAGE_REPO}:${IMAGE_TAG} — build it: ${OPS_DIR}/image/build.sh"
    fi
fi

# ---------------------------------------------------------------------------
# C. Argo Workflows itself
# ---------------------------------------------------------------------------
section "argo workflows"

for crd in workflows.argoproj.io workflowtemplates.argoproj.io cronworkflows.argoproj.io; do
    if kubectl get crd "$crd" >/dev/null 2>&1; then
        ok "CRD $crd"
    else
        bad "CRD $crd missing — Argo Workflows is not installed"
    fi
done

# Deployment names are RELEASE-prefixed — the chart produces
# `argo-workflows-workflow-controller`, not `workflow-controller`. Discover them
# instead of assuming the release name: an earlier version of this check
# hardcoded the unprefixed name and cheerfully reported "not found" while the
# controller was Running, which is worse than no check at all.
argo_deploy() {  # <regex matching the name suffix>
    kubectl -n "$NS_OPS" get deploy -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
        | tr ' ' '\n' | grep -E -- "$1" | head -n1
}

# The `--` below is grep's, not the function's: the pattern starts with a dash.
controller=$(argo_deploy '-workflow-controller$')
if [ -n "$controller" ]; then
    ready=$(kubectl -n "$NS_OPS" get deploy "$controller" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
    if [ "${ready:-0}" -gt 0 ]; then
        ok "controller ${controller} is available"
    else
        bad "controller ${controller} has no available replica"
    fi
else
    bad "no *-workflow-controller Deployment found in ${NS_OPS} — Argo is not running"
fi

# The server is the API/UI front end. Workflows still run without it, so this is
# a warning: only the `argo` CLI and the web UI need it.
server=$(argo_deploy '-server$')
if [ -n "$server" ]; then
    ok "server ${server} present (UI and the argo CLI; not required to run workflows)"
else
    warn "no *-server Deployment found in ${NS_OPS} (not required to run workflows, only for the UI)"
fi

# ---------------------------------------------------------------------------
# C2. node pinning
#
# The step pods are pinned to one node so that the argoexec image is pulled
# once instead of once per node. Two ways this silently fails: the node is
# missing/NotReady (pods stay Pending forever) or the node is tainted, which
# nodeSelector does NOT override.
# ---------------------------------------------------------------------------
section "node pinning"

PINNED_NODE=$(python3 -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
print((d["spec"].get("nodeSelector") or {}).get("kubernetes.io/hostname", ""))
' "$WT" 2>/dev/null)

if [ -z "$PINNED_NODE" ]; then
    warn "no nodeSelector in the WorkflowTemplate — step pods may land on a cold\
 node and re-pull argoexec (minutes each time)"
else
    ok "step pods are pinned to ${PINNED_NODE}"
    if kubectl get node "$PINNED_NODE" >/dev/null 2>&1; then
        node_ready=$(kubectl get node "$PINNED_NODE" \
            -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.status}{end}' 2>/dev/null)
        if [ "$node_ready" = "True" ]; then
            ok "node ${PINNED_NODE} is Ready"
        else
            bad "node ${PINNED_NODE} is not Ready — step pods will never run"
        fi

        taints=$(kubectl get node "$PINNED_NODE" \
            -o jsonpath='{range .spec.taints[*]}{.key}{" "}{end}' 2>/dev/null)
        if [ -n "$taints" ]; then
            bad "node ${PINNED_NODE} is tainted (${taints}) — nodeSelector does not override taints, so step pods stay Pending"
        fi

        # The kubelet's image list is capped, so a miss is a hint rather than
        # proof. Warn, never fail.
        cached=$(kubectl get node "$PINNED_NODE" \
            -o jsonpath='{range .status.images[*]}{.names[*]}{"\n"}{end}' 2>/dev/null)
        for want in "${IMAGE_REPO:-ka6g-ops}" argoexec; do
            if printf '%s' "$cached" | grep -q -- "$want"; then
                ok "node ${PINNED_NODE} has '${want}' cached"
            else
                warn "'${want}' is not in ${PINNED_NODE}'s reported image cache — the first pod may spend minutes pulling it"
            fi
        done
    else
        bad "node ${PINNED_NODE} does not exist — step pods will never schedule"
    fi
fi

# ---------------------------------------------------------------------------
# D. RBAC — the per-action matrix
#
# Checked as the ServiceAccount the step pods actually run as, not as you.
# `kubectl auth can-i --as=` asks the API server the same question it will ask
# when a step pod tries the call.
# ---------------------------------------------------------------------------
section "rbac (as ${SA_FULL})"

if kubectl -n "$NS_OPS" get sa "$SA" >/dev/null 2>&1; then
    ok "ServiceAccount ${NS_OPS}/${SA} exists"
else
    bad "ServiceAccount ${NS_OPS}/${SA} missing — apply argo/rbac.yaml"
fi

# Every entry is something the scripts really do. Format: ns|verb|resource|why
RBAC_MATRIX=(
    "${NS_RAN}|get|pods|container state for the crash gate"
    "${NS_RAN}|create|pods/exec|read /var/log/ocudu/gnb.log and 'ss -A sctp'"
    "${NS_RAN}|patch|deployments|rollout restart of the gNB, and the attempt budget"
    "${NS_RAN}|get|network-attachment-definitions|the transport gate reads ran/ocudu-gnb-n2 for the topology mode and the N2/N3 addresses"
    "${NS_CORE}|get|pods|core liveness"
    "${NS_CORE}|create|pods/exec|ping the gNB from the AMF/UPF, curl the ONOS API"
    "${NS_CORE}|patch|deployments|restart AMF/UPF for gate:core-n2"
    "${NS_CORE}|get|network-attachment-definitions|the transport gate reads core/open5gs-amf-n2 and core/open5gs-upf-n3"
    "${NS_TP}|get|pods|mininet + ONOS liveness"
    "${NS_TP}|create|pods/exec|ovs-vsctl show / ovs-ofctl from the mininet pod"
    "${NS_TP}|get|network-attachment-definitions|the emulated fabric's own NADs (nad-mininet) live here"
    "${NS_RICPLT}|get|pods|RIC liveness"
    "${NS_RICPLT}|create|pods/exec|redis-cli against the SDL, curl e2mgr"
    "${NS_RICPLT}|patch|deployments|restart e2term/e2mgr/submgr"
    "${NS_RICPLT}|patch|statefulsets|restart dbaas (owns the SDL)"
    "${NS_RICXAPP}|get|pods|"
    "${NS_RICXAPP}|get|pods/log|"
    "${NS_RICXAPP}|patch|deployments|restart the xApp"
    "${NS_DB}|get|pods|InfluxDB readiness for the xApp's write-target gate"
    "${NS_DB}|get|pods/log|"
    "${NS_DB}|create|pods/exec|verify-influx.sh probes /metrics from inside the pod on a host run"
    "${NS_DB}|patch|statefulsets|restart influxdb2 for gate:influx-write"
    "${NS_NONRTRIC}|get|pods|the rAppManager and PMS readiness (gate:rappmanager / gate:rapp-deps)"
    "${NS_NONRTRIC}|get|pods/log|verify-rapp.sh reads the rApp's A1 loop from its own log"
    "${NS_NONRTRIC}|patch|deployments|restart the ACM-created rApp Deployment for gate:rapp-pod"
)

for entry in "${RBAC_MATRIX[@]}"; do
    IFS='|' read -r ns verb res why <<< "$entry"

    # Subresources need --subresource, NOT "resource/subresource".
    #
    # `kubectl auth can-i create pods/exec` answers NO even when the permission
    # is granted, because it looks for a resource literally named "pods/exec".
    # `create pods --subresource=exec` answers YES. The same applies to
    # pods/log. This check reported four false failures until it was fixed.
    sub_args=()
    case "$res" in
        */*)
            sub_args=(--subresource="${res#*/}")
            res="${res%%/*}"
            ;;
    esac

    if kubectl auth can-i "$verb" "$res" ${sub_args[@]+"${sub_args[@]}"} -n "$ns" --as="$SA_FULL" 2>/dev/null | grep -q '^yes'; then
        ok "can ${verb} ${res}${sub_args:+ (${sub_args[*]})} in ${ns}${why:+  ($why)}"
    else
        bad "CANNOT ${verb} ${res}${sub_args:+ (${sub_args[*]})} in ${ns}${why:+  ($why)}"
    fi
done

# The Argo chart adds this one, not our rbac.yaml. Without it every step fails
# before running: "workflowtaskresults ... is forbidden".
if kubectl auth can-i create workflowtaskresults.argoproj.io -n "$NS_OPS" --as="$SA_FULL" 2>/dev/null | grep -q '^yes'; then
    ok "can create workflowtaskresults in ${NS_OPS} (added by the argo-workflows chart)"
else
    bad "CANNOT create workflowtaskresults in ${NS_OPS} — check workflow.rbac.create/name in argo/values.yaml"
fi

# ---------------------------------------------------------------------------
# E. the scripts ConfigMap, and whether it is stale
# ---------------------------------------------------------------------------
section "scripts ConfigMap"

if kubectl -n "$NS_OPS" get cm "$CM_NAME" >/dev/null 2>&1; then
    ok "ConfigMap ${NS_OPS}/${CM_NAME} exists"

    # Dumped as JSON and parsed in Python rather than read with jsonpath.
    # `kubectl -o jsonpath="{.data['lib.sh']}"` silently returns EMPTY for keys
    # containing a dot, so this check reported every single script as MISSING
    # while they were all present. `.data.lib\.sh` works, but escaping keys
    # generically is a needless trap.
    cm_json=$(kubectl -n "$NS_OPS" get cm "$CM_NAME" -o json 2>/dev/null)

    stale=0
    for f in "${OPS_DIR}"/scripts/*.sh; do
        base=$(basename "$f")
        remote=$(printf '%s' "$cm_json" | python3 -c '
import json, sys
print(json.load(sys.stdin).get("data", {}).get(sys.argv[1], ""), end="")
' "$base" 2>/dev/null)
        if [ -z "$remote" ]; then
            bad "  ${base} is MISSING from the ConfigMap"
            stale=1
            continue
        fi
        # Normalise the trailing newline: command substitution strips it.
        if ! printf '%s\n' "$remote" | diff -q - "$f" >/dev/null 2>&1; then
            bad "  ${base} in the ConfigMap DIFFERS from the working tree — refresh it"
            stale=1
        fi
    done
    [ "$stale" = "1" ] || ok "all scripts in the ConfigMap match the working tree"
else
    warn "ConfigMap ${NS_OPS}/${CM_NAME} not found (created by argo/install.sh)"
fi

# A helper defined in ONE gate but called from ANOTHER does not exist when the
# other runs standalone — and the workflow runs every gate as its own process.
# verify-xapp.sh called sdl_subs_count(), which lived in verify-ric.sh and was
# therefore "command not found": the count came back empty and the gate reported
# `gate:xapp-sub`, blaming the xApp for a defect in the gate. Only the call site
# is wrong, so no amount of hand-testing finds it unless that exact line runs.
#
# Sourcing is resolved transitively, so the legitimate cases (verify-gnb.sh
# sources verify-ric.sh; verify-all.sh sources everything) are not flagged.
crossfile=$(python3 - "${OPS_DIR}/scripts" <<'PY' 2>/dev/null
import glob, os, re, sys

d = sys.argv[1]

# preflight.sh is a HOST-ONLY tool and is never a workflow step, so no gate can
# ever call into it. Its helpers are named ok()/bad() — ordinary words — and
# including it only produced false positives.
HOST_ONLY = {"preflight.sh"}

text = {}
for f in sorted(glob.glob(os.path.join(d, "*.sh"))):
    if os.path.basename(f) in HOST_ONLY:
        continue
    text[os.path.basename(f)] = open(f).read()

def without_heredocs(t):
    # A heredoc body is another language's source, not shell this gate runs:
    # verify-userplane.sh feeds a Python program to `python3 -` and its
    # `def main():` / `sys.exit(main())` are inert text. Scanning them flagged
    # a phantom "calls main(), defined only in remediate.sh" blocker.
    out, delim = [], None
    for line in t.splitlines():
        if delim is not None:
            if line.strip() == delim:
                delim = None
            continue
        m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", line)
        if m:
            delim = m.group(2)
        out.append(line)
    return "\n".join(out)

text = {b: without_heredocs(t) for b, t in text.items()}

defs = {b: set(re.findall(r"^([a-z_][a-z0-9_]*)\(\)", t, re.M)) for b, t in text.items()}

def sourced(t):
    names = set()
    for line in t.splitlines():
        if re.match(r"^\s*(\.|source)\s", line):
            m = re.search(r"([A-Za-z0-9_.-]+\.sh)", line)
            if m:
                names.add(m.group(1))
    return names

def call_position_names(t):
    # Only an identifier sitting where a COMMAND would be can be a call.
    # Matching bare words anywhere flags the English prose in the comments
    # ("run", "record", "remediate") — 16 false positives on first attempt. A
    # check that cries wolf gets disabled, which is worse than no check.
    names = set()
    for seg in re.split(r"[;&|()\n]|\$\(|\$\{", t):
        seg = seg.strip()
        # `name=$(...)` is an ASSIGNMENT, not a call. Without this, any local
        # variable that happens to share a helper's name (upf_ip, ...) was
        # reported as a cross-file call it could never make.
        if re.match(r"[A-Za-z_][A-Za-z0-9_]*=", seg):
            continue
        m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)", seg)
        if m:
            names.add(m.group(1))
    return names

problems = []
for base, t in text.items():
    # lib.sh + own definitions + everything sourced, transitively:
    # verify-gnb.sh sources verify-ric.sh, which is legitimate and must pass.
    avail = set(defs.get("lib.sh", ())) | set(defs.get(base, ()))
    todo, seen = list(sourced(t)), {base}
    while todo:
        nxt = todo.pop()
        if nxt in seen:
            continue
        seen.add(nxt)
        avail |= set(defs.get(nxt, ()))
        todo.extend(sourced(text.get(nxt, "")))
    for other, odefs in defs.items():
        if other == base or other == "lib.sh":
            continue
        for name in odefs & call_position_names(t):
            if name not in avail:
                problems.append("%s calls %s(), defined only in %s (not sourced there)"
                                % (base, name, other))
print("\n".join(sorted(set(problems))))
PY
)
if [ -z "$crossfile" ]; then
    ok "no gate calls a helper that lives in an unsourced gate (shared helpers are in lib.sh)"
else
    bad "a gate calls a helper it cannot see when run standalone — the call is 'command not found' at runtime:"
    printf '%s\n' "$crossfile" | sed 's/^/        /'
fi

# ---------------------------------------------------------------------------
# F. what is applied, and in which mode
# ---------------------------------------------------------------------------
section "workflow objects"

if kubectl -n "$NS_OPS" get workflowtemplate ka6g-ops >/dev/null 2>&1; then
    ok "WorkflowTemplate ka6g-ops applied"
else
    warn "WorkflowTemplate ka6g-ops not applied (argo/install.sh applies it)"
fi

# Every `when` that compares a gate verdict must QUOTE the substitution.
#
# Argo substitutes the value and then parses the whole string as a boolean
# expression, and a verdict token like `gate:deps` has a colon in it, which is
# not valid in an unquoted term. Server-side schema validation accepts both
# forms, and colon-free verdicts (healthy/skipped/unknown) evaluate fine either
# way — so the unquoted form only explodes when a gate actually FAILS, which is
# precisely when the remediation is supposed to run. That makes it a latent bug
# that no amount of dry-running a healthy testbed can reveal.
if [ -f "$WT" ]; then
    unquoted=$(python3 - "$WT" <<'PY' 2>/dev/null
import re, sys
bad = []
for line in open(sys.argv[1]):
    if "when:" not in line:
        continue
    for m in re.finditer(r"\{\{[^}]*\}\}", line):
        sub = m.group(0)
        # Only verdict substitutions need quoting. {{workflow.parameters.gnbGate}}
        # is a genuine boolean and must stay bare: 'true' == true would compare
        # a string to a bool. Flagging it would be a false positive, and a check
        # that cries wolf is worse than no check.
        if "outputs.parameters" not in sub:
            continue
        before = line[m.start() - 1] if m.start() > 0 else ""
        after = line[m.end()] if m.end() < len(line) else ""
        if before != "'" or after != "'":
            bad.append(line.strip())
            break
print("\n".join(bad))
PY
)
    if [ -z "$unquoted" ]; then
        ok "every when-expression that compares a verdict quotes it (colons in gate:* tokens)"
    else
        bad "a when-expression compares an UNQUOTED verdict — it will error on any gate:* verdict:"
        printf '%s\n' "$unquoted" | sed 's/^/        /'
    fi
fi

if kubectl -n "$NS_OPS" get cronworkflow ka6g-reconcile >/dev/null 2>&1; then
    ok "CronWorkflow ka6g-reconcile applied"

    # Read the parameters BY NAME. A positional read silently reports the wrong
    # value the moment someone reorders the arguments list.
    live_dry=$(kubectl -n "$NS_OPS" get cronworkflow ka6g-reconcile \
        -o jsonpath="{.spec.workflowSpec.arguments.parameters[?(@.name=='dryRun')].value}" 2>/dev/null)
    live_cool=$(kubectl -n "$NS_OPS" get cronworkflow ka6g-reconcile \
        -o jsonpath="{.spec.workflowSpec.arguments.parameters[?(@.name=='cooldown')].value}" 2>/dev/null)
    if [ "$live_dry" = "true" ]; then
        warn "EFFECTIVE MODE: report-only (dryRun=true). Nothing will be restarted."
        warn "  to go live: set dryRun to \"false\" in argo/cronworkflow-reconcile.yaml and re-apply"
    else
        ok "EFFECTIVE MODE: acting (dryRun=${live_dry}) — restarts will be performed"
    fi
    [ -n "$live_cool" ] && [ "$QUIET" = "0" ] && printf '  note  cooldown=%ss\n' "$live_cool"
else
    warn "CronWorkflow ka6g-reconcile not applied (the loop is not running)"
fi

# ---------------------------------------------------------------------------
# G. in-cluster smoke test (--smoke)
#
# Every check above asks the API server a question AS the ServiceAccount. That
# is necessary but not sufficient: it never runs a script, so it cannot catch a
# gate whose answer depends on HOW kubectl is invoked. Two of the three
# divergences this stack produced were invisible to `auth can-i` — most notably
# --request-timeout, which breaks only where there is no kubeconfig.
#
# So: run gate-matrix.sh in a real step pod and diff every verdict against the
# same script run here. A verdict that differs is a gate that will lie inside
# the workflow, and no cheaper check can see it.
# ---------------------------------------------------------------------------
section "in-cluster smoke test"

SMOKE_POD="${SMOKE_POD:-ka6g-ops-preflight-smoke}"

if [ "$SMOKE" != "1" ]; then
    warn "not run (--smoke): read-only checks cannot prove a STEP POD answers what your shell answers"
elif [ -z "${IMAGE:-}" ] || [ -z "${PINNED_NODE:-}" ]; then
    bad "cannot run the smoke test: no image and/or nodeSelector — fix the sections above first"
else
    kubectl -n "$NS_OPS" delete pod "$SMOKE_POD" --ignore-not-found --wait=true >/dev/null 2>&1

    smoke_manifest=$(cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${SMOKE_POD}
  namespace: ${NS_OPS}
  labels:
    ka6g-testbed/role: preflight-smoke
spec:
  serviceAccountName: ${SA}
  restartPolicy: Never
  nodeSelector:
    kubernetes.io/hostname: ${PINNED_NODE}
  containers:
    - name: matrix
      image: ${IMAGE}
      command: ["/bin/bash", "-c"]
      args: ["DETAIL=1 bash /scripts/gate-matrix.sh"]
      volumeMounts:
        - name: scripts
          mountPath: /scripts
          readOnly: true
  volumes:
    - name: scripts
      configMap:
        name: ${CM_NAME}
EOF
)

    if printf '%s' "$smoke_manifest" | kubectl -n "$NS_OPS" apply -f - >/dev/null 2>&1; then
        ok "smoke pod ${SMOKE_POD} created on ${PINNED_NODE}"

        if kubectl -n "$NS_OPS" wait --for=jsonpath='{.status.phase}'=Succeeded \
                pod/"$SMOKE_POD" --timeout="${SMOKE_TIMEOUT:-300}s" >/dev/null 2>&1; then
            ok "smoke pod completed"
        else
            bad "smoke pod did not complete — kubectl -n ${NS_OPS} logs ${SMOKE_POD}"
        fi

        pod_log=$(kubectl -n "$NS_OPS" logs "$SMOKE_POD" 2>/dev/null)
        host_log=$(bash "${SCRIPT_DIR}/gate-matrix.sh" 2>/dev/null)

        # Only well-formed matrix lines count. The DETAIL=1 output and the
        # gates' own diagnostics pass straight through and are ignored here.
        norm() { printf '%s\n' "$1" | awk -F'\t' 'NF==3 && $3 ~ /^[0-9]+$/ {print $1"\t"$2}' | sort -u; }
        pod_norm=$(norm "$pod_log")
        host_norm=$(norm "$host_log")

        if [ -z "$pod_norm" ]; then
            bad "the smoke pod produced no gate results — nothing to compare"
        else
            diverged=0
            labels=$(printf '%s\n%s\n' "$host_norm" "$pod_norm" \
                | awk -F'\t' '{print $1}' | sort -u)
            # Process substitution, NOT a pipe: a piped while-loop runs in a
            # subshell and every FAILURES/WARNINGS entry would be discarded.
            while IFS= read -r label; do
                [ -n "$label" ] || continue
                hv=$(printf '%s\n' "$host_norm" | awk -F'\t' -v l="$label" '$1==l{print $2}')
                pv=$(printf '%s\n' "$pod_norm" | awk -F'\t' -v l="$label" '$1==l{print $2}')
                if [ "$hv" != "$pv" ]; then
                    bad "GATE DIVERGES: ${label} — host '${hv:-<missing>}' vs step pod '${pv:-<missing>}'"
                    diverged=1
                elif [ "$pv" = "unknown" ]; then
                    warn "gate ${label} answers 'unknown' everywhere — the loop cannot tell whether that layer is up"
                elif ! printf '%s' "$pv" | grep -qE '^(healthy|skipped|gate:[a-z0-9._-]+)$'; then
                    # 'HARNESS' lands here, and so does an empty verdict. A gate
                    # that cannot RUN is worse than one that fails: it names an
                    # innocent layer with full confidence.
                    bad "gate ${label} produced no usable verdict ('${pv}') — it did not run correctly"
                    diverged=1
                else
                    ok "step pod agrees: ${label} = ${pv}"
                fi
            done < <(printf '%s\n' "$labels")

            if [ "$diverged" = "1" ]; then
                printf '\n  why the step pod disagreed — its own detail:\n'
                printf '%s\n' "$pod_log" | awk '/^#####/{p=1} p' | head -n 40 | sed 's/^/    /'
            fi
        fi

        kubectl -n "$NS_OPS" delete pod "$SMOKE_POD" --ignore-not-found >/dev/null 2>&1
    else
        bad "could not create the smoke pod — can you create pods in ${NS_OPS}?"
    fi
fi

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------
printf '\n%s\n' "-----------------------------------------"
if [ "${#FAILURES[@]}" -eq 0 ]; then
    printf 'PREFLIGHT PASSED (%d checks)\n' "$CHECKS"
    if [ "${#WARNINGS[@]}" -gt 0 ]; then
        printf 'warnings (not blockers):\n'
        for w in "${WARNINGS[@]}"; do printf '  - %s\n' "$w"; done
    fi
    printf 'The stack can apply actions. Whether it SHOULD is a separate decision:\n'
    printf '  see README "Going live" before setting dryRun=false.\n'
    exit 0
else
    printf 'PREFLIGHT FAILED — %d blocker(s):\n' "${#FAILURES[@]}"
    for f in "${FAILURES[@]}"; do printf '  - %s\n' "$f"; done
    exit 1
fi
