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
  description = "Password for the vCenter user. Mark as sensitive in production."
  type        = string
  sensitive   = true
}

variable "vsphere_allow_unverified_ssl" {
  description = "Set to true to allow unverified TLS certificates for the vCenter connection."
  type        = bool
  default     = false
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

  2 entries with 4 nodes — nodes 01+03 → ds-a, nodes 02+04 → ds-b:
    datastore = ["ds-a", "ds-b"]

  3 entries with 4 nodes — node-04 wraps back to ds-a:
    datastore = ["ds-a", "ds-b", "ds-c"]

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
  description = "Name of the ESXi host on which the OVA deployment will be performed. Required for ovf_deploy."
  type        = string
}

variable "vm_folder" {
  description = <<EOT
(Optional) vSphere VM folder path relative to the datacenter root where all
deployed VMs will be placed (e.g. "cohesity/defender").
When non-empty Terraform creates the folder automatically via vsphere_folder if
it does not already exist, and places every node VM inside it.
Leave empty ("") to place VMs directly at the datacenter root.
EOT
  type        = string
  default     = ""
}

################################################################################
# OVA Source Variable
################################################################################

# ova_path is no longer used by Terraform. The OVA is uploaded once to a
# vCenter Content Library manually (see README), and Terraform clones VMs
# from that library item. Kept here as documentation only; commented out.
# variable "ova_path" { ... }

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
Name of the Content Library item (the OVA/OVF template) to deploy VMs from.
This is the item name as it appears in the Content Library, not the file name.
Example: "cohesity-esx-cluster-16-7.4.0"
EOT
  type        = string
}

################################################################################
# VM Hardware Variables
################################################################################

variable "num_cpus" {
  description = <<EOT
Number of vCPUs for each deployed VM.
Recommended production default from the inspected 7.4 OVA: 24 vCPU.
Safe to tune for test deployments when lab capacity is limited.
EOT
  type        = number
  default     = 24
}

variable "memory_mb" {
  description = <<EOT
Memory in MiB for each deployed VM.
Recommended production default from the inspected 7.4 OVA: 64000 MiB.
Safe to tune for test deployments when lab capacity is limited.
EOT
  type        = number
  default     = 64000
}

################################################################################
# Deployment Mode Variable
################################################################################

variable "deployment_mode" {
  description = <<EOT
Deployment mode for the IBM Storage Defender Data Protect cluster.

  "clustered" — Standard cluster deployment. Nodes receive one metadata disk
                and one data disk after OVA deployment. Supports 1, 3, 4, and
                scale-up-oriented node counts. Automated cluster creation is
                available via issue_cluster_create_cmd.

  "robo"      — ROBO (Remote Office / Branch Office) access-node deployment.
                No extra disks are attached. More than one access node is
                supported. Cluster creation semantics do not apply to ROBO
                access nodes; use issue_cluster_create_cmd = false for ROBO
                deployments.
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
Prefix for names of all created resources (VMs, extra disks).
Must be 1-30 characters, start with a lowercase letter, contain only lowercase
letters, numbers, and hyphens, and not end with a hyphen.
Example: "defender-prod"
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
Number of nodes to deploy.

For "clustered" mode: 1, 3, or 4 nodes are the supported production counts.
A value of 1 is valid for single-node (non-HA) deployments; 3 or more enables
metadata fault tolerance. Future scale-up simply increases this count.

For "robo" mode: One or more access nodes. Cluster-create is not issued for
ROBO deployments; set issue_cluster_create_cmd = false.
EOT
  type        = number
  default     = 3
}

variable "node_ips" {
  description = <<EOT
List of static IPv4 addresses to assign to each node, one entry per node.
The list must have exactly num_nodes entries.
Example: ["192.168.10.11", "192.168.10.12", "192.168.10.13"]
EOT
  type        = list(string)

  validation {
    condition     = length(var.node_ips) == var.num_nodes
    error_message = "node_ips must have exactly num_nodes (${var.num_nodes}) entries."
  }
}

variable "subnet_mask" {
  description = <<EOT
IPv4 subnet mask for the primary (frontend) network of all nodes.
Example: "255.255.255.0"
EOT
  type        = string
}

variable "gateway" {
  description = <<EOT
IPv4 default gateway for the primary (frontend) network of all nodes.
Example: "192.168.10.1"
EOT
  type        = string
}

################################################################################
# Primary Network Variable
################################################################################

variable "frontend_network" {
  description = "Name of the vSphere port group / distributed virtual port group to use as the primary (frontend) network for all nodes."
  type        = string
}

################################################################################
# Secondary (Backend) Network Variables — Optional
################################################################################

variable "enable_secondary_network" {
  description = <<EOT
Set to true to attach a secondary (backend) network interface to every node.
When false, the secondary_* variables are ignored and no second NIC is added.
The secondary network is applied uniformly to all nodes in the deployment.
EOT
  type        = bool
  default     = false
}

variable "secondary_network" {
  description = <<EOT
(Optional) Name of the vSphere port group / distributed virtual port group to
use as the secondary (backend) network. Required when enable_secondary_network
is true. Ignored when enable_secondary_network is false.
EOT
  type        = string
  default     = ""
}

variable "secondary_node_ips" {
  description = <<EOT
(Optional) List of static IPv4 addresses for the secondary NIC of each node,
one entry per node in the same order as node_ips.
Required when enable_secondary_network is true.
Example: ["10.0.10.11", "10.0.10.12", "10.0.10.13"]
EOT
  type        = list(string)
  default     = []

  validation {
    condition     = !var.enable_secondary_network || length(var.secondary_node_ips) == var.num_nodes
    error_message = "secondary_node_ips must have exactly num_nodes (${var.num_nodes}) entries when enable_secondary_network is true."
  }
}

variable "secondary_subnet_mask" {
  description = <<EOT
(Optional) IPv4 subnet mask for the secondary network.
Required when enable_secondary_network is true.
Example: "255.255.255.0"
EOT
  type        = string
  default     = ""
}

variable "secondary_gateway" {
  description = <<EOT
(Optional) IPv4 default gateway for the secondary network.
Required when enable_secondary_network is true.
Example: "10.0.10.1"
EOT
  type        = string
  default     = ""
}

################################################################################
# Extra Disk Variables (clustered mode only)
################################################################################

variable "metadata_disk_count" {
  description = <<EOT
Number of metadata disks to add to each clustered node after OVA deployment.
Ignored in robo mode.
Recommended value: 1.
EOT
  type        = number
  default     = 1
}

variable "metadata_disk_size_gb" {
  description = <<EOT
Size in GiB for each metadata disk added to a clustered node after OVA
deployment. Ignored in robo mode.
Minimum value enforced by iris_cli cluster create: 150 GiB.
Recommended value: 200 GiB.
EOT
  type        = number
  default     = 200

  validation {
    condition     = var.metadata_disk_size_gb >= 150
    error_message = "metadata_disk_size_gb must be at least 150 GiB (iris_cli cluster create minimum)."
  }
}

variable "data_disk_count" {
  description = <<EOT
Number of data disks to add to each clustered node after OVA deployment.
Ignored in robo mode.
Recommended value: 1.
EOT
  type        = number
  default     = 1
}

variable "data_disk_size_gb" {
  description = <<EOT
Size in GiB for each data disk added to a clustered node after OVA
deployment. Ignored in robo mode.
Minimum value enforced by iris_cli cluster create: 150 GiB.
Recommended value: 200 GiB.
EOT
  type        = number
  default     = 200

  validation {
    condition     = var.data_disk_size_gb >= 150
    error_message = "data_disk_size_gb must be at least 150 GiB (iris_cli cluster create minimum)."
  }
}

################################################################################
# Cluster Create Variables
################################################################################

variable "cluster_name" {
  description = "Name to assign to the Cohesity cluster during automated creation."
  type        = string
}

variable "cluster_fqdn" {
  description = <<EOT
(Optional) Fully Qualified Domain Name for the cluster
(e.g. "defender-cluster.example.com").
When set, passed to iris_cli as the fqdn parameter.
Leave empty ("") to omit the parameter and let the cluster derive it from
cluster_name + domain_names.
EOT
  type        = string
  default     = ""
}

variable "cluster_vips" {
  description = <<EOT
(Optional) List of Virtual IP addresses to assign to the cluster for client
access. VIPs float across nodes and are the recommended client endpoint.
Leave empty ([]) to deploy without VIPs.
Example: ["10.33.3.35"]
EOT
  type        = list(string)
  default     = []
}

variable "dns_server_ips" {
  description = "Comma-separated list of DNS server IP addresses for the cluster."
  type        = string
}

variable "ntp_servers" {
  description = "Comma-separated list of NTP server hostnames or IPs for the cluster."
  type        = string
}

variable "domain_names" {
  description = "Comma-separated domain name(s) for the cluster."
  type        = string
}

variable "apps_subnet" {
  description = <<EOT
Private IPv4 base address for the internal Kubernetes overlay network used by
the cluster apps infrastructure.
EOT
  type        = string
  default     = "192.168.0.0"
}

variable "apps_subnet_mask" {
  description = "Subnet mask for the internal Kubernetes overlay network."
  type        = string
  default     = "255.255.0.0"
}

variable "enable_encryption" {
  description = <<EOT
Enable software encryption (FIPS 140-3 compliant) on the cluster.
When true, data at rest is encrypted and encryption_rotation_days controls
how often the cluster rotates the encryption key.
EOT
  type        = bool
  default     = false
}

variable "encryption_rotation_days" {
  description = <<EOT
Number of days between automatic encryption key rotations.
Only used when enable_encryption = true.
The Cohesity UI default is 90 days.
EOT
  type        = number
  default     = 90

  validation {
    condition     = var.encryption_rotation_days >= 1
    error_message = "encryption_rotation_days must be a positive integer."
  }
}

variable "issue_cluster_create_cmd" {
  description = <<EOT
Whether to issue the cluster creation command via SSH after VM deployment.

  true  (default) — Terraform waits for node readiness, then runs the
                    iris_cli cluster create command automatically. Recommended
                    when Terraform has SSH reachability to the first node.

  false           — Terraform prints the exact manual command as output and
                    does not attempt SSH. Use this when Terraform runs from
                    outside the management network, or for ROBO deployments
                    where cluster-create semantics do not apply.
EOT
  type        = bool
  default     = true
}

variable "post_boot_wait" {
  description = "Seconds to wait after VM power-on before polling for node readiness."
  type        = number
  default     = 600
}
