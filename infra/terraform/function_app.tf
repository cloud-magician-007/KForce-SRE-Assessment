resource "azurerm_service_plan" "func" {
  name                         = "asp-${local.name_prefix}"
  resource_group_name          = data.azurerm_resource_group.this.name
  location                     = local.location
  os_type                      = "Windows"
  sku_name                     = "EP1"
  maximum_elastic_worker_count = var.function_app_max_instances
  tags                         = local.tags
}

resource "azurerm_windows_function_app" "this" {
  name                        = "func-${local.name_prefix}"
  resource_group_name         = data.azurerm_resource_group.this.name
  location                    = local.location
  service_plan_id             = azurerm_service_plan.func.id
  functions_extension_version = "~4"

  https_only                                     = true
  public_network_access_enabled                  = false # reachable only through its private endpoint (network.tf)
  ftp_publish_basic_authentication_enabled       = false
  webdeploy_publish_basic_authentication_enabled = false
  builtin_logging_enabled                        = false # needs an account key; M2 adds Application Insights

  # Host storage through the managed identity (no connection string or account key). The provider
  # writes AzureWebJobsStorage__accountName; the two app settings below select the user-assigned identity.
  storage_account_name          = azurerm_storage_account.func.name
  storage_uses_managed_identity = true

  # No Azure Files content share (it requires an account key): the app runs from the package blob.
  # With identity-based storage and no account key the provider adds no content-share settings.
  # content_share_force_disabled is deliberately not set: Azure does not return it, so setting it
  # causes a change on every plan.

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.func.id]
  }
  key_vault_reference_identity_id = azurerm_user_assigned_identity.func.id

  site_config {
    application_stack {
      powershell_core_version = "7.4"
    }
    minimum_tls_version               = "1.2"
    scm_minimum_tls_version           = "1.2"
    ftps_state                        = "Disabled"
    http2_enabled                     = true
    use_32_bit_worker                 = false
    elastic_instance_minimum          = 1
    health_check_path                 = "/api/health"
    health_check_eviction_time_in_min = 10

    # Sets APPLICATIONINSIGHTS_CONNECTION_STRING.
    application_insights_connection_string = azurerm_application_insights.this.connection_string
  }

  app_settings = {
    AzureWebJobsStorage__credential = "managedidentity"
    AzureWebJobsStorage__clientId   = azurerm_user_assigned_identity.func.client_id

    # Run from the uploaded package, read with the managed identity (no SAS token).
    WEBSITE_RUN_FROM_PACKAGE                     = azurerm_storage_blob.functions.url
    WEBSITE_RUN_FROM_PACKAGE_BLOB_MI_RESOURCE_ID = azurerm_user_assigned_identity.func.id

    # Telemetry is sent with the managed identity's Entra ID token (App Insights local auth is off).
    APPLICATIONINSIGHTS_AUTHENTICATION_STRING = "ClientId=${azurerm_user_assigned_identity.func.client_id};Authorization=AAD"

    # Key Vault reference. Versionless, so a rotated secret is picked up without redeploying.
    API_KEY = "@Microsoft.KeyVault(VaultName=${azurerm_key_vault.this.name};SecretName=${azurerm_key_vault_secret.api_key.name})"

    # M5: random-number timer function. The schedule is read from this setting (NCRONTAB), so it
    # can be changed without redeploying the code. WEBSITE_TIME_ZONE makes the schedule local time
    # (with daylight saving) instead of UTC. AZURE_CLIENT_ID selects the managed identity.
    AZURE_CLIENT_ID               = azurerm_user_assigned_identity.func.client_id
    RANDOM_NUMBER_SCHEDULE        = var.random_number_schedule
    RANDOM_NUMBER_STORAGE_ACCOUNT = azurerm_storage_account.func.name
    RANDOM_NUMBER_CONTAINER       = azurerm_storage_container.random_numbers.name
    WEBSITE_TIME_ZONE             = var.timer_time_zone
  }

  tags = local.tags

  depends_on = [
    azurerm_key_vault_access_policy.func,
    time_sleep.rbac_propagation,
    # Audit logging is on before the app (re)starts, so its Key Vault reference read is recorded.
    azurerm_monitor_diagnostic_setting.key_vault,
  ]
}
