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

say() { printf '\n=== %s ===\n' "$*"; }

if [ "$UNINSTALL" = "true" ]; then
    say "uninstalling ka6g objects (the engine is left in place)"
    kubectl -n "$NS" delete cronworkflow ka6g-reconcile --ignore-not-found
    kubectl -n "$NS" delete workflowtemplate ka6g-ops --ignore-not-found
    kubectl -n "$NS" delete configmap ka6g-ops-scripts --ignore-not-found
    kubectl -n "$NS" delete -f "${SCRIPT_DIR}/rbac.yaml" --ignore-not-found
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

say "installing $RELEASE chart $CHART_VERSION in $NS"
helm upgrade --install "$RELEASE" argo/argo-workflows \
    --namespace "$NS" --create-namespace \
    --version "$CHART_VERSION" \
    --values "${SCRIPT_DIR}/values.yaml" \
    --wait

say "RBAC"
kubectl apply -f "${SCRIPT_DIR}/rbac.yaml"

say "scripts ConfigMap (refresh this after editing ops/scripts/)"
kubectl -n "$NS" create configmap ka6g-ops-scripts \
    --from-file="${OPS_DIR}/scripts/" \
    --dry-run=client -o yaml | kubectl apply -f -

say "WorkflowTemplate"
kubectl apply -f "${SCRIPT_DIR}/workflowtemplate-ops.yaml"

if [ "$INSTALL_CRON" = "true" ]; then
    say "CronWorkflow (reconcile loop) — ships in DRY_RUN=true"
    kubectl apply -f "${SCRIPT_DIR}/cronworkflow-reconcile.yaml"
else
    say "CronWorkflow NOT applied (INSTALL_CRON=false)"
    echo "Before enabling it, validate the gates by hand on a healthy testbed:"
    echo "  ${OPS_DIR}/scripts/verify-all.sh"
    echo "Then:"
    echo "  INSTALL_CRON=true $0"
fi

say "next steps"
cat <<EOF
1. Build/push the step image if you have not:
       ${OPS_DIR}/image/build.sh

2. Validate the gates by hand BEFORE trusting the loop (see README):
       ${OPS_DIR}/scripts/verify-all.sh
       PROBE=1 ${OPS_DIR}/scripts/verify-ric.sh

3. Run one loop manually and read the output:
       argo -n $NS submit --from cronwf/ka6g-reconcile --watch

4. Open the UI (if you want one):
       kubectl -n $NS port-forward svc/${RELEASE}-server 2746:2746
EOF
