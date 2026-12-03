# Identity of whoever runs Terraform (a user at the console, or a pipeline's service principal).
data "azurerm_client_config" "current" {}

# The Function App's identity. User-assigned, so it exists (and has its Key Vault and storage
# access) before the app is created: the Key Vault reference resolves on the app's first start.
resource "azurerm_user_assigned_identity" "func" {
  name                = "id-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  tags                = local.tags
}
