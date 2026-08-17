################################################################################
# Local Variables
################################################################################

locals {
  node_indices = range(var.num_nodes)

  # Both "clustered" and "robo" modes require metadata + data disks so the OVA
  # firstboot can assimilate them. "robo" is a single-node Virtual Edition
  # cluster (ROBO = Remote Office/Branch Office per IBM User Guide Ch.31) and
  # needs the same disk tiers as a multi-node cluster to store backup data.
  needs_extra_disks = var.deployment_mode == "clustered" || var.deployment_mode == "robo"

  # OVA selection by deployment mode.
  #
  # ROBO and Clustered editions are SEPARATE OVA files in IBM Passport Advantage:
  #   ROBO (single-node):  cohesity-esx-7.4_release-20260326_e7bbc9e1.ova   (part M12KLEN)
  #   Clustered 8 TB:      cohesity-esx-cluster-7.4_release-20260326_e7bbc9e1.ova   (M12KNEN)
  #   Clustered 16 TB:     cohesity-esx-cluster-16-7.4_release-20260326_e7bbc9e1.ova (M12KPEN)
  #
  # Using the clustered OVA for a ROBO deployment causes virtual_robo_create to
  # fail with "Required Number of Nodes not present" because the clustered OVA
  # registers its node differently in the internal free-node cache.
  #
  # Resolution order for ROBO mode:
  #   1. robo_content_library_item_name (if set) — the dedicated ROBO OVA
  #   2. content_library_item_name — fallback (use only if robo OVA not uploaded yet)
  ova_item_name = (
    var.deployment_mode == "robo" && var.robo_content_library_item_name != ""
    ? var.robo_content_library_item_name
    : var.content_library_item_name
  )

  node_names = [
    for i in local.node_indices :
    format("%s-node-%02d", var.resource_name_prefix, i + 1)
  ]

  # Round-robin datastore assignment: node i → datastore[i % len]
  node_datastore_name = [
    for i in local.node_indices :
    var.datastore[i % length(var.datastore)]
  ]

  secondary_node_ip_map = var.enable_secondary_network ? {
    for i in local.node_indices :
    i => var.secondary_node_ips[i]
  } : {}

  ##############################################################################
  # OVF environment XML — injected via guestinfo.ovfEnv so the Cohesity
  # firstboot network-config script reads the correct per-node IP when cloning
  # from a Content Library item (which does not auto-populate this key).
  ##############################################################################

  ovf_env_xml = [
    for i in local.node_indices :
    join("", [
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
      "<Environment xmlns=\"http://schemas.dmtf.org/ovf/environment/1\"",
      " xmlns:oe=\"http://schemas.dmtf.org/ovf/environment/1\"",
      " xmlns:ve=\"http://www.vmware.com/schema/ovfenv\" oe:id=\"\" ve:esxId=\"\">",
      "<PlatformSection>",
      "<Kind>VMware ESXi</Kind><Version>6.0.0</Version>",
      "<Vendor>VMware, Inc.</Vendor><Locale>en</Locale>",
      "</PlatformSection>",
      "<PropertySection>",
      "<Property oe:key=\"dataIp\" oe:value=\"${var.node_ips[i]}\"/>",
      "<Property oe:key=\"dataNetmask\" oe:value=\"${var.subnet_mask}\"/>",
      "<Property oe:key=\"dataGateway\" oe:value=\"${var.gateway}\"/>",
      "<Property oe:key=\"secondaryIp\" oe:value=\"${var.enable_secondary_network ? local.secondary_node_ip_map[i] : ""}\"/>",
      "<Property oe:key=\"secondaryNetmask\" oe:value=\"${var.enable_secondary_network ? var.secondary_subnet_mask : ""}\"/>",
      "<Property oe:key=\"secondaryGateway\" oe:value=\"${var.enable_secondary_network ? var.secondary_gateway : ""}\"/>",
      "</PropertySection>",
      "</Environment>",
    ])
  ]

  ##############################################################################
  # Extra disk layout — clustered mode only
  #
  # The vsphere provider maps unit_number → SCSI controller using 16 slots per
  # controller (slots 0–15), matching the vSphere UI SCSI(C:S) notation:
  #
  #   Controller 0  → unit_number  0–15   SCSI(0:0) … SCSI(0:15)  ← boot disk
  #   Controller 1  → unit_number 16–31   SCSI(1:0) … SCSI(1:15)  ← metadata
  #   Controller 2  → unit_number 32–47   SCSI(2:0) … SCSI(2:15)  ← data
  #
  # unit_number formula: (controller_index * 16) + slot_within_controller
  #
  #   boot disk        → ctrl 0, slot 0 → unit  0   SCSI(0:0)
  #   metadata-01      → ctrl 1, slot 0 → unit 16   SCSI(1:0)
  #   metadata-02      → ctrl 1, slot 1 → unit 17   SCSI(1:1)
  #   metadata-N       → ctrl 1, slot N-1            SCSI(1:N-1)
  #   data-01          → ctrl 2, slot 0 → unit 32   SCSI(2:0)
  #   data-02          → ctrl 2, slot 1 → unit 33   SCSI(2:1)
  #   data-N           → ctrl 2, slot N-1            SCSI(2:N-1)
  #
  # scsi_controller_count is always 3 in clustered mode (ctrls 0, 1, 2).
  ##############################################################################

  clustered_node_disk_layout = local.needs_extra_disks ? {
    for node_index in local.node_indices :
    node_index => concat(
      # Controller 0 — boot disk at SCSI(0:0).
      [{
        label       = "disk0"
        size_gb     = var.boot_disk_size_gb
        unit_number = 0
      }],
      # Controller 1 — metadata disks at SCSI(1:0), SCSI(1:1), …
      # unit_number = 16 + disk_index
      [for i in range(var.metadata_disk_count) : {
        label       = format("metadata-%02d", i + 1)
        size_gb     = var.metadata_disk_size_gb
        unit_number = 16 + i
      }],
      # Controller 2 — data disks at SCSI(2:0), SCSI(2:1), …
      # unit_number = 32 + disk_index
      [for i in range(var.data_disk_count) : {
        label       = format("data-%02d", i + 1)
        size_gb     = var.data_disk_size_gb
        unit_number = 32 + i
      }]
    )
  } : {}
}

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
# Upload once with govc:
#   govc library.create cohesity-ova-library
#   govc library.import cohesity-ova-library /path/to/cohesity-esx-cluster-16-7.4.0_xx.ova
################################################################################

data "vsphere_content_library" "ova_library" {
  name = var.content_library_name
}

data "vsphere_content_library_item" "ova_item" {
  name       = local.ova_item_name
  library_id = data.vsphere_content_library.ova_library.id
  type       = "ovf"
}

################################################################################
# VM Deployment — one VM per node, cloned from Content Library OVF item
#
# To add a node:  increment num_nodes and add one entry to node_ips, then
#                 run terraform apply in this module only.
#
# To remove a node: FIRST run cluster_init module to drain/eject the node from
#                   the Cohesity cluster. THEN decrement num_nodes and remove
#                   the last entry from node_ips, then terraform apply here.
#                   Never destroy a VM before ejecting it from the cluster.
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
  scsi_controller_count      = local.needs_extra_disks ? 3 : 1

  # Primary NIC — bond0 / ens256 → dport-vlan3 (frontend).
  #
  # When template_uuid points to a Content Library item the vsphere provider
  # uses the vCenter REST deploy path (DeployLibraryItem via createVCenterDeploy),
  # NOT the govmomi/SOAP clone path. Network mapping is built by MapNetworkDevices()
  # which reads the ovf_mapping attribute from each network_interface block:
  #   NetworkMappings{Key: ovf_mapping, Value: network_id}
  #
  # If ovf_mapping is absent or empty on any block, that entry gets Key:"" —
  # with two blocks both entries have Key:"" → HTTP 400 "Element already present
  # in the map". The fix is to set ovf_mapping to the OVA NetworkSection name
  # on each block, giving each entry a unique key.
  #
  # NOTE: ovf_network_map in the clone{} block is irrelevant for this code path —
  # it is only read by the ovf_deploy resource (line 2241 of
  # resource_vsphere_virtual_machine.go). Do not attempt to fix this via
  # ovf_network_map.
  network_interface {
    network_id   = data.vsphere_network.frontend.id
    adapter_type = "vmxnet3"
    ovf_mapping  = "DataNetwork"
  }

  # Secondary NIC — bond1 / ens161 → dport-vlan7 (secondary).
  # ovf_mapping = "SecondaryNetwork" matches the OVA NetworkSection name and
  # gives this entry a unique Key in NetworkMappings.
  dynamic "network_interface" {
    for_each = var.enable_secondary_network ? [1] : []
    content {
      network_id   = data.vsphere_network.secondary[0].id
      adapter_type = "vmxnet3"
      ovf_mapping  = "SecondaryNetwork"
    }
  }

  dynamic "disk" {
    for_each = local.needs_extra_disks ? local.clustered_node_disk_layout[count.index] : [
      { label = "disk0", size_gb = var.boot_disk_size_gb, unit_number = 0 }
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

    # ovf_network_map is not consulted on the Content Library deploy path.
    # Network mapping is driven entirely by ovf_mapping on each network_interface block.
    ovf_network_map = {}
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

  extra_config = {
    "guestinfo.ovfEnv" = local.ovf_env_xml[count.index]
  }

  lifecycle {
    ignore_changes = [
      cpu_reservation,
      memory_reservation,
      # extra_config is written once at clone time (guestinfo.ovfEnv for firstboot).
      # Ignore post-deploy so that adding a new node never reconfigures — and
      # power-cycles — existing nodes.
      extra_config,
      # The clone block (including ovf_network_map) is only relevant at deploy time.
      # Ignore post-deploy to prevent spurious drift on subsequent plan runs.
      clone,
      # network_interface order and configuration may drift after the OVA firstboot
      # reconfigures the interfaces. Ignore to prevent unnecessary VM reconfiguration.
      network_interface,
    ]
  }
}
