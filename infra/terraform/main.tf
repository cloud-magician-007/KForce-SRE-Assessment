data "azurerm_resource_group" "this" {
  name = var.resource_group_name

  lifecycle {
    postcondition {
      condition     = contains(keys(local.region_abbreviations), coalesce(var.location, self.location))
      error_message = "No short name is defined for this region. Add it to local.region_abbreviations in main.tf (and to Get-AzRegionAbbreviation in scripts/modules/AzAccess)."
    }
  }
}

locals {
  location = coalesce(var.location, data.azurerm_resource_group.this.location)

  # Region short names used in resource names. Keep in step with Get-AzRegionAbbreviation in
  # scripts/modules/AzAccess/AzAccess.psm1, which names the Terraform state account the same way.
  region_abbreviations = {
    eastus         = "eus"
    eastus2        = "eus2"
    centralus      = "cus"
    northcentralus = "ncus"
    southcentralus = "scus"
    westcentralus  = "wcus"
    westus         = "wus"
    westus2        = "wus2"
    westus3        = "wus3"
    canadacentral  = "cac"
    uksouth        = "uks"
    westeurope     = "weu"
    northeurope    = "neu"
  }
  region_short = local.region_abbreviations[local.location]

  # Resource names follow the Cloud Adoption Framework pattern <type>-<workload>-<env>-<region>-<instance>,
  # for example kv-sre-lab-eus-01. Storage accounts allow no hyphens: stsrelabeus01.
  # The longest possible prefix is 20 characters, so every name stays within its Azure length limit.
  # If a globally unique name is taken (or held by a soft-deleted Key Vault), increment var.instance.
  name_prefix  = "${var.workload}-${var.environment}-${local.region_short}-${var.instance}"
  name_compact = replace(local.name_prefix, "-", "")

  tags = merge(
    {
      workload    = var.workload
      environment = var.environment
      owner       = var.owner
      managed-by  = "terraform"
    },
    var.tags,
  )
}
