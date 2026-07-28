################################################################################
# Outputs
################################################################################

output "node_ips" {
  description = "Primary IP addresses of all deployed nodes, in deployment order."
  value       = var.node_ips
}

output "deployment_mode" {
  description = "The deployment mode used: clustered or robo."
  value       = var.deployment_mode
}

output "cluster_create_command" {
  description = <<EOT
The iris_cli cluster create command to run manually on any one of the deployed
nodes. Displayed regardless of issue_cluster_create_cmd so operators can
verify or re-run the command if needed. Not applicable for ROBO deployments.
EOT
  value       = local.is_clustered ? local.cluster_create_cmd : "N/A — ROBO deployment does not use cluster create."
}

output "next_steps" {
  description = "Post-deployment instructions for accessing the Cohesity UI and completing cluster setup."
  value       = <<EOT

================================================================================
  NEXT STEPS — IBM Storage Defender Data Protect
================================================================================

  1. Wait ~5 minutes after Terraform completes.

     The cluster services initialise in the background after the cluster create
     command finishes. The Cohesity login page will not be available immediately.

  2. Open a Chrome or Firefox browser and navigate to:

       https://${local.first_node_ip}

     If the page does not load yet, wait another minute and refresh.
     The cluster is ready when the Cohesity login screen appears.

     ⚠  Microsoft Edge is known to have issues with the Cohesity login page.
        Use Chrome or Firefox if the login page does not render correctly.

  3. Log in with the default System Admin credentials:

       Username : admin
       Password : admin

  4. Follow the on-screen wizard to complete the cluster setup
     (verify cluster name, DNS, NTP, etc.) if you chose
     issue_cluster_create_cmd = false, or confirm cluster status
     if Terraform ran the command automatically.

  5. Change the default admin password immediately after first login.

================================================================================
EOT
}
