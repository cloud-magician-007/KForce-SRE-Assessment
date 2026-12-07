variable "subscription_id" {
  description = "Subscription that contains the target resource group."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$", var.subscription_id))
    error_message = "subscription_id must be a GUID."
  }
}

variable "resource_group_name" {
  description = "Existing resource group to deploy into. The group is pre-created and is not managed by this configuration."
  type        = string
}

variable "location" {
  description = "Azure region for all resources. Defaults to the resource group's region."
  type        = string
  default     = null
}

variable "workload" {
  description = "Short workload name used in resource names (lowercase letters and digits, 2-6 chars)."
  type        = string
  default     = "sre"

  validation {
    condition     = can(regex("^[a-z0-9]{2,6}$", var.workload))
    error_message = "workload must be 2-6 lowercase letters or digits."
  }
}

variable "environment" {
  description = "Environment name used in resource names and tags."
  type        = string
  default     = "lab"

  validation {
    condition     = can(regex("^[a-z0-9]{2,5}$", var.environment))
    error_message = "environment must be 2-5 lowercase letters or digits."
  }
}

variable "instance" {
  description = "Two-digit instance number appended to globally unique names. Increment it to deploy side by side with soft-deleted resources that still hold the previous names."
  type        = string
  default     = "01"

  validation {
    condition     = can(regex("^[0-9]{2}$", var.instance))
    error_message = "instance must be two digits, e.g. 01."
  }
}

variable "owner" {
  description = "Owner tag value (person or team accountable for the resources)."
  type        = string
}

variable "tags" {
  description = "Additional tags merged onto every resource (for example tags required by Azure Policy)."
  type        = map(string)
  default     = {}
}

# ---- M1: Function App and Key Vault ---------------------------------------------------------------

variable "api_key" {
  description = "Value stored in the Key Vault secret API-KEY. Supply it at deploy time (export TF_VAR_api_key); it is never written to state or plan files."
  type        = string
  sensitive   = true
  ephemeral   = true
  nullable    = false

  validation {
    condition     = length(trimspace(var.api_key)) > 0
    error_message = "api_key must not be empty."
  }
}

variable "api_key_version" {
  description = "Increment to write a new API-KEY value. Terraform cannot see write-only values, so this number is how it knows the secret changed."
  type        = number
  default     = 1
}

variable "key_vault_purge_protection" {
  description = "Enable Key Vault purge protection. Once enabled it cannot be turned off, and the vault name stays reserved for the retention period after deletion. Keep false while iterating; set true for the final deployment."
  type        = bool
  default     = false
}

variable "function_app_max_instances" {
  description = "Upper limit on Elastic Premium instances the Function App can scale out to."
  type        = number
  default     = 3

  validation {
    condition     = var.function_app_max_instances >= 1 && var.function_app_max_instances <= 20
    error_message = "function_app_max_instances must be between 1 and 20."
  }
}

# ---- M4: network isolation --------------------------------------------------------------------------

variable "private_dns_zone_resource_group_name" {
  description = "Resource group of an existing privatelink.azurewebsites.net zone (for example a central DNS resource group). Null creates the zone in this deployment's resource group."
  type        = string
  default     = null
}

variable "function_vnet_address_space" {
  description = "Address space of the Function App's private network (private endpoint subnet)."
  type        = string
  default     = "10.10.0.0/24"

  validation {
    condition     = can(cidrhost(var.function_vnet_address_space, 0))
    error_message = "function_vnet_address_space must be a valid CIDR block."
  }
}

variable "web_vnet_address_space" {
  description = "Address space of the Web App's network (outbound VNet integration subnet). Must not overlap the Function App network."
  type        = string
  default     = "10.20.0.0/24"

  validation {
    condition     = can(cidrhost(var.web_vnet_address_space, 0))
    error_message = "web_vnet_address_space must be a valid CIDR block."
  }
}

variable "web_app_sku" {
  description = "App Service plan SKU for the Web App. Basic (B1) or higher supports VNet integration."
  type        = string
  default     = "B1"
}

# ---- M5: scheduled random number --------------------------------------------------------------------

variable "random_number_schedule" {
  description = "NCRONTAB schedule (second minute hour day month weekday) for the random-number timer function. Default: Monday, Wednesday and Friday at 03:30, 09:30, 15:30 and 21:30."
  type        = string
  default     = "0 30 3,9,15,21 * * Mon,Wed,Fri"

  validation {
    condition     = length(split(" ", trimspace(var.random_number_schedule))) == 6
    error_message = "random_number_schedule must be a six-field NCRONTAB expression (with seconds)."
  }
}

variable "timer_time_zone" {
  description = "Windows time zone ID for timer schedules (WEBSITE_TIME_ZONE). Follows daylight saving time."
  type        = string
  default     = "Eastern Standard Time"
}
