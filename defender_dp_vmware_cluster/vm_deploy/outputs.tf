################################################################################
# Outputs
################################################################################

output "node_names" {
  description = "Names of all deployed VM nodes, in deployment order."
  value       = [for vm in vsphere_virtual_machine.node : vm.name]
}

output "node_ips" {
  description = <<EOT
Primary IP addresses of all deployed nodes, in deployment order.
Pass these directly as node_ips in the cluster_init module — or rely on the
shared terraform.tfvars file which already contains this list.
EOT
  value = var.node_ips
}

output "first_node_ip" {
  description = "IP of node-01. Used as the cohesity_node_ip input for the cluster_init module."
  value       = var.node_ips[0]
}

output "deployment_mode" {
  description = "The deployment mode used: clustered or robo."
  value       = var.deployment_mode
}

output "next_steps" {
  description = "What to do after this module completes."
  value       = <<EOT

================================================================================
  vm_deploy complete — NEXT STEPS
================================================================================

  Node VMs are deployed and booting. Wait ~10 minutes for the Cohesity
  firstboot service to fully initialise before running the cluster_init module.

  Then, from the cluster_init directory:

    cd ../cluster_init
    terraform init
    terraform plan  -var-file=../terraform.tfvars
    terraform apply -var-file=../terraform.tfvars

  SCALE-UP (adding a node):
    1. Increment num_nodes and add the new IP to node_ips in terraform.tfvars
    2. terraform apply -var-file=../terraform.tfvars  (this module — deploys new VM)
    3. cd ../cluster_init && terraform apply -var-file=../terraform.tfvars  (joins node)

  SCALE-DOWN (removing a node):
    ⚠ Always eject from the cluster BEFORE destroying the VM.
    1. cd ../cluster_init — reduce node_ips, terraform apply (ejects node from cluster)
    2. cd ../vm_deploy   — reduce num_nodes/node_ips, terraform apply (destroys VM)

================================================================================
EOT
}
