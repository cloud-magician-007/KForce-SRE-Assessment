terraform {
  # 1.11+ is required for write-only arguments, which keep the API-KEY value out of state.
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.15"
    }
  }

  # Partial configuration. Values come from backend.hcl, which is created by
  # infra/bootstrap/New-TerraformStateBackend.ps1 and is never committed.
  # See backend.hcl.example.
  backend "azurerm" {}
}
