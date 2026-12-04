#Requires -Version 7.4
<#
.SYNOPSIS
    Validates the Milestone 2 deployment: Application Insights on Log Analytics, connected to the
    Function App, plus platform logs from the Function App and Key Vault.

.DESCRIPTION
    Configuration checks:
      1. Application Insights is workspace-based and uses this deployment's workspace
      2. Application Insights local (key) authentication is disabled
      3. The Function App sends telemetry with Entra ID (connection string + AAD authentication string)
      4. The Function App identity holds Monitoring Metrics Publisher on Application Insights
      5. Diagnostic settings send FunctionAppLogs and Key Vault AuditEvent to the workspace
    Data checks (KQL against the workspace, polling until data arrives):
      6. The script's probe requests appear in AppRequests
      7. The traces written while handling those requests appear in AppTraces
      8. Platform logs appear in FunctionAppLogs
      9. Key Vault SecretGet audit events appear in AZKVAuditLogs

    From M4 the Function App is private, so the probe requests are sent from the M4 Web App
    through its Kudu console.

    Probe requests carry a W3C traceparent header with a new trace ID. The Functions host uses it
    as the operation ID, so checks 6 and 7 find exactly these requests and their traces.

    Read-only apart from sending GET requests to /api/health. Application telemetry usually
    arrives in 2 to 5 minutes. The first platform logs after a new diagnostic setting can take
    up to an hour; later runs are fast.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-kforce-lab"
    pwsh ./scripts/Test-Milestone2.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
    [ValidateRange(60, 1800)][int]$TimeoutSeconds = 900,
    [ValidateRange(1, 50)][int]$ProbeRequests = 5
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

function Get-DiagnosticSetting([string]$ResourceId) {
    $settings = Invoke-AzCli monitor diagnostic-settings list --resource $ResourceId
    if ($null -ne $settings -and $settings.PSObject.Properties['value']) { $settings = $settings.value }
    return @($settings)
}

function Test-LogCategory([object[]]$Settings, [string]$WorkspaceId, [string]$Category) {
    foreach ($setting in $Settings) {
        if ($setting.workspaceId -ne $WorkspaceId) { continue }
        if (@($setting.logs | Where-Object { $_.category -eq $Category -and $_.enabled }).Count -gt 0) { return $true }
    }
    return $false
}

function Get-LogCount([string]$WorkspaceGuid, [string]$Query) {
    $body = @{ query = $Query } | ConvertTo-Json -Compress
    $response = Invoke-AzCli rest --method post --url "https://api.loganalytics.io/v1/workspaces/$WorkspaceGuid/query" `
        --resource 'https://api.loganalytics.io' --headers 'Content-Type=application/json' --body $body
    return [long]$response.tables[0].rows[0][0]
}

# ---- Context ------------------------------------------------------------------------------------------
Write-Host '== Reading Terraform outputs' -ForegroundColor Cyan
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$resourceGroup = $outputs.resource_group_name.value
$appName = $outputs.function_app_name.value
$vaultName = $outputs.key_vault_name.value
$appInsightsName = $outputs.application_insights_name.value
$workspaceName = $outputs.log_analytics_workspace_name.value
$workspaceGuid = $outputs.log_analytics_workspace_id.value
Write-Host "  Function App $appName, Application Insights $appInsightsName, workspace $workspaceName"

$workspace = Invoke-AzCli resource show --resource-group $resourceGroup --name $workspaceName --resource-type 'Microsoft.OperationalInsights/workspaces'
$appInsights = Invoke-AzCli resource show --resource-group $resourceGroup --name $appInsightsName --resource-type 'Microsoft.Insights/components'
$app = Invoke-AzCli functionapp show --name $appName --resource-group $resourceGroup
$vault = Invoke-AzCli keyvault show --name $vaultName --resource-group $resourceGroup

Write-Host '== Configuration' -ForegroundColor Cyan

# 1. Workspace-based and linked to our workspace.
$linkedWorkspace = [string]$appInsights.properties.WorkspaceResourceId
Add-Result 'Application Insights is workspace-based on this workspace' ($linkedWorkspace -ieq $workspace.id) "workspace: $($linkedWorkspace.Split('/')[-1])"

# 2. Local authentication disabled.
Add-Result 'Application Insights local (key) auth is disabled' ($appInsights.properties.DisableLocalAuth -eq $true) "DisableLocalAuth: $($appInsights.properties.DisableLocalAuth)"

# 3. App settings (names and auth mode only; values are not printed).
$settings = @(Invoke-AzCli functionapp config appsettings list --name $appName --resource-group $resourceGroup)
$connection = $settings | Where-Object name -EQ 'APPLICATIONINSIGHTS_CONNECTION_STRING'
$authentication = $settings | Where-Object name -EQ 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING'
$usesEntra = [bool]($connection -and $authentication -and $authentication.value -match 'Authorization=AAD')
Add-Result 'Function App sends telemetry with Entra ID' $usesEntra 'APPLICATIONINSIGHTS_CONNECTION_STRING + AUTHENTICATION_STRING (Authorization=AAD)'

# 4. Role for the app identity.
$principalIds = @($app.identity.userAssignedIdentities.PSObject.Properties.Value | ForEach-Object principalId)
$publisher = @(Invoke-AzCli role assignment list --scope $appInsights.id --role 'Monitoring Metrics Publisher') |
    Where-Object { $principalIds -contains $_.principalId }
Add-Result 'App identity has Monitoring Metrics Publisher on Application Insights' (@($publisher).Count -gt 0) "assignments: $(@($publisher).Count)"

# 5. Diagnostic settings.
$appLogs = Test-LogCategory (Get-DiagnosticSetting $app.id) $workspace.id 'FunctionAppLogs'
$vaultLogs = Test-LogCategory (Get-DiagnosticSetting $vault.id) $workspace.id 'AuditEvent'
Add-Result 'Diagnostic settings: FunctionAppLogs and Key Vault AuditEvent to the workspace' ($appLogs -and $vaultLogs) "FunctionAppLogs: $appLogs, AuditEvent: $vaultLogs"

# ---- Data ----------------------------------------------------------------------------------------------
Write-Host '== Data in Log Analytics (KQL)' -ForegroundColor Cyan
# W3C trace context: the trace ID becomes OperationId on the request and on its traces.
$traceId = [guid]::NewGuid().ToString('N')
$traceparent = "00-$traceId-$([guid]::NewGuid().ToString('N').Substring(0, 16))-01"
for ($i = 1; $i -le $ProbeRequests; $i++) {
    if ($app.publicNetworkAccess -eq 'Disabled') {
        # M4: the Function App is private; send the probes from the Web App's network.
        $null = Invoke-KuduHttpRequest -AppName $outputs.web_app_name.value -Uri $outputs.health_url.value -Headers @{ traceparent = $traceparent }
    }
    else {
        $null = Invoke-WebRequest -Uri $outputs.health_url.value -Headers @{ traceparent = $traceparent } -SkipHttpErrorCheck -TimeoutSec 60
    }
}
Write-Host "  Sent $ProbeRequests requests with trace ID $traceId; waiting for ingestion (up to $TimeoutSeconds s)"

# The PowerShell worker prefixes Write-Information output with "INFORMATION: ".
$queries = [ordered]@{
    'Probe requests in AppRequests'        = "AppRequests | where TimeGenerated > ago(1h) | where OperationId == '$traceId' | count"
    'Probe traces in AppTraces'            = "AppTraces | where TimeGenerated > ago(1h) | where OperationId == '$traceId' | where Message contains 'health: apiKey=' | count"
    'Platform logs in FunctionAppLogs'     = 'FunctionAppLogs | where TimeGenerated > ago(1h) | count'
    'Key Vault SecretGet in AZKVAuditLogs' = "AZKVAuditLogs | where TimeGenerated > ago(1d) | where OperationName == 'SecretGet' | count"
}
$counts = [ordered]@{}
$lastError = @{}
foreach ($name in $queries.Keys) { $counts[$name] = 0 }

$deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    foreach ($name in @($counts.Keys)) {
        if ($counts[$name] -gt 0) { continue }
        try { $counts[$name] = Get-LogCount $workspaceGuid $queries[$name]; $lastError.Remove($name) }
        catch { $lastError[$name] = ($_.Exception.Message -split "`n")[0] }
    }
    $pending = @($counts.Keys | Where-Object { $counts[$_] -eq 0 })
    if ($pending.Count -eq 0) { break }
    Write-Host "  waiting for: $($pending -join ', ')"
    Start-Sleep -Seconds 30
} while ([datetime]::UtcNow -lt $deadline)

foreach ($name in $counts.Keys) {
    $detail = $lastError.ContainsKey($name) ? "query error: $($lastError[$name])" : "rows: $($counts[$name])"
    Add-Result $name ($counts[$name] -gt 0) $detail
}
if (@($counts.Values | Where-Object { $_ -eq 0 }).Count -gt 0) {
    Write-Host '  Platform log tables can take up to an hour to receive their first rows. Run the script again later.' -ForegroundColor Yellow
}

# ---- Summary ------------------------------------------------------------------------------------------
$failed = @($results | Where-Object Result -EQ 'FAIL')
Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "Milestone 2: $($failed.Count) of $($results.Count) checks FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "Milestone 2: all $($results.Count) checks passed" -ForegroundColor Green
