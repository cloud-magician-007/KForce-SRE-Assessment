#Requires -Version 7.4
<#
.SYNOPSIS
    Writes a file containing a random 20-digit number to the storage account, from this machine.

.DESCRIPTION
    Uses the same module as the Function App's random-number timer function
    (src/functions/Modules/RandomNumber), so both produce identical files. Here the Entra ID token
    comes from the Azure CLI login; in the Function App it comes from the managed identity.

    The file is written to <container>/laptop/random-number-<UTC timestamp>Z.txt and contains only
    the number. Needs Storage Blob Data Contributor on the account (granted to the deployer).

.PARAMETER StorageAccountName
    Defaults to the storage_account_name Terraform output.

.PARAMETER ContainerName
    Defaults to the random_number_container_name Terraform output.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
    pwsh ./scripts/New-RandomNumberFile.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$StorageAccountName,
    [string]$ContainerName,
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../src/functions/Modules/RandomNumber/RandomNumber.psm1') -Force

if (-not $StorageAccountName -or -not $ContainerName) {
    $outputJson = & terraform "-chdir=$((Resolve-Path $TerraformPath).Path)" output -json
    if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Pass -StorageAccountName and -ContainerName, or run terraform init first.' }
    $outputs = $outputJson | ConvertFrom-Json
    if (-not $StorageAccountName) { $StorageAccountName = $outputs.storage_account_name.value }
    if (-not $ContainerName) { $ContainerName = $outputs.random_number_container_name.value }
}

# Token for Azure Storage from the Azure CLI login; held in memory only.
$token = (Invoke-AzCli account get-access-token --resource 'https://storage.azure.com/').accessToken

$file = New-RandomNumberFile -StorageAccountName $StorageAccountName -ContainerName $ContainerName -Source 'laptop' -AccessToken $token
if ($file) {
    Write-Host "Wrote $($file.Url)" -ForegroundColor Green
    Write-Host "Number: $($file.Number)"
    $file
}
