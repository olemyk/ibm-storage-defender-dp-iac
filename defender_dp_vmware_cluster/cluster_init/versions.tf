################################################################################
# Provider Requirements
################################################################################

terraform {
  required_version = ">= 1.9"

  required_providers {
    dataprotect = {
      source  = "ibm-storage-defender/dataprotect"
      version = "~> 1.0"
    }
  }
}
