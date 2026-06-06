# OS-level node preparation

The Kubernetes operators (`../install.sh`) assume each GPU node has already been
prepared at the host-OS level. This is the layer that lives *below* Kubernetes
and is easy to forget — without it the operators install cleanly but RDMA never
actually carries traffic.

Do these steps on **every GPU node** before running `../install.sh`.

## 1. Host drivers (NVIDIA GPU + ConnectX/RDMA)

DGX Spark ships with NVIDIA DGX OS, which already includes:

- the NVIDIA GPU kernel driver (`nvidia-smi` works out of the box), and
- the ConnectX (RDMA/RoCE) drivers and userspace tools (`rdma`, `ibv_devices`,
  `ib_write_bw`).

Verify:

```bash
nvidia-smi --query-gpu=name,driver_version --format=csv,noheader
rdma link show          # ConnectX ports, ACTIVE/DOWN state
ibv_devices             # RDMA verbs devices
```

Because the host already provides these, the charts disable the operator-managed
driver containers:

- `nvidia-gpu-operator/values.yaml` → `driver.enabled: false`
- `nvidia-nic-cluster-policy/templates/nic-cluster-policy.yaml` → `ofedDriver` omitted

> On a non-DGX GPU node with **no** host driver, flip `driver.enabled: true` and
> add an `ofedDriver` section instead.

## 2. RDMA NIC addressing (netplan)

RoCE needs L3 addresses on the ConnectX ports so `rdma_cm` can resolve a route
between nodes. Copy the example for each node, edit interface names/IPs, and
apply:

```bash
sudo cp netplan/gpu-node-a-40-cx7.yaml /etc/netplan/40-cx7.yaml   # on node A
sudo cp netplan/gpu-node-b-40-cx7.yaml /etc/netplan/40-cx7.yaml   # on node B
sudo chmod 600 /etc/netplan/40-cx7.yaml
sudo netplan apply
```

Confirm the ports come up with addresses on the same directly-cabled subnet:

```bash
ip -br addr show enp1s0f0np0
# node A -> 192.168.100.1/24 ,  node B -> 192.168.100.3/24
ping -c2 192.168.100.1        # from node B, over the RoCE fabric
```

Notes:

- Interface names (`enp1s0f0np0`, `enP2p1s0f0np0`) are DGX Spark specific — verify
  with `ip -br link`. Only the **ACTIVE** links (see `rdma link show`) need IPs.
- Use a dedicated RoCE subnet that does not overlap your management or pod
  networks. The examples use `192.168.100.0/24` as a placeholder.
- MTU 9000 (jumbo frames) must match on both ends and any switch in between.

## 3. k3s cluster join + GPU label

Join each GPU node to your k3s cluster as an agent (per your normal join flow),
then label them so the operators and `install.sh` can target them:

```bash
kubectl label node <gpu-node> \
  nvidia.com/gpu=true \
  nvidia.com/gpu.vendor=nvidia \
  example.com/gpu-sku=dgx-spark \
  --overwrite
```

The label key `example.com/gpu-sku` (value `dgx-spark`) is referenced throughout
the charts and `install.sh`. If you change it, change it everywhere.

## 4. Tooling on your workstation

`install.sh` runs from a machine with cluster access and needs:

- `kubectl` (with the cluster context selected)
- `helm` and `helmfile`
- SSH access to the GPU nodes **with passwordless sudo** (the `heal_multus` step
  symlinks the multus CNI binary on each node)

Once all four steps are done, proceed to [`../README.md`](../README.md).
