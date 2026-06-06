# DGX Spark + k3s: GPU & multi-node RDMA (RoCE)

**GPU scheduling & multi-node RDMA (RoCE) for NVIDIA DGX Spark on k3s.**

_By [noise2signal](https://github.com/TheNoise2Signal)._

How to get **single-node GPU scheduling** and **multi-node RDMA over RoCE**
working on NVIDIA DGX Spark nodes running [k3s](https://k3s.io), using the
NVIDIA **GPU Operator** and **Network Operator**.

This is a sanitized, self-contained extract of a working production setup. It
documents not just the happy path but the **non-obvious failure modes** on k3s
(which uses non-standard CNI paths) that cost real debugging time.

```
┌───────────────────────────────────────────────────────────────┐
│  Host OS (DGX OS)         NVIDIA driver + ConnectX drivers    │
│  Netplan                  RoCE NIC IPs on ConnectX-7 port     │
├───────────────────────────────────────────────────────────────┤
│  k3s                      containerd, flannel overlay         │
├───────────────────────────────────────────────────────────────┤
│  GPU Operator             nvidia.com/gpu  (device plugin,...) │
│  Network Operator         rdma/rdma_shared_device_a (RoCE)    │
│    + NicClusterPolicy       RDMA shared device plugin, Multus │
└───────────────────────────────────────────────────────────────┘
```

## What you get

- `nvidia.com/gpu` schedulable resource on the GPU nodes (GPU Operator)
- `rdma/rdma_shared_device_a` schedulable resource (Network Operator + RDMA
  shared device plugin)
- A reproducible `ib_write_bw` test proving cross-node RoCEv2 bandwidth
  (~100 Gb/s on DGX Spark ConnectX-7)

## Layout

```
gpu-os/
├── README.md                       # you are here
├── install.sh                      # phased installer + RDMA test
├── helmfile.yaml                   # the three releases
├── nvidia-gpu-operator/            # wrapper chart (driver disabled)
├── nvidia-network-operator/        # values for the upstream chart
├── nvidia-nic-cluster-policy/      # NicClusterPolicy (RDMA + Multus, node-pinned)
├── rdma-test/                      # ib_write_bw server/client + script
└── os-prep/                        # host-level prereqs (drivers, netplan, labels)
```

## Prerequisites

See [`os-prep/README.md`](os-prep/README.md). In short:

1. Host NVIDIA GPU + ConnectX drivers present (DGX OS provides them).
2. RDMA NIC IPs configured on each GPU node (netplan example included).
3. GPU nodes joined to k3s and labelled `example.com/gpu-sku=dgx-spark`.
4. `kubectl`, `helm`, `helmfile`, and SSH + passwordless sudo to the GPU nodes.

## Quick start

```bash
# 1. Single-node GPU
./install.sh phase1

# 2. Multi-node RDMA over RoCE
./install.sh phase2

# 3. Prove it (cross-node ib_write_bw, RoCEv2)
./install.sh rdmatest

# anytime: show GPU + RDMA allocatable resources
./install.sh verify
```

## Design decisions (and why)

- **Driver containers disabled.** DGX OS already ships the GPU and ConnectX
  drivers. Layering operator-managed drivers on top conflicts with the host
  driver. → `driver.enabled: false`, `ofedDriver` omitted.
- **No SR-IOV.** DGX Spark's ConnectX-7 NICs run RoCE in Ethernet mode and do
  not expose SR-IOV virtual functions. The SR-IOV operator is disabled; RDMA is
  exposed via the **RDMA shared device plugin** (`rdma/rdma_shared_device_a`).
- **All DaemonSets pinned to GPU nodes.** Both the GPU Operator
  (`daemonsets.nodeSelector`) and the Network Operator (NicClusterPolicy
  `spec.nodeAffinity`) target `example.com/gpu-sku=dgx-spark` only, so nothing
  schedules onto unrelated nodes.

## k3s gotchas that will bite you

These are the parts that differ from a kubeadm cluster and caused the most pain.

### 1. CNI binary path (the big one)

k3s searches **`/var/lib/rancher/k3s/data/cni`** for CNI plugin binaries — not
the kubeadm-style `/opt/cni/bin`. The Network Operator must be told this via:

```yaml
# nvidia-network-operator/values.yaml
operator:
  cniBinDirectory: /var/lib/rancher/k3s/data/cni
  cniNetworkDirectory: /var/lib/rancher/k3s/agent/etc/cni/net.d
```

If this is wrong, `cni-plugins-ds` installs `multus` somewhere k3s can't see it.
Then **every** multus-delegated pod sandbox fails to create — including the
**operator pod itself** and its helm hook jobs. The result is a self-reinforcing
deadlock: a dead operator can't reconcile the DaemonSet that would fix the path.

`install.sh`'s `heal_multus` step is the escape hatch: it symlinks the multus
binary into the path k3s expects, breaking the deadlock so the operator can
start and take over. It's idempotent and a no-op on a healthy cluster.

### 2. Stuck pre-upgrade hook

On re-runs, the chart runs a `network-operator-keep-ncp` pre-upgrade hook Job. If
the cluster is in the deadlock above, that Job can't schedule and the helm
upgrade hangs, leaving the release `pending-upgrade`. The next run then fails
with *"another operation in progress."* `install.sh`'s `clear_stuck_release`
rolls the release back automatically before syncing.

### 3. Orphaned SriovOperatorConfig

If SR-IOV was ever briefly enabled, a `SriovOperatorConfig/default` can linger
with a finalizer its (now-removed) controller can't clear, keeping
`sriov-network-config-daemon` pods alive forever. `install.sh`'s
`cleanup_orphaned_sriov` strips the finalizer and deletes it.

## How the RDMA test works

`rdma-test/` runs `ib_write_bw` between two GPU nodes. Both pods use
`hostNetwork: true` + `privileged: true` so they use the host's RDMA devices and
RoCE NIC IPs directly, and each requests `rdma/rdma_shared_device_a: 1`.

The script uses **`ib_write_bw -R`** (rdma_cm). This is essential on RoCE: without
`-R`, the tool defaults to GID index 0 (often RoCEv1 / link-local) and hangs.
`-R` makes rdma_cm resolve the correct RoCEv2 GID and device from the IP route.

Expected output (server and client agree):

```
 Device: rocep1s0f0   Link type: Ethernet   GID index: 3 (RoCEv2)
 #bytes   #iterations    BW average[Gb/sec]
 65536    1247808        ~100
```

For real workloads (NCCL/MPI, GPUDirect RDMA) you'd typically define a Multus
`NetworkAttachmentDefinition` rather than `hostNetwork`; the device plugin and
RoCE plumbing here are the foundation for that.

## Results

```
[gpu-install] --- Multi-node RDMA bandwidth test (ib_write_bw over RoCEv2) ---
configmap/rdma-bw-script unchanged
pod/rdma-bw-server created
[gpu-install] Waiting ~30s for server to install perftest and start listening...
pod/rdma-bw-client created
[gpu-install] Running test (~45s)...
[gpu-install] 
[gpu-install] === RESULT (BW average over RoCEv2) ===
 #bytes     #iterations    BW peak[Gb/sec]    BW average[Gb/sec]   MsgRate[Mpps]
 65536      1247713          0.00               109.03             0.207950
---------------------------------------------------------------------------------------
[gpu-install] 
[gpu-install] Cleaning up test pods...
```

```
./install.sh verify
[gpu-install] === GPU + RDMA resources per node ===
k3s-control-1    gpu=    rdma=
spark-0  gpu=1   rdma=63
spark-1     gpu=1   rdma=63
```

## Versions

| Component | Version |
|-----------|---------|
| GPU Operator chart | `v25.10.1` |
| Network Operator chart | `25.10.0` |
| RDMA / Multus / nv-ipam images | `network-operator-v25.10.0` |

## License

MIT © 2026 noise2signal. See [`LICENSE`](LICENSE).
