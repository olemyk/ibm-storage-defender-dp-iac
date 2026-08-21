################################################################################
# Node / Network Variables
################################################################################

variable "node_ips" {
  description = <<EOT
List of static IPv4 addresses of all deployed nodes, in node order.
Must match the node_ips used in vm_deploy exactly.
EOT
  type = list(string)
}

variable "num_nodes" {
  description = "Number of nodes. Must match num_nodes in vm_deploy and the length of node_ips."
  type        = number
  default     = 3

  validation {
    condition     = var.num_nodes == length(var.node_ips)
    error_message = "num_nodes (${var.num_nodes}) must equal the number of entries in node_ips (${length(var.node_ips)})."
  }
}

variable "subnet_mask" {
  description = "IPv4 subnet mask for the cluster network. Example: \"255.255.255.0\""
  type        = string
}

variable "gateway" {
  description = "IPv4 default gateway for the cluster network. Example: \"10.33.3.1\""
  type        = string
}

################################################################################
# Authentication Variables
#
# admin_password — Cohesity REST API admin user.
# support_password — SSH 'support' user for node addition (scale-up only).
#   Node removal uses REST and does NOT need support_password.
#   Both are sensitive — set via TF_VAR_ environment variables.
################################################################################

variable "admin_password" {
  description = <<EOT
Password for the 'admin' REST API user.
For a fresh cluster this is "admin" (factory default). After cluster creation
Cohesity forces a mandatory password change in the UI. Once changed, update
this value and run: terraform refresh
Set via: export TF_VAR_admin_password="YourNewPassword"
EOT
  type      = string
  sensitive = true
  default   = "admin"
}

variable "support_password" {
  description = <<EOT
SSH password for the 'support' user after cluster formation.
Used only for iris_cli cluster add-nodes during scale-up.
SSH must be enabled on the cluster first (Cohesity UI → Admin → Security → SSH Settings).
Node removal uses REST and does not require this field.
Set via TF_VAR_support_password. Minimum 14 characters.
EOT
  type      = string
  sensitive = true
  default   = ""
}

################################################################################
# Cluster Identity Variables
################################################################################

variable "cluster_name" {
  description = "Name to assign to the Cohesity cluster."
  type        = string
}

variable "hostname" {
  description = <<EOT
Hostname for the cluster virtual IPs (vipHostName in networkConfig).
Typically the VIP hostname or the first node IP when no VIP is set initially.
EOT
  type = string
}

variable "dns_server_ips" {
  description = "Comma-separated DNS server IPs. Example: \"10.33.3.10,10.33.3.11\""
  type        = string
}

variable "ntp_servers" {
  description = "Comma-separated NTP server hostnames or IPs."
  type        = string
}

variable "domain_names" {
  description = "Comma-separated search domain(s). Example: \"example.local\""
  type        = string
  default     = ""
}

variable "apps_subnet" {
  description = "Base address for the internal Kubernetes overlay network."
  type        = string
  default     = ""
}

variable "apps_subnet_mask" {
  description = "Subnet mask for the internal Kubernetes overlay network."
  type        = string
  default     = ""
}

variable "cluster_vips" {
  description = <<EOT
(Optional) List of Virtual IP addresses for the cluster.
Set at creation time via POST /v2/clusters networkConfig.vips.
Example: ["10.33.3.35"]
EOT
  type    = list(string)
  default = []
}

# VIP configuration per interface group.
# Each variable controls the native (untagged) VLAN VIPs for the corresponding
# interface group resource in node_networking.tf via POST/PUT /network/vlans.
#
# intf_group1_vips → intf_group1 (primary NIC / bond0 / dport-vlan3)
# intf_group2_vips → intf_group2 (secondary NIC / bond1 / dport-vlan7)
#
# Leave as the default empty object to skip VIP assignment for that group.
# When ips is non-empty the provider will create or update the VLAN entry.

variable "intf_group1_vips" {
  description = <<EOT
(Optional) VIP configuration for intf_group1 (primary interface group / bond0).
Creates or updates the native VLAN entry (vlanInterfaceGroupName = "intf_group1.0").
  ips                  — list of VIP IP addresses, e.g. ["10.33.3.35"]
  subnet               — CIDR subnet, e.g. "10.33.3.0/24"
  fqdn                 — FQDN (must be resolvable in DNS), e.g. "cluster.example.local"
  gateway              — subnet gateway, e.g. "10.33.3.1"
  dns_delegation_zones — optional inbound DNS zones (see Inbound DNS in the UI)
Leave ips = [] (default) to skip VIP assignment for intf_group1.
EOT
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
  default = {
    ips                  = []
    subnet               = ""
    fqdn                 = ""
    gateway              = ""
    dns_delegation_zones = []
  }
}

variable "intf_group2_vips" {
  description = <<EOT
(Optional) VIP configuration for intf_group2 (secondary interface group / bond1).
Creates or updates the native VLAN entry (vlanInterfaceGroupName = "intf_group2.0").
  ips                  — list of VIP IP addresses, e.g. ["10.33.7.135"]
  subnet               — CIDR subnet, e.g. "10.33.7.0/24"
  fqdn                 — FQDN (must be resolvable in DNS)
  gateway              — subnet gateway, e.g. "10.33.7.1"
  dns_delegation_zones — optional inbound DNS zones (see Inbound DNS in the UI)
Leave ips = [] (default) to skip VIP assignment for intf_group2.
EOT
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
  default = {
    ips                  = []
    subnet               = ""
    fqdn                 = ""
    gateway              = ""
    dns_delegation_zones = []
  }
}

variable "metadata_fault_tolerance" {
  description = <<EOT
Metadata fault tolerance for the cluster.
-1 = auto (API chooses based on node count — recommended).
 0 = single-node tolerance (1-node clusters only).
 1 = tolerate 1 node failure (requires 3+ nodes).
EOT
  type    = number
  default = -1

  validation {
    condition     = var.metadata_fault_tolerance >= -1
    error_message = "metadata_fault_tolerance must be -1 (auto) or a non-negative integer."
  }
}

variable "enable_encryption" {
  description = <<EOT
Enable FIPS 140-3 compliant software encryption on the cluster.
Warning: irreversible once enabled.
EOT
  type    = bool
  default = false
}

variable "encryption_rotation_days" {
  description = "Key rotation interval in days. Only active when enable_encryption = true."
  type        = number
  default     = 90

  validation {
    condition     = var.encryption_rotation_days >= 1
    error_message = "encryption_rotation_days must be a positive integer."
  }
}

################################################################################
# Pass-through Variables (vm_deploy only — declared here to suppress
# "undeclared variable" warnings when using the shared terraform.tfvars)
#
# CONTRACT: Any variable added to vm_deploy/variables.tf that is NOT in this
# pass-through block, or vice versa, will cause Terraform to emit "Values for
# undeclared variables" warnings when running with the shared terraform.tfvars.
# Run `terraform validate` in both module directories after adding new variables
# to either module to catch drift early.
################################################################################

variable "vsphere_server" {
  description = "(vm_deploy only) Hostname or IP of the vCenter Server."
  type        = string
  default     = ""
}

variable "vsphere_user" {
  description = "(vm_deploy only) vCenter username."
  type        = string
  default     = ""
}

variable "vsphere_password" {
  description = "(vm_deploy only) vCenter password."
  type        = string
  sensitive   = true
  default     = ""
}

variable "dataprotect_allow_unverified_ssl" {
  description = <<EOT
Allow unverified TLS certificates when connecting to the Cohesity cluster REST API.
Set to true for lab environments and ROBO clusters that use self-signed certificates.
Set to false (default) for production clusters with CA-signed certificates.
EOT
  type    = bool
  default = false
}

variable "vsphere_allow_unverified_ssl" {
  description = "(vm_deploy only) Allow unverified TLS certificates for vCenter."
  type        = bool
  default     = false
}

variable "datacenter" {
  description = "(vm_deploy only) vSphere datacenter name."
  type        = string
  default     = ""
}

variable "cluster_compute_resource" {
  description = "(vm_deploy only) vSphere cluster compute resource name."
  type        = string
  default     = ""
}

variable "resource_pool" {
  description = "(vm_deploy only) vSphere resource pool name."
  type        = string
  default     = ""
}

variable "datastore" {
  description = "(vm_deploy only) List of datastore names."
  type        = list(string)
  default     = []
}

variable "host_system" {
  description = "(vm_deploy only) ESXi host FQDN or IP for OVA deployment."
  type        = string
  default     = ""
}

variable "vm_folder" {
  description = "(vm_deploy only) vSphere VM folder path."
  type        = string
  default     = ""
}

variable "content_library_name" {
  description = "(vm_deploy only) vCenter Content Library name."
  type        = string
  default     = ""
}

variable "content_library_item_name" {
  description = "(vm_deploy only) Content Library OVA item name for clustered mode."
  type        = string
  default     = ""
}

variable "robo_content_library_item_name" {
  description = "(vm_deploy only) Content Library OVA item name for ROBO single-node mode."
  type        = string
  default     = ""
}

variable "deployment_mode" {
  description = <<EOT
Deployment mode for the Cohesity cluster.
  "robo"      — single-node Virtual Edition; calls v1 virtual_robo_create.
  "clustered" — multi-node Virtual Edition;  calls POST /v2/clusters.
Must match the deployment_mode used in vm_deploy.
EOT
  type    = string
  default = "clustered"

  validation {
    condition     = contains(["robo", "clustered"], var.deployment_mode)
    error_message = "deployment_mode must be \"robo\" or \"clustered\"."
  }
}

variable "resource_name_prefix" {
  description = "(vm_deploy only) Prefix for VM names."
  type        = string
  default     = ""
}

variable "num_cpus" {
  description = "(vm_deploy only) Number of vCPUs per node VM."
  type        = number
  default     = 0
}

variable "memory_mb" {
  description = "(vm_deploy only) RAM in MiB per node VM."
  type        = number
  default     = 0
}

variable "frontend_network" {
  description = "(vm_deploy only) Primary vSphere port group name."
  type        = string
  default     = ""
}

variable "enable_secondary_network" {
  description = "(vm_deploy only) Attach a secondary NIC to every node."
  type        = bool
  default     = false
}

variable "secondary_network" {
  description = "(vm_deploy only) Port group name for the secondary network. Pass-through."
  type        = string
  default     = ""
  validation {
    condition     = !var.enable_secondary_network || var.secondary_network != ""
    error_message = "secondary_network must be set when enable_secondary_network is true."
  }
}

variable "secondary_node_ips" {
  description = "(vm_deploy only) Static IPs for the secondary NIC, one per node. Pass-through."
  type        = list(string)
  default     = []
  validation {
    # Checks non-empty rather than == num_nodes because cluster_init does not
    # consume secondary_node_ips directly — it is a pass-through to vm_deploy,
    # which enforces the exact per-node count in its own variables.tf.
    condition     = !var.enable_secondary_network || length(var.secondary_node_ips) > 0
    error_message = "secondary_node_ips must be set when enable_secondary_network is true."
  }
}

variable "secondary_subnet_mask" {
  description = "(vm_deploy only) Subnet mask for the secondary network. Pass-through."
  type        = string
  default     = ""
  validation {
    condition     = !var.enable_secondary_network || var.secondary_subnet_mask != ""
    error_message = "secondary_subnet_mask must be set when enable_secondary_network is true."
  }
}

variable "secondary_gateway" {
  description = "(vm_deploy only) Default gateway for the secondary network. Pass-through."
  type        = string
  default     = ""
  validation {
    condition     = !var.enable_secondary_network || var.secondary_gateway != ""
    error_message = "secondary_gateway must be set when enable_secondary_network is true."
  }
}

variable "metadata_disk_count" {
  description = "(vm_deploy only) Number of metadata disks per node."
  type        = number
  default     = 0
}

variable "metadata_disk_size_gb" {
  description = "(vm_deploy only) Size in GiB for each metadata disk."
  type        = number
  default     = 0
}

variable "data_disk_count" {
  description = "(vm_deploy only) Number of data disks per node."
  type        = number
  default     = 0
}

variable "data_disk_size_gb" {
  description = "(vm_deploy only) Size in GiB for each data disk."
  type        = number
  default     = 0
}

variable "static_routes" {
  description = <<EOT
(Optional) List of static routes to configure on the cluster.
Each entry maps to one dataprotect_static_route resource.
  interface_group     — interface group name, e.g. "intf_group1"
  destination_network — CIDR notation, e.g. "0.0.0.0/0"
  next_hop            — gateway IP address, e.g. "10.33.3.1"
  description         — (optional) human-readable label

Immutability: changing interface_group, destination_network, or next_hop destroys
and recreates the route. Changing description alone does NOT trigger a
destroy+recreate — the provider does not sync an empty description back from the
API, so description drift is intentionally ignored on subsequent applies. To
update a description on an already-created route, taint the resource manually.
Leave as [] (default) to manage no static routes via Terraform.
EOT
  type = list(object({
    interface_group     = string
    destination_network = string
    next_hop            = string
    description         = optional(string, "")
  }))
  default = []
}
