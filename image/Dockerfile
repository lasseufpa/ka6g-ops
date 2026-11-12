# Image for the ka6g ops workflow step pods.
#
# Why a dedicated image rather than a stock one: the gates need bash, kubectl,
# curl and jq together, with the scripts at a known path. Baking the scripts in
# also means a workflow step cannot run a stale copy.
#
# It is also the image the host NIC preparation DaemonSet runs (nodes[].nic):
# that pod needs `ip link set ... vf` (real iproute2 -- busybox's cut-down
# `ip` has no `vf` support) and `ethtool -G` for the PF ring buffers. Keep one
# tooling image rather than a second build pipeline.
# Build (see build.sh): the testbed's own registry is used, so the nodes can
# pull it without internet access.

ARG KUBECTL_VERSION=v1.35.1
FROM alpine:3.20

ARG KUBECTL_VERSION
# jq is used by nothing yet but is worth having for ad-hoc probes from a step pod.
RUN apk add --no-cache bash curl jq ca-certificates iproute2 ethtool \
 && curl -fsSLo /usr/local/bin/kubectl \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
 && chmod 0755 /usr/local/bin/kubectl \
 && kubectl version --client

# Scripts are bind-mounted from the ka6g-ops-scripts ConfigMap in the workflow,
# but shipping a copy in the image makes `kubectl run` debugging trivial and
# gives a known-good fallback path.
COPY scripts/ /scripts/
RUN chmod 0755 /scripts/*.sh

WORKDIR /scripts
ENTRYPOINT ["/bin/bash"]
