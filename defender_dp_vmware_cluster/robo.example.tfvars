###############################################################################
# IBM Storage Defender Data Protect — ROBO / Single-Node Cluster Deployment
#
# ROBO = Remote Office / Branch Office = single-node Virtual Edition cluster.
#
# IBM Storage Defender Setup Guide (SetupGuideVirtualEditionVMware.pdf):
#   "Cohesity Virtual Edition for VMware is a single-node Cohesity cluster
#    hosted on a single Virtual Machine (VM) in an ESXi Host of a VMware
#    vCenter Server."
#
# IBM Passport Advantage — ROBO uses its OWN dedicated OVA (part M12KLEN):
#   cohesity-esx-7.4_release-20260326_e7bbc9e1.ova
#
# !! CRITICAL: This is DIFFERENT from the clustered edition OVA !!
#   Clustered 16 TB (M12KPEN): cohesity-esx-cluster-16-7.4_release-20260326_e7bbc9e1.ova
#   Clustered  8 TB (M12KNEN): cohesity-esx-cluster-7.4_release-20260326_e7bbc9e1.ova
#
# Using the clustered OVA for a ROBO deployment will cause cluster creation to
# fail with "Error Required Number of Nodes not present" — the clustered OVA
# does not register itself correctly in the internal ROBO free-node cache.
#
# Cluster creation: POST /v2/clusters uses type="Virtual" with 1 node and
# metadataFaultTolerance=0. The server returns clusterType: kVirtualRobo.
#
# Usage:
#   cd vm_deploy    && terraform apply -var-file=../robo.example.tfvars
#   cd cluster_init && terraform apply -var-file=../robo.example.tfvars
#
#   Or with deploy.sh:
#   ./deploy.sh robo.example.tfvars
#
# Sensitive values — always set via environment variables, never store here:
#   export TF_VAR_vsphere_password="..."
#   export TF_VAR_admin_password="admin"    # change after first login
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
###############################################################################

# admin_password   — default on fresh OVA is "admin"; set via TF_VAR_admin_password
# support_password — only needed for node addition (not applicable to single-node ROBO)
# support_password = ""   # not needed for a ROBO cluster

# Allow self-signed TLS certificates for the Cohesity cluster REST API.
# true  — recommended for ROBO and lab deployments (self-signed cert).
# false — set for production clusters with CA-signed certificates.
dataprotect_allow_unverified_ssl = true

###############################################################################
# VMware Placement  (vm_deploy only)
###############################################################################

datacenter               = "DC1"
cluster_compute_resource = "Cluster1"
resource_pool            = ""            # leave empty for cluster root pool
datastore                = ["vsanDatastore"]
host_system              = "esx-host.example.com"
vm_folder                = "IBM-Storage-Defender-ROBO"

###############################################################################
# Content Library  (vm_deploy only)
#
# Upload the ROBO OVA to vCenter Content Library before running terraform apply:
#   govc library.create cohesity-ova-library
#   govc library.import cohesity-ova-library cohesity-esx-7.4_release-20260326_e7bbc9e1.ova
#
# The ROBO OVA name in IBM Passport Advantage (part M12KLEN) after renaming:
#   cohesity-esx-7.4_release-20260326_e7bbc9e1.ova
###############################################################################

content_library_name           = "cohesity-ova-library"
robo_content_library_item_name = "cohesity-esx-7.4_release-20260326_e7bbc9e1"
# content_library_item_name not needed for pure ROBO deployments; set a
# placeholder to avoid "variable not set" warnings from the shared tfvars:
content_library_item_name      = ""

###############################################################################
# Deployment Mode  (vm_deploy only)
#
# "robo" selects the ROBO OVA and attaches metadata + data disks.
# The VM is a single-node Virtual Edition cluster — not a multi-node cluster.
###############################################################################

deployment_mode = "robo"

###############################################################################
# Node Definition  (both modules)
#
# ROBO = 1 node only. The node acts as its own VIP (no separate VIP address).
###############################################################################

resource_name_prefix = "defender-robo"
num_nodes            = 1

node_ips = [
  "192.168.10.11",
]

subnet_mask = "255.255.255.0"
gateway     = "192.168.10.1"

###############################################################################
# VM Hardware  (vm_deploy only)
#
# Official sizing from SetupGuideVirtualEditionVMware.pdf:
#
#   Configuration │ vCPUs │ RAM   │ Boot Disk
#   ──────────────┼───────┼───────┼──────────────────────────────────────
#   SMALL         │  12   │ 32 GB │ 250 GB (versions 7.3.1+)
#   LARGE         │  24   │ 64 GB │ 250 GB (versions 7.3.1+)
#
# Minimum requirements: 4 vCPUs, 32 GB RAM (SMALL). 8 vCPUs, 64 GB (LARGE).
# LARGE supports up to 16 TB data total; SMALL up to 8 TB.
# Cohesity recommends AVX instruction set support on the underlying vCPU.
###############################################################################

num_cpus  = 12         # SMALL config minimum recommended (4 is absolute min)
memory_mb = 32768      # 32 GiB — SMALL config. Use 65536 for LARGE (16 TB)

###############################################################################
# Primary Network  (vm_deploy only)
###############################################################################

frontend_network = "VM Network"

###############################################################################
# Secondary (Backend) Network — Optional  (vm_deploy only)
###############################################################################

enable_secondary_network = false
# secondary_network     = "Backend-PG"
# secondary_node_ips    = ["10.0.10.11"]
# secondary_subnet_mask = "255.255.255.0"
# secondary_gateway     = "10.0.10.1"

###############################################################################
# Extra Disks  (vm_deploy only)
#
# Official sizing from SetupGuideVirtualEditionVMware.pdf:
#
#   Disk          │ SMALL config         │ LARGE config
#   ──────────────┼──────────────────────┼───────────────────────
#   Metadata disk │ 256 GB – 1000 GB     │ 256 GB – 2000 GB
#   Data Tier disk│ 512 GB – 8000 GB     │ 512 GB – 16000 GB
#
# Virtual Edition supports MULTIPLE metadata disks and MULTIPLE data disks
# (all on different SCSI controllers per the guide).
# Disk format: Thick Provision Lazy Zeroed. Mode: Independent-Persistent.
#
# Constraints (from guide):
#   - Data Tier disk size must NOT exceed 16× the Metadata disk size
#   - Total Data Tier capacity per node ≤ 8 TB (SMALL) or 16 TB (LARGE)
#   - Metadata disk MUST BE SMALLER than Data Tier disk
#
# For a minimal ROBO node: 1 metadata disk + 1 data disk.
# The OVA firstboot auto-assimilates the FIRST independent-persistent disk as
# metadata (PCIeSSD tier). Additional metadata disks need manual assimilation:
#   iris_cli admin> disk assimilate disk-paths=<path> node-id=<id> is-metadata=true
###############################################################################

metadata_disk_count   = 1     # minimum for a functional single-node cluster
metadata_disk_size_gb = 256   # GiB — min 256, preferred 512

data_disk_count   = 1         # minimum; add more for higher capacity
data_disk_size_gb = 512       # GiB — min 512, preferred 1024; must be > metadata size

###############################################################################
# Cluster Configuration  (cluster_init only)
###############################################################################

cluster_name = "defender-robo"

# For a single-node cluster, hostname = node_ips[0].
# No separate VIP is needed — the node IP is the cluster endpoint.
hostname = "192.168.10.11"

dns_server_ips = "192.168.10.2,192.168.10.3"
ntp_servers    = "time1.google.com,time2.google.com"
domain_names   = "example.local"

# Internal Kubernetes overlay network  (cluster_init only)
apps_subnet      = "192.168.0.0"
apps_subnet_mask = "255.255.0.0"

# metadata_fault_tolerance = 0 is REQUIRED for single-node clusters.
# -1 (auto) lets the API decide, but setting 0 explicitly is clearer for ROBO.
metadata_fault_tolerance = 0

# No VIPs needed for a single-node ROBO cluster.
# cluster_vips = []
