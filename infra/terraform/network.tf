# M4: network isolation. Two networks connected by peering:
#   vnet-func  the Function App's private network: its private endpoint lives here
#   vnet-web   the Web App's network: its outbound VNet integration subnet lives here
# Private DNS (privatelink.azurewebsites.net) resolves the Function App's name to the private
# endpoint IP inside both networks.

locals {
  function_pe_subnet_prefix  = cidrsubnet(var.function_vnet_address_space, 3, 0) # /27 of a /24
  web_outbound_subnet_prefix = cidrsubnet(var.web_vnet_address_space, 3, 0)
}

# ---- Function App network -------------------------------------------------------------------------

resource "azurerm_virtual_network" "func" {
  name                = "vnet-func-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  address_space       = [var.function_vnet_address_space]

  tags = local.tags
}

resource "azurerm_subnet" "pe" {
  name                 = "snet-pe"
  resource_group_name  = data.azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.func.name
  address_prefixes     = [local.function_pe_subnet_prefix]

  # Apply the subnet's NSG to private endpoint traffic too.
  private_endpoint_network_policies = "Enabled"
  # Nothing in this subnet needs to reach the internet.
  default_outbound_access_enabled = false
}

# ---- Web App network ------------------------------------------------------------------------------

resource "azurerm_virtual_network" "web" {
  name                = "vnet-web-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location
  address_space       = [var.web_vnet_address_space]

  tags = local.tags
}

# Outbound VNet integration subnet: dedicated to App Service.
resource "azurerm_subnet" "web_outbound" {
  name                 = "snet-web-outbound"
  resource_group_name  = data.azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.web.name
  address_prefixes     = [local.web_outbound_subnet_prefix]
  # Only private (RFC 1918) traffic is routed into the VNet; internet traffic keeps using App
  # Service's own outbound path, so the subnet needs no default outbound access.
  default_outbound_access_enabled = false

  delegation {
    name = "app-service"
    service_delegation {
      name    = "Microsoft.Web/serverFarms"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

# ---- Network security groups ----------------------------------------------------------------------
# Default rules only: they allow traffic within and between the peered networks and deny inbound
# traffic from the internet. Custom rules can be added here as needs appear.

resource "azurerm_network_security_group" "pe" {
  name                = "nsg-pe-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location

  tags = local.tags
}

resource "azurerm_network_security_group" "web_outbound" {
  name                = "nsg-web-outbound-${local.name_prefix}"
  resource_group_name = data.azurerm_resource_group.this.name
  location            = local.location

  tags = local.tags
}

resource "azurerm_subnet_network_security_group_association" "pe" {
  subnet_id                 = azurerm_subnet.pe.id
  network_security_group_id = azurerm_network_security_group.pe.id
}

resource "azurerm_subnet_network_security_group_association" "web_outbound" {
  subnet_id                 = azurerm_subnet.web_outbound.id
  network_security_group_id = azurerm_network_security_group.web_outbound.id
}

# ---- Peering (both directions are required) -------------------------------------------------------

resource "azurerm_virtual_network_peering" "func_to_web" {
  name                         = "peer-func-to-web"
  resource_group_name          = data.azurerm_resource_group.this.name
  virtual_network_name         = azurerm_virtual_network.func.name
  remote_virtual_network_id    = azurerm_virtual_network.web.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
}

resource "azurerm_virtual_network_peering" "web_to_func" {
  name                         = "peer-web-to-func"
  resource_group_name          = data.azurerm_resource_group.this.name
  virtual_network_name         = azurerm_virtual_network.web.name
  remote_virtual_network_id    = azurerm_virtual_network.func.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
}

# ---- Private DNS ----------------------------------------------------------------------------------
# Use an existing central zone when one is given (the usual enterprise setup), otherwise create the
# zone here.

data "azurerm_private_dns_zone" "sites" {
  count = var.private_dns_zone_resource_group_name == null ? 0 : 1

  name                = "privatelink.azurewebsites.net"
  resource_group_name = var.private_dns_zone_resource_group_name
}

resource "azurerm_private_dns_zone" "sites" {
  count = var.private_dns_zone_resource_group_name == null ? 1 : 0

  name                = "privatelink.azurewebsites.net"
  resource_group_name = data.azurerm_resource_group.this.name

  tags = local.tags
}

locals {
  sites_dns_zone_id = var.private_dns_zone_resource_group_name == null ? azurerm_private_dns_zone.sites[0].id : data.azurerm_private_dns_zone.sites[0].id

  dns_linked_networks = {
    func = azurerm_virtual_network.func
    web  = azurerm_virtual_network.web
  }
}

# The Web App's network needs the link to resolve the private IP; the Function App's network is
# linked too so anything placed there later resolves it the same way.
resource "azurerm_private_dns_zone_virtual_network_link" "sites" {
  for_each = local.dns_linked_networks

  name                 = "link-${each.value.name}"
  private_dns_zone_id  = local.sites_dns_zone_id
  virtual_network_id   = each.value.id
  registration_enabled = false

  tags = local.tags
}

# ---- Function App private endpoint ----------------------------------------------------------------

resource "azurerm_private_endpoint" "func" {
  name                          = "pe-func-${local.name_prefix}"
  resource_group_name           = data.azurerm_resource_group.this.name
  location                      = local.location
  subnet_id                     = azurerm_subnet.pe.id
  custom_network_interface_name = "nic-pe-func-${local.name_prefix}"

  private_service_connection {
    name                           = "func-sites"
    private_connection_resource_id = azurerm_windows_function_app.this.id
    subresource_names              = ["sites"]
    is_manual_connection           = false
  }

  # Writes the A records for the app and its scm (Kudu) site into the zone.
  private_dns_zone_group {
    name                 = "privatelink-azurewebsites-net"
    private_dns_zone_ids = [local.sites_dns_zone_id]
  }

  tags = local.tags

  depends_on = [azurerm_subnet_network_security_group_association.pe]
}
