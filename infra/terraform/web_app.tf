# M4: a Web App on its own network that reaches the private Function App. Its Development Tools
# (Kudu) are used to prove private DNS resolution and connectivity.

resource "azurerm_service_plan" "web" {
  name                = "asp-web-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  os_type             = "Windows"
  sku_name            = var.web_app_sku

  tags = local.tags
}

resource "azurerm_windows_web_app" "this" {
  name                = "app-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  service_plan_id     = azurerm_service_plan.web.id

  https_only              = true
  client_affinity_enabled = false

  # The Web App is the client in this scenario and is reached over the internet (portal, Kudu).
  public_network_access_enabled = true

  # No publishing credentials: Kudu and deployments use Entra ID.
  ftp_publish_basic_authentication_enabled       = false
  webdeploy_publish_basic_authentication_enabled = false

  # Outbound VNet integration. Private IP ranges (RFC 1918), which include the Function App's
  # private endpoint, are routed through the VNet by default. DNS queries use the VNet's DNS,
  # so the linked private zone applies.
  virtual_network_subnet_id = azurerm_subnet.web_outbound.id

  site_config {
    always_on               = true
    minimum_tls_version     = "1.2"
    scm_minimum_tls_version = "1.2"
    ftps_state              = "Disabled"
    http2_enabled           = true
    use_32_bit_worker       = false
    vnet_route_all_enabled  = false

    # Recycle the worker if it keeps failing: 20 server errors within 5 minutes. The minimum
    # execution time stops a fresh worker from being recycled during start-up.
    auto_heal_setting {
      action {
        action_type                    = "Recycle"
        minimum_process_execution_time = "00:05:00"
      }
      trigger {
        status_code {
          status_code_range = "500-599"
          count             = 20
          interval          = "00:05:00"
        }
      }
    }
  }

  tags = local.tags

  depends_on = [azurerm_subnet_network_security_group_association.web_outbound]
}
