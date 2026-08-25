# IBM Storage Defender Data Protect — VMware IaC

> **Disclaimer:** This project is **not an official IBM product or IBM-supported project**.
> It is an independent, community-driven effort released under the
> [Apache License 2.0](LICENSE). IBM, IBM Storage Defender, and related trademarks
> are the property of International Business Machines Corporation. Use of those names
> here is solely to describe the software being automated and does not imply endorsement
> or sponsorship by IBM.

Terraform automation for deploying an **IBM Storage Defender Data Protect** cluster on VMware vSphere.

The project is structured as **two independent modules** with a single shared `terraform.tfvars`:

- **`vm_deploy/`** — deploys node VMs from a vCenter Content Library OVA (vSphere provider only)
- **`cluster_init/`** — creates and manages the Cohesity cluster from the running nodes (custom `dataprotect` provider)

Each module has its own Terraform state file. This separation enforces safe scale-up / scale-down
sequencing and gives the cluster lifecycle proper idempotent state management via the Cohesity REST API.

> **Tested on** VMware vSphere 8.0U3 · IBM Storage Defender Data Protect (Cohesity) 7.4.x

---

## Deployment Overview

> For a detailed architecture diagram with phase breakdown see [ARCHITECTURE.md](ARCHITECTURE.md).

```mermaid
flowchart LR
    OVA["OVA\nDownload"] --> LIB["Upload to\nContent Library"]
    LIB --> PRE["Pre-flight\nValidation"]
    PRE --> TFVARS["Edit\nterraform.tfvars\n(one file)"]

    TFVARS --> M1
    TFVARS --> M2

    subgraph M1["① vm_deploy"]
        direction TB
        D["Resolve vSphere objects"] --> F["Clone OVA → N VMs\n+ OVF network injection"]
        F --> G["Attach disks\n(clustered only)"]
    end

    subgraph M2["② cluster_init"]
        direction TB
        H["dataprotect_cluster\nPOST /v2/clusters REST API\nno SSH · no sshpass"] --> I["Cluster ID\nin Terraform state"]
    end

    M1 --> |"run after M1 finishes"| M2
    M2 --> CL["IBM Storage Defender\nCluster ready"]
```

---

## Table of Contents

1. [Prerequisites](#1-prerequisites)
   - [Local tooling](#11-local-tooling)
   - [vCenter infrastructure](#12-vcenter-infrastructure)
   - [Network & services](#13-network--services)
2. [OVA: Download & Upload to vCenter](#2-ova-download--upload-to-vcenter)
3. [Pre-Flight Validation](#3-pre-flight-validation)
4. [Deployment](#4-deployment)
   - [Quick start](#41-quick-start)
   - [deploy.sh modes](#42-deploysh-modes)
   - [Step-by-step manual run](#43-step-by-step-manual-run)
   - [Variable reference](#44-variable-reference)
5. [Scale Operations](#5-scale-operations)
   - [Scale up (add a node)](#51-scale-up-add-a-node)
   - [Scale down (remove a node)](#52-scale-down-remove-a-node)
6. [Post-Deployment: First Login](#6-post-deployment-first-login)
7. [Troubleshooting](#7-troubleshooting)
8. [Extending Node Capacity](#8-extending-node-capacity-virtual-edition-for-vmware)
9. [Legacy Archive](#9-legacy-archive)

---

## 1. Prerequisites

### 1.1 Local tooling

| Tool | Minimum version | Purpose |
|------|----------------|---------|
| [Terraform](https://developer.hashicorp.com/terraform/downloads) | `>= 1.9` | Infrastructure provisioning |
| [govc](https://github.com/vmware/govmomi/releases) | `>= 0.30` | OVA upload to Content Library; pre-flight checks |
| [aria2c](https://aria2.github.io/) | any | Fast multi-connection OVA download *(optional but recommended)* |
| `ssh` / `nc` / `dig` | OS-provided | Pre-flight network checks |
| `python3` | `>= 3.6` | Pre-flight JSON parsing |

> **`sshpass` is not required.** Cluster creation uses the Cohesity REST API
> (`POST /v2/clusters`) — no SSH needed at all. SSH (`golang.org/x/crypto/ssh`, no external binary)
> is only used for node scale-up (`iris_cli cluster add-nodes`) and only when `support_password` is set.

**macOS (Homebrew):**
```bash
brew install terraform govc aria2
```

**RHEL / Rocky / AlmaLinux:**
```bash
# Add HashiCorp repo by downloading the .repo file directly (avoid dnf config-manager URL truncation bug)
curl -fsSL https://rpm.releases.hashicorp.com/RHEL/hashicorp.repo \
  -o /etc/yum.repos.d/hashicorp.repo
dnf install -y terraform

curl -Lo /tmp/govc.tar.gz \
  "https://github.com/vmware/govmomi/releases/latest/download/govc_Linux_x86_64.tar.gz"
tar -xz -C /usr/local/bin -f /tmp/govc.tar.gz govc && chmod +x /usr/local/bin/govc
```

> **Note — RHEL 8 with active subscription:** The HashiCorp repo requires `https://rpm.releases.hashicorp.com`
> to be reachable. If you get a 404 on `repomd.xml`, a stale repo entry from a previous
> `dnf config-manager --add-repo` run may exist. Clean it up first:
> ```bash
> # List and remove any broken hashicorp entries
> ls /etc/yum.repos.d/ | grep hashicorp
> rm -f /etc/yum.repos.d/hashicorp.rep   # broken entry (no trailing 'o')
> rm -f /etc/yum.repos.d/hashicorp.repo  # remove old entry before re-adding
> # Then re-run the curl command above
> ```

**Ubuntu / Debian:**
```bash
apt-get install -y gnupg software-properties-common aria2
wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor \
  -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
  https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | tee /etc/apt/sources.list.d/hashicorp.list
apt-get update && apt-get install -y terraform

curl -Lo /tmp/govc.tar.gz \
  "https://github.com/vmware/govmomi/releases/latest/download/govc_Linux_x86_64.tar.gz"
tar -xz -C /usr/local/bin -f /tmp/govc.tar.gz govc && chmod +x /usr/local/bin/govc
```

---

### 1.2 vCenter infrastructure

| Object | Notes |
|--------|-------|
| **vCenter user** | Must have: *VirtualMachine.Inventory.Create*, *VirtualMachine.Config.AddExistingDisk*, *ContentLibrary.AddLibraryItem*, *Datastore.AllocateSpace*, *Network.Assign*, *Resource.AssignVMToPool* |
| **Datacenter** | e.g. `DC1` |
| **Compute cluster** | e.g. `Cluster1` |
| **ESXi host** | Target host for OVA placement |
| **Datastore(s)** | **Per node (clustered):** 250 GiB boot + 200 GiB metadata + 200 GiB data = **≥ 650 GiB** |
| **Port group / dvPortGroup** | One for frontend; optionally one for backend |
| **vCenter Content Library** | OVA uploaded once, cloned for every node |

#### Virtual Edition configurations — 8 TB (Small) and 16 TB (Large)

IBM Storage Defender Data Protect ships in two predefined Virtual Edition sizes.
The edition is selected during the **initial OVA deployment** and cannot be changed afterwards.
The limits below apply **per node** and govern both initial disk sizing and future capacity expansion.

> The IaC project was tested with the **16 TB (Large) edition** — `cohesity-esx-cluster-16-7.4.0_xx.ova`.

| Setting | 8 TB Edition (Small) | 16 TB Edition (Large) |
|---------|----------------------|----------------------|
| **Minimum CPUs** | 4 | 8 |
| **Minimum RAM** | 32 GiB | 64 GiB |
| **Boot disk** | 250 GiB (thick) | 250 GiB (thick) |
| **Min metadata disk size** | 256 GiB *(preferred 512 GiB)* | 256 GiB *(preferred 512 GiB)* |
| **Max metadata disk size** | 1 TiB | 1 TiB |
| **Max metadata disks per node** | 2 | 4 |
| **Max total metadata per node** | 1 TiB | 2 TiB |
| **Min data disk size** | 512 GiB *(preferred 1 TiB)* | 512 GiB *(preferred 1 TiB)* |
| **Max data disk size** | 8 TiB | 8 TiB |
| **Max data disks per node** | 8 | 8 |
| **Max total data per node** | 8 TiB | 16 TiB |
| **Data/metadata size ratio (max)** | x/y ≤ 20 | x/y ≤ 20 |
| **Data/metadata size ratio (preferred)** | x/y ≤ 16 | x/y ≤ 16 |

> **Terraform defaults** — `metadata_disk_size_gb = 256` and `data_disk_size_gb = 512` match
> the official production minimums for both editions.
> See the [Extra disks variable reference](#extra-disks-vm_deploy-clustered-mode-only) for
> all configurable disk variables.

---

### 1.3 Network & services

| Item | Example | Notes |
|------|---------|-------|
| **Node IPs** | `10.33.3.30–33` | One static IPv4 per node |
| **Subnet mask** | `255.255.255.0` | |
| **Default gateway** | `10.33.3.1` | |
| **DNS server(s)** | `10.33.3.10` | TCP/53 reachable |
| **NTP server(s)** | `no.pool.ntp.org` | UDP/123 reachable — hard requirement for cluster create |
| **Domain name(s)** | `example.local` | |
| **Apps subnet** | `192.168.0.0/16` | Internal Kubernetes overlay; must not overlap production subnets |
| **Port 443** | node IPs → Terraform host | Cohesity REST API — required for cluster create and all provider operations |

> **`support_password`** is only needed for scale-up (node addition via SSH).
> It is **not** needed for initial cluster creation or node removal.
> Minimum 14 characters: uppercase + lowercase + digit + symbol.

---

## 2. OVA: Download & Upload to vCenter

### 2.1 Download the OVA

```bash
# Fast download with parallel connections
aria2c \
  --max-connection-per-server=16 --split=16 \
  --min-split-size=50M --file-allocation=none \
  --out=cohesity-esx-cluster-16-7.4.1_xx.ova \
  "https://fixcentral.ibm.com/.../<release>/cohesity-esx-cluster-16-7.4.1_xx.ova"
```

### 2.2 Upload to Content Library

Use the `govc_import_ova.sh` helper script in `helper_scripts/`. It reads all connection and
placement values directly from your `terraform.tfvars` file, so no flags need to be repeated.

**Recommended — using `--tfvars` (password via environment variable):**

```bash
cd defender_dp_vmware_cluster

export TF_VAR_vsphere_password="YourPassword"

./helper_scripts/govc_import_ova.sh import-library \
  --tfvars terraform.tfvars \
  --ova    cohesity-esx-cluster-16-7.4.1_xx.ova
```

The script reads the following values automatically from `terraform.tfvars`:

| tfvars key                     | Used as                                  |
|--------------------------------|------------------------------------------|
| `vsphere_server`               | vCenter hostname                         |
| `vsphere_user`                 | vCenter username                         |
| `vsphere_allow_unverified_ssl` | `--insecure` flag                        |
| `content_library_name`         | target Content Library                   |
| `content_library_item_name`    | library item name (default: OVA filename)|

> **Password precedence (highest → lowest):**
> 1. `$TF_VAR_vsphere_password` environment variable ← **use this, never store plaintext**
> 2. `--password` flag
> 3. `vsphere_password` value in the tfvars file

**Re-upload / overwrite an existing library item:**

```bash
./helper_scripts/govc_import_ova.sh import-library \
  --tfvars terraform.tfvars \
  --ova    cohesity-esx-cluster-16-7.4.1_xx.ova \
  --force
```

`--force` deletes the existing library item first, then re-imports.

**Manual (explicit flags, no tfvars):**

```bash
export GOVC_URL="https://administrator@vsphere.local:YourPassword@vcenter.example.com"
export GOVC_INSECURE=1

govc library.create cohesity-ova-library
govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.1_xx.ova
govc library.ls /cohesity-ova-library/    # confirm item name
```

Or with explicit flags to the helper script:

```bash
./helper_scripts/govc_import_ova.sh import-library \
  --vcenter  vcenter.example.com \
  --user     administrator@vsphere.local \
  --password "YourPassword" \
  --insecure \
  --library  cohesity-ova-library \
  --ova      /path/to/cohesity-esx-cluster-16-7.4.1_xx.ova
```

### 2.3 Script modes reference

`govc_import_ova.sh` supports two modes:

| Mode             | Purpose                                                                                         |
|------------------|-------------------------------------------------------------------------------------------------|
| `import-library` | Upload OVA to a vCenter Content Library item (**run once**, then Terraform handles deployments) |
| `deploy-vm`      | Deploy a single VM directly from a local OVA — break-glass / troubleshooting only              |

The `deploy-vm` mode also accepts `--tfvars` and populates `--datacenter`, `--datastore`,
`--host`, `--folder`, `--data-ip`, `--netmask`, `--gateway`, `--frontend-network`, and
secondary NIC parameters from tfvars. Only `--vm-name` must always be supplied explicitly.

```bash
# Break-glass: deploy node-01 directly from OVA (bypasses Content Library)
export TF_VAR_vsphere_password="YourPassword"

./helper_scripts/govc_import_ova.sh deploy-vm \
  --tfvars terraform.tfvars \
  --vm-name defender-cluster-node-01 \
  --ova     cohesity-esx-cluster-16-7.4.1_xx.ova
```

Run `./helper_scripts/govc_import_ova.sh --help` for the full flag reference.

---

## 3. Pre-Flight Validation

> The validation script lives in `helper_scripts/`.

```bash
cd defender_dp_vmware_cluster

# Auto-read from your terraform.tfvars (recommended)
./helper_scripts/validate_vcenter_environment.sh \
  --tfvars terraform.tfvars

# Explicit flags
./helper_scripts/validate_vcenter_environment.sh \
  --vcenter vcenter.example.com --user administrator@vsphere.local \
  --password "YourPassword" --insecure \
  --datacenter DC1 --cluster Cluster1 --host esx01.example.com \
  --datastore vsanDatastore --frontend-network "VM Network" \
  --content-library cohesity-ova-library \
  --library-item "cohesity-esx-cluster-16-7.4.0_xx" \
  --prefix defender-prod --num-nodes 3 --num-cpus 24 --memory-mb 65536 \
  --node-ips "10.33.3.30,10.33.3.31,10.33.3.32" \
  --gateway 10.33.3.1 --dns-servers "10.33.3.10" \
  --ntp-servers "no.pool.ntp.org" --domain-names example.local
```

---

## 4. Deployment

### 4.1 Quick start

#### Option A — Bootstrap from scratch (no git clone needed)

Run a single `curl` command on any Linux machine with `terraform` installed.
The script downloads the required files, installs the provider, and prints the next steps:

```bash
curl -fsSL https://raw.githubusercontent.com/olemyk/ibm-storage-defender-dp-iac/main/bootstrap.sh | bash
```

Or download and inspect it first:

```bash
curl -fsSL https://raw.githubusercontent.com/olemyk/ibm-storage-defender-dp-iac/main/bootstrap.sh -o bootstrap.sh
chmod +x bootstrap.sh && ./bootstrap.sh
```

> **What `bootstrap.sh` does** (no git clone, no manual file list):
>
> 1. Downloads the repo as a single ZIP from GitHub — one request, always in sync with `main`
> 2. Extracts `install-provider.sh` and the full `defender_dp_vmware_cluster/` tree (Terraform state, lock files, and `.terraform/` cache are excluded)
> 3. Installs `govc` to `/usr/local/bin/govc` — skipped if already present; pass `--skip-govc` to skip explicitly
> 4. Runs `install-provider.sh` which downloads the pre-built provider binary from the GitHub Release and installs it into `~/.terraform.d/plugins/`
>
> Prerequisites: `curl`, `unzip`, `terraform >= 1.9`.
>
> Pass `--skip-govc` to skip the `govc` install step:
> ```bash
> ./bootstrap.sh --skip-govc
> ```

After `bootstrap.sh` completes:

```bash
cd defender_dp_vmware_cluster

# 1. Fill in your variables
cp example.tfvars terraform.tfvars
vi terraform.tfvars

# 2. Set sensitive credentials — never store these in terraform.tfvars
export TF_VAR_vsphere_password="YourVCenterPassword"
# export TF_VAR_admin_password="admin"          # default on a fresh node
# export TF_VAR_support_password="Pass14+Chars" # scale-up only

# 3. Deploy
./deploy.sh
```

---

#### Option B — Clone the full repository

```bash
git clone https://github.com/olemyk/ibm-storage-defender-dp-iac.git
cd ibm-storage-defender-dp-iac

# Install the custom dataprotect provider (once per machine)
./install-provider.sh

cd defender_dp_vmware_cluster

# 1. Copy and fill in the shared variable file
cp example.tfvars terraform.tfvars
vi terraform.tfvars

# 2. Set sensitive credentials — never store these in terraform.tfvars
export TF_VAR_vsphere_password="YourVCenterPassword"
# admin_password defaults to "admin" on a fresh node — override if changed:
# export TF_VAR_admin_password="admin"
# support_password is only needed for node scale-up:
# export TF_VAR_support_password="YourStrong@Pass14Chars"

# 3. Full deployment (vm_deploy → wait → cluster_init)
./deploy.sh
```

`deploy.sh` runs `vm_deploy` → waits 10 minutes for firstboot → runs `cluster_init`.
Override the boot wait: `export BOOT_WAIT_SECONDS=300 && ./deploy.sh`

> **After the first `cluster_init` apply — two required follow-up steps:**
>
> Cohesity forces a mandatory password change on the `admin` account immediately after
> cluster creation. The provider completes with `status = "pending_password_change"` and
> the `dataprotect_node_networking` resources are **not yet applied**.
>
> 1. **Change the password** — log in to the Cohesity UI and set a new `admin` password.
> 2. **Export the new password** and re-run cluster:
>    ```bash
>    export TF_VAR_admin_password="YourNewPassword"
>    ./deploy.sh cluster
>    ```
>    This second apply authenticates with the new password, refreshes the cluster state,
>    and applies the `dataprotect_node_networking` interface group configuration.

---

### 4.2 deploy.sh modes

`deploy.sh` accepts an optional first argument to select the operation:

```bash
./deploy.sh                           # full deploy: vm_deploy → wait → cluster_init
./deploy.sh vms                       # Phase 1 only — deploy VMs
./deploy.sh cluster                   # Phase 2 only — create/update cluster (no vSphere needed)
./deploy.sh add-node <IP>             # scale up: deploy VM + join node via SSH
./deploy.sh remove-node <IP>          # scale down: eject node via REST + destroy VM
./deploy.sh destroy                   # destroy everything: cluster state first, then VMs
./deploy.sh destroy-vms               # destroy VMs only (run after cluster destroy)
./deploy.sh force-destroy-vms         # ★ EMERGENCY: cluster down — skip API, delete VMs immediately

# A custom tfvars file can be passed as the second argument:
./deploy.sh cluster my-env.tfvars
./deploy.sh destroy my-env.tfvars
```

| Mode | What it does | Requires |
|------|-------------|---------|
| *(none)* | Full deploy: vm_deploy → boot wait → cluster_init | `TF_VAR_vsphere_password` |
| `vms` | Phase 1 only — deploy/update node VMs | `TF_VAR_vsphere_password` |
| `cluster` | Phase 2 only — create/update cluster (no vSphere credential needed) | — |
| `add-node <IP>` | Scale up by 1: updates tfvars, deploys VM, waits for boot, joins via SSH | `TF_VAR_vsphere_password`, `TF_VAR_support_password` |
| `remove-node <IP>` | Scale down by 1: updates tfvars, runs pre-checks, ejects node via REST, destroys VM | `TF_VAR_vsphere_password` |
| `destroy` | Safe reverse-order teardown: cluster state first, then VMs | `TF_VAR_vsphere_password` |
| `destroy-vms` | Destroy VMs only (cluster state already removed) | `TF_VAR_vsphere_password` |
| `force-destroy-vms` | **Emergency**: removes cluster state without API calls, then destroys VMs | `TF_VAR_vsphere_password` |

> **`./deploy.sh cluster`** is the recommended way to retry a failed cluster creation after fixing
> an issue — it skips the VM deployment phase entirely and does not require `TF_VAR_vsphere_password`.

> **`./deploy.sh destroy`** runs in the safe order: removes cluster state first
> (`terraform destroy` on `cluster_init`), then destroys VMs (`terraform destroy` on `vm_deploy`).

> **`./deploy.sh force-destroy-vms`** is for emergency use only when the Cohesity cluster is
> confirmed down or unrecoverable. It uses `terraform state rm` (no API calls) to clear
> `cluster_init` state, then destroys all VMs. Requires double confirmation.

---

### 4.3 Step-by-step manual run

```bash
cd defender_dp_vmware_cluster

export TF_VAR_vsphere_password="YourVCenterPassword"

# --- Module 1: deploy VMs ---
cd vm_deploy
terraform init
terraform plan  -var-file=../terraform.tfvars
terraform apply -var-file=../terraform.tfvars

# Wait for nodes to fully boot (~10–15 minutes for firstboot to complete)
sleep 600

# --- Module 2: initialise cluster (first apply) ---
cd ../cluster_init
terraform init
terraform plan  -var-file=../terraform.tfvars
terraform apply -var-file=../terraform.tfvars
# → Provider completes with status="pending_password_change".
#   Cohesity forces a mandatory admin password change after cluster creation.
#   dataprotect_node_networking resources are NOT applied yet.
```

**After the first `cluster_init` apply:**

1. Log in to the Cohesity UI (`https://<node-01-ip>`) and change the `admin` password.
2. Export the new password and run a second apply to refresh cluster state and apply network config:

```bash
export TF_VAR_admin_password="YourNewPassword"

cd cluster_init   # if not already there
terraform plan  -var-file=../terraform.tfvars
terraform apply -var-file=../terraform.tfvars
# → Authenticates with new password, marks cluster active, applies
#   dataprotect_node_networking interface group configuration.
```

---

### 4.4 Variable reference

All variables are set in the single shared `terraform.tfvars` file.
Variables are grouped by the module(s) that consume them.

#### vCenter connection *(vm_deploy)*

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `vsphere_server` | ✅ | — | Hostname or IP of vCenter |
| `vsphere_user` | ✅ | — | vCenter username |
| `vsphere_password` | ✅ | — | Set via `TF_VAR_vsphere_password` |
| `vsphere_allow_unverified_ssl` | | `false` | `true` for self-signed certificates |

#### dataprotect provider credentials *(cluster_init)*

> All are sensitive — set via environment variables only, never in `terraform.tfvars`.

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `admin_password` | | `"admin"` | REST API admin password. Set via `TF_VAR_admin_password` — change after first login |
| `support_password` | | `""` | SSH password for `support` user. **Required only for node scale-up (add-node)**. Set via `TF_VAR_support_password`. Min 14 chars. See [§5.1](#51-scale-up-add-a-node) |

#### VMware placement *(vm_deploy)*

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `datacenter` | ✅ | — | vSphere datacenter name |
| `cluster_compute_resource` | ✅ | — | Compute cluster name |
| `resource_pool` | | `""` | Leave empty for cluster root pool |
| `datastore` | ✅ | — | List of datastores; applied round-robin |
| `host_system` | ✅ | — | ESXi host FQDN or IP |
| `vm_folder` | | `""` | VM folder path; **created automatically** |

#### Content Library *(vm_deploy)*

| Variable | Required | Description |
|----------|----------|-------------|
| `content_library_name` | ✅ | Name of the Content Library |
| `content_library_item_name` | ✅ | Name of the OVF item |

#### VM hardware *(vm_deploy)*

| Variable | Default | Description |
|----------|---------|-------------|
| `num_cpus` | `24` | vCPUs per node |
| `memory_mb` | `64000` | RAM in MiB per node |

#### Node definitions *(both modules)*

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `deployment_mode` | ✅ | — | `"clustered"` or `"robo"` |
| `resource_name_prefix` | ✅ | — | VM name prefix |
| `num_nodes` | | `3` | Number of nodes |
| `node_ips` | ✅ | — | Static IPv4 list, one per node |
| `subnet_mask` | ✅ | — | e.g. `255.255.255.0` |
| `gateway` | ✅ | — | Default gateway |

#### Secondary (backend) network *(vm_deploy, optional)*

| Variable | Default | Description |
|----------|---------|-------------|
| `enable_secondary_network` | `false` | Attach a second NIC to every node |
| `secondary_network` | `""` | Port group name |
| `secondary_node_ips` | `[]` | One IP per node |
| `secondary_subnet_mask` | `""` | |
| `secondary_gateway` | `""` | |

#### Extra disks *(vm_deploy, clustered mode only)*

Disk sizing is governed by the Virtual Edition edition — see [hardware requirements](#virtual-edition-configurations--8-tb-small-and-16-tb-large) for per-edition limits.

| Variable | Default | Min (prod) | Description |
|----------|---------|------------|-------------|
| `boot_disk_size_gb` | `250` | 250 GiB | GiB for the boot disk (disk0) — matches OVA size; rarely needs changing |
| `metadata_disk_count` | `1` | 1 | Number of metadata disks per node |
| `metadata_disk_size_gb` | `256` | **256 GiB** | GiB per metadata disk — official minimum is 256 GiB (preferred 512 GiB) |
| `data_disk_count` | `1` | 1 | Number of data disks per node |
| `data_disk_size_gb` | `512` | **512 GiB** | GiB per data disk — official minimum is 512 GiB (preferred 1 TiB) |

> **Note:** The Terraform variable validations allow values down to `>= 150 GiB` (a legacy code
> floor for lab use). The **official per-edition minimums** are stricter: 256 GiB for metadata,
> 512 GiB for data. Always size to the edition limits above for production deployments.

#### Cluster configuration *(cluster_init)*

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `cluster_name` | ✅ | — | Cluster display name |
| `hostname` | ✅ | — | Cluster hostname / VIP FQDN (passed as `vipHostName` in `POST /v2/clusters`) |
| `dns_server_ips` | ✅ | — | Comma-separated DNS IPs |
| `ntp_servers` | ✅ | — | Comma-separated NTP hosts |
| `domain_names` | | `""` | Comma-separated search domains |
| `apps_subnet` | | `""` | Kubernetes overlay base address — **required by 7.4.x firmware** |
| `apps_subnet_mask` | | `""` | Kubernetes overlay mask — **required by 7.4.x firmware** |
| `cluster_vips` | | `[]` | Virtual IPs set at cluster creation time |
| `metadata_fault_tolerance` | | `-1` | `-1` = API auto (recommended). `0` = 1-node. `1` = tolerate 1 failure (3+ nodes) |
| `enable_encryption` | | `false` | FIPS 140-3 encryption config — **`enableEncryption` is always sent as `true` to the API** (7.4.x firmware requirement) |
| `encryption_rotation_days` | | `90` | DEK rotation interval in days |

---

## 5. Scale Operations

### 5.1 Scale up (add a node)

> ⚠ **SSH required — uses `support` user with `support_password` (SET required)**
>
> Node addition uses `iris_cli cluster add-nodes` executed over SSH as the `support` user.
> SSH is **disabled by default** on the cluster after initial creation (7.4.x).
> Both prerequisites must be met before running `add-node`:
>
> 1. **Set the support user password** in the Cohesity UI:
>    **Settings → Access Management → Support tab → Linux Shell Password → Update Password**
> 2. **Set the support password env var:** `export TF_VAR_support_password="YourStrong@Pass14Chars"`
>
> The provider uses `golang.org/x/crypto/ssh` internally — no `sshpass` binary is needed.
> The `support_password` is the SSH login password for the `support` OS user on the cluster nodes.

**Using `deploy.sh` (recommended):**
```bash
export TF_VAR_support_password="YourStrong@Pass14Chars"
./deploy.sh add-node 10.33.3.33
```

`deploy.sh add-node` handles the full sequence automatically:
1. Adds the IP to `node_ips` in `terraform.tfvars` and increments `num_nodes`
2. Deploys the new VM via `vm_deploy`
3. Waits for node firstboot (`BOOT_WAIT_SECONDS`, default 600 s)
4. Calls `iris_cli cluster add-nodes` via SSH, then polls until the node is fully active

**Manual steps:**
```bash
# 1. Edit terraform.tfvars — increment num_nodes, add new IP
num_nodes = 4
node_ips  = ["10.33.3.30","10.33.3.31","10.33.3.32","10.33.3.33"]

# 2. Deploy the new VM
cd vm_deploy && terraform apply -var-file=../terraform.tfvars

# 3. Wait for the new node to finish firstboot (~10–15 min), then join it
export TF_VAR_support_password="YourStrong@Pass14Chars"
cd ../cluster_init && terraform apply -var-file=../terraform.tfvars
```

Password requirements: minimum 14 characters · uppercase · lowercase · digit · symbol (`@#$%^&*()_+-=[]{}|;:,.<>?`) · **not** `!` `` ` `` `"` `\`

---

### 5.2 Scale down (remove a node)

> ⚠ **Critical ordering:** always eject the node from Cohesity **before** destroying the VM.
> Deleting the VM first leaves the cluster in an inconsistent state.
>
> Node removal uses REST only — **no SSH required** (`POST /v2/nodes/{id}/remove`).

> ⚠ **Known bug — Node Removal may hang in current tested version (7.4.x)**
>
> The `waitForNodeRemoval` polling loop (`POST /v2/nodes/{id}/remove` + `GET /v2/clusters/status`)
> has been observed to **hang indefinitely** on firmware `7.4_release-20260326_e7bbc9e1`.
> The Cohesity API accepts the removal request and the UI may show the node as "Removing",
> but `currentOperation` in `GET /v2/clusters/status` never clears to idle, causing Terraform
> to wait until the 3-hour timeout expires.
>
> **Workaround:** If node removal hangs, cancel via the REST API and destroy the VM manually:
> ```bash
> TOKEN=$(curl -sk -X POST https://<node-ip>/v2/access-tokens \
>   -H 'Content-Type: application/json' \
>   -d '{"username":"admin","password":"<pass>","domain":"LOCAL"}' \
>   | python3 -c 'import sys,json; print(json.load(sys.stdin)["accessToken"])')
> # Cancel the removal
> curl -sk -X POST "https://<node-ip>/v2/nodes/<node-id>/remove" \
>   -H "Authorization: Bearer $TOKEN" \
>   -H 'Content-Type: application/json' \
>   -d '{"cancel":true}'
> ```
> Then use `terraform state rm dataprotect_cluster.cluster` and manually rebuild state via
> `terraform import`, or use `./deploy.sh force-destroy-vms` as a last resort.

**Using `deploy.sh` (recommended):**
```bash
./deploy.sh remove-node 10.33.3.33
```

`deploy.sh remove-node` handles the full sequence:
1. Removes the IP from `node_ips` in `terraform.tfvars` and decrements `num_nodes`
2. Runs node removal pre-checks (`POST /v2/nodes/{id}/remove` with `isValidateOnly=true`)
3. Ejects the node via REST and waits for full data drain
4. Destroys the VM in vSphere
5. Restores the `terraform.tfvars` backup if any step fails

**Manual steps:**
```bash
# 1. Edit terraform.tfvars — decrement num_nodes, remove the last IP
num_nodes = 3
node_ips  = ["10.33.3.30","10.33.3.31","10.33.3.32"]

# 2. Eject the node from the Cohesity cluster first (REST — no SSH needed)
cd cluster_init && terraform apply -var-file=../terraform.tfvars

# 3. Only after Cohesity confirms ejection — destroy the VM
cd ../vm_deploy && terraform apply -var-file=../terraform.tfvars
```

---

## 6. Post-Deployment: First Login

1. **Wait ~5 minutes** after `cluster_init` completes — cluster services initialise in the background.

2. **Open Chrome or Firefox** and navigate to:
   ```
   https://<cohesity_node_ip>
   ```
   Accept the self-signed certificate warning if prompted.
   > **⚠ Microsoft Edge** is known to have issues with the Cohesity login page.

3. **Log in** with the default System Admin credentials:
   | Field | Value |
   |-------|-------|
   | Username | `admin` |
   | Password | `admin` |

4. **Change the default `admin` password immediately** after first login.

---

## 7. Troubleshooting

### Nodes do not appear as free — `waitForFreeNodes` timeout

The provider calls `GET /v2/clusters/nodes/free` (no IP filter) and matches returned nodes
client-side. If nodes never appear:

1. **Verify the API is reachable** from the Terraform host:
   ```bash
   curl -sk https://10.33.3.30/v2/clusters/nodes/free | python3 -m json.tool
   ```
2. **Check nodes are powered on** and have finished firstboot (OVA boot + iris startup can take 15+ min on slow storage).
3. **Nodes already clustered?** If VMs were re-deployed but persistent disks survived, they may boot into an old cluster state. Run `./deploy.sh destroy` then re-apply.
4. Increase the boot wait: `export BOOT_WAIT_SECONDS=900 && ./deploy.sh`

---

### `POST /v2/clusters` fails — `enableEncryption in body is required`

This is a 7.4.x firmware validation quirk. The provider always sends `enableEncryption: true`
(the server rejects `false`). If you see this error you may be running an older provider binary.
Rebuild and reinstall:
```bash
cd terraform-provider-dataprotect && bash build.sh && cd ..
bash install-provider.sh
cd defender_dp_vmware_cluster/cluster_init && terraform init
```

---

### `POST /v2/clusters` fails — apps subnet error

7.4.x requires `appsSubnetIp` and `appsSubnetMask` in the request body. Ensure both are set in `terraform.tfvars`:
```hcl
apps_subnet      = "192.168.0.0"
apps_subnet_mask = "255.255.0.0"
```

---

### Only one node appears during cluster creation

The frontend port group has promiscuous mode disabled. IBM Storage Defender Data Protect requires
promiscuous mode for VXLAN node discovery.

**Fix in vCenter:**
> Networking → Select your DSwitch → Port Group → Edit Settings → Security → **Promiscuous Mode = Accept**

---

### NTP servers unreachable — cluster create fails

`POST /v2/clusters` performs a hard NTP reachability check.

```bash
nc -z -u -w 3 pool.ntp.org 123 && echo "OK" || echo "FAIL"
```

Update `terraform.tfvars`:
```hcl
ntp_servers = "10.33.3.10,10.33.3.11"
```

---

### Datastore space insufficient

```hcl
# Spread nodes across multiple datastores
datastore = ["ds-node01", "ds-node02", "ds-node03"]

# Or reduce disk sizes for lab use (minimum accepted: 150 GiB)
metadata_disk_size_gb = 150
data_disk_size_gb     = 150
```

---

### Host memory insufficient

Minimum RAM for cluster create: **60 GiB = 61 440 MiB**

```hcl
memory_mb = 61440
```

---

### Content Library item not found

```bash
export GOVC_URL="https://administrator@vsphere.local:Password@vcenter.example.com"
export GOVC_INSECURE=1
govc library.ls /cohesity-ova-library/

# Re-upload if missing
govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
```

---

### Terraform state is inconsistent after a failed apply

```bash
# Refresh cluster_init state (reads live cluster via REST)
cd cluster_init && terraform refresh -var-file=../terraform.tfvars

# Import an existing cluster into state (if create succeeded but state was lost)
cd cluster_init
TOKEN=$(curl -sk -X POST https://10.33.3.30/v2/access-tokens \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"admin","domain":"LOCAL"}' \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['tokenType']+' '+d['accessToken'])")
CLUSTER_ID=$(curl -sk -H "Authorization: $TOKEN" https://10.33.3.30/v2/clusters \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
terraform import dataprotect_cluster.cluster "${CLUSTER_ID}"

# Full reset — destroy VMs and start fresh
./deploy.sh destroy
./deploy.sh
```

---

### Scale-up fails — `support_password` not set or SSH disabled

Node addition uses `iris_cli cluster add-nodes` over SSH as the `support` user.
On 7.4.x, SSH is disabled after cluster creation.

1. Set the support user password in the Cohesity UI:
   **Settings → Access Management → Support tab → Linux Shell Password → Update Password**
2. Set the support password env var:
   ```bash
   export TF_VAR_support_password="YourStrong@Pass14Chars"
   ```
3. Re-run:
   ```bash
   cd cluster_init && terraform apply -var-file=../terraform.tfvars
   # or
   ./deploy.sh add-node <IP>
   ```

Password requirements: minimum 14 characters · uppercase · lowercase · digit · symbol (`@#$%^&*()_+-=[]{}|;:,.<>?`) · **not** `!` `` ` `` `"` `\`

---

### Node removal hangs — `waitForNodeRemoval` timeout

> ⚠ **Known bug in tested version (7.4_release-20260326_e7bbc9e1)**

`POST /v2/nodes/{id}/remove` initiates node removal, but `GET /v2/clusters/status` may never
clear `currentOperation` from `"NodeRemoval"` to idle, causing the provider to wait until the
3-hour `nodeRemovalPollMax` timeout expires.

**Recovery steps:**

1. **Cancel the in-progress removal** via the REST API:
   ```bash
   TOKEN=$(curl -sk -X POST https://<node-ip>/v2/access-tokens \
     -H 'Content-Type: application/json' \
     -d '{"username":"admin","password":"<pass>","domain":"LOCAL"}' \
     | python3 -c 'import sys,json; print(json.load(sys.stdin)["accessToken"])')
   curl -sk -X POST "https://<node-ip>/v2/nodes/<node-id>/remove" \
     -H "Authorization: Bearer $TOKEN" \
     -H 'Content-Type: application/json' \
     -d '{"cancel":true}'
   ```
   Get `<node-id>` from Terraform state:
   ```bash
   terraform state show dataprotect_cluster.cluster | grep node_ip_map
   ```

2. **If the cluster is in a consistent state** with the node still present, restore tfvars from backup and retry:
   ```bash
   cp terraform.tfvars.bak terraform.tfvars
   # Resolve the underlying cluster issue, then re-attempt
   ./deploy.sh remove-node <IP>
   ```

3. **If the cluster is unreachable / unrecoverable**, use the emergency path:
   ```bash
   ./deploy.sh force-destroy-vms
   ```

---

## 8. Disk Limitations and Capacity Expansion

This section covers known limitations of the current IaC implementation regarding metadata
and data disk management, and the planned roadmap for automated disk scale-up.

> **Reference:** IBM Data Protect 7.4 User Guide, Chapter 31 — *Virtual Edition for VMware*

### Metadata disk — limitation

Cohesity Virtual Edition classifies disks as **metadata** (`PCIeSSD` tier) or **data**
(`SATA-HDD` tier) during assimilation. The classification is **not** determined automatically
by SCSI controller slot or disk size — it requires an explicit `is-metadata=true` flag when
assimilating via `iris_cli`.

**Current IaC behaviour:**

- The OVA firstboot script auto-assimilates the **first** independent-persistent disk it
  detects as the metadata disk (`PCIeSSD` tier). This is the disk at SCSI(1:0) (`unit_number=16`).
- Any additional independent-persistent disks — including extra metadata disks you attach —
  are assimilated as **data disks** (`SATA-HDD` tier).
- Setting `metadata_disk_count > 1` in `terraform.tfvars` attaches the extra disks to vSphere
  correctly, but they will **not** be picked up as metadata by Cohesity. They will appear as
  additional data disks.

**Recommendation:** keep `metadata_disk_count = 1` for all deployments. The Cohesity v2 REST
API has no `isMetadata` field on the disk assimilation endpoint (`POST /v2/disks/assimilate`),
so additional metadata disks cannot be activated without SSH access to the node.

If you need a second metadata disk, enable SSH on the cluster and run:

```bash
# Find the disk path on the node
lsblk

# Assimilate as metadata (SSH required — REST API does not support this)
iris_cli admin> disk assimilate disk-paths=<path> node-id=<id> is-metadata=true
```

### Data disk — limitation

**Current IaC behaviour:**

The `vm_deploy` module attaches data disks to each node VM in vSphere at deployment time,
controlled by `data_disk_count` and `data_disk_size_gb`. These disks are assimilated
automatically by the OVA firstboot script as data (`SATA-HDD`) disks.

**Adding data disks to an existing, running cluster is not yet automated** by this IaC project.
The full procedure requires:

1. **VM power-off** — the cluster must be stopped and each node VM powered off before attaching
   new VMDKs in vSphere (IBM User Guide Ch.31 requirement)
2. **Cluster services stop** — `iris_cli cluster stop` must be run before assimilation
3. **Disk assimilation via REST** — `GET /v2/disks/discover` → `POST /v2/disks/assimilate`
4. **Cluster services start** — `iris_cli cluster start` after assimilation completes

> ⚠ **Adding data disks post-deployment via Terraform is under consideration for a future
> release.** See [`disk-scale-plan.md`](disk-scale-plan.md) for the full design.

### Data/metadata ratio constraint

When planning your disk layout, the total data capacity per node must not exceed 20× the
metadata disk size. The **preferred** limit is 16×.

```text
total_data_per_node  =  data_disk_count  ×  data_disk_size_gb
ratio                =  total_data_per_node  /  metadata_disk_size_gb

preferred:   ratio ≤ 16  (e.g. 4 × 512 GB data / 256 GB metadata = 8 ✓)
maximum:     ratio ≤ 20  (exceeding this is unsupported)
```

> **Warning (IBM User Guide Ch.31):** Do not change the size of existing data disks.
> Only add new disks — do not resize disks already attached to a running cluster.

Example at current defaults (`metadata=256 GB`, `data=512 GB`, `data_disk_count=3`):

```text
ratio = (3 × 512) / 256 = 6  ✓ well within the preferred limit
```

### Capacity limits per edition

| Limit | 8 TB (Small) | 16 TB (Large) |
|-------|-------------|--------------|
| Max metadata disks per node | 2 | 4 |
| Max total metadata per node | 1 TiB | 2 TiB |
| Max data disks per node | 8 | 8 |
| Max total data per node | 8 TiB | 16 TiB |
| Data/metadata ratio (max) | x/y ≤ 20 | x/y ≤ 20 |
| Data/metadata ratio (preferred) | x/y ≤ 16 | x/y ≤ 16 |
| Min metadata disk size | 256 GiB (preferred 512 GiB) | 256 GiB (preferred 512 GiB) |
| Min data disk size | 512 GiB (preferred 1 TiB) | 512 GiB (preferred 1 TiB) |

### Disk SCSI controller assignment

All disks must be attached to different SCSI controllers (IBM User Guide Ch.31 requirement).
The `vm_deploy` module satisfies this automatically:

```
SCSI controller 0   unit  0      — disk0 (boot disk)
SCSI controller 1   unit 16+     — metadata disks  SCSI(1:0), SCSI(1:1), …
SCSI controller 2   unit 32+     — data disks      SCSI(2:0), SCSI(2:1), …
```

### Cluster readiness check

Before any capacity extension, verify the cluster is idle:

```bash
TOKEN=$(curl -sk -X POST https://<node-ip>/v2/access-tokens \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"<pass>","domain":"LOCAL"}' \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['tokenType']+' '+d['accessToken'])")

curl -sk -H "Authorization: $TOKEN" https://<node-ip>/v2/clusters/status \
  | python3 -m json.tool
# currentOperation must be "" or absent
```

Or via `iris_cli`:
```bash
iris_cli cluster status
# SERVICE STATE SYNC:       DONE
# CLUSTER ACTIVE OPERATION: <empty>
# CLUSTER HEAL STATUS:      NORMAL
```

---

## 9. Legacy Archive

The `defender_dp_vmware_cluster/_legacy_cluster_create/` directory is retained for reference
only. **Do not run Terraform commands from that directory.**

| Why it was retired | Detail |
|--------------------|--------|
| **`sshpass` dependency** | Exposed the default OVA password in shell process arguments (visible via `ps`, shell history, and CI logs). Multiple CVEs. |
| **Weak idempotency** | `null_resource` triggers record intent, not achieved state. A partial failure leaves the resource marked "created" with no recovery path. |
| **Merged state** | VM deployment and cluster creation in one module made safe scale-down ordering impossible to enforce. |
| **Wrong cluster create path** | Used `iris_cli cluster create` via SSH. The current provider uses `POST /v2/clusters` REST API — no SSH needed for creation. |

The active workflow uses `vm_deploy/` + `cluster_init/` (with the custom `dataprotect` provider)
which addresses all of the above. See [`ARCHITECTURE.md`](ARCHITECTURE.md) for the full picture.
