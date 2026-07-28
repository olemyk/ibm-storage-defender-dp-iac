# Pre-Flight vCenter Environment Validation

Before running `terraform apply`, use [`validate_vcenter_environment.sh`](validate_vcenter_environment.sh)
to confirm the target vCenter environment is ready for an IBM Storage Defender Data Protect deployment.

## What It Checks

| # | Category | Details |
|---|----------|---------|
| 1 | **Tool dependencies** | `govc`, `nc`, `python3`, `dig`/`nslookup` present in `PATH` |
| 2 | **vCenter connectivity** | Authentication succeeds, vCenter version retrieved |
| 3 | **VMware objects** | Datacenter, compute cluster, ESXi host, datastore(s), frontend network, secondary network (if `enable_secondary_network = true`), VM folder |
| 4 | **Datastore free space** | Free GiB ≥ `(boot + metadata_count×metadata_gb + data_count×data_gb) × num_nodes`; metadata and data disks each validated ≥ 150 GiB (Cohesity minimum) |
| 5 | **ESXi host memory** | Free RAM ≥ `memory_mb × num_nodes` |
| 6 | **Cluster vCPU capacity** | Aggregate free MHz ≥ estimated MHz for `num_cpus × num_nodes` |
| 7 | **Content Library** | Library exists and the named OVA item is present |
| 8 | **VM name conflicts** | No VM named `<prefix>-node-NN` already exists in vCenter |
| 9 | **IP availability** | Primary node IPs, secondary node IPs (if enabled), and cluster VIPs all free (ping) |
| 10 | **Gateway reachability** | Default gateway responds to ping |
| 11 | **DNS servers** | Each DNS server reachable on TCP/53; test resolution of vCenter hostname attempted |
| 12 | **Reverse DNS** | PTR records for each planned node IP (advisory) |
| 13 | **NTP servers** | Each NTP server reachable on UDP/123 — hard requirement for Cohesity cluster create |
| 14 | **vCenter DNS resolution** | vCenter hostname resolves from the machine running the script |
| 15 | **Cluster hostname** | `hostname` (vipHostName) resolves if FQDN, or is available if IP |
| 16 | **Apps subnet** | `apps_subnet` + `apps_subnet_mask` both set for clustered deployments; overlap check against node subnet |
| 17 | **SSH reachability** _(optional)_ | After VM boot: SSH/22 open on each node IP (`--ssh-check`) |
| 18 | **vSwitch promiscuous mode** | Frontend port group promiscuous mode — required for Cohesity node discovery |

## Requirements

- [`govc`](https://github.com/vmware/govmomi/releases) ≥ 0.30 in `PATH`
- `nc` (netcat) for port-level reachability checks
- `python3` (standard library only) for JSON parsing
- `dig` or `nslookup` for DNS checks

> **Note:** `sshpass` is no longer required. Cluster creation now uses the
> Cohesity REST API directly (via the custom `dataprotect` Terraform provider).
> SSH is only needed for node scale-up — and only when explicitly passing `--ssh-check`.

## Usage

### Option A — Auto-read from your terraform.tfvars (recommended)

```bash
cd defender_dp_vmware_cluster
./helper_scripts/validate_vcenter_environment.sh \
  --tfvars terraform.tfvars
```

The script parses all values directly from the shared `terraform.tfvars` file
used by both the `vm_deploy` and `cluster_init` modules.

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
  --datastore  "vmware_svc_cluster_fs900_3_2,vmware_svc_cluster_fs900_3_3" \
  --frontend-network dport-vlan3 \
  --content-library  cohesity-ova-library \
  --library-item     "cohesity-esx-cluster-16-7.4.0_xx" \
  --prefix           dp-cluster-test \
  --num-nodes        4 \
  --num-cpus         24 \
  --memory-mb        64000 \
  --metadata-disk-gb 200 \
  --data-disk-gb     200 \
  --node-ips         "10.33.3.30,10.33.3.31,10.33.3.32,10.33.3.33" \
  --subnet-mask      255.255.255.0 \
  --gateway          10.33.3.1 \
  --dns-servers      "10.33.3.10,10.33.3.11" \
  --ntp-servers      "pool.ntp.org,time.cloudflare.com" \
  --domain-names     oslo.forum.ibm.com \
  --cluster-name     defender-cluster \
  --hostname         10.33.3.30 \
  --apps-subnet      192.168.0.0 \
  --apps-subnet-mask 255.255.0.0 \
  --deployment-mode  clustered
```

### Option C — Override individual tfvars values

```bash
./validate_vcenter_environment.sh \
  --tfvars terraform.tfvars \
  --num-nodes 3          # override just this value
```

### Option D — Include secondary (backend) network

```bash
./validate_vcenter_environment.sh \
  --tfvars terraform.tfvars \
  --enable-secondary \
  --secondary-network   Backend-PG \
  --secondary-node-ips  "10.0.10.30,10.0.10.31,10.0.10.32,10.0.10.33"
```

When `enable_secondary_network = true` is set in `terraform.tfvars` the script
reads the secondary network values automatically — no extra flags needed.

### Option E — Check SSH reachability after VMs boot

```bash
./validate_vcenter_environment.sh \
  --tfvars terraform.tfvars \
  --ssh-check
```

> SSH is only needed for **node scale-up** (`terraform apply` with additional
> IPs in `node_ips`). Initial cluster creation is fully REST-based.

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

The OVA must be uploaded manually once before Terraform runs.
Use the helper script in this folder:

```bash
./govc_import_ova.sh import-library \
  --vcenter  vcenter.example.com \
  --user     administrator@vsphere.local \
  --password "YourPassword" \
  --insecure \
  --library  cohesity-ova-library \
  --ova      /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
```

Or directly with govc:

```bash
export GOVC_URL="https://administrator@vsphere.local:Password@vcenter.example.com"
export GOVC_INSECURE=1
govc library.create cohesity-ova-library
govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
```

### NTP servers unreachable

Cohesity cluster create hard-fails if any NTP host is unreachable at creation
time. Remove or replace unreachable entries in `terraform.tfvars`:

```hcl
# Use public pool servers reachable from the cluster network
ntp_servers = "pool.ntp.org,time.cloudflare.com"
```

### Node IPs already in use

Stale ARP or a live VM is holding the IP. Remove the conflicting host or choose
different IPs in `node_ips`.

### Cluster VIP already in use

A cluster VIP (`cluster_vips`) must be a free address before deployment. If it
responds to ping, either remove the conflicting host or choose a different VIP.

### apps_subnet / apps_subnet_mask not set

Both fields are required by Cohesity 7.4.x for clustered deployments:

```hcl
apps_subnet      = "192.168.0.0"
apps_subnet_mask = "255.255.0.0"
```

Choose a range that does not overlap with your node or gateway subnet.

### Only one node visible during cluster creation

> If only one connected node is shown, change vSwitch security **Promiscuous Mode = Accept**

Fix in vCenter: **Networking → Port Group → Edit Settings → Security → Promiscuous Mode → Accept**

### Datastore space insufficient

Either add more capacity, reduce disk sizes, or spread nodes across multiple
datastores using round-robin assignment:

```hcl
datastore = [
  "ds-node01",
  "ds-node02",
  "ds-node03",
  "ds-node04",
]
```

### Host memory insufficient

Reduce `memory_mb` for lab/test deployments
(Cohesity minimum for cluster create: **60 GiB = 61440 MiB**):

```hcl
memory_mb = 61440
```

## Related Helper Scripts

| Script | Purpose |
|--------|---------|
| [`validate_vcenter_environment.sh`](validate_vcenter_environment.sh) | This pre-flight check |
| [`govc_import_ova.sh`](govc_import_ova.sh) | Upload OVA to Content Library, or deploy a single node directly |

## Deployment Workflow

```
Pre-flight check (this script)
        ↓
govc_import_ova.sh import-library   ← upload OVA once
        ↓
./deploy.sh                         ← vm_deploy (Phase 1) + cluster_init (Phase 2)
```
