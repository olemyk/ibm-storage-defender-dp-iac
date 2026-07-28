# Plan: Data Disk Scale-Up — vSphere + Cohesity REST Assimilation

## Top-Level Overview

**Goal:** Allow the operator to add data disks to an existing, running cluster by:
1. Validating the data/metadata ratio constraint before touching anything
2. Powering off each node VM, attaching new VMDKs in vSphere, powering back on
3. Stopping Cohesity cluster services, running disk assimilation via REST, restarting services

**Why power-off is required:**
The IBM Data Protect 7.4 User Guide, Chapter 31 (p.4736) states explicitly:
> *"During this process, the cluster services must be stopped and the cluster must be
> powered off. Therefore, during this process, the cluster is unable to run workflow
> tasks such as Protection Groups, Recover tasks, Replicating Data tasks, etc."*

The vSphere provider cannot attach a disk to a running VM without powering it off first —
`force_power_off` must be used, or the VM must be powered off before the apply.

**Why the ratio constraint must be pre-checked:**
From p.4738:
> *"Note: If the newly added disk is for the data tier, the data tier size after
> extension must be at most 16 times the size of the metadata tier."*
> *"Warning: Do not change the size of existing data disks."*

If the total data capacity after adding the new disk would exceed `metadata_disk_size_gb × 16`
the cluster will not accept the assimilation, or the configuration will be unsupported.

**Scope:**
- The `vm_deploy` module manages VMDK attachment; increasing `data_disk_count` and
  re-applying attaches new disks. The VM must be powered off first.
- The `dataprotect` custom provider gains a new `dataprotect_disk_assimilate` resource
  that calls `GET /v2/disks/discover` → `POST /v2/disks/assimilate` (pure REST, no SSH).
- A pre-flight ratio validator (Terraform `precondition` or provider-side check) blocks
  the apply if the new total data capacity would violate the 16× rule.
- Cluster stop/start (`iris_cli cluster stop` / `cluster start`) is required around the
  assimilation step per the guide — this must be done via SSH (no REST equivalent exists
  in the v2 API for cluster stop/start).

**Non-goals:**
- Metadata disk addition via REST (not possible — `FreeDisk` schema has no `isMetadata` field)
- Extending existing disk sizes (`disk extend` via iris_cli — separate operation, out of scope)
- PCIeSSD / metadata tier assimilation via REST

**Key API facts (from cluster_v2_api.yaml):**
- `GET  /v2/disks/discover`   — returns `ClusterFreeDisks` (nodeId + freeDisks[serialNumber, path, sizeInBytes])
- `POST /v2/disks/assimilate` — accepts `ClusterFreeDisks`, assimilates all listed disks as SATA-HDD (data tier)
- `FreeDisk` schema: `{ serialNumber, path, location, sizeInBytes }` — no tier/isMetadata field
- No REST endpoint for cluster stop/start — requires `iris_cli cluster stop` / `cluster start` over SSH

**Limits from IBM Data Protect 7.4 User Guide, Chapter 31 (pp.4734–4738):**

| Rule | Value |
|------|-------|
| Min data disk size | 512 GB (preferred 1 TB) |
| Max data disk size | 8 TB |
| Max data disks per node (16TB edition) | 8 |
| Max total data per node (16TB edition) | 16 TB |
| Data/metadata ratio — **preferred** | `total_data / metadata_disk_size ≤ 16` |
| Data/metadata ratio — **maximum** | `total_data / metadata_disk_size ≤ 20` |
| Metadata disk must be **smaller** than each data disk | enforced |
| **Warning: Do not change size of existing data disks** | size changes to existing disks are unsupported |

---

## Sub-Tasks

---

### Sub-Task 1 — Add ratio pre-flight validation to `vm_deploy`

**Status:** `[ ] pending`

**Intent:**
Before Terraform attaches any new VMDK to a VM, validate that the resulting total data
capacity per node stays within the 16× preferred ratio and 20× hard maximum ratio
relative to `metadata_disk_size_gb`. This catches misconfiguration at `plan` time,
before any vSphere or cluster change occurs.

Also add the warning from the guide that existing disk sizes must not be changed —
a `precondition` that fires if `data_disk_size_gb` changes while the Terraform state
already has nodes deployed (i.e., this is a scale-up, not a fresh deploy).

**Expected Outcomes:**
- `terraform plan` with `data_disk_count=9` (exceeds 8-disk limit) fails validation
- `terraform plan` where `data_disk_count × data_disk_size_gb > metadata_disk_size_gb × 20`
  fails with a clear message citing the User Guide ratio rule
- `terraform plan` where ratio is between 16× and 20× emits a visible warning but proceeds
- The validation only fires on scale-up (i.e., the resource already exists in state)

**Todo List:**
1. In `vm_deploy/variables.tf` add a cross-variable `validation` block on `data_disk_count`
   that checks: `data_disk_count × data_disk_size_gb ≤ metadata_disk_count × metadata_disk_size_gb × 20`
   with an error message quoting the IBM User Guide chapter 31 rule.
2. Add a second `validation` block enforcing the preferred ratio ≤ 16× as a warning
   (Terraform validations are hard errors, so document the 16× preferred limit in the
   description rather than a separate validation, and make the validation enforce the 20× hard limit only).
3. Add a `locals` block in `vm_deploy/main.tf` that computes
   `total_data_per_node_gb = data_disk_count × data_disk_size_gb` and
   `ratio = total_data_per_node_gb / metadata_disk_size_gb` — used for the validation
   and surfaced as an output for operator visibility.
4. Update `vm_deploy/outputs.tf` to output `disk_ratio` and `total_data_per_node_gb`
   so the operator can see the ratio at the end of every apply.

**Relevant Context:**
- [`defender_dp_vmware_cluster/vm_deploy/variables.tf:270`](defender_dp_vmware_cluster/vm_deploy/variables.tf) — `metadata_disk_count`, `metadata_disk_size_gb`
- [`defender_dp_vmware_cluster/vm_deploy/variables.tf:303`](defender_dp_vmware_cluster/vm_deploy/variables.tf) — `data_disk_count`, `data_disk_size_gb`
- IBM User Guide Ch.31 p.4738: ratio ≤ 16 preferred, ≤ 20 maximum, metadata must be smaller than data

---

### Sub-Task 2 — Power-off/on lifecycle in `vm_deploy` for disk scale-up

**Status:** `[ ] pending`

**Intent:**
The IBM guide explicitly requires the VM to be powered off before a disk is added
(p.4736, p.4738 step 5: "If the VM is running, right-click the VM and select Power Off").
The vsphere Terraform provider's `vsphere_virtual_machine` resource has a `shutdown_wait_timeout`
and `force_power_off` attribute, but disk changes on a running VM require the provider to
power-cycle the VM automatically (this is controlled by `allow_unverified_ssl` and the
resource's own behaviour when hardware changes are detected).

This sub-task verifies and documents the exact vsphere provider behaviour and ensures the
`vm_deploy` resource is configured to handle graceful power-off before disk attach.

**Expected Outcomes:**
- When `data_disk_count` is increased, `terraform apply` powers off each VM gracefully,
  attaches the new VMDK, then powers it back on — without operator manual intervention
- The resource has `shutdown_wait_timeout` set to allow the Cohesity node OS to shut down cleanly
- A clear warning comment in `main.tf` states that the VM (and the cluster) will be
  unavailable during the disk attach window

**Todo List:**
1. Verify whether the vsphere provider automatically powers off a running VM when
   a new `disk {}` block is added. If it does, document it. If it does not
   (`ForceNew: false` on disk means in-place attachment while running), determine
   whether running attachment is safe for Cohesity VMs.
2. If the vsphere provider requires a power-off: ensure `force_power_off = true` is
   set on the `vsphere_virtual_machine.node` resource (it already is in `main.tf:line 207`)
   and that `shutdown_wait_timeout = 3` (already set) is sufficient.
3. Add a `lifecycle` precondition or `null_resource` that prints a clear warning to
   the operator before the apply proceeds:
   *"NOTICE: Adding disks requires VM power-off. The cluster will be unavailable
   during this window. Stop all protection jobs before proceeding."*
4. Document the power-off requirement in the module's comments and in the
   scale-up section of `vm_deploy/outputs.tf`'s `next_steps` output.

**Relevant Context:**
- [`defender_dp_vmware_cluster/vm_deploy/main.tf:197`](defender_dp_vmware_cluster/vm_deploy/main.tf) — `vsphere_virtual_machine.node` resource, `force_power_off`, `shutdown_wait_timeout`
- IBM User Guide Ch.31 p.4736: *"the cluster services must be stopped and the cluster must be powered off"*
- IBM User Guide Ch.31 p.4738 step 5: *"If the VM is running, right-click the VM and select Power Off"*
- IBM User Guide Ch.31 p.4738 step 10: *"Right-click the VM and select Power On"*

---

### Sub-Task 3 — Add cluster stop/start and `DiscoverDisks`/`AssimilateDisks` REST+SSH functions

**Status:** `[ ] pending`

**Intent:**
The guide requires cluster services to be stopped before disk assimilation and restarted
after (p.4739 steps 12–13, 16). The v2 REST API has no cluster stop/start endpoint.
This means the assimilation resource needs to SSH in to run
`iris_cli cluster stop` / `iris_cli cluster start` around the REST assimilation call,
using the same SSH approach as node scale-up.

Also add the two new REST client functions: `DiscoverDisks` and `AssimilateDisks`.

**Expected Outcomes:**
- `client.DiscoverDisks(host, token)` → `GET /v2/disks/discover` → `*ClusterFreeDisks`
- `client.AssimilateDisks(host, token, disks)` → `POST /v2/disks/assimilate` → `*ClusterFreeDisks`
- `ssh.ClusterStop(host, supportPassword)` → `iris_cli cluster stop` via SSH
- `ssh.ClusterStart(host, supportPassword)` → `iris_cli cluster start` via SSH
- New Go structs in `rest.go`: `FreeDisk`, `NodeFreeDisks`, `ClusterFreeDisks`

**Todo List:**
1. Add to `rest.go`:
   ```
   FreeDisk          { SerialNumber, Path, Location string; SizeInBytes int64 }
   NodeFreeDisks     { NodeID int64; Slot *int64; ChassisSerial string; FreeDisks []FreeDisk }
   ClusterFreeDisks  { NodeFreeDisks []NodeFreeDisks }
   ```
2. Implement `DiscoverDisks(host, token string) (*ClusterFreeDisks, error)` in `rest.go`.
   Return nil (not error) when the response has zero free disks.
3. Implement `AssimilateDisks(host, token string, disks *ClusterFreeDisks) (*ClusterFreeDisks, error)`
   in `rest.go`.
4. In `ssh.go`, add `ClusterStop(host, supportPassword string) error` —
   runs `iris_cli cluster stop` and waits for confirmation.
   Add `ClusterStart(host, supportPassword string) error` —
   runs `iris_cli cluster start` and waits until the cluster is idle again
   (poll `GET /v2/clusters/status` until `currentOperation == ""`).

**Relevant Context:**
- [`terraform-provider-dataprotect/internal/client/rest.go`](terraform-provider-dataprotect/internal/client/rest.go) — existing REST pattern with `doJSON`
- [`terraform-provider-dataprotect/internal/client/ssh.go`](terraform-provider-dataprotect/internal/client/ssh.go) — existing SSH client, add-nodes pattern
- [`cluster_v2_api.yaml:95067`](cluster_v2_api.yaml) — `POST /v2/disks/assimilate`
- [`cluster_v2_api.yaml:95095`](cluster_v2_api.yaml) — `GET /v2/disks/discover`
- IBM User Guide Ch.31 p.4739: step 12 `cluster stop`, step 16 `cluster start`

---

### Sub-Task 4 — Add `dataprotect_disk_assimilate` resource to the provider

**Status:** `[ ] pending`

**Intent:**
A new Terraform resource that orchestrates the full IBM-prescribed disk assimilation
sequence for a running cluster: stop cluster → discover free disks → assimilate →
poll until Online → start cluster.

The `support_password` (SSH) is required for the cluster stop/start steps. The operator
must have SSH enabled on the cluster (same prerequisite as node scale-up).

**Schema:**
```
dataprotect_disk_assimilate:
  cluster_node_ip   string   required  — IP of any live cluster node (SSH + REST target)
  support_password  string   required, sensitive — SSH 'support' user password
  triggers          map      optional  — changing any value forces re-assimilation
  disks_assimilated int      computed  — total disks assimilated in this run
  node_disk_map     map      computed  — nodeId (string) → disks assimilated (string int)
```

**Full lifecycle sequence (Create/Update):**
```
1. iris_cli cluster stop             (SSH)
   Wait 2 minutes for services to stop (per guide p.4739 step 12)
2. GET /v2/disks/discover            (REST)
   → collect ClusterFreeDisks
   If empty: skip to step 5
3. POST /v2/disks/assimilate         (REST)
   → body: ClusterFreeDisks from step 2
4. Poll GET /v2/disks/local (per node) (REST)
   Until all submitted disks reach status == "Online"
   Timeout: 10 minutes, poll every 30s
5. iris_cli cluster start            (SSH)
   Wait 2 minutes for services to start (per guide p.4739 step 16)
6. Poll GET /v2/clusters/status      (REST)
   Until currentOperation == "" (cluster idle)
7. Store disks_assimilated + node_disk_map in state
```

**Read lifecycle:**
- `GET /v2/disks/local` per node — count `HddDisk` / `Online` disks
- Drift detected if count < `disks_assimilated` (disk was removed out-of-band)

**Delete:** no-op — remove from state only.

**Expected Outcomes:**
- The Cohesity UI shows new disks as Online / SATA-HDD after apply completes
- `terraform plan` with no `triggers` change shows no changes
- The cluster is back online and idle before `terraform apply` returns

**Todo List:**
1. Create `resource_disk_assimilate.go` with schema and CRUD.
2. Register resource as `"dataprotect_disk_assimilate"` in `provider.go`.
3. Implement the 7-step sequence in Create/Update using functions from Sub-Task 3.
4. Add a `precondition`-style check at the start of Create: if
   `support_password` is empty, return a clear error telling the operator
   to enable SSH and set `TF_VAR_support_password`.
5. Implement Read as described above.
6. Implement Delete as no-op.

**Relevant Context:**
- [`terraform-provider-dataprotect/internal/provider/resource_cluster.go:667`](terraform-provider-dataprotect/internal/provider/resource_cluster.go) — `resourceClusterUpdate` — reference for SSH + REST combined operations
- [`terraform-provider-dataprotect/internal/client/ssh.go`](terraform-provider-dataprotect/internal/client/ssh.go) — existing SSH session pattern
- IBM User Guide Ch.31 p.4739 steps 12–16 — exact cluster stop/assimilate/start sequence

---

### Sub-Task 5 — Wire into `cluster_init` Terraform module

**Status:** `[ ] pending`

**Intent:**
Add the new `dataprotect_disk_assimilate` resource to `cluster_init/main.tf` so that
the complete disk scale-up happens in two `terraform apply` calls — one for vSphere
(vm_deploy) and one for Cohesity (cluster_init).

**Expected Outcomes:**
```
# Operator workflow:
1. Edit terraform.tfvars: data_disk_count = N+1
2. cd vm_deploy    && terraform apply -var-file=../terraform.tfvars
   → VM powered off, new VMDK attached at SCSI(2:N), VM powered back on
3. cd cluster_init && terraform apply -var-file=../terraform.tfvars
   → cluster stop → discover → assimilate → cluster start
   → Cohesity UI: N+1 HDDs Online
```

**Todo List:**
1. Add to `cluster_init/main.tf`:
   ```hcl
   resource "dataprotect_disk_assimilate" "data_disks" {
     cluster_node_ip  = var.node_ips[0]
     support_password = var.support_password
     triggers = {
       data_disk_count    = tostring(var.data_disk_count)
       data_disk_size_gb  = tostring(var.data_disk_size_gb)
     }
   }
   ```
2. Add `data_disk_count` and `data_disk_size_gb` pass-through variables
   to `cluster_init/variables.tf`.
3. Add outputs `disks_assimilated` and `node_disk_map` to `cluster_init/outputs.tf`.
4. Update the `next_steps` output in `cluster_init/outputs.tf` to include
   the data disk scale-up workflow with the IBM User Guide warnings.
5. Update `deploy.sh` to add a `disks` mode: `./deploy.sh disks` which
   runs only the `cluster_init` apply (for post-vSphere disk activation).

**Relevant Context:**
- [`defender_dp_vmware_cluster/cluster_init/main.tf`](defender_dp_vmware_cluster/cluster_init/main.tf)
- [`defender_dp_vmware_cluster/cluster_init/variables.tf`](defender_dp_vmware_cluster/cluster_init/variables.tf)
- [`defender_dp_vmware_cluster/deploy.sh`](defender_dp_vmware_cluster/deploy.sh)
- [`defender_dp_vmware_cluster/terraform.tfvars`](defender_dp_vmware_cluster/terraform.tfvars)

---

### Sub-Task 6 — Build, install, and validate

**Status:** `[ ] pending`

**Intent:**
Rebuild the provider, reinstall, re-init `cluster_init`, and validate end-to-end
on the live cluster.

**Todo List:**
1. `cd terraform-provider-dataprotect && bash build.sh`
2. `bash install-provider.sh`
3. `rm defender_dp_vmware_cluster/cluster_init/.terraform.lock.hcl`
4. `cd defender_dp_vmware_cluster/cluster_init && terraform init && terraform validate`
5. `terraform plan -var-file=../terraform.tfvars` — should show no changes (no `triggers` change)
6. Increase `data_disk_count` by 1 in `terraform.tfvars`
7. `cd vm_deploy && terraform apply` — verify VMDK attached in vCenter, VM powered back on
8. `cd cluster_init && terraform apply` — verify cluster stop → assimilate → start
9. Check Cohesity UI: Nodes → N+1 HDDs, all Online
10. Update `CHANGELOG.md` and `.bob/skills/dataprotect-iac/SKILL.md`

**Relevant Context:**
- [`terraform-provider-dataprotect/build.sh`](terraform-provider-dataprotect/build.sh)
- [`install-provider.sh`](install-provider.sh)
- [`.bob/skills/dataprotect-iac/SKILL.md`](.bob/skills/dataprotect-iac/SKILL.md)

---

## Corrected Data Flow

```
terraform.tfvars: data_disk_count = 4  (was 3)
        │
        ▼
┌─────────────────────────────────────────────────────┐
│  vm_deploy  —  terraform apply                      │
│                                                     │
│  Pre-check: ratio = 4 × 512 / 256 = 8 ≤ 16 ✓      │
│                                                     │
│  vsphere_virtual_machine.node (each):               │
│    force_power_off → VM powered off                 │
│    new disk: SCSI(2:3), 512GB, independent_persist. │
│    VM powered back on                               │
└─────────────────────────────────────────────────────┘
        │
        │  Cohesity node OS boots, sees /dev/sdX (not assimilated)
        ▼
┌─────────────────────────────────────────────────────┐
│  cluster_init  —  terraform apply                   │
│                                                     │
│  dataprotect_disk_assimilate.data_disks:            │
│    triggers.data_disk_count changed 3→4             │
│                                                     │
│    1. SSH: iris_cli cluster stop                    │
│       wait 2 min                                    │
│    2. REST: GET /v2/disks/discover                  │
│       → { nodeId: 123, freeDisks: [{serial,path}] } │
│    3. REST: POST /v2/disks/assimilate               │
│       → disks queued                                │
│    4. REST: poll GET /v2/disks/local (per node)     │
│       until status == Online  (≤10 min)             │
│    5. SSH: iris_cli cluster start                   │
│       wait 2 min                                    │
│    6. REST: poll GET /v2/clusters/status            │
│       until currentOperation == ""                  │
└─────────────────────────────────────────────────────┘
        │
        ▼
  Cohesity UI: Nodes → 4 HDDs, 5 Online
  Capacity: ~2.2 TiB per node
```
