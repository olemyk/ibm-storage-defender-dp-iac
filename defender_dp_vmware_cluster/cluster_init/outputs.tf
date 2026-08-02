################################################################################
# Outputs
################################################################################

output "cluster_id" {
  description = "The Cohesity cluster ID assigned at creation. Stored in Terraform state."
  value       = dataprotect_cluster.cluster.cluster_id
}

output "cluster_name" {
  description = "The name of the Cohesity cluster."
  value       = dataprotect_cluster.cluster.name
}

output "node_ips" {
  description = "IP addresses of all nodes currently part of the cluster."
  value       = dataprotect_cluster.cluster.node_ips
}

output "node_ip_map" {
  description = "Map of Cohesity node IDs (string) to their IP addresses. Populated after create."
  value       = dataprotect_cluster.cluster.node_ip_map
}

output "current_node_ips" {
  description = "Live IP addresses of all nodes currently in the cluster, as reported by GET /v2/clusters/nodes. Differs from node_ips (the desired list) when a scale operation is in progress."
  value       = dataprotect_cluster.cluster.current_node_ips
}

output "next_steps" {
  description = "Post-deployment instructions."
  value       = <<EOT

================================================================================
  cluster_init complete
================================================================================

  INITIAL CLUSTER CREATION
  ─────────────────────────────────────────────────────────────────────────────
  If this was a fresh cluster deployment:

  1. Open Chrome or Firefox and accept the self-signed certificate:

       https://${var.node_ips[0]}

     ⚠  Microsoft Edge is known to have issues with the Cohesity login page.
     ⚠  Use Chrome or Firefox — they handle the self-signed cert warning correctly.

  2. Log in with the factory-default credentials:

       Username : admin
       Password : admin

  3. Accept the Cohesity Terms and Conditions (EULA):

       Click "Agree" on the licence agreement page.

  4. Choose management mode:

       Select "Manage on Cluster"  (not Helios SaaS).
       Click "Connect to Cluster".

  5. Choose licensing mode:

       Select "Skip licensing at this time"  (or choose your preferred mode).
       Click "Continue".

  6. Change the admin password when prompted:

       Enter current password : admin
       Enter new password     : <your-new-password>
       Click "Confirm".

       Cohesity enforces a mandatory password change on first login.

  7. Export the new password so Terraform can authenticate:

       export TF_VAR_admin_password="<your-new-password>"

  8. Re-run terraform apply to adopt the cluster into Terraform state:

       cd cluster_init
       terraform apply -var-file=../terraform.tfvars

     The provider's idempotency guard detects the existing cluster and
     adopts it instantly (typically <2 seconds) — no cluster is re-created.

  9. Verify state is consistent — should show no changes:

       terraform plan -var-file=../terraform.tfvars

  SCALE-UP (node added)
  ─────────────────────────────────────────────────────────────────────────────
  If this was a node addition (add-node):

  • The new node has been confirmed Active in the cluster (Cluster → Nodes).
  • Terraform state has been updated with the new node_ip_map entry.
  • No further action is required.

  To verify:
       terraform plan -var-file=../terraform.tfvars   # should show: No changes

  SCALE-DOWN (node removed)
  ─────────────────────────────────────────────────────────────────────────────
  If this was a node removal (remove-node):

  • The node has been fully drained and ejected from the cluster.
  • Its VM has been (or will be) destroyed by deploy.sh.
  • No further action is required.

================================================================================
EOT
}
