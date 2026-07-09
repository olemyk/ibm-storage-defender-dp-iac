# IBM Storage Defender Data Protect — VMware IaC

Terraform automation for deploying an **IBM Storage Defender Data Protect** cluster on VMware vSphere.
Each node is cloned directly from a vCenter Content Library OVF item, network-configured via OVF
environment injection, and — in clustered mode — the cluster is created automatically via SSH once
all nodes are ready.

> **Tested on** VMware vSphere 8.0 · IBM Storage Defender Data Protect (Cohesity) 7.4.0

---

## Deployment Overview

> For a detailed architecture diagram with phase breakdown see [ARCHITECTURE.md](ARCHITECTURE.md).

```mermaid
flowchart LR
    OVA["OVA\nDownload"] --> LIB["Upload to\nContent Library"]
    LIB --> PRE["Pre-flight\nValidation"]

    PRE --> TF

    subgraph TF["terraform apply"]
        direction TB
        D["Resolve vSphere objects"] --> F["Clone OVA → N VMs\n+ OVF network injection"]
        F --> G["Attach disks\n(clustered only)"]
        G --> H["Wait for boot"]
        H --> I["Poll nodes\niris_cli cluster status"]
        I --> J["iris_cli cluster create\nvia SSH"]
    end

    TF --> CL["IBM Storage Defender\nCluster ready"]
    J -.->|"skipped — ROBO mode"| CL
```

---

## Table of Contents

1. [Prerequisites](#1-prerequisites)
   - [Local tooling](#11-local-tooling)
   - [vCenter infrastructure](#12-vcenter-infrastructure)
   - [Network & services](#13-network--services)
2. [OVA: Download & Upload to vCenter](#2-ova-download--upload-to-vcenter)
   - [Fast download with aria2c](#21-fast-download-with-aria2c)
   - [Upload to a Content Library with govc](#22-upload-to-a-content-library-with-govc)
3. [Pre-Flight Validation](#3-pre-flight-validation)
4. [Deployment](#4-deployment)
   - [Clone and configure variables](#41-clone-and-configure-variables)
   - [Variable reference](#42-variable-reference)
   - [Run Terraform](#43-run-terraform)
5. [Post-Deployment: First Login & Cluster Setup](#5-post-deployment-first-login--cluster-setup)
6. [Troubleshooting](#6-troubleshooting)

---

## 1. Prerequisites

### 1.1 Local tooling

Install all of the following on the machine you run Terraform from:

| Tool | Minimum version | Purpose |
|------|----------------|---------|
| [Terraform](https://developer.hashicorp.com/terraform/downloads) | `>= 1.3` | Infrastructure provisioning |
| [govc](https://github.com/vmware/govmomi/releases) | `>= 0.30` | OVA upload to Content Library; pre-flight checks |
| [aria2c](https://aria2.github.io/) | any | Fast multi-connection OVA download *(optional but recommended)* |
| [sshpass](https://sourceforge.net/projects/sshpass/) | any | Automated SSH cluster-create *(required when `issue_cluster_create_cmd = true`)* |
| `ssh` / `nc` / `dig` | OS-provided | Pre-flight network checks |
| `python3` | `>= 3.6` | OVA spec generation and pre-flight JSON parsing |

**macOS (Homebrew):**
```bash
brew install terraform govc aria2 sshpass
```

**RHEL / Rocky / AlmaLinux:**
```bash
# Terraform
dnf install -y dnf-plugins-core
dnf config-manager --add-repo https://rpm.releases.hashicorp.com/RHEL/hashicorp.repo
dnf install -y terraform

# govc — download the binary directly
curl -Lo /usr/local/bin/govc \
  "https://github.com/vmware/govmomi/releases/latest/download/govc_Linux_x86_64.tar.gz" \
  | tar -xz -C /usr/local/bin govc
chmod +x /usr/local/bin/govc

# aria2 + sshpass
dnf install -y aria2 sshpass
```

**Ubuntu / Debian:**
```bash
# Terraform
apt-get install -y gnupg software-properties-common
wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor \
  -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
  https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | tee /etc/apt/sources.list.d/hashicorp.list
apt-get update && apt-get install -y terraform

# govc
curl -Lo /tmp/govc.tar.gz \
  "https://github.com/vmware/govmomi/releases/latest/download/govc_Linux_x86_64.tar.gz"
tar -xz -C /usr/local/bin -f /tmp/govc.tar.gz govc && chmod +x /usr/local/bin/govc

# aria2 + sshpass
apt-get install -y aria2 sshpass
```

---

### 1.2 vCenter infrastructure

Ensure the following vCenter objects exist and the deploying user has sufficient privileges:

| Object | Notes |
|--------|-------|
| **vCenter user** | Must have: *VirtualMachine.Inventory.Create*, *VirtualMachine.Config.AddExistingDisk*, *ContentLibrary.AddLibraryItem*, *Datastore.AllocateSpace*, *Network.Assign*, *Resource.AssignVMToPool* |
| **Datacenter** | e.g. `DC1` |
| **Compute cluster** | e.g. `Cluster1` |
| **ESXi host** | The target host for OVA placement; must be reachable from Terraform host |
| **Datastore(s)** | **Per node (clustered mode):** 250 GiB boot + 200 GiB metadata + 200 GiB data = **≥ 650 GiB thick-provisioned** |
| **Port group / dvPortGroup** | One for the primary (frontend) network; optionally a second for the backend network |
| **vCenter Content Library** | Local or subscribed; the OVA is uploaded here once and cloned for every node |
| **VM folder** *(optional)* | Terraform creates it automatically when `vm_folder` is set |

> **Promiscuous mode:** IBM Storage Defender Data Protect uses VXLAN-based node discovery.
> If only one node appears during cluster creation, set the frontend port group
> **Security → Promiscuous Mode = Accept** in vCenter.

#### Per-node hardware requirements (production)

| Resource | Requirement |
|----------|------------|
| vCPU | 24 |
| RAM | 64 GiB (65 536 MiB) |
| Boot disk | 250 GiB (thick) |
| Metadata disk | 200 GiB min (independent persistent) — `iris_cli` enforces ≥ 150 GiB |
| Data disk | 200 GiB min (independent persistent) — `iris_cli` enforces ≥ 150 GiB |

For **lab / test** deployments you can reduce vCPU to 8–12 and RAM to 24–32 GiB.
The minimum RAM for `cluster create` to succeed is **60 GiB (61 440 MiB)**.

---

### 1.3 Network & services

Collect the following before starting. You will enter these values into `terraform.tfvars`.

| Item | Example | Notes |
|------|---------|-------|
| **Node IPs** | `10.33.3.30–32` | One static IPv4 per node; must not be in use |
| **Subnet mask** | `255.255.255.0` | |
| **Default gateway** | `10.33.3.1` | Must be reachable from each node |
| **DNS server(s)** | `10.33.3.10` | TCP/53 reachable; forward + reverse entries recommended |
| **NTP server(s)** | `no.pool.ntp.org` | UDP/123 reachable — hard requirement for cluster create |
| **Domain name(s)** | `example.local` | Search domain appended by the cluster |
| **FQDN** *(optional)* | `defender-cluster.example.local` | Derived from cluster name + domain if omitted |
| **VIP(s)** *(optional)* | `10.33.3.35` | Floating cluster endpoint; recommended for production |
| **Apps subnet** | `192.168.0.0/16` | Internal Kubernetes overlay; must not overlap production subnets |

---

## 2. OVA: Download & Upload to vCenter

The OVA is uploaded **once** to a vCenter Content Library. Terraform then clones nodes from
that library item — no OVA upload on every apply, no stuck vCenter tasks.

### 2.1 Fast download with aria2c

`aria2c` downloads the OVA using up to 16 parallel connections, dramatically reducing download
time compared to a single-stream `curl` or `wget`.

```bash
# Replace the URL with the IBM Fix Central link for your release
aria2c \
  --max-connection-per-server=16 \
  --split=16 \
  --min-split-size=50M \
  --file-allocation=none \
  --out=cohesity-esx-cluster-16-7.4.0_xx.ova \
  "https://fixcentral.ibm.com/.../<release>/cohesity-esx-cluster-16-7.4.0_xx.ova"
```

> Verify the SHA256 checksum after download if IBM provides one with the release.

---

### 2.2 Upload to a Content Library with govc

```bash
# 1. Set credentials (use env vars — avoid passwords in shell history)
export GOVC_URL="https://administrator@vsphere.local:YourPassword@vcenter.example.com"
export GOVC_INSECURE=1          # omit if vCenter has a trusted certificate

# 2. Create the Content Library (skip if it already exists)
govc library.create cohesity-ova-library

# 3. Import the OVA — govc uploads and registers it as an OVF item
govc library.import \
  cohesity-ova-library \
  /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova

# 4. Verify the item is present
govc library.ls /cohesity-ova-library/
```

The value you see from `govc library.ls` is what you set as `content_library_item_name` in
`terraform.tfvars`.

---

## 3. Pre-Flight Validation

Before running `terraform apply`, run the included validation script to confirm the vCenter
environment is ready:

```bash
cd defender_dp_vmware_cluster

# Option A — read everything from your terraform.tfvars (recommended)
./cluster_create/scripts/validate_vcenter_environment.sh \
  --tfvars cluster_create/terraform.tfvars

# Option B — explicit flags (useful for CI or when tfvars is not yet written)
./cluster_create/scripts/validate_vcenter_environment.sh \
  --vcenter    vcenter.example.com \
  --user       administrator@vsphere.local \
  --password   "YourPassword" \
  --insecure \
  --datacenter DC1 \
  --cluster    Cluster1 \
  --host       esx01.example.com \
  --datastore  vsanDatastore \
  --frontend-network "VM Network" \
  --content-library  cohesity-ova-library \
  --library-item     "cohesity-esx-cluster-16-7.4.0_xx" \
  --prefix           defender-prod \
  --num-nodes        3 \
  --num-cpus         24 \
  --memory-mb        65536 \
  --node-ips         "10.33.3.30,10.33.3.31,10.33.3.32" \
  --gateway          10.33.3.1 \
  --dns-servers      "10.33.3.10" \
  --ntp-servers      "no.pool.ntp.org" \
  --domain-names     example.local

# Option C — after VMs are booted, verify SSH and iris_cli readiness
./cluster_create/scripts/validate_vcenter_environment.sh \
  --tfvars cluster_create/terraform.tfvars \
  --ssh-check
```

The script checks 16 categories and exits `1` if any **FAIL** is found:

| # | Category |
|---|----------|
| 1 | Tool dependencies (`govc`, `ssh`, `nc`, `dig`) |
| 2 | vCenter connectivity and credential auth |
| 3 | Datacenter, cluster, host, datastores, networks, VM folder |
| 4 | Datastore free space ≥ required per-node × num_nodes |
| 5 | ESXi host free RAM ≥ memory_mb × num_nodes |
| 6 | Cluster free vCPU capacity |
| 7 | Content Library exists and OVA item is present |
| 8 | No VM name conflicts (`<prefix>-node-NN`) |
| 9 | Node IPs not in use (ping) |
| 10 | Gateway reachable (ping) |
| 11 | DNS TCP/53 reachable + test resolution |
| 12 | Reverse DNS PTR records (advisory) |
| 13 | NTP UDP/123 reachable (hard requirement for cluster create) |
| 14 | vCenter hostname resolves from this machine |
| 15 | SSH/22 + iris_cli ready *(optional, `--ssh-check`)* |
| 16 | Port group promiscuous mode advisory |

---

## 4. Deployment

### 4.1 Clone and configure variables

```bash
cd defender_dp_vmware_cluster/cluster_create

# Copy the example variables file
cp example.tfvars terraform.tfvars

# Edit with your values
vi terraform.tfvars
```

### 4.2 Variable reference

#### vCenter connection

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `vsphere_server` | ✅ | — | Hostname or IP of vCenter |
| `vsphere_user` | ✅ | — | vCenter username |
| `vsphere_password` | ✅ | — | Set via `TF_VAR_vsphere_password` env var |
| `vsphere_allow_unverified_ssl` | | `false` | Set `true` for self-signed certificates |

#### VMware placement

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `datacenter` | ✅ | — | vSphere datacenter name |
| `cluster_compute_resource` | ✅ | — | Compute cluster name |
| `resource_pool` | | `""` | Leave empty to use the cluster root pool |
| `datastore` | ✅ | — | List of datastore names; applied round-robin across nodes |
| `host_system` | ✅ | — | ESXi host FQDN or IP |
| `vm_folder` | | `""` | VM folder path (e.g. `IBM-Storage-Defender`); **created automatically** if non-empty |

#### Content Library

| Variable | Required | Description |
|----------|----------|-------------|
| `content_library_name` | ✅ | Name of the Content Library holding the OVA |
| `content_library_item_name` | ✅ | Name of the OVF item in the library |

#### VM hardware

| Variable | Default | Description |
|----------|---------|-------------|
| `num_cpus` | `24` | vCPUs per node |
| `memory_mb` | `64000` | RAM in MiB per node (min 61 440 for cluster create) |

#### Deployment mode

| Variable | Required | Description |
|----------|----------|-------------|
| `deployment_mode` | ✅ | `"clustered"` — standard HA cluster; `"robo"` — ROBO access node |

#### Node definitions

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `resource_name_prefix` | ✅ | — | VM name prefix, e.g. `defender-prod` → `defender-prod-node-01` |
| `num_nodes` | | `3` | Number of nodes (1, 3, or 4 for clustered; 1+ for ROBO) |
| `node_ips` | ✅ | — | Static IPv4 list, one per node |
| `subnet_mask` | ✅ | — | e.g. `255.255.255.0` |
| `gateway` | ✅ | — | Default gateway for all nodes |

#### Secondary (backend) network *(optional)*

| Variable | Default | Description |
|----------|---------|-------------|
| `enable_secondary_network` | `false` | Attach a second NIC to every node |
| `secondary_network` | `""` | Port group name |
| `secondary_node_ips` | `[]` | One IP per node |
| `secondary_subnet_mask` | `""` | |
| `secondary_gateway` | `""` | |

#### Extra disks *(clustered mode only)*

| Variable | Default | Description |
|----------|---------|-------------|
| `metadata_disk_size_gb` | `200` | GiB per metadata disk per node — `iris_cli` enforces ≥ 150 GiB |
| `data_disk_size_gb` | `200` | GiB per data disk per node — `iris_cli` enforces ≥ 150 GiB |

#### Cluster create

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `cluster_name` | ✅ | — | Cluster display name |
| `cluster_fqdn` | | `""` | FQDN for the cluster; derived automatically if empty |
| `cluster_vips` | | `[]` | List of Virtual IPs, e.g. `["10.33.3.35"]` |
| `dns_server_ips` | ✅ | — | Comma-separated DNS IPs |
| `ntp_servers` | ✅ | — | Comma-separated NTP hosts |
| `domain_names` | ✅ | — | Comma-separated search domains |
| `apps_subnet` | | `192.168.0.0` | Kubernetes overlay base address |
| `apps_subnet_mask` | | `255.255.0.0` | Kubernetes overlay mask |
| `enable_encryption` | | `false` | Enable FIPS 140-3 software encryption |
| `encryption_rotation_days` | | `90` | Key rotation interval (days); active only when encryption is enabled |
| `issue_cluster_create_cmd` | | `true` | `true` = Terraform SSHes in and creates the cluster automatically |
| `post_boot_wait` | | `600` | Seconds to wait after power-on before polling node readiness |

### 4.3 Run Terraform

```bash
cd defender_dp_vmware_cluster/cluster_create

# Store your vCenter password in an env var — never hardcode it in tfvars
export TF_VAR_vsphere_password="YourPassword"

# Initialise providers
terraform init

# Review the execution plan
terraform plan -var-file=terraform.tfvars

# Deploy
terraform apply -var-file=terraform.tfvars
```

A 3-node clustered deployment typically takes **15–25 minutes** end-to-end:

| Phase | Time |
|-------|------|
| VM cloning from Content Library (×3) | 3–8 min |
| VM first boot (`post_boot_wait`) | 10 min (default) |
| Node readiness polling | 1–5 min |
| `cluster create` via SSH | 1–2 min |

After `apply` completes, Terraform prints:

```
Outputs:

node_ips                = ["10.33.3.30", "10.33.3.31", "10.33.3.32"]
deployment_mode         = "clustered"
cluster_create_command  = "iris_cli ... cluster create name=defender-cluster ..."
next_steps              = <<EOT
  ...
  1. Open a Chrome or Firefox browser and navigate to:
       https://10.33.3.30
  2. Log in with: Username: admin  Password: admin
  ...
EOT
```

---

## 5. Post-Deployment: First Login & Cluster Setup

1. **Wait ~5 minutes** after `terraform apply` completes. Cluster services initialise in the
   background — the login page will not be available immediately.

2. **Open Chrome or Firefox** and navigate to the first node IP shown in the `next_steps` output:
   ```
   https://<first-node-ip>
   ```
   Accept the self-signed certificate warning if prompted.

   > **⚠ Microsoft Edge** is known to have issues with the Cohesity login page.
   > Use **Chrome or Firefox** if the login page does not render correctly.

3. **Log in** with the default System Admin credentials:
   | Field | Value |
   |-------|-------|
   | Username | `admin` |
   | Password | `admin` |

4. **Complete the cluster wizard** — only needed when `issue_cluster_create_cmd = false` or when
   you want to verify the automated result:
   - Confirm cluster name, domain, DNS, NTP, gateway, and subnet
   - Add VIP addresses if not already set via Terraform
   - Review *Failures Tolerated* (automatically set to `1` for 3+ nodes)
   - Enable *Software Encryption* with a key rotation period if required

5. **Change the default `admin` password immediately** after first login.

---

## 6. Troubleshooting

### Only one node appears during cluster creation

The frontend port group has promiscuous mode disabled. IBM Storage Defender Data Protect requires
promiscuous mode for VXLAN node discovery.

**Fix in vCenter:**
> Networking → Select your DSwitch → Port Group → Edit Settings → Security → **Promiscuous Mode = Accept**

---

### Node IPs already in use

A stale ARP entry or live VM is holding one of the planned IPs. The pre-flight script detects this.

```bash
# Find which device owns the IP
ping -c 3 10.33.3.30
arp -n 10.33.3.30

# Choose a different IP range, or decommission the conflicting host
```

---

### NTP servers unreachable — cluster create fails

`cluster create` performs a hard NTP reachability check. If any NTP host is unreachable from the
cluster network the command fails immediately.

```bash
# Test from the Terraform machine
nc -z -u -w 3 pool.ntp.org 123 && echo "OK" || echo "FAIL"

# If blocked, use NTP servers inside your network perimeter
```

Update `terraform.tfvars`:
```hcl
ntp_servers = "10.33.3.10,10.33.3.11"
```

---

### iris_cli cluster create returns "connection refused"

The `iris` service is still initialising even though `cluster status` returned "not part of a cluster".
Terraform automatically retries up to 40 times (every 15 s = ~10 min). If it still fails:

```bash
# SSH to the first node manually
sshpass -p 'Cohe$1ty' ssh -o StrictHostKeyChecking=no cohesity@10.33.3.30

# Check iris service status
iris_cli --username=admin --password=admin cluster status

# Re-run the cluster create command from the terraform output
iris_cli ... cluster create name=... node-ips=...
```

---

### Datastore space insufficient

Check free space per datastore and either add capacity or spread nodes across multiple datastores:

```hcl
# One datastore per node
datastore = ["ds-node01", "ds-node02", "ds-node03"]
```

For lab use, reduce disk sizes in `terraform.tfvars`:
```hcl
metadata_disk_size_gb = 150  # minimum enforced by iris_cli cluster create
data_disk_size_gb     = 150  # minimum enforced by iris_cli cluster create
```

---

### Host memory insufficient

Minimum RAM for `cluster create` to succeed: **60 GiB = 61 440 MiB**

```hcl
memory_mb = 61440   # minimum for cluster create
```

---

### Content Library item not found

The OVA must be uploaded before Terraform runs. Verify with:

```bash
export GOVC_URL="https://administrator@vsphere.local:Password@vcenter.example.com"
export GOVC_INSECURE=1
govc library.ls /cohesity-ova-library/
```

If the item is missing, re-upload it:
```bash
govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
```

---

### Terraform state is inconsistent after a failed apply

```bash
# Refresh state without re-applying
terraform refresh -var-file=terraform.tfvars

# Destroy and re-apply if VMs are in an unknown state
terraform destroy -var-file=terraform.tfvars
terraform apply  -var-file=terraform.tfvars
```

---

### Viewing the exact cluster create command without running it

Set `issue_cluster_create_cmd = false` in `terraform.tfvars` before applying.
Terraform will print the full `iris_cli cluster create ...` command in the
`cluster_create_command` output so you can inspect and run it manually from any node.
