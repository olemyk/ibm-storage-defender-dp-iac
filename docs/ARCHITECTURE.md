# Deployment Architecture

> For VIP, Inbound DNS, and interface group configuration details, see [node_networking.md](node_networking.md).

Detailed flow diagram for the IBM Storage Defender Data Protect VMware IaC deployment.

---

```mermaid
flowchart TD
    OVA["📦 IBM Storage Defender OVA\n(cohesity-esx-cluster-16-7.4.0_xx.ova)"]

    subgraph PRE["Pre-deployment — one-time manual steps"]
        direction TB
        A["Download OVA\naria2c / browser"]
        B["Upload to vCenter Content Library\ngovc library.import"]
        C["Run pre-flight validation\nvalidate_vcenter_environment.sh"]
        A --> B --> C
    end

    subgraph M1["Module 1 — vm_deploy\nterraform apply -var-file=../terraform.tfvars"]
        direction TB
        D["Resolve vSphere objects\nDatacenter · Cluster · Host\nDatastore · Network · Content Library"]
        E["Create VM folder\nvsphere_folder  (optional)"]
        F["Clone OVA → N VMs\nvsphere_virtual_machine × num_nodes\nOVF env injected → static IP at boot"]
        G["Attach extra disks\nMetadata 200 GiB  SCSI-1\nData 200 GiB  SCSI-2\n(clustered mode only)"]
        WAIT["Wait for firstboot\n~10 min"]
        D --> E --> F --> G --> WAIT
    end

    subgraph M2["Module 2 — cluster_init\nterraform apply -var-file=../terraform.tfvars"]
        direction TB
        H["dataprotect_cluster resource\nibm-storage-defender/dataprotect provider\nCreate: REST API only — no SSH\nAdd node: SSH as support user (iris_cli)\nRemove node: REST API (⚠ known hang bug on 7.4.x)"]
        I["Cluster ID stored in Terraform state\nDrift-detected on every plan\nvia /v2/clusters REST API"]
        J["dataprotect_node_networking resource\nAdopts intf_group1 (bond0) via PUT\nCreates intf_group2 (bond1) if secondary NIC enabled"]
        H --> I --> J
    end

    subgraph VCENTER["VMware vSphere 8.0U3"]
        direction LR
        CL["Content Library\nOVF template"]
        VM1["node-01"] & VM2["node-02"] & VM3["node-03"]
        CL -->|"clone"| VM1 & VM2 & VM3
    end

    subgraph CLUSTER["IBM Storage Defender Cluster"]
        N1["Node 01"] <-->|"cluster fabric"| N2["Node 02"]
        N2 <-->|"cluster fabric"| N3["Node 03"]
        N1 <-->|"cluster fabric"| N3
        VIP(["Virtual IP\n(optional)"])
        N1 & N2 & N3 --- VIP
    end

    OVA --> PRE --> M1 --> M2
    M1 --> VCENTER
    M2 --> CLUSTER
```

---

## Module separation

The project is split into two independent Terraform root modules with separate state files.
A single shared `terraform.tfvars` drives both — Terraform silently ignores keys not declared
in the active module.

```
defender_dp_vmware_cluster/
├── terraform.tfvars          # ONE file — shared by both modules
├── example.tfvars            # Annotated reference copy
├── deploy.sh                 # Convenience wrapper: runs both modules in order
│
├── vm_deploy/                # Module 1 — vSphere only
│   ├── versions.tf           # vmware/vsphere = 2.16.1 (pinned for ovf_mapping support)
│   ├── variables.tf          # vCenter, placement, hardware, network, disk vars
│   ├── main.tf               # vsphere_virtual_machine × num_nodes; ovf_mapping for dual-NIC
│   ├── outputs.tf            # node_names, node_ips, first_node_ip, next_steps
│   └── scripts/
│       ├── deploy_vm_govc.sh # Alternative: deploy via govc library.deploy (used by null_resource)
│       └── get_vm_uuid.sh    # Retrieve VM UUID for Terraform external data source
│
└── cluster_init/             # Module 2 — dataprotect provider only
    ├── versions.tf           # ibm-storage-defender/dataprotect ~> 2.4
    ├── variables.tf          # admin credentials, node_ips, cluster config, secondary-network pass-through
    ├── main.tf               # dataprotect_cluster resource (REST-only, no SSH for create/remove)
    ├── node_networking.tf    # dataprotect_node_networking — interface groups (intf_group1/2)
    └── outputs.tf            # cluster_id, node_ip_map, next_steps
```

## Why separate modules?

| Concern | vm_deploy | cluster_init |
|---------|-----------|--------------|
| State file | VM UUIDs, disk IDs | Cohesity cluster ID |
| Provider | vmware/vsphere | ibm-storage-defender/dataprotect |
| Scale-up sequence | 1. Add VM first | 2. Join node second |
| Scale-down sequence | 2. Destroy VM last | 1. Eject node first |
| Failure blast radius | vSphere objects only | Cluster config only |

Merging the two into one module creates an **unenforceable destroy ordering** problem:
on scale-down, Terraform cannot guarantee it ejects a node from the Cohesity cluster
before deleting the VM. Running them as separate sequential steps makes the safe
ordering explicit and operator-controlled.

## Phase breakdown

### Pre-deployment (manual, one-time)

| Step | Tool | Detail |
|------|------|--------|
| Download OVA | `aria2c` or browser | IBM Fix Central — `cohesity-esx-cluster-16-7.4.0_xx.ova` |
| Upload to Content Library | `govc library.import` | Creates a reusable OVF item; no re-upload on every `terraform apply` |
| Pre-flight validation | `validate_vcenter_environment.sh` | 16 checks: vCenter auth, placement objects, disk space, memory, NTP, DNS, IPs |

### Module 1 — vm_deploy

| Step | Terraform resource | Detail |
|------|--------------------|--------|
| Resolve vSphere objects | `data.*` sources | Datacenter, compute cluster, host, datastore(s), networks, content library |
| Create VM folder | `vsphere_folder` | Optional; created automatically when `vm_folder` is set |
| Clone OVA → VMs | `vsphere_virtual_machine` | One VM per node; OVF env XML injected via `guestinfo.ovfEnv` for static IP; `ovf_mapping` on each NIC for correct Content Library deploy |
| Attach extra disks | `disk {}` blocks | Metadata (SCSI ctrl 1) and data (SCSI ctrl 2) disks in clustered/robo mode |

#### Dual-NIC deploy (secondary network)

When `enable_secondary_network = true` a second `vmxnet3` NIC is attached per VM.
`ovf_mapping` on each `network_interface` block sets the unique key for the vCenter REST
network-mapping map — without this, deploying from a Content Library item with two NICs
returns HTTP 400 "Element already present in the map" because both NICs get `Key:""`.

| NIC | Bond | vApp property | `ovf_mapping` value |
|-----|------|---------------|---------------------|
| Primary (frontend) | `bond0` | `dataIp` / `dataNetmask` / `dataGateway` | `DataNetwork` |
| Secondary (backend) | `bond1` | `secondaryIp` / `secondaryNetmask` / `secondaryGateway` | `SecondaryNetwork` |

### Module 2 — cluster_init

| Step | Terraform resource | Detail |
|------|--------------------|--------|
| Create cluster | `dataprotect_cluster` | **REST API only — no SSH.** `POST /v2/clusters` with `type=Virtual`; polls `GET /v2/clusters/status` until active |
| Store state | Terraform state file | Cluster ID and `node_ip_map` stored; `/v2/clusters/status` REST read on every plan |
| Add node | `dataprotect_cluster` update | **⚠ SSH required (support_password must be SET).** SSH as `support` user → `iris_cli cluster add-nodes`; SSH must be enabled first in the Cohesity UI |
| Remove node | `dataprotect_cluster` update | **REST only — no SSH.** `POST /v2/nodes/{id}/remove`; runs pre-checks first; polls until node drained. **⚠ Known bug on 7.4.x — removal may hang (see below)** |
| Configure interface groups | `dataprotect_node_networking` | Adopts `intf_group1` (bond0) via PUT; creates `intf_group2` (bond1) when secondary NIC is enabled. Requires a formed cluster (`depends_on dataprotect_cluster`). |
| Assign VIPs | `cluster_vips` block in `dataprotect_node_networking` | Sets VIPs via `PUT /irisservices/api/v1/public/vlans/0` (v1 API — v2 returns 500 for native VLANs). Multiple IPs per group supported; all share one `fqdn`. Maps to Settings → Networking → VIPs. |
| Configure Inbound DNS | `dns_delegation_zones` in `cluster_vips` | Declares DNS zones the cluster is authoritative for. Cleared atomically with VIPs — no separate removal step needed. Maps to the "Inbound DNS" section per VIP in the UI. |

### Scale operations

```
SCALE-UP (add a node):
  Prerequisite: Set support user password in Cohesity UI (Settings → Access Management → Support tab → Linux Shell Password → Update Password)
  Prerequisite: export TF_VAR_support_password="YourPass14+Chars"

  Using deploy.sh (recommended — handles tfvars + VM + SSH join automatically):
    ./deploy.sh add-node 10.33.3.33

  Manual:
    1. Add new IP to node_ips and increment num_nodes in terraform.tfvars
    2. cd vm_deploy   && terraform apply -var-file=../terraform.tfvars   # deploy new VM
    3. cd cluster_init && terraform apply -var-file=../terraform.tfvars  # join node via SSH

SCALE-DOWN (remove a node):
  ⚠  Always eject from Cohesity BEFORE destroying the VM.
  ⚠  Known bug on 7.4.x: node removal may hang — see troubleshooting section in README.

  Using deploy.sh (recommended — handles pre-checks, ejection, VM destroy, and rollback):
    ./deploy.sh remove-node 10.33.3.32

  Manual:
    1. Remove the IP from node_ips and decrement num_nodes in terraform.tfvars
    2. cd cluster_init && terraform apply -var-file=../terraform.tfvars  # eject node (REST)
    3. cd vm_deploy   && terraform apply -var-file=../terraform.tfvars   # destroy VM
```

### deploy.sh modes

`deploy.sh` wraps both modules and provides convenience modes for every lifecycle operation:

| Mode | Command | What it does |
|------|---------|--------------|
| full *(default)* | `./deploy.sh` | vm_deploy → boot wait → cluster_init |
| vms | `./deploy.sh vms` | Phase 1 only: deploy VMs via vSphere |
| cluster | `./deploy.sh cluster` | Phase 2 only: run cluster_init (no vSphere credential needed) |
| add-node | `./deploy.sh add-node <IP>` | Scale up: update tfvars, deploy VM, boot wait, join via SSH (`support_password` required) |
| remove-node | `./deploy.sh remove-node <IP>` | Scale down: update tfvars, pre-checks, REST eject, wait, destroy VM; rolls back tfvars on failure |
| destroy | `./deploy.sh destroy` | Safe reverse-order teardown: cluster state first, then VMs |
| destroy-vms | `./deploy.sh destroy-vms` | VMs only (cluster state already removed) |
| force-destroy-vms | `./deploy.sh force-destroy-vms` | **Emergency**: `terraform state rm` (no API) + destroy VMs. Use when cluster is DOWN |

A tfvars file can be passed as the second argument: `./deploy.sh cluster my-env.tfvars`

### Node addition — SSH mechanism

Node addition uses **SSH** with the `support` OS user:

- **Protocol:** `golang.org/x/crypto/ssh` (embedded in the provider binary — no `sshpass` dependency)
- **User:** `support`
- **Authentication:** password — set via `TF_VAR_support_password` (min 14 chars, complexity enforced)
- **Command executed:** `iris_cli cluster add-nodes node-ips=<ip1,ip2,...>`
- **SSH prerequisite:** SSH is **disabled by default** on the cluster after creation.
  Set the support user Linux Shell Password in the Cohesity UI:
  **Settings → Access Management → Support tab → Linux Shell Password → Update Password**
- **Post-SSH polling:** The provider polls `GET /v2/clusters/status` and `GET /v2/clusters/nodes`
  until the new node's `activeOperation == "kNoActiveOperation"` and `inCluster == true`

> **⚠ Disclaimer:** The `support_password` credential must be explicitly SET before running
> `add-node`. The provider will return an error immediately if `support_password` is empty.

### Node removal — REST mechanism and known bug

Node removal uses the **REST API only** — no SSH required:

- **Pre-check:** `POST /v2/nodes/{id}/remove` with `isValidateOnly: true` — validates space,
  quorum, and partition checks before committing. Aborts immediately if pre-checks fail.
- **Removal:** `POST /v2/nodes/{id}/remove` with `cancel: false`
- **Polling:** `GET /v2/clusters/status` until `currentOperation` is idle AND node absent from
  `GET /v2/clusters/nodes`
- **Timeout:** 3 hours (`nodeRemovalPollMax`)
- **Cancel:** `POST /v2/nodes/{id}/remove` with `cancel: true`

> **⚠ Known bug — Node Removal hangs on tested version (7.4_release-20260326_e7bbc9e1)**
>
> `GET /v2/clusters/status` may never clear `currentOperation` from `"NodeRemoval"` to idle,
> causing the provider to block until the 3-hour timeout expires. The Cohesity API accepts the
> removal request and the UI may show "Removing", but the completion signal is never returned.
>
> **Workaround:** Cancel the removal via REST (`cancel: true`), restore `terraform.tfvars` from
> the `.bak` backup created by `deploy.sh remove-node`, then either retry or use
> `./deploy.sh force-destroy-vms` if the cluster is unrecoverable.

### Deployment modes

| Mode | Extra disks | Cluster create | Typical node count |
|------|-------------|----------------|--------------------|
| `clustered` | ✅ metadata + data | ✅ via `dataprotect_cluster` | 1, 3, 4+ |
| `robo` | ❌ none | ❌ not applicable | 1+ access nodes |

### Disk layout per clustered node

The configuration supports up to the per-edition maximums defined in the Virtual Edition for
VMware specification. All disks must be on different SCSI controllers.

```
SCSI controller 0   unit 0     — disk0 (boot disk, var.boot_disk_size_gb, default 250 GiB)
SCSI controller 1   unit 15+   — metadata disks (var.metadata_disk_count × var.metadata_disk_size_gb)
SCSI controller 2   unit 30+   — data disks     (var.data_disk_count    × var.data_disk_size_gb)
```

#### Disk sizing by edition

| Setting | 8 TB Edition (Small) | 16 TB Edition (Large) |
|---------|----------------------|----------------------|
| Min metadata disk | 256 GiB *(pref 512 GiB)* | 256 GiB *(pref 512 GiB)* |
| Max metadata disks per node | 2 | 4 |
| Max total metadata per node | 1 TiB | 2 TiB |
| Min data disk | 512 GiB *(pref 1 TiB)* | 512 GiB *(pref 1 TiB)* |
| Max data disks per node | 8 | 8 |
| Max total data per node | 8 TiB | 16 TiB |
| Data/metadata ratio (preferred) | x/y ≤ 16 | x/y ≤ 16 |

> This IaC project was tested with the **16 TB (Large) edition** — `cohesity-esx-cluster-16-7.4.0_xx.ova`.
> Terraform variable defaults (`metadata_disk_size_gb = 256`, `data_disk_size_gb = 512`) meet the
> official minimums. For production deployments prefer ≥ 512 GiB metadata and ≥ 1024 GiB (1 TiB)
> data disks to match IBM's preferred sizing. The legacy `_legacy_cluster_create/example.tfvars`
> still references the old 200 GiB values and should not be used for new deployments.

---

*See [README.md](README.md) for full prerequisites, variable reference, and troubleshooting.*
