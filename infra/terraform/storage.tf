# Storage used by the Functions runtime (AzureWebJobsStorage) and holding the deployment package.
# Shared-key access is disabled: every caller authenticates with Entra ID.
#
# Accepted risk (reviewed in M4): access is identity-only (shared keys disabled). A default-Deny
# firewall would block Terraform's package upload, the M3 demo and the M5 laptop script whenever
# the laptop's IP changes. Production path: private endpoints for blob/queue/table/file, Function
# App VNet integration, and a deployment agent inside the network. See
# docs/milestones/M4-network-isolation.md.
#trivy:ignore:AVD-AZU-0012
#trivy:ignore:AZU-0012
resource "azurerm_storage_account" "func" {
  name                     = "st${local.name_compact}"
  resource_group_name      = data.azurerm_resource_group.this.name
  location                 = local.location
  account_kind             = "StorageV2"
  account_tier             = "Standard"
  account_replication_type = "LRS"
  access_tier              = "Hot"

  https_traffic_only_enabled       = true
  min_tls_version                  = "TLS1_2"
  allow_nested_items_to_be_public  = false
  shared_access_key_enabled        = false
  default_to_oauth_authentication  = true
  allowed_copy_scope               = "AAD"
  cross_tenant_replication_enabled = false
  local_user_enabled               = false # no SFTP/local-user access paths

  # Reachable over the public endpoint, authenticated by identity only (see the note above).
  public_network_access = "Enabled"

  blob_properties {
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }

  tags = local.tags
}

resource "azurerm_storage_container" "packages" {
  name                  = "function-packages"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

# M5: files with a random 20-digit number, written by the laptop script and the timer function.
resource "azurerm_storage_container" "random_numbers" {
  name                  = "random-numbers"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

# ---- Data-plane roles ---------------------------------------------------------------------------

# Function App identity: what the Functions host needs for AzureWebJobsStorage (blobs for leases
# and the package, queues and tables for internal coordination).
resource "azurerm_role_assignment" "func_storage" {
  for_each = toset([
    "Storage Blob Data Owner",
    "Storage Queue Data Contributor",
    "Storage Table Data Contributor",
  ])

  scope                = azurerm_storage_account.func.id
  role_definition_name = each.value
  principal_id         = azurerm_user_assigned_identity.func.principal_id
  principal_type       = "ServicePrincipal"
}

# Deployer: upload the function package. Scoped to this account only.
resource "azurerm_role_assignment" "deployer_blob" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# New role assignments take a short while to apply. Waiting here avoids a 403 on the package
# upload, on the app's first start and on its first telemetry upload.
resource "time_sleep" "rbac_propagation" {
  create_duration = "60s"

  triggers = {
    assignments = join(",", concat(
      [for ra in azurerm_role_assignment.func_storage : ra.id],
      [azurerm_role_assignment.deployer_blob.id, azurerm_role_assignment.func_appi.id],
    ))
  }
}

# ---- Function package -----------------------------------------------------------------------------

data "archive_file" "functions" {
  type             = "zip"
  source_dir       = "${path.module}/../../src/functions"
  output_path      = "${path.module}/.build/functions.zip"
  output_file_mode = "0644"
  excludes         = ["local.settings.json", "local.settings.json.example", ".funcignore", "**/.DS_Store"]
}

# The blob name contains the package hash: a code change uploads a new blob and updates
# WEBSITE_RUN_FROM_PACKAGE, which restarts the app on the new version.
resource "azurerm_storage_blob" "functions" {
  name                 = "functions-${substr(data.archive_file.functions.output_sha256, 0, 12)}.zip"
  storage_container_id = azurerm_storage_container.packages.id
  type                 = "Block"
  source               = data.archive_file.functions.output_path
  content_md5          = data.archive_file.functions.output_md5
  content_type         = "application/zip"

  depends_on = [time_sleep.rbac_propagation]

  # Zero-downtime code deploys: upload the new package and repoint the app before deleting the
  # package it is currently running from. Blob names differ by hash, so both can exist at once.
  lifecycle {
    create_before_destroy = true
  }
}
