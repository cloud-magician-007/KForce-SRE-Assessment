config {
  call_module_type = "all"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "azurerm" {
  enabled = true
  version = "0.33.0"
  source  = "github.com/terraform-linters/tflint-ruleset-azurerm"
}

# prevent_destroy would block `terraform destroy`, and this environment is torn down and rebuilt
# from code. Stateful resources are protected by soft delete instead (Key Vault and blob/container
# retention). Enable this rule for long-lived production environments.
rule "azurerm_resources_missing_prevent_destroy" {
  enabled = false
}
