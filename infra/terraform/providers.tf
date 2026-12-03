provider "azurerm" {
  subscription_id = var.subscription_id

  # The deployment identity is scoped to a single resource group and cannot register
  # resource providers at subscription scope. This is the v5 default; stated explicitly
  # so the intent is clear to readers.
  resource_provider_registrations = "none"

  features {
    key_vault {
      # Purging a vault needs a subscription-scope permission the deployment identity does not
      # have, so destroy leaves vaults/secrets soft-deleted and the next apply recovers them.
      purge_soft_delete_on_destroy          = false
      purge_soft_deleted_secrets_on_destroy = false
      recover_soft_deleted_key_vaults       = true
      recover_soft_deleted_secrets          = true
    }
  }
}
