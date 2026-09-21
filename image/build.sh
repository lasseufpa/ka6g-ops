#!/usr/bin/env bash
# Build and push the ka6g ops step image to the testbed's local registry.
#
# The tag used here must match `image` in argo/workflowtemplate-ops.yaml.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

REGISTRY="${REGISTRY:-10.10.61.41:32000}"
IMAGE="${IMAGE:-ka6g-ops}"
TAG="${TAG:-0.1.0}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.35.1}"

FULL="${REGISTRY}/${IMAGE}:${TAG}"

echo "building  ${FULL}"
echo "  kubectl ${KUBECTL_VERSION}"
echo "  context ${OPS_DIR}"

# The Dockerfile does COPY scripts/ ... so the build context is the ops root.
docker build \
    --build-arg "KUBECTL_VERSION=${KUBECTL_VERSION}" \
    -t "${FULL}" \
    -f "${SCRIPT_DIR}/Dockerfile" \
    "${OPS_DIR}"

echo "pushing   ${FULL}"
docker push "${FULL}"

cat <<EOF

Done: ${FULL}

If you changed the tag, update the 'image' parameter in argo/workflowtemplate-ops.yaml:
    parameters:
      - name: image
        value: ${FULL}
and re-apply it:
    kubectl -n argo apply -f argo/workflowtemplate-ops.yaml

The scripts are ALSO delivered via the ka6g-ops-scripts ConfigMap, which is
re-read on every step (the mount is per-pod). So for script-only changes you
only need to refresh the ConfigMap — no image rebuild:
    kubectl -n argo create configmap ka6g-ops-scripts \\
        --from-file=scripts/ --dry-run=client -o yaml | kubectl apply -f -
EOF
