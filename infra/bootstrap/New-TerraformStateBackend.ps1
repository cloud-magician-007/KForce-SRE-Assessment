#Requires -Version 7.4
<#
.SYNOPSIS
    Creates or verifies the storage account that holds Terraform state, then writes backend.hcl.

.DESCRIPTION
    Terraform cannot create the backend that stores its own state, so this one-time step uses the
    Azure CLI. The script is idempotent: re-running it verifies and corrects settings.

    In the target resource group it ensures:
      - a StorageV2 account: HTTPS only, TLS 1.2 minimum, no anonymous blob access,
        blob versioning, 7-day blob and container soft delete
      - a private container for state, created through ARM (no data-plane role needed)
      - AuthMode Entra: shared-key access disabled and Storage Blob Data Contributor granted to the
        signed-in identity on the account
      - AuthMode AccessKey: shared-key access enabled; Terraform reads the key through ARM (listKeys)

    Then writes infra/terraform/backend.hcl (git-ignored).

.PARAMETER ResourceGroupName
    Existing resource group to create the state account in.

.PARAMETER StorageAccountName
    Optional. Defaults to the repo naming convention: st + tfstate + workload + environment + region +
    instance, for example sttfstatesrelabeus01. Must be globally unique; if it is taken, pass
    another -Instance.

.PARAMETER Workload
    Workload short name, same as var.workload in Terraform. Default 'sre'.

.PARAMETER Environment
    Environment short name, same as var.environment in Terraform. Default 'lab'.

.PARAMETER Instance
    Two-digit instance number, same as var.instance in Terraform. Default '01'.

.PARAMETER Tag
    Extra tags for a newly created account, for example tags required by Azure Policy:
    -Tag @{ 'cost-center' = '<value>' }. Existing accounts keep their tags.

.PARAMETER AuthMode
    Auto (default) uses Entra when the signed-in identity can create role assignments on the
    resource group, otherwise AccessKey.

.EXAMPLE
    ./infra/bootstrap/New-TerraformStateBackend.ps1 -ResourceGroupName <resource-group>

.EXAMPLE
    ./infra/bootstrap/New-TerraformStateBackend.ps1 -ResourceGroupName <resource-group> -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [ValidatePattern('^[a-z0-9]{3,24}$')][string]$StorageAccountName,
    [ValidatePattern('^[a-z0-9]{2,6}$')][string]$Workload = 'sre',
    [ValidatePattern('^[a-z0-9]{2,5}$')][string]$Environment = 'lab',
    [hashtable]$Tag = @{},
    [ValidatePattern('^[0-9]{2}$')][string]$Instance = '01',
    [ValidatePattern('^[a-z0-9-]{3,63}$')][string]$ContainerName = 'tfstate',
    [string]$StateKey = 'sre-assessment.tfstate',
    [ValidateSet('Auto', 'Entra', 'AccessKey')][string]$AuthMode = 'Auto',
    [string]$BackendConfigPath = (Join-Path $PSScriptRoot '../terraform/backend.hcl')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../scripts/modules/AzAccess/AzAccess.psm1') -Force

$blobDataContributor = 'Storage Blob Data Contributor'
$retentionDays = 7

function Write-Step([string]$Message) { Write-Host "-> $Message" -ForegroundColor Cyan }

# ---- Context ---------------------------------------------------------------------------------------
$account = Invoke-AzCli account show
$rg = Invoke-AzCli group show --name $ResourceGroupName
if (-not $StorageAccountName) {
    $StorageAccountName = "sttfstate$Workload$Environment$(Get-AzRegionAbbreviation -Region $rg.location)$Instance"
    if ($StorageAccountName.Length -gt 24) {
        throw "Derived state account name '$StorageAccountName' exceeds 24 characters. Use shorter -Workload/-Environment values or pass -StorageAccountName."
    }
}
Write-Step "Resource group '$ResourceGroupName' in $($rg.location); state account '$StorageAccountName'"

if ($AuthMode -eq 'Auto') {
    $permissions = @((Invoke-AzCli rest --method get --url "https://management.azure.com$($rg.id)/providers/Microsoft.Authorization/permissions?api-version=2022-04-01").value)
    $canAssign = Test-AzActionAllowed -Permission $permissions -Action 'Microsoft.Authorization/roleAssignments/write'
    $AuthMode = if ($canAssign) { 'Entra' } else { 'AccessKey' }
    Write-Step "AuthMode Auto resolved to '$AuthMode' (role assignments allowed: $canAssign)"
}
$useEntra = $AuthMode -eq 'Entra'
$sharedKey = if ($useEntra) { 'false' } else { 'true' }

# ---- Storage account ---------------------------------------------------------------------------------
$existing = $null
try { $existing = Invoke-AzCli storage account show --name $StorageAccountName --resource-group $ResourceGroupName }
catch { if ($_.Exception.Message -notmatch 'ResourceNotFound|was not found|could not be found') { throw } }

if ($null -eq $existing) {
    $nameCheck = Invoke-AzCli storage account check-name --name $StorageAccountName
    if (-not $nameCheck.nameAvailable) {
        throw "Storage account name '$StorageAccountName' is not available ($($nameCheck.reason)). Pass -StorageAccountName with another name."
    }
    $tagArguments = (@{ purpose = 'terraform-state'; 'managed-by' = 'bootstrap' } + $Tag).GetEnumerator() |
        ForEach-Object { "$($_.Key)=$($_.Value)" }
    if ($PSCmdlet.ShouldProcess($StorageAccountName, 'Create storage account for Terraform state')) {
        Write-Step 'Creating storage account'
        Invoke-AzCli storage account create `
            --name $StorageAccountName --resource-group $ResourceGroupName --location $rg.location `
            --kind StorageV2 --sku Standard_LRS --access-tier Hot `
            --https-only true --min-tls-version TLS1_2 --allow-blob-public-access false `
            --allow-shared-key-access $sharedKey `
            --tags @tagArguments | Out-Null
    }
}
elseif ($PSCmdlet.ShouldProcess($StorageAccountName, 'Enforce security settings on existing storage account')) {
    Write-Step 'Storage account exists; enforcing security settings'
    Invoke-AzCli storage account update `
        --name $StorageAccountName --resource-group $ResourceGroupName `
        --https-only true --min-tls-version TLS1_2 --allow-blob-public-access false `
        --allow-shared-key-access $sharedKey | Out-Null
}

if ($PSCmdlet.ShouldProcess($StorageAccountName, "Enable blob versioning and $retentionDays-day soft delete")) {
    Write-Step 'Enabling blob versioning and soft delete'
    Invoke-AzCli storage account blob-service-properties update `
        --account-name $StorageAccountName --resource-group $ResourceGroupName `
        --enable-versioning true `
        --enable-delete-retention true --delete-retention-days $retentionDays `
        --enable-container-delete-retention true --container-delete-retention-days $retentionDays | Out-Null
}

# ---- Container (management plane: needs no data-plane role) --------------------------------------
$containerExists = $false
if (-not $WhatIfPreference -or $existing) {
    $containerExists = (Invoke-AzCli storage container-rm exists --storage-account $StorageAccountName `
            --resource-group $ResourceGroupName --name $ContainerName).exists
}
if (-not $containerExists -and $PSCmdlet.ShouldProcess("$StorageAccountName/$ContainerName", 'Create private container')) {
    Write-Step "Creating container '$ContainerName'"
    Invoke-AzCli storage container-rm create --storage-account $StorageAccountName `
        --resource-group $ResourceGroupName --name $ContainerName --public-access off | Out-Null
}

# ---- Data-plane role for Entra auth -----------------------------------------------------------------
if ($useEntra) {
    $principalId = if ($account.user.type -eq 'user') {
        (Invoke-AzCli ad signed-in-user show).id
    }
    else {
        (Invoke-AzCli ad sp show --id $account.user.name).id
    }
    $principalType = if ($account.user.type -eq 'user') { 'User' } else { 'ServicePrincipal' }
    $scope = "$($rg.id)/providers/Microsoft.Storage/storageAccounts/$StorageAccountName"
    # In a -WhatIf run against a new account there is nothing to query yet: the grant is simply reported.
    $assigned = @()
    if (-not $WhatIfPreference -or $existing) {
        $assigned = @(Invoke-AzCli role assignment list --assignee $principalId --role $blobDataContributor --scope $scope)
    }
    # The target names the account rather than the full scope, so console output carries no subscription ID.
    if ($assigned.Count -eq 0 -and $PSCmdlet.ShouldProcess($StorageAccountName, "Grant '$blobDataContributor' to signed-in identity")) {
        Write-Step "Granting '$blobDataContributor' on the state account"
        Invoke-AzCli role assignment create --assignee-object-id $principalId --assignee-principal-type $principalType `
            --role $blobDataContributor --scope $scope | Out-Null
        Write-Host '   Role assignments can take a few minutes to apply. If terraform init returns 403, wait and retry.' -ForegroundColor Yellow
    }
}

# ---- backend.hcl ----------------------------------------------------------------------------------------
$backend = @"
# Generated by infra/bootstrap/New-TerraformStateBackend.ps1 - do not commit.
subscription_id      = "$($account.id)"
resource_group_name  = "$ResourceGroupName"
storage_account_name = "$StorageAccountName"
container_name       = "$ContainerName"
key                  = "$StateKey"
use_azuread_auth     = $($useEntra.ToString().ToLowerInvariant())
"@
if ($PSCmdlet.ShouldProcess($BackendConfigPath, 'Write Terraform backend configuration')) {
    Set-Content -Path $BackendConfigPath -Value $backend -Encoding utf8NoBOM
    Write-Step "Wrote $([System.IO.Path]::GetFullPath($BackendConfigPath))"
}

Write-Host ''
Write-Host 'Next:' -ForegroundColor Green
Write-Host '  terraform -chdir=infra/terraform init -backend-config=backend.hcl'
