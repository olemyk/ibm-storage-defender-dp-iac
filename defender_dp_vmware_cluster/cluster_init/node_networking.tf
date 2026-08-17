################################################################################
# Interface Group 1 — intf_group1 on bond0 (primary NIC / dport-vlan3)
#
# Auto-created by the cluster on formation. This resource adopts it via PUT.
#
# Node IPs are driven from var.node_ips (set in terraform.tfvars) so this file
# never needs editing when the node IP list changes.
#
# expected_mac is intentionally omitted: VMware assigns a new MAC address on
# every fresh VM deploy, so hardcoding MACs would break deploy.sh cluster after
# each redeploy. The provider skips MAC validation when expected_mac is absent.
#
# cluster_vips — optional VIP configuration for this interface group.
# When intf_group1_vips.ips is non-empty the provider will create or update the
# native VLAN entry (vlanInterfaceGroupName = "intf_group1.0") via /network/vlans.
# This corresponds to Settings → Networking → VIPs in the Cohesity UI.
################################################################################

resource "dataprotect_node_networking" "intf_group1" {
  name = "intf_group1"
  type = "Bond"

  depends_on = [dataprotect_cluster.cluster]

  dynamic "node_interfaces" {
    for_each = var.node_ips
    content {
      node_ip        = node_interfaces.value
      interface_name = "bond0"
    }
  }

  dynamic "cluster_vips" {
    for_each = length(var.intf_group1_vips.ips) > 0 ? [var.intf_group1_vips] : []
    content {
      ips     = cluster_vips.value.ips
      subnet  = cluster_vips.value.subnet
      fqdn    = cluster_vips.value.fqdn
      gateway = cluster_vips.value.gateway

      dynamic "dns_delegation_zones" {
        for_each = cluster_vips.value.dns_delegation_zones
        content {
          name                   = dns_delegation_zones.value.name
          dns_zone_vips          = dns_delegation_zones.value.dns_zone_vips
          dns_zone_resolved_vips = dns_delegation_zones.value.dns_zone_resolved_vips
        }
      }
    }
  }
}

################################################################################
# Interface Group 2 — intf_group2 on bond1 (secondary NIC / dport-vlan7)
#
# bond1 is created automatically by the OVA firstboot script when the secondary
# NIC (ens161) is present at first VM boot. No pre-cluster POST /network/bonds
# is needed — the OVA handles bond creation internally.
#
# Like intf_group1, a single dataprotect_node_networking resource manages the
# named interface group across ALL cluster nodes at once. The dynamic block
# iterates var.node_ips so every node gets one entry in nodeInterfaceParams.
#
# Only created when enable_secondary_network = true.
#
# cluster_vips — optional VIP configuration for intf_group2.
# When intf_group2_vips.ips is non-empty the provider will create or update the
# native VLAN entry (vlanInterfaceGroupName = "intf_group2.0") via /network/vlans.
################################################################################

resource "dataprotect_node_networking" "intf_group2" {
  count = var.enable_secondary_network ? 1 : 0

  name = "intf_group2"
  type = "Bond"

  depends_on = [dataprotect_cluster.cluster]

  dynamic "node_interfaces" {
    for_each = var.node_ips
    content {
      node_ip        = node_interfaces.value
      interface_name = "bond1"
    }
  }

  dynamic "cluster_vips" {
    for_each = length(var.intf_group2_vips.ips) > 0 ? [var.intf_group2_vips] : []
    content {
      ips     = cluster_vips.value.ips
      subnet  = cluster_vips.value.subnet
      fqdn    = cluster_vips.value.fqdn
      gateway = cluster_vips.value.gateway

      dynamic "dns_delegation_zones" {
        for_each = cluster_vips.value.dns_delegation_zones
        content {
          name                   = dns_delegation_zones.value.name
          dns_zone_vips          = dns_delegation_zones.value.dns_zone_vips
          dns_zone_resolved_vips = dns_delegation_zones.value.dns_zone_resolved_vips
        }
      }
    }
  }
}
