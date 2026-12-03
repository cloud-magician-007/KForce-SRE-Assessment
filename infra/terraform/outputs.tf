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
