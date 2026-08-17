################################################################################
# Provider Requirements
################################################################################

terraform {
  required_version = ">= 1.9"

  required_providers {
    vsphere = {
      source  = "vmware/vsphere"
      # Pinned to 2.16.1: earlier versions do not support ovf_mapping on
      # network_interface blocks when deploying from a Content Library item.
      # Without ovf_mapping, MapNetworkDevices() assigns Key:"" to every NIC
      # entry, causing HTTP 400 "Element already present in the map" on
      # multi-NIC deployments. Do not loosen without testing dual-NIC deploys.
      version = "= 2.16.1"
    }
  }
}
