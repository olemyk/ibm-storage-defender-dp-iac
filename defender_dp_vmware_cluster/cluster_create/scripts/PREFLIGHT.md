# Pre-Flight vCenter Environment Validation

Before running `terraform apply`, use [`validate_vcenter_environment.sh`](validate_vcenter_environment.sh)
to confirm the target vCenter environment is ready for an IBM Storage Defender Data Protect deployment.

## What It Checks

| # | Category | Details |
|---|----------|---------|
| 1 | **Tool dependencies** | `govc`, `ssh`, `nc`, `dig`/`nslookup` present in `PATH` |
| 2 | **vCenter connectivity** | Authentication succeeds, vCenter version retrieved |
| 3 | **VMware objects** | Datacenter, compute cluster, ESXi host, datastore(s), network(s), VM folder all exist |
| 4 | **Datastore free space** | Free GiB ≥ `(boot + metadata + data) × num_nodes`; metadata disk validated ≥ 150 GiB (`iris_cli` minimum) |
| 5 | **ESXi host memory** | Free RAM ≥ `memory_mb × num_nodes` |
| 6 | **Cluster vCPU capacity** | Aggregate free MHz ≥ estimated MHz for `num_cpus × num_nodes` |
| 7 | **Content Library** | Library exists and the named OVA item is present |
| 8 | **VM name conflicts** | No VM named `<prefix>-node-NN` already exists in vCenter |
| 9 | **Node IP availability** | None of the planned node IPs respond to ping |
| 10 | **Gateway reachability** | Default gateway responds to ping |
| 11 | **DNS servers** | Each DNS server is reachable on TCP/53; test resolution attempted |
| 12 | **Reverse DNS** | PTR records exist for each planned node IP (advisory) |
| 13 | **NTP servers** | Each NTP server is reachable on UDP/123 — hard requirement for `iris_cli cluster create` |
| 14 | **vCenter DNS** | vCenter hostname resolves from the machine running the script |
| 15 | **SSH + iris_cli** _(optional)_ | After VM boot: SSH/22 open, iris_cli responds "not part of a cluster" |
| 16 | **vSwitch promiscuous mode** | Frontend port group promiscuous mode — required for Cohesity node discovery |

## Requirements

- [`govc`](https://github.com/vmware/govmomi/releases) ≥ 0.30 in `PATH`
- `nc` (netcat) for port-level reachability checks
- `dig` or `nslookup` for DNS checks
- `python3` (standard library only) for JSON parsing
- `sshpass` — only needed when `--ssh-check` is passed

## Usage

### Option A — Auto-read from your terraform.tfvars (recommended)

```bash
./validate_vcenter_environment.sh \
  --tfvars ../terraform.tfvars
```

The script parses `vsphere_server`, `vsphere_user`, `vsphere_password`,
`vsphere_allow_unverified_ssl`, and all placement/network/disk values
directly from the `.tfvars` file.

### Option B — Explicit flags

```bash
./validate_vcenter_environment.sh \
  --vcenter    vcenter.oslo.forum.ibm.com \
  --user       administrator@vsphere.local \
  --password   "YourPassword" \
  --insecure \
  --datacenter TEC \
  --cluster    ProdGen8 \
  --host       vmware01.oslo.forum.ibm.com \
  --datastore  vmware_svc_cluster_fs900_3_1 \
  --frontend-network dport-vlan3 \
  --content-library  cohesity-ova-library \
  --library-item     "cohesity-esx-cluster-16-7.4.0_xx" \
  --prefix           defender-test \
  --num-nodes        4 \
  --num-cpus         24 \
  --memory-mb        65536 \
  --metadata-disk-gb 200 \
  --data-disk-gb     200 \
  --node-ips         "10.33.3.30,10.33.3.31,10.33.3.32,10.33.3.33" \
  --gateway          10.33.3.1 \
  --dns-servers      "10.33.3.10,10.33.3.11" \
  --ntp-servers      "no.pool.ntp.org,time.cloudflare.com" \
  --domain-names     oslo.forum.ibm.com \
  --deployment-mode  clustered
```

### Option C — Override individual tfvars values

```bash
./validate_vcenter_environment.sh \
  --tfvars ../terraform.tfvars \
  --num-nodes 3          # override just this value
```

### Check SSH/iris_cli readiness after VMs boot

```bash
./validate_vcenter_environment.sh \
  --tfvars ../terraform.tfvars \
  --ssh-check
```

## Exit Codes

| Code | Meaning |
|------|---------|
| `0`  | All checks passed (or passed with warnings) |
| `1`  | One or more **FAIL** items — do not proceed with `terraform apply` |

## Interpreting Results

```
[PASS]  item passed
[WARN]  advisory — not a hard blocker but review before deploying
[FAIL]  must be resolved before running Terraform
```

## Common Issues and Fixes

### Content Library item not found
The OVA must be uploaded manually once before Terraform runs:
```bash
export GOVC_URL="https://administrator@vsphere.local:Password@vcenter.example.com"
export GOVC_INSECURE=1
govc library.create cohesity-ova-library
govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
```

### NTP servers unreachable
`iris_cli cluster create` hard-fails if any NTP host is unreachable at cluster
creation time.  Remove or replace unreachable NTP entries in `terraform.tfvars`:
```hcl
# Use public pool servers reachable from the cluster network
ntp_servers = "no.pool.ntp.org,time.cloudflare.com"
```

### Node IPs already in use
Stale ARP or a live VM is holding the IP.  Remove the conflicting host or
choose different IPs in `node_ips`.

### Only one node visible during cluster creation
The deployment guide notes:
> If only one connected node is shown, change vSwitch security **Promiscuous Mode = Accept**

Fix in vCenter: **Networking → Port Group → Edit Settings → Security → Promiscuous Mode → Accept**

### Datastore space insufficient
Either add more capacity to the datastore, reduce disk sizes in `terraform.tfvars`
(`metadata_disk_size_gb`, `data_disk_size_gb`), or spread nodes across multiple
datastores:
```hcl
datastore = ["ds-node01", "ds-node02", "ds-node03", "ds-node04"]
```

### Host memory insufficient
Reduce `memory_mb` in `terraform.tfvars` for lab/test deployments
(minimum for `iris_cli cluster create`: **60 GiB = 61440 MiB**):
```hcl
memory_mb = 61440
```
