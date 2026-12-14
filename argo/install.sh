#!/usr/bin/env bash
# Install / upgrade Argo Workflows and the ka6g ops workflows.
#
# Argo Workflows is a WORKLOAD, not a Kubespray addon: this is deliberately not
# wired into k8s/inventory/ka6g-cluster/. See the README ("Decisions").
#
#   ./install.sh                    # engine + RBAC + templates (cron NOT enabled)
#   INSTALL_CRON=true ./install.sh  # ... and enable the reconcile loop
#   UNINSTALL=true ./install.sh     # remove the ka6g objects (leave the engine)
#
# On a slow cluster (this one), the first install may exceed helm's default
# 5-minute --wait while images are still pulling. Two escape hatches:
#   HELM_WAIT=false ./install.sh    # install without blocking; pods come up on
#                                   # their own. Check with:
#                                   #   kubectl -n argo get pods -w
#   HELM_TIMEOUT=30m ./install.sh   # or just be patient
#
# Why the cron is opt-in: the rollout plan is report-only first. Enabling the
# loop on day one, before the gates have been validated against a healthy
# testbed, is how you get a remediator that restarts the wrong thing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

NS="${NS:-argo}"
RELEASE="${RELEASE:-argo-workflows}"
CHART_VERSION="${CHART_VERSION:-2.0.5}"
INSTALL_CRON="${INSTALL_CRON:-false}"
UNINSTALL="${UNINSTALL:-false}"

# How long helm --wait may take.
#
# The chart's default is 5m, which is NOT enough here: pulling the three Argo
# images from quay.io takes minutes per image on this cluster (the 221 MB
# crd-installer alone took 3m19s), so --wait expires while the Deployments are
# still in ContainerCreating. The release is then marked failed even though
# everything is fine and merely slow, and the failure looks like a broken
# chart.
#
# Re-running this script resumes the same release. If you want the install to be
# fast and reproducible, mirror the three images into the local registry and set
# images.registry / images.tag in values.yaml (see README "Going live").
HELM_TIMEOUT="${HELM_TIMEOUT:-20m}"
# Set false to install without blocking on --wait. Useful on the first install,
# where the image pulls are slower than any sane timeout.
HELM_WAIT="${HELM_WAIT:-true}"

WAIT_OPTS=()
if [ "$HELM_WAIT" = "true" ]; then
    WAIT_OPTS=(--wait)
fi

say() { printf '\n=== %s ===\n' "$*"; }

if [ "$UNINSTALL" = "true" ]; then
    say "uninstalling ka6g objects (the engine is left in place)"
    kubectl -n "$NS" delete cronworkflow ka6g-reconcile --ignore-not-found
    kubectl -n "$NS" delete workflowtemplate ka6g-ops --ignore-not-found
    kubectl -n "$NS" delete configmap ka6g-ops-scripts --ignore-not-found

    # NOT `-n "$NS"` here. rbac.yaml holds namespaced objects in SEVEN namespaces:
    # the ServiceAccount in argo, plus a Role and a RoleBinding each in ran, core,
    # tp-net, ricplt, ricxapp and linuxptp. With -n, kubectl rejects every object whose
    # metadata.namespace differs — "the namespace from the provided object
    # \"tp-net\" does not match the namespace \"argo\"" — so this line silently
    # left all ten of them behind, and because this script runs under set -e it
    # then exited 1 before printing any of the guidance below. Without -n, kubectl
    # honours the namespace each object already declares.
    kubectl delete -f "${SCRIPT_DIR}/rbac.yaml" --ignore-not-found

    # Verify rather than trust the deletes. The failure being guarded against
    # scrolled past as ten lines of text in the middle of the output, which is
    # exactly how it went unnoticed.
    say "verify the removal"
    leftover=0
    for n in "$NS" ran core tp-net ricplt ricxapp linuxptp; do
        found=$(kubectl -n "$n" get role,rolebinding,sa,configmap,workflowtemplate,cronworkflow \
            -o name 2>/dev/null | grep ka6g || true)
        if [ -n "$found" ]; then
            printf '%s\n' "$found"
            leftover=1
        fi
    done
    if [ "$leftover" = "1" ]; then
        printf 'WARNING: some ka6g objects survived — see the list above.\n' >&2
    else
        printf 'all ka6g objects removed (argo, ran, core, tp-net, ricplt, ricxapp, linuxptp)\n'
    fi

    say "note: the argo-workflows CRDs are kept by crds.keep=true"
    echo "to remove everything including the CRDs:"
    echo "  helm -n $NS uninstall $RELEASE"
    echo "  kubectl get crd -o name | grep argoproj.io | xargs kubectl delete"
    exit 0
fi

if ! command -v helm >/dev/null 2>&1; then
    echo "helm not found in PATH (Kubespray installs it when helm_enabled: true)" >&2
    exit 1
fi

say "helm repo"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo update >/dev/null

say "resolved chart versions (confirm kubeVersion supports this cluster)"
helm show chart argo/argo-workflows --version "$CHART_VERSION" \
    | grep -iE '^(version|appVersion|kubeVersion)' || true

say "installing $RELEASE chart $CHART_VERSION in $NS (wait=$HELM_WAIT, timeout $HELM_TIMEOUT)"
if ! helm upgrade --install "$RELEASE" argo/argo-workflows \
    --namespace "$NS" --create-namespace \
    --version "$CHART_VERSION" \
    --values "${SCRIPT_DIR}/values.yaml" \
    --timeout "$HELM_TIMEOUT" \
    "${WAIT_OPTS[@]}"
then
    # Print the state instead of just exiting under `set -e`: "context deadline
    # exceeded" on its own tells you nothing about which resource was slow.
    say "helm FAILED or timed out — current state"
    kubectl -n "$NS" get pods -o wide 2>&1 | head -20 || true
    printf '\nmost recent events:\n'
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -12 || true
    printf '\n'
    printf 'If the pods above are ContainerCreating, it is image-pull latency, not a broken chart.\n'
    printf '  resume the same release:  %s\n' "$0"
    printf '  or pre-pull the images and wait for them to finish:\n'
    printf '    kubectl -n %s get pods -o wide\n' "$NS"
    exit 1
fi

say "validating manifests against the real schema"
# Server-side dry-run, now that the CRDs exist.
#
# This is not belt-and-braces: without it, a schema error in ANY of these files
# is discovered halfway through the install, after RBAC and the ConfigMap have
# already been applied — a half-installed state that looks like success until
# something tries to run. It is also the only validation available here, since
# the `argo` CLI is not installed.
#
# It caught a real error: `continueOn` declared on a Template instead of a
# WorkflowStep (unknown field "spec.templates[2].continueOn"), which rejects the
# entire WorkflowTemplate object.
validate() {
    for f in "$@"; do
        if ! kubectl apply --dry-run=server -f "$f" >/dev/null 2>&1; then
            printf 'schema validation FAILED: %s\n' "$f" >&2
            kubectl apply --dry-run=server -f "$f" 2>&1 | head -20 >&2
            exit 1
        fi
        printf '  ok  %s\n' "$(basename "$f")"
    done
}
validate "${SCRIPT_DIR}/rbac.yaml" "${SCRIPT_DIR}/workflowtemplate-ops.yaml"
if [ "$INSTALL_CRON" = "true" ]; then
    validate "${SCRIPT_DIR}/cronworkflow-reconcile.yaml"
fi

# apply_file <manifest> — create or replace, never `apply`.
#
# `kubectl apply` stores the ENTIRE manifest in the object's
# last-applied-configuration annotation, so once the WorkflowTemplate (or the
# scripts ConfigMap) grew past the 256 KiB annotation limit the apply was
# REJECTED with `metadata.annotations: Too long` — and because the error was not
# checked, the object silently kept its PREVIOUS content. Found 2026-12-01: the
# loop in the cluster was still running a template from before the per-function
# gNB gate, which made a pass look slow and made the edits look ineffective.
# These objects are generated whole, so they have no use for that annotation.
apply_file() {
    if ! kubectl -n "$NS" replace -f "$1" >/dev/null 2>&1; then
        kubectl -n "$NS" create -f "$1"
    fi
}

say "RBAC"
kubectl apply -f "${SCRIPT_DIR}/rbac.yaml"

say "scripts ConfigMap (refresh this after editing ops/scripts/)"
# `kubectl apply` keeps a copy of the whole manifest in the
# last-applied-configuration annotation, and this ConfigMap carries every
# script: once ops/scripts/ grew past ~256 KiB the apply was REJECTED with
# `metadata.annotations: Too long`, the ConfigMap silently kept the OLD
# scripts, and a step pod ran a stale gate that no longer matched the working
# tree (found 2026-12-01: verify-ccc-xapp.sh was one edit behind). A generated
# ConfigMap has no use for that annotation, so it is replaced instead.
cm_manifest=$(kubectl -n "$NS" create configmap ka6g-ops-scripts \
    --from-file="${OPS_DIR}/scripts/" \
    --dry-run=client -o yaml)
if ! printf '%s' "$cm_manifest" | kubectl -n "$NS" replace -f - >/dev/null; then
    printf '%s' "$cm_manifest" | kubectl -n "$NS" create -f -
fi

say "WorkflowTemplate"
apply_file "${SCRIPT_DIR}/workflowtemplate-ops.yaml"

if [ "$INSTALL_CRON" = "true" ]; then
    say "CronWorkflow (reconcile loop) — controlled by argo.cron in testbed.yaml"
    apply_file "${SCRIPT_DIR}/cronworkflow-reconcile.yaml"
else
    say "CronWorkflow NOT applied (INSTALL_CRON=false)"
    echo "Before enabling it, validate the gates by hand on a healthy testbed:"
    echo "  ${OPS_DIR}/scripts/verify-all.sh"
    echo "Then:"
    echo "  INSTALL_CRON=true $0"
fi

say "next steps"

# Read the UI settings out of values.yaml rather than repeating them here, so
# this guidance cannot drift from what was actually installed.
UI_TYPE=$(awk '/^  serviceType:/{print $2; exit}' "${SCRIPT_DIR}/values.yaml")
UI_PORT=$(awk '/^  serviceNodePort:/{print $2; exit}' "${SCRIPT_DIR}/values.yaml")

cat <<EOF
1. Build/push the step image if you have not:
       ${OPS_DIR}/image/build.sh

2. Validate the gates by hand BEFORE trusting the loop (see README):
       ${OPS_DIR}/scripts/verify-all.sh
       PROBE=1 ${OPS_DIR}/scripts/verify-ric.sh

3. Run one loop manually and read the output. The argo CLI is NOT installed on
   this cluster, so these are the kubectl equivalents:
       kubectl -n $NS create -f - <<'YAML'
       apiVersion: argoproj.io/v1alpha1
       kind: Workflow
       metadata: {generateName: ka6g-once-, namespace: $NS}
       spec:
         workflowTemplateRef: {name: ka6g-ops}
         arguments: {parameters: [{name: dryRun, value: "true"}]}
       YAML
       kubectl -n $NS get wf
       kubectl -n $NS get wf -o jsonpath='{range .status.nodes.*}{.displayName}{"  "}{.phase}{"\n"}{end}'

4. Open the UI — serviceType=${UI_TYPE:-ClusterIP}, on port ${UI_PORT:-2746}. It is
   served on every node's IP, and it wants a token because anyone who can reach
   this API can submit workflows (see README "The web UI"):
       http://<node-ip>:${UI_PORT:-2746}
   Get the ready-to-paste value (the "Bearer " prefix IS required — the UI stores
   what you paste verbatim in a cookie, and a bare token is rejected with a
   silent redirect back to /login):
       kubectl -n $NS get secret ka6g-ui-token -o jsonpath='{.data.token}' \\
         | base64 -d | sed 's/^/Bearer /' > ~/ka6g-argo-ui-token-PASTE-THIS.txt
   If the service is ClusterIP instead, port-forward:
       kubectl -n $NS port-forward svc/${RELEASE}-server 2746:2746
EOF
