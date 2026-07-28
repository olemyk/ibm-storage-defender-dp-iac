################################################################################
# Local Variables
################################################################################

locals {

  ##############################################################################
  # Node identity
  ##############################################################################

  # Zero-padded node indices for stable, sortable names: 00, 01, 02 …
  node_indices = range(var.num_nodes)

  # The effective datastore name for each node index, assigned round-robin:
  # node i uses var.datastore[i % length(var.datastore)].
  node_datastore_name = [
    for i in local.node_indices :
    var.datastore[i % length(var.datastore)]
  ]

  # True when running in clustered mode
  is_clustered = var.deployment_mode == "clustered"

  # True when running in ROBO access-node mode
  is_robo = var.deployment_mode == "robo"

  node_names = [
    for i in local.node_indices :
    format("%s-node-%02d", var.resource_name_prefix, i + 1)
  ]

  secondary_node_ip_map = var.enable_secondary_network ? {
    for i in local.node_indices :
    i => var.secondary_node_ips[i]
  } : {}

  ##############################################################################
  # OVF environment XML — injected into guestinfo.ovfEnv so the Cohesity
  # firstboot network-config script gets the correct IP when cloning from a
  # Content Library item (which does not auto-populate this key unlike a direct
  # OVF deploy).
  ##############################################################################

  # Single-line OVF environment XML — no newlines so the VMX extraConfig
  # entry is compact and written atomically before first power-on.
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
  # Cluster create command helpers
  ##############################################################################

  # Comma-separated string of all node IPs (primary interface)
  node_ips_string = join(",", var.node_ips)

  # Comma-separated string of VIPs (empty string when none supplied)
  cluster_vips_string = join(",", var.cluster_vips)

  # First node IP is the SSH target for automated cluster create
  first_node_ip = var.node_ips[0]

  # Metadata fault tolerance: 1 when more than one node, 0 for single-node
  metadata_fault_tolerance = var.num_nodes > 1 ? 1 : 0

  ##############################################################################
  # iris_cli command assembly (mirrors aws/cluster_create/main.tf pattern)
  ##############################################################################

  iris_cli_cmd_prefix = join(" ", [
    "iris_cli",
    "--v=10",
    "--username=admin",
    "--password=admin",
    "--skip_password_prompt=true",
    "--skip_force_password_change=true",
  ])

  # Build optional argument fragments — included only when the user sets them.
  # Param names verified against iris_cli cluster create --help output (7.4.x):
  #   vips                     — comma-separated Virtual IP addresses
  #   enable-software-encryption — enable FIPS 140-3 encryption (irreversible)
  #   rotation-period-days     — DEK rotation interval in days
  #   trust-domain             — FQDN trust domain
  _fqdn_arg       = var.cluster_fqdn != "" ? "trust-domain=${var.cluster_fqdn}" : ""
  _vips_arg       = length(var.cluster_vips) > 0 ? "vips=${local.cluster_vips_string}" : ""
  _encrypt_arg    = var.enable_encryption ? "enable-software-encryption=true" : ""
  _rotation_arg   = var.enable_encryption ? "rotation-period-days=${var.encryption_rotation_days}" : ""

  # Compact list: required args first, then optional ones (empty strings filtered out).
  # Note: metadata-fault-tolerance is not a valid iris_cli param in 7.4.x — removed.
  _cluster_create_args = compact([
    "name=${var.cluster_name}",
    "node-ips=${local.node_ips_string}",
    "hostname=${local.first_node_ip}",
    "subnet-gateway=${var.gateway}",
    "subnet-mask=${var.subnet_mask}",
    "dns-server-ips=${var.dns_server_ips}",
    "ntp-servers=${var.ntp_servers}",
    "domain-names=${var.domain_names}",
    "apps-subnet=${var.apps_subnet}",
    "apps-subnet-mask=${var.apps_subnet_mask}",
    local._fqdn_arg,
    local._vips_arg,
    local._encrypt_arg,
    local._rotation_arg,
  ])

  cluster_create_cmd = join(" ", concat([local.iris_cli_cmd_prefix, "cluster create"], local._cluster_create_args))

  cluster_status_cmd = join(" ", [
    local.iris_cli_cmd_prefix,
    "cluster status",
  ])

  sshpass_cmd_prefix         = "sshpass -p 'Cohe$1ty' ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null cohesity@${local.first_node_ip}"
  sshpass_cluster_create_cmd = "${local.sshpass_cmd_prefix} '${local.cluster_create_cmd}'"
  sshpass_cluster_status_cmd = "${local.sshpass_cmd_prefix} '${local.cluster_status_cmd}'"

  ##############################################################################
  # Extra disk layout — clustered mode only
  ##############################################################################

  metadata_disks = local.is_clustered ? flatten([
    for node_index in local.node_indices : [
      for disk_index in range(var.metadata_disk_count) : {
        label       = format("metadata-%02d", disk_index + 1)
        size_gb     = var.metadata_disk_size_gb
        unit_number = 15 + disk_index
        node_index  = node_index
      }
    ]
  ]) : []

  data_disks = local.is_clustered ? flatten([
    for node_index in local.node_indices : [
      for disk_index in range(var.data_disk_count) : {
        label       = format("data-%02d", disk_index + 1)
        size_gb     = var.data_disk_size_gb
        unit_number = 30 + disk_index
        node_index  = node_index
      }
    ]
  ]) : []

  clustered_node_disk_layout = local.is_clustered ? {
    for node_index in local.node_indices :
    node_index => concat(
      [{
        label       = "disk0"
        size_gb     = 250
        unit_number = 0
      }],
      [for disk in local.metadata_disks : {
        label       = disk.label
        size_gb     = disk.size_gb
        unit_number = disk.unit_number
      } if disk.node_index == node_index],
      [for disk in local.data_disks : {
        label       = disk.label
        size_gb     = disk.size_gb
        unit_number = disk.unit_number
      } if disk.node_index == node_index]
    )
  } : {}
}
