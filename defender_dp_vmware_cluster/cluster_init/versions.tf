################################################################################
# Provider Requirements
################################################################################

terraform {
  required_version = ">= 1.9"

  required_providers {
    dataprotect = {
      source  = "ibm-storage-defender/dataprotect"
      # Aligned with the IaC repository release version (see CHANGELOG.md).
      # ~> 2.5 allows patch releases (2.5.x) but blocks a future major bump.
      version = "~> 2.5"
    }
  }
}
