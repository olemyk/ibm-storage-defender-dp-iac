###############################################################################
# IBM Storage Defender Data Protect — VMware Cluster Deployment
# Reference variable values
###############################################################################

###############################################################################
# vCenter Connection
###############################################################################

# Hostname or IP of the vCenter Server.
vsphere_server = "vcenter.example.com"

# vCenter user with OVA deploy + VM create/modify privileges.
vsphere_user = "administrator@vsphere.local"

# Set via TF_VAR_vsphere_password env var rather than storing plaintext here.
# vsphere_password = ""

# Set to true only if vCenter uses a self-signed certificate.
vsphere_allow_unverified_ssl = false

###############################################################################
# VMware Placement
###############################################################################

datacenter               = "DC1"
cluster_compute_resource = "Cluster1"

# Leave empty to use the cluster root resource pool.
resource_pool = ""

datastore = ["vsanDatastore"]

# ESXi host used for OVA deployment.
host_system = "esx-host.example.com"


# Optional VM folder path relative to datacenter root.
# Terraform creates the folder automatically if it does not already exist.
# Nested paths (e.g. "IBM/defender") are supported.
vm_folder = "IBM-Storage-Defender"

###############################################################################
# Content Library
# Upload the OVA once manually with govc, then reference it here.
#
#   govc library.create cohesity-ova-library
#   govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
###############################################################################

content_library_name      = "cohesity-ova-library"
content_library_item_name = "cohesity-esx-cluster-16-7.4.0_xx"

###############################################################################
# Deployment Mode
###############################################################################

# "clustered" for standard cluster deployment (1, 3, 4, or more nodes).
# "robo"      for ROBO access-node deployment (set issue_cluster_create_cmd = false).
deployment_mode = "clustered"

###############################################################################
# Node Definition
###############################################################################

resource_name_prefix = "defender-prod"

# For clustered mode: 1, 3, or 4 are the currently expected deployment counts.
# For robo mode: one or more access nodes.
num_nodes = 3

# One static IP per node — list length must equal num_nodes.
node_ips = [
  "192.168.10.11",
  "192.168.10.12",
  "192.168.10.13",
]

# Safe to tune.
# Recommended production default from the inspected 7.4.0 OVA: 24 vCPU.
# Test example: 8 or 12 vCPU if your lab is resource constrained.
num_cpus = 24

# Safe to tune.
# Recommended production default from the inspected 7.4.0 OVA: 64000 MiB RAM.
# Test example: 24576 or 32768 MiB if your lab is resource constrained.
memory_mb = 64000

# Specify the Subnet mask and gateway for nodes primary network. 
subnet_mask = "255.255.255.0"
gateway     = "192.168.10.1"

###############################################################################
# Primary Network
###############################################################################

frontend_network = "VM Network"

###############################################################################
# Secondary (Backend) Network — Optional
###############################################################################

enable_secondary_network = false

# Uncomment and populate when enable_secondary_network = true.
# secondary_network = "Backend-PG"
# secondary_node_ips = [
#   "10.0.10.11",
#   "10.0.10.12",
#   "10.0.10.13",
# ]
# secondary_subnet_mask = "255.255.255.0"
# secondary_gateway     = "10.0.10.1"

###############################################################################
# Extra Disks (clustered mode only — ignored for robo)
###############################################################################

# Metadata disk per clustered node.
# iris_cli cluster create requires minimum 150 GiB for SSD/metadata disk.
metadata_disk_size_gb = 200

# iris_cli cluster create requires minimum 150 GiB for data disk.
# Increase this for production capacity planning.
data_disk_size_gb = 200

###############################################################################
# Cluster Create
###############################################################################

cluster_name     = "defender-cluster"
dns_server_ips   = "192.168.10.2,192.168.10.3"
ntp_servers      = "time1.google.com,time2.google.com"
domain_names     = "example.local"
apps_subnet      = "192.168.0.0"
apps_subnet_mask = "255.255.0.0"

# (Optional) Fully Qualified Domain Name for the cluster.
# Leave empty ("") to let the cluster derive it from cluster_name + domain_names.
# cluster_fqdn = "defender-cluster.example.local"
cluster_fqdn = ""

# (Optional) Virtual IP addresses for the cluster. VIPs float across nodes and
# are the recommended client access endpoint. Use an empty list for no VIPs.
# cluster_vips = ["10.33.3.35"]
cluster_vips = []

# Enable FIPS 140-3 compliant software encryption for data at rest.
# When true, encryption_rotation_days sets the key rotation interval.
enable_encryption = false

# Number of days between automatic encryption key rotations.
# Only active when enable_encryption = true. Cohesity default: 90 days.
encryption_rotation_days = 90

# Safe to tune.
# true  — Terraform issues the cluster create command via SSH.
# false — Terraform prints the command and lets an operator run it manually.
# Recommended for production: true when Terraform has SSH reachability to the first node.
# Recommended for ROBO: false.
issue_cluster_create_cmd = true

# Seconds to wait after VM power-on before probing for readiness.
post_boot_wait = 600
