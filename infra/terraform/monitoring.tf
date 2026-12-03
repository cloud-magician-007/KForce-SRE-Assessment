# Log Analytics: one workspace for application telemetry (via Application Insights) and platform
# logs (via diagnostic settings). M3's KQL queries run here too.
resource "azurerm_log_analytics_workspace" "this" {
  name                = "log-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  sku                 = "PerGB2018"
  retention_in_days   = 30

  # Only Entra ID-authenticated callers (no workspace shared keys).
  local_authentication_enabled = false

  tags = local.tags
}

# Workspace-based Application Insights (classic resources are retired). Local authentication is
# disabled, so the instrumentation key alone cannot send telemetry: the Function App's identity
# must authenticate with Entra ID.
resource "azurerm_application_insights" "this" {
  name                         = "appi-${local.name_prefix}"
  resource_group_name          = data.azurerm_resource_group.this.name
  location                     = local.location
  workspace_id                 = azurerm_log_analytics_workspace.this.id
  application_type             = "web"
  local_authentication_enabled = false

  tags = local.tags
}

# Lets the Function App identity publish telemetry with Entra ID authentication.
resource "azurerm_role_assignment" "func_appi" {
  scope                = azurerm_application_insights.this.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.func.principal_id
  principal_type       = "ServicePrincipal"
}

# ---- Platform logs (diagnostic settings) ----------------------------------------------------------
# Resource-specific ("Dedicated") tables such as FunctionAppLogs and AZKVAuditLogs are easier to
# query and cheaper than the shared AzureDiagnostics table.

# App Service always writes to resource-specific tables and does not store a destination type,
# so setting log_analytics_destination_type here would show as a change on every plan.
resource "azurerm_monitor_diagnostic_setting" "func" {
  name                       = "to-${azurerm_log_analytics_workspace.this.name}"
  target_resource_id         = azurerm_windows_function_app.this.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id

  enabled_log {
    category = "FunctionAppLogs"
  }
  enabled_log {
    category = "AppServiceAuditLogs"
  }
  enabled_metric {
    category = "AllMetrics"
  }
}

# Every read of the API-KEY secret (including Key Vault reference resolution) is audited.
resource "azurerm_monitor_diagnostic_setting" "key_vault" {
  name                           = "to-${azurerm_log_analytics_workspace.this.name}"
  target_resource_id             = azurerm_key_vault.this.id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.this.id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category = "AuditEvent"
  }
  enabled_metric {
    category = "AllMetrics"
  }
}
