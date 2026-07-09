# Deployment Architecture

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

    subgraph TF["terraform apply"]
        direction TB
        D["Resolve vSphere objects\nDatacenter · Cluster · Host\nDatastore · Network · Content Library"]
        E["Create VM folder\nvsphere_folder  (optional)"]
        F["Clone OVA → N VMs\nvsphere_virtual_machine × num_nodes\nOVF env injected → static IP at boot"]
        G["Attach extra disks\nMetadata disk  200 GiB  SCSI-1\nData disk  200 GiB  SCSI-2\n(clustered mode only)"]
        H["Wait for boot\nsleep post_boot_wait  (default 600 s)"]
        I["Poll every node\niris_cli cluster status via SSH\nuntil: not part of a cluster"]
        J["Run cluster create\niris_cli cluster create\nvia SSH on node-01"]
        D --> E --> F --> G --> H --> I --> J
    end

    subgraph VCENTER["VMware vSphere 8"]
        direction LR
        CL["Content Library\nOVF template"]
        VM1["node-01\nvCPU · RAM · NICs · Disks"]
        VM2["node-02\nvCPU · RAM · NICs · Disks"]
        VM3["node-03\nvCPU · RAM · NICs · Disks"]
        CL -->|"clone"| VM1
        CL -->|"clone"| VM2
        CL -->|"clone"| VM3
    end

    subgraph CLUSTER["IBM Storage Defender Cluster"]
        N1["Node 01"] <-->|"cluster fabric"| N2["Node 02"]
        N2 <-->|"cluster fabric"| N3["Node 03"]
        N1 <-->|"cluster fabric"| N3
        VIP(["Virtual IP\n(optional)"])
        N1 & N2 & N3 --- VIP
    end

    OVA --> PRE
    PRE --> TF
    TF --> VCENTER
    VCENTER --> CLUSTER

    ROBO["ROBO mode\nno extra disks · no cluster create\nissue_cluster_create_cmd = false"]
    style ROBO fill:#f7f8fa,stroke:#e5e7eb,color:#57606a
    J -.->|"skipped in ROBO mode"| ROBO
```

---

## Phase breakdown

### Pre-deployment (manual, one-time)

| Step | Tool | Detail |
|------|------|--------|
| Download OVA | `aria2c` or browser | IBM Fix Central — `cohesity-esx-cluster-16-7.4.0_xx.ova` |
| Upload to Content Library | `govc library.import` | Creates a reusable OVF item; no re-upload on every `terraform apply` |
| Pre-flight validation | `validate_vcenter_environment.sh` | 16 checks: vCenter auth, placement objects, disk space, memory, NTP, DNS, IPs |

### terraform apply

| Step | Terraform resource | Detail |
|------|--------------------|--------|
| Resolve vSphere objects | `data.*` sources | Datacenter, compute cluster, host, datastore(s), networks, content library |
| Create VM folder | `vsphere_folder` | Optional; created automatically when `vm_folder` is set |
| Clone OVA → VMs | `vsphere_virtual_machine` | One VM per node; OVF env XML injected via `guestinfo.ovfEnv` for static IP |
| Attach extra disks | `disk {}` blocks | Metadata disk (SCSI unit 15+) and data disk (SCSI unit 30+); clustered mode only |
| Wait for boot | `null_resource` local-exec | `sleep post_boot_wait` before polling starts |
| Poll node readiness | `null_resource` local-exec | SSH loop: `iris_cli cluster status` on every node until "not part of a cluster" |
| Cluster create | `null_resource` local-exec | `iris_cli cluster create` via SSH on node-01; retries with backoff for up to 10 min |

### Deployment modes

| Mode | Extra disks | Cluster create | Typical node count |
|------|-------------|----------------|--------------------|
| `clustered` | ✅ metadata + data | ✅ automated via SSH | 1, 3, 4+ |
| `robo` | ❌ none | ❌ skipped | 1+ access nodes |

### Disk layout per clustered node

```
SCSI controller 0   unit 0   — disk0       (OVA boot disk,  250 GiB)
SCSI controller 1   unit 15  — metadata-01 (200 GiB default, min 150 GiB, Independent Persistent)
SCSI controller 2   unit 30  — data-01     (200 GiB default, min 150 GiB, Independent Persistent)
```

---

*See [README.md](README.md) for full prerequisites, variable reference, and troubleshooting.*
