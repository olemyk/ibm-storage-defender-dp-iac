###############################################################################
# IBM Storage Defender Data Protect — VMware Cluster Deployment
# Shared variable values — used by BOTH vm_deploy and cluster_init modules.
#
# Usage:
#   cd vm_deploy    && terraform apply -var-file=../terraform.tfvars
#   cd cluster_init && terraform apply -var-file=../terraform.tfvars
#
# Terraform reads only the variables declared in each module. Any key in this
# file that is not declared in the active module is silently ignored — so a
# single file covers both modules without duplication.
#
# For ROBO (single-node) clusters, see robo.example.tfvars which documents
# the differences:  deployment_mode="robo", num_nodes=1,
#                   metadata_fault_tolerance=0, reduced CPU/memory.
###############################################################################

###############################################################################
# vCenter Connection  (vm_deploy only)
###############################################################################

vsphere_server = "vcenter.example.com"
vsphere_user   = "administrator@vsphere.local"
# Set via env var — never store plaintext passwords:
#   export TF_VAR_vsphere_password="YourVCenterPassword"
vsphere_allow_unverified_ssl = false

###############################################################################
# dataprotect Provider Credentials  (cluster_init only)
#
# admin_password   — Cohesity REST API admin password.
#                    Default on a fresh OVA is "admin". Cohesity forces a change
#                    on first login; update this value after that and re-run:
#                      terraform refresh -var-file=../terraform.tfvars
# support_password — SSH 'support' user password; only needed for node scale-up.
#
# Set sensitive values via environment variables — never store plaintext here:
#   export TF_VAR_admin_password="YourSecurePassword"
#   export TF_VAR_support_password="YourPass14+"       # only needed for node scale-up
###############################################################################

# support_password = ""      # optional; only for scale-up; set via TF_VAR_support_password
# admin_password   = "admin" # default;  set via TF_VAR_admin_password

###############################################################################
# VMware Placement  (vm_deploy only)
###############################################################################

datacenter               = "DC1"
cluster_compute_resource = "Cluster1"
resource_pool            = ""            # leave empty for cluster root pool
datastore                = ["vsanDatastore"]
host_system              = "esx-host.example.com"
vm_folder                = "IBM-Storage-Defender"

###############################################################################
# Content Library  (vm_deploy only)
# Upload OVA once:
#   govc library.create cohesity-ova-library
#   govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
###############################################################################

content_library_name      = "cohesity-ova-library"
content_library_item_name = "cohesity-esx-cluster-16-7.4.0_xx"

###############################################################################
# Deployment Mode  (vm_deploy only)
###############################################################################

deployment_mode = "clustered"

###############################################################################
# Node Definition  (both modules)
# node_ips, num_nodes, subnet_mask, and gateway are shared — they are used by
# vm_deploy for OVF network injection and by cluster_init for Cohesity config.
###############################################################################

resource_name_prefix = "defender-prod"
num_nodes            = 3

node_ips = [
  "192.168.10.11",
  "192.168.10.12",
  "192.168.10.13",
]

subnet_mask = "255.255.255.0"
gateway     = "192.168.10.1"

# VM hardware (vm_deploy only)
num_cpus  = 24
memory_mb = 64000

###############################################################################
# Primary Network  (vm_deploy only)
###############################################################################

frontend_network = "VM Network"

###############################################################################
# Secondary (Backend) Network — Optional  (vm_deploy only)
###############################################################################

enable_secondary_network = false
# secondary_network      = "Backend-PG"
# secondary_node_ips     = ["10.0.10.11","10.0.10.12","10.0.10.13"]
# secondary_subnet_mask  = "255.255.255.0"
# secondary_gateway      = "10.0.10.1"

###############################################################################
# Extra Disks  (vm_deploy only — clustered mode)
#
# IBM Data Protect 7.4 User Guide, Chapter 31 — Virtual Edition limits:
#
#   Edition │ Metadata disks (max) │ Metadata total │ Data disks (max) │ Data total
#   ─────────┼──────────────────────┼────────────────┼──────────────────┼───────────
#   8TB  (S) │          2           │     1 TB       │        8         │    8 TB
#   16TB (L) │          4           │     2 TB       │        8         │   16 TB
#
# IMPORTANT: Only the FIRST metadata disk is auto-assimilated (as PCIeSSD tier)
# by the OVA firstboot script. Any additional metadata disks you attach here
# must be manually assimilated AFTER cluster creation:
#   iris_cli admin> disk assimilate disk-paths=<path> node-id=<id> is-metadata=true
#
# Data disk size must be LARGER than metadata disk size.
# Preferred ratio: data_disk_size / metadata_disk_size <= 16
# Maximum ratio:   data_disk_size / metadata_disk_size <= 20
###############################################################################

metadata_disk_count   = 1     # 1 auto-assimilated at firstboot; add more manually post-cluster
metadata_disk_size_gb = 256   # GiB — min 256, preferred 512, max 1024 (1 TB)

data_disk_count   = 3         # 16TB edition: up to 8 disks, max 16 TB total per node
data_disk_size_gb = 512       # GiB — min 512, preferred 1024, max 8192 (8 TB)
                               # must be larger than metadata_disk_size_gb


###############################################################################
# Cluster Configuration  (cluster_init only)
###############################################################################

cluster_name = "defender-cluster"

# hostname is what Cohesity uses as its own FQDN/VIP identifier.
# Use node_ips[0] if no VIP is allocated at deployment time.
hostname = "192.168.10.11"

dns_server_ips = "192.168.10.2,192.168.10.3"
ntp_servers    = "time1.google.com,time2.google.com"
domain_names   = "example.local"

# Internal Kubernetes overlay network (cluster_init only)
# Leave empty to skip. If set, both must be provided.
apps_subnet      = "192.168.0.0"
apps_subnet_mask = "255.255.0.0"

# Optional VIPs — set at cluster creation time.
# cluster_vips = ["192.168.10.35"]

###############################################################################
# VIPs and Inbound DNS  (cluster_init only)
#
# Maps to Settings → Networking → VIPs in the Cohesity UI.
# Managed post-cluster via PUT /irisservices/api/v1/public/vlans/0.
#
# Fields:
#   ips    — VIP address(es) for this interface group.
#            Leave empty ([]) to skip VIP assignment.
#   subnet — Subnet in CIDR notation.
#   fqdn   — Cluster FQDN. Must be a fully qualified domain name (not an IP)
#            and must be resolvable in your DNS server.
#   gateway — Subnet gateway.
#
# dns_delegation_zones — Inbound DNS (optional).
#   Tells the cluster which DNS zones it is authoritative for.
#   Maps to the "Inbound DNS" section in Settings → Networking → VIPs.
#   Add as many zones as needed (the list replaces the full set on every apply).
#
#   Fields per zone:
#     name                   — Zone Name in the UI.
#                              The DNS zone this cluster serves (e.g. "backup.example.local").
#     dns_zone_vips          — DNS Server VIPs in the UI.
#                              The cluster VIP that answers DNS queries for this zone.
#                              Must be a VIP already assigned to this interface group.
#     dns_zone_resolved_vips — Resolved VIPs in the UI.
#                              The VIP(s) returned in DNS answers. Usually the same as dns_zone_vips.
###############################################################################

# intf_group1 — primary NIC (bond0).
intf_group1_vips = {
  ips     = ["192.168.10.35"]
  subnet  = "192.168.10.0/24"
  fqdn    = "defender-cluster.example.local"
  gateway = "192.168.10.1"

  # No Inbound DNS zones — the primary interface typically handles cluster management only.
  dns_delegation_zones = []

  # Example with one zone:
  # dns_delegation_zones = [
  #   {
  #     name                   = "backup.example.local"  # Zone Name
  #     dns_zone_vips          = ["192.168.10.35"]       # DNS Server VIPs
  #     dns_zone_resolved_vips = ["192.168.10.35"]       # Resolved VIPs
  #   }
  # ]

  # Example with multiple zones:
  # dns_delegation_zones = [
  #   {
  #     name                   = "backup.example.local"
  #     dns_zone_vips          = ["192.168.10.35"]
  #     dns_zone_resolved_vips = ["192.168.10.35"]
  #   },
  #   {
  #     name                   = "archive.example.local"
  #     dns_zone_vips          = ["192.168.10.35"]
  #     dns_zone_resolved_vips = ["192.168.10.35"]
  #   }
  # ]
}

# intf_group2 — secondary NIC (bond1).
# Only active when enable_secondary_network = true.
# Set ips = [] to skip VIP assignment on the secondary interface.
intf_group2_vips = {
  ips     = []     # e.g. ["10.0.10.35"]
  subnet  = "10.0.10.0/24"
  fqdn    = "defender-cluster-backend.example.local"
  gateway = "10.0.10.1"

  # Inbound DNS — backup clients that use the secondary network resolve zone queries here.
  dns_delegation_zones = []

  # Example:
  # dns_delegation_zones = [
  #   {
  #     name                   = "backup.example.local"  # Zone Name
  #     dns_zone_vips          = ["10.0.10.35"]          # DNS Server VIPs
  #     dns_zone_resolved_vips = ["10.0.10.35"]          # Resolved VIPs
  #   }
  # ]
}

###############################################################################
# Static Routes  (cluster_init only)
#
# Maps to Settings → Networking → Routes in the Cohesity UI.
# Managed via POST /v2/network/routes.
#
# Each entry creates one dataprotect_static_route resource.
# Routes are immutable — changing interface_group, destination_network, or
# next_hop destroys and recreates the route (matching the UI: Add/Delete only).
#
# Changing description alone does NOT trigger a destroy+recreate. The
# description is written once at creation. To update it on an existing route,
# taint the resource first:
#   terraform taint 'dataprotect_static_route.routes["intf_group1:0.0.0.0/0"]'
#
# Fields:
#   interface_group     — Interface group the route is associated with.
#                         Must match an interface group name on the cluster
#                         (e.g. "intf_group1" for the primary NIC).
#   destination_network — Destination in CIDR notation.
#                         Use "0.0.0.0/0" for a default gateway route.
#   next_hop            — Next-hop gateway IP address.
#   description         — (Optional) Human-readable label shown in the UI.
#
# Leave as [] (default) to manage no static routes via Terraform.
###############################################################################

# static_routes = []   # default — no routes managed

# Minimal example — single default gateway on the primary interface:
# static_routes = [
#   {
#     interface_group     = "intf_group1"
#     destination_network = "0.0.0.0/0"
#     next_hop            = "192.168.10.1"
#     description         = "default gateway"
#   }
# ]

# Multi-route example — default gateway on primary + specific subnet on secondary:
# static_routes = [
#   {
#     interface_group     = "intf_group1"
#     destination_network = "0.0.0.0/0"
#     next_hop            = "192.168.10.1"
#     description         = "default gateway via intf_group1"
#   },
#   {
#     interface_group     = "intf_group2"
#     destination_network = "10.0.20.0/24"
#     next_hop            = "10.0.10.1"
#     description         = "backup client subnet via intf_group2"
#   },
# ]
