################################################################################
# Provider Configuration
################################################################################

provider "vsphere" {
  vsphere_server       = var.vsphere_server
  user                 = var.vsphere_user
  password             = var.vsphere_password
  allow_unverified_ssl = var.vsphere_allow_unverified_ssl
}

################################################################################
# Data Sources — VMware placement lookups
################################################################################

data "vsphere_datacenter" "dc" {
  name = var.datacenter
}

data "vsphere_compute_cluster" "cluster" {
  name          = var.cluster_compute_resource
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_resource_pool" "pool" {
  name          = var.resource_pool != "" ? var.resource_pool : "${var.cluster_compute_resource}/Resources"
  datacenter_id = data.vsphere_datacenter.dc.id
}

# One data source per unique datastore name. When a single name is given all
# nodes resolve to index 0. When per-node names are given each node resolves
# to its own entry.
data "vsphere_datastore" "datastore" {
  for_each      = toset(var.datastore)
  name          = each.key
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_host" "host" {
  name          = var.host_system
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_network" "frontend" {
  name          = var.frontend_network
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_network" "secondary" {
  count         = var.enable_secondary_network ? 1 : 0
  name          = var.secondary_network
  datacenter_id = data.vsphere_datacenter.dc.id
}

################################################################################
# VM Folder — created when vm_folder is non-empty
################################################################################

resource "vsphere_folder" "vm_folder" {
  count = var.vm_folder != "" ? 1 : 0

  path          = var.vm_folder
  type          = "vm"
  datacenter_id = data.vsphere_datacenter.dc.id
}

################################################################################
# Content Library — OVA template source
#
# The OVA is uploaded once to a vCenter Content Library as a manual step:
#
#   export GOVC_URL="https://<user>:<pass>@<vcenter>" GOVC_INSECURE=1
#   govc library.create cohesity-ova-library
#   govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
#
# After that Terraform clones VMs directly from the library item — no OVA
# upload on every apply, no stuck vCenter tasks, no tool timeouts.
################################################################################

data "vsphere_content_library" "ova_library" {
  name = var.content_library_name
}

data "vsphere_content_library_item" "ova_item" {
  name       = var.content_library_item_name
  library_id = data.vsphere_content_library.ova_library.id
  type       = "ovf"
}

################################################################################
# VM Deployment — clone from Content Library OVF item
#
# Each VM is deployed by cloning the Content Library item. vApp properties
# inject the static IP/network configuration at first boot via OVF environment.
# The clone is fast (vCenter handles the copy internally) and reliable.
################################################################################

resource "vsphere_virtual_machine" "node" {
  count = var.num_nodes

  name             = local.node_names[count.index]
  folder           = var.vm_folder != "" ? vsphere_folder.vm_folder[0].path : null
  resource_pool_id = data.vsphere_resource_pool.pool.id
  datastore_id     = data.vsphere_datastore.datastore[local.node_datastore_name[count.index]].id
  host_system_id   = data.vsphere_host.host.id

  num_cpus = var.num_cpus
  memory   = var.memory_mb

  wait_for_guest_ip_timeout  = 0
  wait_for_guest_net_timeout = 0
  scsi_controller_count      = local.is_clustered ? 3 : 1

  network_interface {
    network_id   = data.vsphere_network.frontend.id
    adapter_type = "vmxnet3"
  }

  dynamic "network_interface" {
    for_each = var.enable_secondary_network ? [1] : []
    content {
      network_id   = data.vsphere_network.secondary[0].id
      adapter_type = "vmxnet3"
    }
  }

  # Boot disk from OVA + extra metadata/data disks (clustered mode only).
  # All disks are managed in a single resource to avoid the "name already
  # exists" error that occurs when a second vsphere_virtual_machine resource
  # references the same VM name.
  dynamic "disk" {
    for_each = local.is_clustered ? local.clustered_node_disk_layout[count.index] : [
      { label = "disk0", size_gb = 250, unit_number = 0 }
    ]
    content {
      label            = disk.value.label
      size             = disk.value.size_gb
      unit_number      = disk.value.unit_number
      controller_type  = "scsi"
      disk_mode        = disk.value.label == "disk0" ? null : "independent_persistent"
      thin_provisioned = false
    }
  }

  clone {
    template_uuid = data.vsphere_content_library_item.ova_item.id

    ovf_network_map = var.enable_secondary_network ? {
      DataNetwork      = data.vsphere_network.frontend.id
      SecondaryNetwork = data.vsphere_network.secondary[0].id
      } : {
      DataNetwork = data.vsphere_network.frontend.id
    }
  }

  vapp {
    properties = merge(
      {
        dataIp      = var.node_ips[count.index]
        dataNetmask = var.subnet_mask
        dataGateway = var.gateway
      },
      var.enable_secondary_network ? {
        secondaryIp      = local.secondary_node_ip_map[count.index]
        secondaryNetmask = var.secondary_subnet_mask
        secondaryGateway = var.secondary_gateway
      } : {}
    )
  }

  # Inject the OVF environment into guestinfo so the Cohesity firstboot
  # network-config script reads the correct IP on every power-on.
  # The vApp transport is com.vmware.guestInfo — vCenter normally writes this
  # automatically, but when cloning from a Content Library item it does not.
  # Setting it explicitly here ensures the correct value is present at boot.
  extra_config = {
    "guestinfo.ovfEnv" = local.ovf_env_xml[count.index]
  }

  # The OVA bakes in cpu/memory_reservation values; ignore them so Terraform
  # does not attempt to clear them after the initial deploy.
  lifecycle {
    ignore_changes = [
      cpu_reservation,
      memory_reservation,
    ]
  }
}

################################################################################
# Cluster Create
################################################################################

resource "null_resource" "print_cluster_create_command" {
  count = local.is_clustered ? 1 : 0

  triggers = {
    cluster_create_command = local.cluster_create_cmd
  }

  provisioner "local-exec" {
    command = "echo 'Run on any deployed node: ${self.triggers.cluster_create_command}'"
  }
}

resource "null_resource" "post_boot_commands" {
  count = local.is_clustered && var.issue_cluster_create_cmd ? 1 : 0

  depends_on = [
    vsphere_virtual_machine.node,
  ]

  triggers = {
    first_node_ip          = local.first_node_ip
    post_boot_wait         = tostring(var.post_boot_wait)
    cluster_status_command = local.sshpass_cluster_status_cmd
  }

  provisioner "local-exec" {
    command = <<EOT
      echo "Waiting for ${self.triggers.post_boot_wait} seconds for VM services to be ready..."
      sleep ${self.triggers.post_boot_wait}

      # Wait for ALL nodes to be SSH-reachable and iris_cli-ready, not just node-01.
      # MAX_NODE_WAIT: max seconds to poll each node before giving up (30 min).
      MAX_NODE_WAIT=1800
      ALL_IPS="${join(" ", var.node_ips)}"
      for NODE_IP in $ALL_IPS; do
        echo "Waiting for node $NODE_IP to be ready (timeout $${MAX_NODE_WAIT}s)..."
        elapsed=0
        while [ $elapsed -lt $MAX_NODE_WAIT ]; do
          node_out=$(sshpass -p 'Cohe$1ty' ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 cohesity@$NODE_IP \
            'iris_cli --v=10 --username=admin --password=admin --skip_password_prompt=true --skip_force_password_change=true cluster status' 2>&1)
          if echo "$node_out" | grep -q "is not part of a cluster"; then
            echo "Node $NODE_IP is ready"
            break
          fi
          sleep 30
          elapsed=$((elapsed + 30))
          echo "Node $NODE_IP not ready yet ($${elapsed}s elapsed). Retrying in 30 seconds..."
        done
        if [ $elapsed -gt $MAX_NODE_WAIT ]; then
          echo "ERROR: Node $NODE_IP did not become ready within $${MAX_NODE_WAIT}s. Aborting."
          exit 1
        fi
      done
      echo "All nodes ready."
    EOT
  }
}

resource "null_resource" "execute_cluster_create_command" {
  count = local.is_clustered && var.issue_cluster_create_cmd ? 1 : 0

  depends_on = [null_resource.post_boot_commands]

  triggers = {
    cluster_create_command = local.sshpass_cluster_create_cmd
  }

  provisioner "local-exec" {
    # iris_cli cluster create can fail with "connection refused" if the iris
    # service is still initialising after cluster status succeeds. Retry with
    # backoff for up to 10 minutes before giving up.
    command = <<EOT
      MAX_RETRIES=40
      WAIT=15
      for i in $(seq 1 $MAX_RETRIES); do
        echo "Cluster create attempt $i/$MAX_RETRIES..."
        output=$(${self.triggers.cluster_create_command} 2>&1)
        echo "$output"
        if echo "$output" | grep -qiE "success|created|cluster create initiated|createCluster"; then
          echo "Cluster create succeeded."
          exit 0
        fi
        if echo "$output" | grep -qiE "already exists|already part"; then
          echo "Cluster already created — treating as success."
          exit 0
        fi
        echo "Not ready yet. Waiting $WAIT seconds..."
        sleep $WAIT
      done
      echo "Cluster create failed after $MAX_RETRIES attempts."
      exit 1
    EOT
  }
}
