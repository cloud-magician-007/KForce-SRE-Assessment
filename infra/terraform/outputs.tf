output "resource_group_name" {
  description = "Resource group the configuration deploys into."
  value       = data.azurerm_resource_group.this.name
}

output "location" {
  description = "Region used for all resources."
  value       = local.location
}

output "tags" {
  description = "Tags applied to every resource."
  value       = local.tags
}

output "name_prefix" {
  description = "Name stem shared by all resources, e.g. sre-lab-eus-01 (Key Vault kv-sre-lab-eus-01, storage stsrelabeus01)."
  value       = local.name_prefix
}

output "name_compact" {
  description = "Name stem without hyphens, for resources that do not allow them (storage accounts)."
  value       = local.name_compact
}

output "function_app_name" {
  description = "Function App name."
  value       = azurerm_windows_function_app.this.name
}

output "health_url" {
  description = "Health endpoint: 200 when the API-KEY Key Vault reference resolved."
  value       = "https://${azurerm_windows_function_app.this.default_hostname}/api/health"
}

output "protected_url" {
  description = "Endpoint that requires the x-api-key header."
  value       = "https://${azurerm_windows_function_app.this.default_hostname}/api/protected"
}

output "key_vault_name" {
  description = "Key Vault holding the API-KEY secret."
  value       = azurerm_key_vault.this.name
}

output "storage_account_name" {
  description = "Storage account used by the Function App."
  value       = azurerm_storage_account.func.name
}

output "function_package" {
  description = "Blob the Function App runs from."
  value       = azurerm_storage_blob.functions.name
}

output "log_analytics_workspace_name" {
  description = "Log Analytics workspace holding telemetry and platform logs."
  value       = azurerm_log_analytics_workspace.this.name
}

output "log_analytics_workspace_id" {
  description = "Workspace (customer) ID used by the Log Analytics query API."
  value       = azurerm_log_analytics_workspace.this.workspace_id
}

output "application_insights_name" {
  description = "Application Insights resource connected to the Function App."
  value       = azurerm_application_insights.this.name
}

output "audit_container_name" {
  description = "Blob container used for the storage access audit (M3)."
  value       = azurerm_storage_container.audit_demo.name
}

output "audit_share_name" {
  description = "File share used for the storage access audit (M3)."
  value       = azurerm_storage_share.audit_demo.name
}

output "query_pack_name" {
  description = "Query pack holding the saved storage access queries."
  value       = azurerm_log_analytics_query_pack.this.name
}

output "web_app_name" {
  description = "Web App used to validate private access to the Function App (M4)."
  value       = azurerm_windows_web_app.this.name
}

output "web_app_kudu_url" {
  description = "Development Tools (Kudu) for the Web App."
  value       = "https://${azurerm_windows_web_app.this.name}.scm.azurewebsites.net"
}

output "function_private_ip" {
  description = "Private IP address of the Function App's private endpoint."
  value       = azurerm_private_endpoint.func.private_service_connection[0].private_ip_address
}

output "random_number_container_name" {
  description = "Blob container for the random number files (M5)."
  value       = azurerm_storage_container.random_numbers.name
}

output "random_number_schedule" {
  description = "Schedule of the random-number timer function and its time zone."
  value       = "${var.random_number_schedule} (${var.timer_time_zone})"
}
