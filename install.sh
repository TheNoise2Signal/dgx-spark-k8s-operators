#!/usr/bin/env bash
# install.sh
# Deploy NVIDIA GPU + Network Operator on DGX Spark worker nodes running k3s.
#
# Phase 1: GPU Operator  → single-node GPU workloads (nvidia.com/gpu scheduling)
# Phase 2: Network Op     → multi-node RDMA over RoCE (ConnectX-7 NICs)
#
# Prerequisites (see README.md and os-prep/README.md):
#   - A working k3s cluster; GPU nodes joined and labelled example.com/gpu-sku=dgx-spark
#   - Host NVIDIA + ConnectX drivers present (DGX OS provides these)
#   - RDMA NIC IPs configured on each GPU node (os-prep/netplan/)
#   - helm, helmfile, kubectl (with cluster context), and SSH + passwordless
#     sudo to the GPU nodes
#
# Usage:
#   ./install.sh           # deploy both phases
#   ./install.sh phase1    # GPU operator only
#   ./install.sh phase2    # network operator only (requires phase1 complete)
#   ./install.sh rdmatest  # prove multi-node RDMA with ib_write_bw (RoCEv2)
#   ./install.sh verify    # check resources on nodes
set -euo pipefail

PHASE="${1:-all}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# GPU nodes are auto-discovered by this label (apply it at node-join time;
# see os-prep/README.md).
GPU_LABEL="example.com/gpu-sku=dgx-spark"
# Path k3s actually searches for CNI plugin binaries. MUST match cniBinDirectory
# in nvidia-network-operator/values.yaml.
K3S_CNI_BIN_DIR="/var/lib/rancher/k3s/data/cni"

log() { echo "[gpu-install] $*"; }

# Names of nodes carrying the DGX Spark GPU label.
gpu_nodes() {
  kubectl get nodes -l "${GPU_LABEL}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

# --- Network Operator resiliency helpers -----------------------------------
# These encode the one-off manual fixes that were needed to get RDMA working on
# k3s + DGX Spark, so a from-scratch deploy "just works". All are idempotent.

# Bootstrap deadlock breaker. k3s searches ${K3S_CNI_BIN_DIR} for CNI plugins,
# but the Network Operator's cni-plugins-ds must be told (cniBinDirectory in
# nvidia-network-operator/values.yaml) to install multus there. If multus is ever
# missing from that path, EVERY multus-delegated pod sandbox fails to create —
# including the operator pod and its helm hook jobs — which wedges the rollout.
# This guarantees multus is reachable. Idempotent: no-op once the DaemonSet has
# copied the real binary into ${K3S_CNI_BIN_DIR}. Requires passwordless sudo on
# the worker nodes.
heal_multus() {
  local node
  for node in $(gpu_nodes); do
    ssh "${node}" "bash -s" <<EOSSH || log "  [${node}] heal skipped (ssh/sudo unavailable)"
set -e
if [ -e "${K3S_CNI_BIN_DIR}/multus" ]; then
  echo "  [${node}] multus already in place"
  exit 0
fi
src=\$(find /var/lib/rancher/k3s/data -name multus -type f 2>/dev/null | head -1)
if [ -z "\$src" ]; then
  echo "  [${node}] multus not found yet — cni-plugins-ds still installing"
  exit 0
fi
sudo ln -sf "\$src" "${K3S_CNI_BIN_DIR}/multus"
echo "  [${node}] symlinked \$src -> ${K3S_CNI_BIN_DIR}/multus"
EOSSH
  done
}

# SR-IOV is disabled (DGX Spark ConnectX-7 exposes no virtual functions). An
# earlier revision can leave a SriovOperatorConfig whose finalizer never clears
# (its controller is gone), keeping sriov-network-config-daemon pods alive
# forever. Strip the finalizer and delete it.
cleanup_orphaned_sriov() {
  if kubectl -n network-operator get sriovoperatorconfig default >/dev/null 2>&1; then
    log "Removing orphaned SriovOperatorConfig/default (SR-IOV is disabled)..."
    kubectl -n network-operator patch sriovoperatorconfig default \
      --type=merge -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
    kubectl -n network-operator delete sriovoperatorconfig default \
      --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}

# A Ctrl-C'd or timed-out helm op leaves the release in a pending-* state; the
# next sync then fails with "another operation in progress". Roll it back first
# so re-runs are safe.
clear_stuck_release() {
  local st
  st=$(helm status nvidia-network-operator -n network-operator -o json 2>/dev/null \
        | python3 -c 'import sys,json; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || echo "")
  if [[ "${st}" == pending-* ]]; then
    log "Clearing stuck network-operator release (status=${st})..."
    helm rollback nvidia-network-operator -n network-operator >/dev/null 2>&1 || true
  fi
}

verify() {
  log "=== GPU + RDMA resources per node ==="
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}gpu={.status.allocatable.nvidia\.com/gpu}{"\t"}rdma={.status.allocatable.rdma/rdma_shared_device_a}{"\n"}{end}'
  echo ""
  log "=== GPU Operator pods ==="
  kubectl -n gpu-operator get pods -o wide 2>/dev/null || echo "(not deployed yet)"
  echo ""
  log "=== Network Operator pods ==="
  kubectl -n network-operator get pods -o wide 2>/dev/null || echo "(not deployed yet)"
}

phase1() {
  log "--- Phase 1: GPU Operator ---"
  log "Updating Helm chart dependencies..."
  helm dependency update "${SCRIPT_DIR}/nvidia-gpu-operator"

  log "Deploying GPU Operator (driver disabled — DGX Spark has pre-installed drivers)..."
  helmfile -f "${SCRIPT_DIR}/helmfile.yaml" -l name=nvidia-gpu-operator sync

  log "Waiting for GPU Operator pods..."
  kubectl -n gpu-operator wait --for=condition=ready pod \
    -l app.kubernetes.io/managed-by=gpu-operator --timeout=300s 2>/dev/null || true

  log ""
  log "Verifying nvidia.com/gpu resources on GPU nodes:"
  kubectl get nodes -l "${GPU_LABEL}" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' \
    || log "  (no GPU resources yet — give it 60s for device-plugin to register)"
  log ""
  log "Phase 1 complete. To schedule a GPU workload:"
  log '  resources: { limits: { "nvidia.com/gpu": 1 } }'
  log '  nodeSelector: { "example.com/gpu-sku": "dgx-spark" }'
}

phase2() {
  log "--- Phase 2: Network Operator (RDMA over RoCE) ---"
  log ""
  log "RDMA NIC interfaces are configured in:"
  log "  nvidia-nic-cluster-policy/templates/nic-cluster-policy.yaml (selectors.ifNames)"
  log "Confirm they match the ACTIVE links from 'rdma link show' on the GPU nodes:"
  log '  ssh <gpu-node> "rdma link show"'
  log ""
  read -r -p "Interface names confirmed? [y/N] " confirm
  [[ "${confirm}" =~ ^[Yy]$ ]] || { log "Aborted. Update selectors.ifNames first."; exit 1; }

  # Re-runs after a Ctrl-C/timeout would otherwise fail with "another operation
  # in progress".
  clear_stuck_release

  log "Deploying Network Operator..."
  helmfile -f "${SCRIPT_DIR}/helmfile.yaml" -l name=nvidia-network-operator sync

  log "Deploying NicClusterPolicy (RDMA shared device plugin + Multus, pinned to GPU nodes)..."
  helmfile -f "${SCRIPT_DIR}/helmfile.yaml" -l name=nvidia-nic-cluster-policy sync

  log "Waiting 20s for cni-plugins-ds to install the multus binary..."
  sleep 20

  log "Ensuring multus is reachable by k3s on GPU nodes (bootstrap deadlock guard)..."
  heal_multus

  cleanup_orphaned_sriov

  log "Waiting for network operator pods..."
  kubectl -n network-operator wait --for=condition=ready pod \
    -l app.kubernetes.io/name=network-operator --timeout=300s 2>/dev/null || true

  log ""
  log "Verifying rdma/rdma_shared_device_a resources on GPU nodes:"
  kubectl get nodes -l "${GPU_LABEL}" -o custom-columns=\
"NODE:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu,RDMA:.status.allocatable.rdma/rdma_shared_device_a"
  log ""
  log "Phase 2 complete. Prove multi-node RDMA with:  ./install.sh rdmatest"
}

# Multi-node RDMA bandwidth test: ib_write_bw over RoCEv2 between two GPU nodes
# (server on gpu-node-a, client on gpu-node-b). Proves the RDMA shared device
# plugin + RoCE path work end-to-end. Edit rdma-test/*.yaml for your node names
# and server IP.
rdmatest() {
  log "--- Multi-node RDMA bandwidth test (ib_write_bw over RoCEv2) ---"
  local td="${SCRIPT_DIR}/rdma-test"
  kubectl delete pod rdma-bw-server rdma-bw-client -n default --ignore-not-found >/dev/null 2>&1 || true
  kubectl apply -f "${td}/configmap.yaml"
  kubectl apply -f "${td}/server.yaml"
  log "Waiting ~30s for server to install perftest and start listening..."
  sleep 30
  kubectl apply -f "${td}/client.yaml"
  log "Running test (~45s)..."
  sleep 45
  log ""
  log "=== RESULT (BW average over RoCEv2) ==="
  kubectl logs rdma-bw-client -n default 2>/dev/null | grep -A2 -E "#bytes" \
    || kubectl logs rdma-bw-client -n default 2>/dev/null | tail -15
  log ""
  log "Cleaning up test pods..."
  kubectl delete pod rdma-bw-server rdma-bw-client -n default --ignore-not-found >/dev/null 2>&1 || true
}

case "${PHASE}" in
  phase1) phase1 ;;
  phase2) phase2 ;;
  rdmatest) rdmatest ;;
  verify) verify ;;
  all)
    phase1
    echo ""
    phase2
    echo ""
    verify
    ;;
  *) echo "Usage: $0 [phase1|phase2|rdmatest|verify|all]"; exit 1 ;;
esac
