# Key Vault using the access-policy permission model (the assessment asks for a vault access
# policy). Access policies grant per-object permissions on the whole vault.
resource "azurerm_key_vault" "this" {
  name                       = "kv-${local.name_prefix}"
  resource_group_name        = data.azurerm_resource_group.this.name
  location                   = local.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = false
  soft_delete_retention_days = 7
  purge_protection_enabled   = var.key_vault_purge_protection

  # Public endpoint, identity-only access (access policies). See the exception below.
  public_network_access_enabled = true

  # Accepted risk (reviewed in M4): every call needs an Entra ID identity with an access policy;
  # there are no keys. Default Deny would need the Function App to resolve its Key Vault
  # reference through VNet integration, and the deployer's IP allow-listed for Terraform, which
  # breaks deployments whenever that IP changes. Production path: private endpoint for the vault
  # plus a deployment agent inside the network. See docs/milestones/M4-network-isolation.md.
  #trivy:ignore:AVD-AZU-0013
  #trivy:ignore:AZU-0013
  network_acls {
    default_action = "Allow"
    bypass         = "AzureServices"
  }

  tags = local.tags
}

# Deployer: enough to create, update and remove the secret, nothing more (no keys or certificates).
resource "azurerm_key_vault_access_policy" "deployer" {
  key_vault_id       = azurerm_key_vault.this.id
  tenant_id          = data.azurerm_client_config.current.tenant_id
  object_id          = data.azurerm_client_config.current.object_id
  secret_permissions = ["Get", "List", "Set", "Delete", "Recover"]
}

# Function App identity: read secrets only.
resource "azurerm_key_vault_access_policy" "func" {
  key_vault_id       = azurerm_key_vault.this.id
  tenant_id          = data.azurerm_client_config.current.tenant_id
  object_id          = azurerm_user_assigned_identity.func.principal_id
  secret_permissions = ["Get"]
}

# value_wo is write-only: the value is sent to Key Vault but never stored in state or plan files.
resource "azurerm_key_vault_secret" "api_key" {
  name             = "API-KEY"
  key_vault_id     = azurerm_key_vault.this.id
  value_wo         = var.api_key
  value_wo_version = var.api_key_version
  content_type     = "text/plain"

  depends_on = [azurerm_key_vault_access_policy.deployer]
}
