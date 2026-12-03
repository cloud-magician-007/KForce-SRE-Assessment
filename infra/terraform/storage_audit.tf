# M3: audit who or what accesses blobs and file shares on the storage account.
# Blob and file service logs go to the Log Analytics workspace; the KQL queries in
# queries/storage/ are deployed to a query pack so they can be run from the portal.

# ---- Data to audit ----------------------------------------------------------------------------

# A container for user data, separate from the function package container.
resource "azurerm_storage_container" "audit_demo" {
  name                  = "audit-demo"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

# A file share. Created through the management plane, so it works with shared keys disabled.
# Clients reach it with Entra ID over REST (see the role below); there is no SMB access.
resource "azurerm_storage_share" "audit_demo" {
  name               = "audit-demo"
  storage_account_id = azurerm_storage_account.func.id
  quota              = 1
  access_tier        = "TransactionOptimized"
}

# Entra ID access to file data over REST needs this role (blob access is granted in storage.tf).
resource "azurerm_role_assignment" "deployer_file" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage File Data Privileged Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# ---- Access logs ------------------------------------------------------------------------------
# Storage writes only to resource-specific tables (StorageBlobLogs, StorageFileLogs), so no
# destination type is set (it would show as a change on every plan).

locals {
  storage_log_categories = ["StorageRead", "StorageWrite", "StorageDelete"]
  storage_log_services = {
    blob = "${azurerm_storage_account.func.id}/blobServices/default"
    file = "${azurerm_storage_account.func.id}/fileServices/default"
  }
}

resource "azurerm_monitor_diagnostic_setting" "storage" {
  for_each = local.storage_log_services

  name                       = "to-${azurerm_log_analytics_workspace.this.name}"
  target_resource_id         = each.value
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id

  dynamic "enabled_log" {
    for_each = local.storage_log_categories
    content {
      category = enabled_log.value
    }
  }

  # The file service exists only once a share has been created.
  depends_on = [azurerm_storage_share.audit_demo]
}

# ---- Saved queries ----------------------------------------------------------------------------
# Each .kql file is the single source of truth: Terraform deploys it as is.

locals {
  storage_queries = {
    access-summary = {
      display_name = "Storage access: who or what accessed blobs and files"
      description  = "One row per caller and service: identity, authentication, IP addresses, operations and failures."
    }
    access-timeline = {
      display_name = "Storage access: request timeline"
      description  = "Every blob and file request with caller, path and result. Filter by caller at the top."
    }
    failed-access = {
      display_name = "Storage access: failed requests"
      description  = "Who was refused, why and from where."
    }
    object-history = {
      display_name = "Storage access: history of one blob or file"
      description  = "Everyone who touched a given blob or file. Set the name at the top."
    }
  }
}

resource "azurerm_log_analytics_query_pack" "this" {
  name                = "pack-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location

  tags = local.tags
}

resource "azurerm_log_analytics_query_pack_query" "storage" {
  for_each = local.storage_queries

  # Query names must be GUIDs. Deriving one from the file name keeps it stable across deployments.
  name           = uuidv5("dns", "${each.key}.storage.queries.${local.name_prefix}")
  query_pack_id  = azurerm_log_analytics_query_pack.this.id
  display_name   = each.value.display_name
  description    = each.value.description
  body           = file("${path.module}/../../queries/storage/${each.key}.kql")
  categories     = ["audit"]
  resource_types = ["microsoft.operationalinsights/workspaces", "microsoft.storage/storageaccounts"]
}
