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
