#Requires -Version 7.4
<#
.SYNOPSIS
    Before a redeploy: recovers the soft-deleted Key Vault and imports it into Terraform state.

.DESCRIPTION
    terraform destroy leaves the Key Vault soft-deleted (purging needs subscription-scope rights),
    which reserves its name for the retention period. Terraform's own recovery
    (recover_soft_deleted_key_vaults) first reads the deleted vault at subscription scope
    (Microsoft.KeyVault/locations/deletedVaults/read). An identity that only has rights on the
    resource group cannot do that, so the apply fails. This fills that gap:

      1. Reads the vault name, resource group, location and tags from the Terraform configuration
         (terraform console), so names are never duplicated here.
      2. Vault already in state: nothing to do.
      3. Vault exists in the resource group but not in state: imports it.
      4. Vault missing and its name is taken: recovers it with a resource-group-scoped request
         (PUT with createMode "recover"), then imports it.
      5. Name free: nothing to do; terraform apply creates a new vault.

    Afterwards run the usual terraform plan/apply. Terraform recreates the access policies and
    recovers the soft-deleted API-KEY secret inside the vault.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
    pwsh ./infra/bootstrap/Restore-KeyVault.ps1

.EXAMPLE
    pwsh ./infra/bootstrap/Restore-KeyVault.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../terraform'),
    [string]$VarFile = 'envs/lab.tfvars'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../scripts/modules/AzAccess/AzAccess.psm1') -Force

$TerraformPath = (Resolve-Path $TerraformPath).Path
$apiVersion = '2023-07-01'

# The API key variable is required by the configuration but not used by console or import.
$restoreApiKey = -not $env:TF_VAR_api_key
if ($restoreApiKey) { $env:TF_VAR_api_key = 'not-used-by-console-or-import' }
try {
    # ---- Names from the Terraform configuration ---------------------------------------------------
    $expression = 'jsonencode({ name = "kv-${local.name_prefix}", resource_group = var.resource_group_name, subscription = var.subscription_id, location = local.location, tags = local.tags })'
    $raw = $expression | & terraform "-chdir=$TerraformPath" console "-var-file=$VarFile"
    if ($LASTEXITCODE -ne 0) { throw 'terraform console failed. Run terraform init with the backend first.' }
    $config = ($raw | Out-String | ConvertFrom-Json) | ConvertFrom-Json
    $vaultId = "/subscriptions/$($config.subscription)/resourceGroups/$($config.resource_group)/providers/Microsoft.KeyVault/vaults/$($config.name)"
    Write-Host "Key Vault $($config.name) in $($config.location)" -ForegroundColor Cyan

    # ---- Already managed? -------------------------------------------------------------------------
    $inState = @(& terraform "-chdir=$TerraformPath" state list) -contains 'azurerm_key_vault.this'
    if ($LASTEXITCODE -ne 0) { throw 'terraform state list failed.' }
    if ($inState) {
        Write-Host '  Already in Terraform state. Nothing to do.' -ForegroundColor Green
        return
    }

    # ---- Exists, deleted, or free? ----------------------------------------------------------------
    $exists = $true
    try { $null = Invoke-AzCli rest --method get --url "https://management.azure.com$($vaultId)?api-version=$apiVersion" }
    catch { if ($_.Exception.Message -match 'ResourceNotFound|was not found|\(404\)') { $exists = $false } else { throw } }

    if (-not $exists) {
        $availability = Invoke-AzCli rest --method post `
            --url "https://management.azure.com/subscriptions/$($config.subscription)/providers/Microsoft.KeyVault/checkNameAvailability?api-version=$apiVersion" `
            --body (@{ name = $config.name; type = 'Microsoft.KeyVault/vaults' } | ConvertTo-Json -Compress)
        if ($availability.nameAvailable) {
            Write-Host '  Name is free. Nothing to recover; terraform apply creates the vault.' -ForegroundColor Green
            return
        }

        Write-Host "  Not in the resource group and the name is taken: recovering the soft-deleted vault ($($availability.reason))."
        if (-not $PSCmdlet.ShouldProcess($config.name, 'Recover soft-deleted Key Vault')) { return }
        $tenantId = (Invoke-AzCli account show).tenantId
        $body = @{
            location   = $config.location
            tags       = $config.tags
            properties = @{ createMode = 'recover'; tenantId = $tenantId; sku = @{ family = 'A'; name = 'standard' } }
        } | ConvertTo-Json -Depth 5 -Compress
        try {
            $recovered = Invoke-AzCli rest --method put --url "https://management.azure.com$($vaultId)?api-version=$apiVersion" --body $body
        }
        catch {
            throw "Recovery failed. If the name belongs to a vault in another subscription or resource group, recover or purge it there. $($_.Exception.Message)"
        }
        Write-Host "  Recovered: $($recovered.properties.provisioningState)" -ForegroundColor Green
    }

    # ---- Import into state ------------------------------------------------------------------------
    if (-not $PSCmdlet.ShouldProcess('azurerm_key_vault.this', "terraform import $($config.name)")) { return }
    & terraform "-chdir=$TerraformPath" import "-var-file=$VarFile" -input=false azurerm_key_vault.this $vaultId | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'terraform import failed.' }
    Write-Host '  Imported into Terraform state. Next: terraform plan and apply as usual.' -ForegroundColor Green
}
finally {
    if ($restoreApiKey) { Remove-Item Env:TF_VAR_api_key -ErrorAction SilentlyContinue }
}
