################################################################################
# vCenter Connection Variables
################################################################################

variable "vsphere_server" {
  description = "Hostname or IP address of the vCenter Server."
  type        = string
}

variable "vsphere_user" {
  description = "vCenter username with privileges to deploy OVAs and create/modify VMs."
  type        = string
}

variable "vsphere_password" {
  description = "Password for the vCenter user. Set via TF_VAR_vsphere_password env var."
  type        = string
  sensitive   = true
}

variable "vsphere_allow_unverified_ssl" {
  description = "Set to true to allow unverified TLS certificates for the vCenter connection."
  type        = bool
  default     = false
}

variable "dataprotect_allow_unverified_ssl" {
  description = "(cluster_init only) Allow unverified TLS certificates for the Cohesity cluster REST API."
  type        = bool
  default     = true
}

################################################################################
# VMware Placement Variables
################################################################################

variable "datacenter" {
  description = "Name of the vSphere datacenter where VMs will be deployed."
  type        = string
}

variable "cluster_compute_resource" {
  description = "Name of the vSphere cluster (compute resource) where VMs will be placed."
  type        = string
}

variable "resource_pool" {
  description = <<EOT
Name of the vSphere resource pool within the cluster.
Leave empty ("") to use the root resource pool of the cluster.
EOT
  type        = string
  default     = ""
}

variable "datastore" {
  description = <<EOT
One or more vSphere datastore names. The list is applied round-robin across
nodes, so any list length from 1 up to num_nodes is valid:

  1 entry  — all nodes share the same datastore:
    datastore = ["ds-a"]

  4 entries with 4 nodes — each node gets its own datastore:
    datastore = ["ds-a", "ds-b", "ds-c", "ds-d"]

Assignment is by index modulo list length, in the same order as node_ips.
Each VM's vmx, boot disk, and extra disks all land on that node's datastore.
EOT
  type        = list(string)

  validation {
    condition     = length(var.datastore) >= 1 && length(var.datastore) <= var.num_nodes
    error_message = "datastore must have between 1 and num_nodes entries (got ${length(var.datastore)} for num_nodes=${var.num_nodes})."
  }
}

variable "host_system" {
  description = "Name of the ESXi host used for OVA deployment (FQDN or IP)."
  type        = string
}

variable "vm_folder" {
  description = <<EOT
(Optional) vSphere VM folder path relative to the datacenter root.
Terraform creates the folder automatically when non-empty.
Leave empty ("") to place VMs at the datacenter root.
EOT
  type        = string
  default     = ""
}

################################################################################
# Content Library Variables
################################################################################

variable "content_library_name" {
  description = <<EOT
Name of the vCenter Content Library that contains the Cohesity OVA/OVF item.
Upload the OVA once with govc (see README), then set this to that library name.
Example: "cohesity-ova-library"
EOT
  type        = string
}

variable "content_library_item_name" {
  description = <<EOT
Name of the Content Library item for CLUSTERED mode OVA (3-node editions).
IBM Passport Advantage part M12KPEN / M12KNEN:
  "cohesity-esx-cluster-16-7.4_release-20260326_e7bbc9e1"   (16 TB Large)
  "cohesity-esx-cluster-7.4_release-20260326_e7bbc9e1"      (8 TB Small)
Used when deployment_mode = "clustered".
EOT
  type        = string
  default     = ""
}

variable "robo_content_library_item_name" {
  description = <<EOT
Name of the Content Library item for the ROBO single-node Virtual Edition OVA.
IBM Passport Advantage part M12KLEN:
  "cohesity-esx-7.4_release-20260326_e7bbc9e1"
This is a DIFFERENT OVA from the clustered edition. The ROBO OVA registers
itself in the internal free-node cache as a ROBO-capable node, which is required
for POST /v2/clusters to route correctly to virtual_robo_create.
Used when deployment_mode = "robo". Leave empty to fall back to content_library_item_name.
EOT
  type        = string
  default     = ""
}

################################################################################
# VM Hardware Variables
################################################################################

variable "num_cpus" {
  description = <<EOT
Number of vCPUs per node VM.
Edition minimums: 4 vCPU (8 TB Small), 8 vCPU (16 TB Large).
Recommended production default: 24. Safe to reduce for lab use.
EOT
  type        = number
  default     = 24
}

variable "memory_mb" {
  description = <<EOT
RAM in MiB per node VM.
Edition minimums: 32 GiB / 32768 MiB (8 TB Small), 64 GiB / 65536 MiB (16 TB Large).
Recommended production default: 64000 MiB.
EOT
  type        = number
  default     = 64000
}

################################################################################
# Deployment Mode
################################################################################

variable "deployment_mode" {
  description = <<EOT
"clustered" — multi-node HA Virtual Edition cluster. Metadata + data disks attached.
"robo"      — single-node Virtual Edition (ROBO) cluster. Same disk layout as clustered.
EOT
  type        = string

  validation {
    condition     = contains(["clustered", "robo"], var.deployment_mode)
    error_message = "deployment_mode must be either \"clustered\" or \"robo\"."
  }
}

################################################################################
# Node Definition Variables
################################################################################

variable "resource_name_prefix" {
  description = <<EOT
Prefix for all VM names. e.g. "defender-prod" → "defender-prod-node-01".
Must be 1-30 chars, start with a lowercase letter, contain only lowercase
letters, numbers, and hyphens, and not end with a hyphen.
EOT
  type        = string

  validation {
    condition = (
      length(var.resource_name_prefix) >= 1 &&
      length(var.resource_name_prefix) <= 30 &&
      can(regex("^[a-z]([a-z0-9-]*[a-z0-9])?$", var.resource_name_prefix))
    )
    error_message = "resource_name_prefix must be 1-30 chars, start with a lowercase letter, contain only lowercase letters, numbers, and hyphens, and not end with a hyphen."
  }
}

variable "num_nodes" {
  description = <<EOT
Number of node VMs to deploy.
Clustered mode: 1, 3, or 4 nodes. ROBO mode: 1 or more access nodes.
EOT
  type        = number
  default     = 3
}

variable "node_ips" {
  description = <<EOT
List of static IPv4 addresses, one per node (same order as node index).
Must have exactly num_nodes entries.
Example: ["192.168.10.11", "192.168.10.12", "192.168.10.13"]
EOT
  type        = list(string)

  validation {
    condition     = length(var.node_ips) == var.num_nodes
    error_message = "node_ips must have exactly num_nodes (${var.num_nodes}) entries."
  }
}

variable "subnet_mask" {
  description = "IPv4 subnet mask for the primary (frontend) network. Example: \"255.255.255.0\""
  type        = string
}

variable "gateway" {
  description = "IPv4 default gateway for the primary (frontend) network. Example: \"192.168.10.1\""
  type        = string
}

################################################################################
# Network Variables
################################################################################

variable "frontend_network" {
  description = "Name of the vSphere port group to use as the primary (frontend) network."
  type        = string
}

variable "enable_secondary_network" {
  description = "Set to true to attach a secondary (backend) NIC to every node."
  type        = bool
  default     = false
}

variable "secondary_network" {
  description = "(Optional) Port group name for the secondary network. Required when enable_secondary_network = true."
  type        = string
  default     = ""
}

variable "secondary_node_ips" {
  description = <<EOT
(Optional) Static IPv4 addresses for the secondary NIC, one per node.
Required when enable_secondary_network = true.
EOT
  type        = list(string)
  default     = []

  validation {
    condition     = !var.enable_secondary_network || length(var.secondary_node_ips) == var.num_nodes
    error_message = "secondary_node_ips must have exactly num_nodes (${var.num_nodes}) entries when enable_secondary_network is true."
  }
}

variable "secondary_subnet_mask" {
  description = "(Optional) Subnet mask for the secondary network. Required when enable_secondary_network = true."
  type        = string
  default     = ""
}

variable "secondary_gateway" {
  description = "(Optional) Default gateway for the secondary network. Required when enable_secondary_network = true."
  type        = string
  default     = ""
}

################################################################################
# Extra Disk Variables (clustered mode only)
################################################################################

variable "boot_disk_size_gb" {
  description = <<EOT
Size in GiB for the boot disk (disk0) on every node VM.
The Cohesity OVA ships with a 250 GiB boot disk; increase this value only if
a newer OVA version requires more space.
EOT
  type    = number
  default = 250

  validation {
    condition     = var.boot_disk_size_gb >= 100
    error_message = "boot_disk_size_gb must be at least 100 GiB."
  }
}

variable "metadata_disk_count" {
  description = <<EOT
Number of metadata disks to attach per clustered node. Ignored in robo mode.

From the IBM Data Protect 7.4 User Guide, Chapter 31 (Virtual Edition):
  8TB  (Small): max 2 metadata disks per node, max total 1 TB
  16TB (Large): max 4 metadata disks per node, max total 2 TB

IMPORTANT — disks attached here are NOT automatically assimilated as metadata.
The OVA firstboot script assimilates only the FIRST independent-persistent disk
it finds as metadata (PCIeSSD tier). Any additional metadata disks must be
manually assimilated via iris_cli after cluster creation:
  iris_cli admin> disk assimilate disk-paths=<path> node-id=<id> is-metadata=true

Recommendation: set to 1 for initial deployment. Add more after cluster is up
using the iris_cli procedure described in the User Guide Ch.31.

All metadata disks share SCSI controller 1: SCSI(1:0), SCSI(1:1), …
EOT
  type    = number
  default = 1

  validation {
    condition     = var.metadata_disk_count >= 1 && var.metadata_disk_count <= 4
    error_message = "metadata_disk_count must be between 1 and 4 (16TB VE max; 8TB VE max is 2)."
  }
}

variable "metadata_disk_size_gb" {
  description = <<EOT
Size in GiB for each metadata disk.
Official minimum: 256 GiB (preferred: 512 GiB) — User Guide Ch.31.
Maximum per disk: 1024 GiB (1 TB).
Metadata disk must be SMALLER than data disk (ratio enforcement: data/metadata <= 16 preferred, <= 20 max).
EOT
  type        = number
  default     = 256

  validation {
    condition     = var.metadata_disk_size_gb >= 150 && var.metadata_disk_size_gb <= 1024
    error_message = "metadata_disk_size_gb must be 150–1024 GiB (official minimum 256 GiB, maximum 1 TB)."
  }
}

variable "data_disk_count" {
  description = <<EOT
Number of data disks to attach per clustered node. Ignored in robo mode.

From the IBM Data Protect 7.4 User Guide, Chapter 31 (Virtual Edition):
  8TB  (Small): max 8 data disks per node, max total  8 TB
  16TB (Large): max 8 data disks per node, max total 16 TB

All data disks share SCSI controller 2: SCSI(2:0), SCSI(2:1), …
EOT
  type    = number
  default = 1

  validation {
    condition     = var.data_disk_count >= 1 && var.data_disk_count <= 8
    error_message = "data_disk_count must be between 1 and 8 (VE max per node, both editions)."
  }
}

variable "data_disk_size_gb" {
  description = <<EOT
Size in GiB for each data disk.
Official minimum: 512 GiB (preferred: 1024 GiB / 1 TiB) — User Guide Ch.31.
Maximum per disk: 8192 GiB (8 TB).
Data disk must be LARGER than metadata disk (ratio: data/metadata <= 16 preferred, <= 20 max).
EOT
  type        = number
  default     = 512

  validation {
    condition     = var.data_disk_size_gb >= 150 && var.data_disk_size_gb <= 8192
    error_message = "data_disk_size_gb must be 150–8192 GiB (official minimum 512 GiB, maximum 8 TB)."
  }
}

################################################################################
# Pass-through Variables (cluster_init only — declared here to suppress
# "undeclared variable" warnings when using the shared terraform.tfvars)
#
# CONTRACT: Any variable added to cluster_init/variables.tf that is NOT in
# this pass-through block, or vice versa, will cause Terraform to emit
# "Values for undeclared variables" warnings when running with the shared
# terraform.tfvars. Run `terraform validate` in both module directories after
# adding new variables to either module to catch drift early.
################################################################################

variable "cluster_name" {
  description = "(cluster_init only) Name of the Cohesity cluster."
  type        = string
  default     = ""
}

variable "hostname" {
  description = "(cluster_init only) VIP hostname / first node IP for cluster creation."
  type        = string
  default     = ""
}

variable "dns_server_ips" {
  description = "(cluster_init only) Comma-separated DNS server IPs."
  type        = string
  default     = ""
}

variable "ntp_servers" {
  description = "(cluster_init only) Comma-separated NTP server hostnames or IPs."
  type        = string
  default     = ""
}

variable "domain_names" {
  description = "(cluster_init only) Comma-separated search domain(s)."
  type        = string
  default     = ""
}

variable "apps_subnet" {
  description = "(cluster_init only) Base address for the internal Kubernetes overlay network."
  type        = string
  default     = ""
}

variable "apps_subnet_mask" {
  description = "(cluster_init only) Subnet mask for the internal Kubernetes overlay network."
  type        = string
  default     = ""
}

variable "admin_password" {
  description = "(cluster_init only) Admin password. Pass-through to suppress undeclared-variable warning when using shared terraform.tfvars."
  type        = string
  sensitive   = true
  default     = ""
}

variable "cluster_vips" {
  description = "(cluster_init only) Optional cluster VIP addresses. Pass-through to suppress undeclared-variable warning when using shared terraform.tfvars."
  type        = list(string)
  default     = []
}

variable "metadata_fault_tolerance" {
  description = "(cluster_init only) Metadata fault tolerance. Pass-through to suppress undeclared-variable warning when using shared terraform.tfvars."
  type        = number
  default     = -1
}

variable "intf_group1_vips" {
  description = "(cluster_init only) VIP config for intf_group1. Pass-through to suppress undeclared-variable warning."
  type = object({
    ips     = list(string)
    subnet  = string
    fqdn    = string
    gateway = string
    dns_delegation_zones = optional(list(object({
      name                   = string
      dns_zone_vips          = optional(list(string), [])
      dns_zone_resolved_vips = optional(list(string), [])
    })), [])
  })
  default = { ips = [], subnet = "", fqdn = "", gateway = "", dns_delegation_zones = [] }
}

variable "intf_group2_vips" {
  description = "(cluster_init only) VIP config for intf_group2. Pass-through to suppress undeclared-variable warning."
  type = object({
    ips     = list(string)
    subnet  = string
    fqdn    = string
    gateway = string
    dns_delegation_zones = optional(list(object({
      name                   = string
      dns_zone_vips          = optional(list(string), [])
      dns_zone_resolved_vips = optional(list(string), [])
    })), [])
  })
  default = { ips = [], subnet = "", fqdn = "", gateway = "", dns_delegation_zones = [] }
}

variable "static_routes" {
  description = "(cluster_init only) Static routes to configure on the cluster. Pass-through to suppress undeclared-variable warning when using shared terraform.tfvars."
  type = list(object({
    interface_group     = string
    destination_network = string
    next_hop            = string
    description         = optional(string, "")
  }))
  default = []
}
