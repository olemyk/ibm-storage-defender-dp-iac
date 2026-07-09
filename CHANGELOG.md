# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

---

## [1.0.0] — 2025-07-10

> **Note:** `metadata_disk_size_gb` default raised from 32 GiB to 200 GiB.
> `iris_cli cluster create` enforces a minimum of 150 GiB for the SSD/metadata disk.
> A `validation` block now rejects values below 150 GiB at `terraform plan` time.

Initial public release of the IBM Storage Defender Data Protect VMware IaC project.

### Tested on

| Component | Version |
|-----------|---------|
| VMware vSphere | 8.0 |
| IBM Storage Defender Data Protect (Cohesity) | 7.4.0 |
| Terraform | ≥ 1.3 |
| VMware vSphere Terraform Provider | 2.16.1 |

### Added

#### Terraform module — `defender_dp_vmware_cluster/cluster_create/`

- **OVF/OVA deployment from vCenter Content Library** — VMs are cloned directly
  from a Content Library item via `vsphere_virtual_machine` (`ovf_deploy` block),
  eliminating the need to run `govc` for every node.
- **OVF environment injection** — per-node network settings (IP, netmask, gateway)
  are injected via `guestinfo.ovfEnv` so the Data Protect firstboot script
  configures networking correctly when deploying from a library clone.
- **Deployment modes** — `clustered` (1-, 3-, 4-node and scale-up) and `robo`
  (one or more ROBO access nodes) are selectable via a single `deployment_mode`
  variable.
- **Automated cluster creation** — when `issue_cluster_create_cmd = true`
  (default), Terraform waits for node readiness and issues the `iris_cli cluster
  create` command over SSH using `sshpass`. Falls back to printing the full manual
  command when disabled.
- **Round-robin datastore assignment** — the `datastore` variable accepts 1 to
  `num_nodes` entries; nodes are assigned to datastores by index modulo list
  length, supporting shared, split, and per-node datastore layouts.
- **Optional VM folder** — `vm_folder` variable causes Terraform to create the
  folder via `vsphere_folder` and place all node VMs inside it.
- **Optional secondary (backend) network** — `enable_secondary_network` attaches
  a second NIC to every node and injects secondary IP settings via OVF environment.
- **Extra disks (clustered mode)** — each clustered node gets one metadata disk
  (default 200 GiB, SCSI unit 15+) and one data disk (default 200 GiB, SCSI
  unit 30+), placed on a separate SCSI controller from the OVA boot disk.
  ROBO nodes receive no extra disks.
- **Resource name prefix validation** — `resource_name_prefix` is validated to
  be 1–30 characters, lowercase alphanumeric + hyphens, start with a letter, and
  not end with a hyphen.
- **Encryption support** — optional software encryption (`enable_encryption`) with
  configurable key rotation period (`encryption_rotation_days`).
- **VIP support** — optional `cluster_vips` list passed to `iris_cli cluster
  create`.
- **Provider pinning** — `vmware/vsphere ~> 2.12` and `hashicorp/null ~> 3.2`
  pinned in `versions.tf`; Terraform `>= 1.3` required.

#### Scripts

- **`cluster_create/scripts/govc_import_ova.sh`** — idempotent per-node OVA
  import helper driven by environment variables from a Terraform `null_resource`
  local-exec block. Skips reimport if the VM already exists.
- **`cluster_create/scripts/validate_vcenter_environment.sh`** — pre-flight
  validation script (16 checks: tool dependencies, vCenter auth, datacenter /
  cluster / host / datastore / network / folder existence, datastore space,
  host memory, vCPU capacity, Content Library item, VM name conflicts, node IP
  availability, gateway, DNS, reverse DNS, NTP, vSwitch promiscuous mode, and
  optional post-boot SSH / `iris_cli` readiness check).

#### Configuration

- **`cluster_create/example.tfvars`** — annotated variable reference file covering
  all inputs for both clustered and ROBO deployments.

#### Documentation

- **`README.md`** — full deployment guide covering prerequisites, OVA download
  with `aria2c`, Content Library upload with `govc`, pre-flight validation,
  variable reference, Terraform run instructions, post-deployment first-login
  steps, and a troubleshooting section with 9 common failure scenarios.
- **`cluster_create/scripts/PREFLIGHT.md`** — standalone reference for the
  validation script, listing all 16 checks, usage options (auto-parse tfvars,
  explicit flags, override individual values, SSH check), exit codes, and
  expected output examples.
- **`vmware-data-protect-plan.md`** — internal design plan documenting the
  architecture decisions, scope, and implementation approach.

---

[1.0.0]: https://github.com/IBM/ibm-storage-defender-vm-iac/releases/tag/v1.0.0
