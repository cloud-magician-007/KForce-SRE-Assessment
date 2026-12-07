#Requires -Version 7.4
<#
.SYNOPSIS
    Validates the Milestone 1 deployment: Function App, Key Vault secret and access policy, and the
    Key Vault reference in the app settings.

.DESCRIPTION
    Read-only. Reads names from the Terraform outputs, then checks:
      1. /api/health returns 200 (the API_KEY Key Vault reference resolved inside the app)
      2. App Service reports the API_KEY reference as Resolved
      3. The API_KEY app setting holds a Key Vault reference, not a plain value
      4. /api/protected returns 200 with the correct x-api-key, 401 with a wrong or missing key
      5. The Function App identity has only 'Get' on secrets in the vault access policy
      6. The Function App storage account has shared-key access disabled
      7. The API-KEY value does not appear anywhere in Terraform state

    The expected API key is read from TF_VAR_api_key or, on macOS, from the login Keychain
    (service name given by -KeychainService). The value is never printed.

    From M4 the Function App is private. The HTTP checks then run from the M4 Web App through
    its Kudu console, which is inside the Web App's network. For the correct-key check the key is
    written to a temporary header file on the Web App and handed to curl with -H @file, so it
    never appears on a command line or in Kudu's logs; the file is deleted right after.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
    pwsh ./scripts/Test-Milestone1.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
    [string]$KeychainService = 'sre-assessment-api-key',
    [ValidateRange(30, 900)][int]$WarmUpSeconds = 300
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force

$TerraformPath = (Resolve-Path $TerraformPath).Path
$results = [System.Collections.Generic.List[object]]::new()

function Add-Result([string]$Check, [bool]$Passed, [string]$Detail) {
    $results.Add([pscustomobject]@{ Result = ($Passed ? 'PASS' : 'FAIL'); Check = $Check; Detail = $Detail })
    Write-Host ('  {0}  {1}  ({2})' -f ($Passed ? 'PASS' : 'FAIL'), $Check, $Detail) -ForegroundColor ($Passed ? 'Green' : 'Red')
}

function Get-ExpectedApiKey([string]$Service) {
    if ($env:TF_VAR_api_key) { return $env:TF_VAR_api_key }
    if ($IsMacOS) {
        $value = & security find-generic-password -s $Service -w 2>$null
        if ($LASTEXITCODE -eq 0 -and $value) { return $value }
    }
    throw "No API key available. Set TF_VAR_api_key or store it in the Keychain under '$Service'."
}

function Invoke-Endpoint([string]$Uri, [hashtable]$Headers = @{}) {
    if ($script:webAppName) { return Invoke-KuduHttpRequest -AppName $script:webAppName -Uri $Uri -Headers $Headers }
    $response = Invoke-WebRequest -Uri $Uri -Headers $Headers -SkipHttpErrorCheck -TimeoutSec 30
    [pscustomobject]@{ Status = [int]$response.StatusCode; Body = [string]$response.Content }
}

# ---- Context from Terraform -----------------------------------------------------------------------
Write-Host '== Reading Terraform outputs' -ForegroundColor Cyan
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$resourceGroup = $outputs.resource_group_name.value
$appName = $outputs.function_app_name.value
$vaultName = $outputs.key_vault_name.value
$storageName = $outputs.storage_account_name.value
$expectedKey = Get-ExpectedApiKey -Service $KeychainService
$subscriptionId = (Invoke-AzCli account show).id
$app = Invoke-AzCli functionapp show --name $appName --resource-group $resourceGroup
Write-Host "  Function App $appName, Key Vault $vaultName, storage $storageName"

# M4 makes the Function App private: reach it from the Web App's network instead.
$script:webAppName = $null
if ($app.publicNetworkAccess -eq 'Disabled') {
    if (-not $outputs.PSObject.Properties['web_app_name']) { throw 'The Function App is private but there is no web_app_name output to reach it from.' }
    $script:webAppName = $outputs.web_app_name.value
    Write-Host "  Function App is private: HTTP checks run from Web App $($script:webAppName) (Kudu)" -ForegroundColor Yellow
}

Write-Host '== Checks' -ForegroundColor Cyan

# 1. Health (also warms the app, which triggers Key Vault reference resolution).
$deadline = [datetime]::UtcNow.AddSeconds($WarmUpSeconds)
do {
    try { $health = Invoke-Endpoint $outputs.health_url.value } catch { $health = [pscustomobject]@{ Status = 0; Body = $_.Exception.Message } }
    if ($health.Status -eq 200) { break }
    Start-Sleep -Seconds 10
} while ([datetime]::UtcNow -lt $deadline)
Add-Result 'GET /api/health returns 200' ($health.Status -eq 200) "HTTP $($health.Status) $($health.Body -replace '\s+', '')"

# 2. Key Vault reference status as reported by App Service.
$referenceUrl = "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.Web/sites/$appName/config/configreferences/appsettings/API_KEY?api-version=2023-12-01"
$reference = Invoke-AzCli rest --method get --url $referenceUrl
Add-Result 'API_KEY Key Vault reference is Resolved' ($reference.properties.status -eq 'Resolved') "status: $($reference.properties.status)"

# 3. The app setting holds the reference, not the secret.
$setting = @(Invoke-AzCli functionapp config appsettings list --name $appName --resource-group $resourceGroup) |
    Where-Object name -EQ 'API_KEY'
$isReference = [bool]($setting -and $setting.value -like '@Microsoft.KeyVault(*')
Add-Result 'API_KEY app setting is a Key Vault reference' $isReference ($isReference ? $setting.value : 'not a reference')

# 4. Protected endpoint.
$protectedUrl = $outputs.protected_url.value
$wrong = Invoke-Endpoint $protectedUrl @{ 'x-api-key' = 'not-the-key' }
$none = Invoke-Endpoint $protectedUrl
if ($script:webAppName) {
    # The key reaches curl through a temporary file (same method as the M5 on-demand run).
    $keyFile = 'data/m1-run/headers.txt'
    try {
        Set-KuduFile -AppName $script:webAppName -Path $keyFile -Content "x-api-key: $expectedKey"
        $command = "curl -s -m 30 -H @%HOME%\data\m1-run\headers.txt $protectedUrl -w ""\nHTTPSTATUS:%{http_code}"""
        $right = ConvertFrom-KuduCurlOutput -Output (Invoke-KuduCommand -AppName $script:webAppName -Command $command).Output
    }
    finally { Remove-KuduFile -AppName $script:webAppName -Path $keyFile }
}
else {
    $right = Invoke-Endpoint $protectedUrl @{ 'x-api-key' = $expectedKey }
}
Add-Result 'GET /api/protected with correct key returns 200' ($right.Status -eq 200) "HTTP $($right.Status)"
Add-Result 'GET /api/protected with wrong key returns 401' ($wrong.Status -eq 401) "HTTP $($wrong.Status)"
Add-Result 'GET /api/protected without key returns 401' ($none.Status -eq 401) "HTTP $($none.Status)"

# 5. Least-privilege access policy for the app identity.
$principalIds = @($app.identity.userAssignedIdentities.PSObject.Properties.Value | ForEach-Object principalId)
$vault = Invoke-AzCli keyvault show --name $vaultName --resource-group $resourceGroup
$policy = @($vault.properties.accessPolicies | Where-Object { $principalIds -contains $_.objectId })
$secretPermissions = @($policy | ForEach-Object { $_.permissions.secrets } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
$otherPermissions = @($policy | ForEach-Object { @($_.permissions.keys) + @($_.permissions.certificates) + @($_.permissions.storage) } | Where-Object { $_ })
$leastPrivilege = ($policy.Count -eq 1) -and (($secretPermissions -join ',') -eq 'get') -and ($otherPermissions.Count -eq 0)
Add-Result 'App identity access policy is secrets Get only' $leastPrivilege "vault model: $($vault.properties.enableRbacAuthorization ? 'RBAC' : 'access policy'); secrets: $($secretPermissions -join ',')"

# 6. Storage keys disabled.
$storage = Invoke-AzCli storage account show --name $storageName --resource-group $resourceGroup
Add-Result 'Storage shared-key access is disabled' ($storage.allowSharedKeyAccess -eq $false) "allowSharedKeyAccess: $($storage.allowSharedKeyAccess)"

# 7. Secret value never in state.
$state = (& terraform "-chdir=$TerraformPath" state pull) -join "`n"
if ($LASTEXITCODE -ne 0) { throw 'terraform state pull failed.' }
Add-Result 'API-KEY value is not in Terraform state' (-not $state.Contains($expectedKey)) 'searched the full state file'

# ---- Summary ------------------------------------------------------------------------------------------
$failed = @($results | Where-Object Result -EQ 'FAIL')
Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "Milestone 1: $($failed.Count) of $($results.Count) checks FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "Milestone 1: all $($results.Count) checks passed" -ForegroundColor Green
