################################################################################
# Provider Configuration
#
# cluster_node_ip points to node-01 for initial cluster creation.
# After the cluster is formed you can update this to any live node IP.
################################################################################

provider "dataprotect" {
  cluster_node_ip      = var.node_ips[0]
  admin_username       = "admin"
  admin_password       = var.admin_password
  admin_domain         = "LOCAL"
  allow_unverified_ssl = var.dataprotect_allow_unverified_ssl
}

################################################################################
# Cohesity Cluster — Create / Read / Update / Delete
#
# This resource creates the Cohesity cluster via the REST API
# (POST /v2/clusters, type=Virtual). No SSH is required for initial creation.
#
# IDEMPOTENCY:
#   - terraform plan will show no changes if the cluster matches desired state
#   - terraform apply on an existing cluster only changes what has drifted
#
# SCALE-UP:   add new node IP to node_ips → terraform apply
#   ⚠  Node addition uses iris_cli via SSH. SSH must be enabled first:
#      Cohesity UI → Admin → Security → SSH Settings → Enable SSH.
#      Set support_password in your env: export TF_VAR_support_password="..."
# SCALE-DOWN: remove IP from node_ips    → terraform apply  (REST, no SSH)
#   ⚠  Run vm_deploy destroy AFTER this module has removed the node.
################################################################################

resource "dataprotect_cluster" "cluster" {
  # Cluster identity.
  name     = var.cluster_name
  hostname = var.hostname

  # Deployment mode.
  # "robo"      → single-node Virtual Edition; calls v1 virtual_robo_create.
  # "clustered" → multi-node Virtual Edition; calls POST /v2/clusters.
  # Must match the deployment_mode used in vm_deploy.
  deployment_mode = var.deployment_mode

  # Node membership.
  node_ips = var.node_ips

  # Network configuration.
  gateway        = var.gateway
  subnet_mask    = var.subnet_mask
  dns_server_ips = var.dns_server_ips
  ntp_servers    = var.ntp_servers
  domain_names   = var.domain_names

  # Optional apps (K8s overlay) subnet.
  apps_subnet      = var.apps_subnet != "" ? var.apps_subnet : null
  apps_subnet_mask = var.apps_subnet_mask != "" ? var.apps_subnet_mask : null

  # Optional VIPs set at cluster creation time.
  vips = length(var.cluster_vips) > 0 ? var.cluster_vips : null

  # Metadata fault tolerance.
  # -1 = let the API decide (recommended; API picks based on node count).
  #  0 = single-node tolerance (1-node clusters only).
  #  1 = tolerate 1 failure (requires 3+ nodes).
  metadata_fault_tolerance = var.metadata_fault_tolerance

  # Optional encryption (irreversible once enabled).
  enable_encryption        = var.enable_encryption
  encryption_rotation_days = var.encryption_rotation_days

  # SSH password for the 'support' user — only needed for scale-up (node addition).
  # Node removal uses REST and does not require this.
  support_password = var.support_password
}
