#Requires -Version 7.4
<#
.SYNOPSIS
    Validates Milestone 3: storage access logs for blobs and file shares, and the KQL queries that
    show who or what accessed them.

.DESCRIPTION
    Configuration checks:
      1. The audit blob container and file share exist
      2. Blob and file diagnostic settings send StorageRead, StorageWrite and StorageDelete to the workspace
      3. The query pack contains the four storage access queries
      4. Shared-key access is still disabled on the storage account
    Data checks: runs Invoke-StorageAccessDemo.ps1 (unless -SkipDemo with -RunId), waits for its
    requests to reach Log Analytics, then runs each query exactly as stored in queries/storage/:
      5. object-history:  the demo's blob and file operations
      6. failed-access:   the demo's deliberate failures, blob and file
      7. access-summary:  the signed-in user, with blob and file access
      8. access-summary:  the Function App's managed identity, with blob access
      9. access-timeline: the demo's requests, filtered by the signed-in user

    User names are not printed, so the output is safe to show on screen.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-kforce-lab"
    pwsh ./scripts/Test-Milestone3.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
    [string]$QueryPath = (Join-Path $PSScriptRoot '../queries/storage'),
    [ValidateRange(60, 1800)][int]$TimeoutSeconds = 900,
    [switch]$SkipDemo,
    [string]$RunId
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force

if ($SkipDemo -and -not $RunId) { throw '-SkipDemo needs -RunId from an earlier demo run.' }
$TerraformPath = (Resolve-Path $TerraformPath).Path
$QueryPath = (Resolve-Path $QueryPath).Path
$results = [System.Collections.Generic.List[object]]::new()

function Add-Result([string]$Check, [bool]$Passed, [string]$Detail) {
    $results.Add([pscustomobject]@{ Result = ($Passed ? 'PASS' : 'FAIL'); Check = $Check; Detail = $Detail })
    Write-Host ('  {0}  {1}  ({2})' -f ($Passed ? 'PASS' : 'FAIL'), $Check, $Detail) -ForegroundColor ($Passed ? 'Green' : 'Red')
}

# Reads a query file and replaces the value of a "let name = ...;" line at the top.
function Get-StorageQuery([string]$Name, [hashtable]$Let = @{}) {
    $query = Get-Content -Raw -Path (Join-Path $QueryPath "$Name.kql")
    foreach ($key in $Let.Keys) {
        $value = $Let[$key] -replace '"', ''
        $query = [regex]::Replace($query, "(?m)^let\s+$key\s*=\s*[^;]*;", "let $key = `"$value`";")
    }
    return $query
}

function Test-ServiceLogging([string]$ResourceId, [string]$WorkspaceId) {
    $settings = Invoke-AzCli monitor diagnostic-settings list --resource $ResourceId
    if ($null -ne $settings -and $settings.PSObject.Properties['value']) { $settings = $settings.value }
    foreach ($setting in @($settings)) {
        if ($setting.workspaceId -ne $WorkspaceId) { continue }
        $enabled = @($setting.logs | Where-Object enabled | ForEach-Object category)
        if (@('StorageRead', 'StorageWrite', 'StorageDelete' | Where-Object { $enabled -notcontains $_ }).Count -eq 0) { return $true }
    }
    return $false
}

# ---- Context ------------------------------------------------------------------------------------------
Write-Host '== Reading Terraform outputs' -ForegroundColor Cyan
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$resourceGroup = $outputs.resource_group_name.value
$accountName = $outputs.storage_account_name.value
$containerName = $outputs.audit_container_name.value
$shareName = $outputs.audit_share_name.value
$workspaceName = $outputs.log_analytics_workspace_name.value
$workspaceGuid = $outputs.log_analytics_workspace_id.value
$appName = $outputs.function_app_name.value
Write-Host "  Storage $accountName, container and share '$containerName' / '$shareName', workspace $workspaceName"

$account = Invoke-AzCli storage account show --name $accountName --resource-group $resourceGroup
$workspace = Invoke-AzCli resource show --resource-group $resourceGroup --name $workspaceName --resource-type 'Microsoft.OperationalInsights/workspaces'
$pack = Invoke-AzCli resource show --resource-group $resourceGroup --name $outputs.query_pack_name.value --resource-type 'Microsoft.OperationalInsights/queryPacks'
$app = Invoke-AzCli functionapp show --name $appName --resource-group $resourceGroup
$signedInUser = (Invoke-AzCli account show).user.name

# ---- Configuration ------------------------------------------------------------------------------------
Write-Host '== Configuration' -ForegroundColor Cyan

# 1. Container and share.
$container = Invoke-AzCli storage container-rm show --storage-account $accountName --resource-group $resourceGroup --name $containerName
$share = Invoke-AzCli storage share-rm show --storage-account $accountName --resource-group $resourceGroup --name $shareName
Add-Result 'Audit blob container and file share exist' ([bool]($container -and $share)) "container: $($container.name), share: $($share.name) ($($share.shareQuota) GiB)"

# 2. Diagnostic settings on the blob and file services.
$blobLogging = Test-ServiceLogging "$($account.id)/blobServices/default" $workspace.id
$fileLogging = Test-ServiceLogging "$($account.id)/fileServices/default" $workspace.id
Add-Result 'Blob and file access logs go to the workspace' ($blobLogging -and $fileLogging) "blob: $blobLogging, file: $fileLogging (StorageRead/Write/Delete)"

# 3. Saved queries.
$packQueries = Invoke-AzCli rest --method get --url "https://management.azure.com$($pack.id)/queries?api-version=2019-09-01"
$queryNames = @($packQueries.value | ForEach-Object { $_.properties.displayName } | Where-Object { $_ -like 'Storage access:*' })
Add-Result 'Query pack contains the storage access queries' ($queryNames.Count -eq 4) "$($queryNames.Count) of 4 in $($pack.name)"

# 4. M3 must not weaken M1.
Add-Result 'Shared-key access is still disabled' ($account.allowSharedKeyAccess -eq $false) "allowSharedKeyAccess: $($account.allowSharedKeyAccess)"

# ---- Generate access ----------------------------------------------------------------------------------
if (-not $SkipDemo) {
    Write-Host '== Generating access (Invoke-StorageAccessDemo.ps1)' -ForegroundColor Cyan
    $demo = & (Join-Path $PSScriptRoot 'Invoke-StorageAccessDemo.ps1') -TerraformPath $TerraformPath | Select-Object -Last 1
    if ($LASTEXITCODE -ne 0 -or -not $demo) { throw 'The storage access demo reported unexpected results.' }
    $RunId = $demo.RunId
}

# ---- Data ----------------------------------------------------------------------------------------------
Write-Host "== Waiting for run $RunId in Log Analytics (up to $TimeoutSeconds s)" -ForegroundColor Cyan
$expectedOperations = @('PutBlob', 'GetBlob', 'DeleteBlob', 'CreateFile', 'PutRange', 'GetFile', 'DeleteFile')
$historyQuery = Get-StorageQuery 'object-history' @{ objectName = $RunId }
$history = @()
$deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    try { $history = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query $historyQuery) }
    catch { Write-Verbose $_.Exception.Message }
    $seen = @($history | ForEach-Object OperationName | Sort-Object -Unique)
    $missing = @($expectedOperations | Where-Object { $seen -notcontains $_ })
    if ($missing.Count -eq 0 -and @($history | Where-Object { [int]$_.StatusCode -ge 400 }).Count -ge 2) { break }
    Write-Host "  waiting for: $(if ($missing.Count) { $missing -join ', ' } else { 'failed requests' })"
    Start-Sleep -Seconds 30
} while ([datetime]::UtcNow -lt $deadline)

# 5. Object history.
$seen = @($history | ForEach-Object OperationName | Sort-Object -Unique)
$missing = @($expectedOperations | Where-Object { $seen -notcontains $_ })
Add-Result 'object-history: the demo run''s blob and file operations' ($missing.Count -eq 0) "$($history.Count) requests; operations: $($seen -join ', ')$(if ($missing.Count) { "; missing: $($missing -join ', ')" })"

# 6. Failed access.
$failed = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query (Get-StorageQuery 'failed-access') |
        Where-Object { @($_.Paths | Where-Object { $_ -like "*$RunId*" }).Count -gt 0 })
$failedServices = @($failed | ForEach-Object Service | Sort-Object -Unique)
$reasons = @($failed | ForEach-Object { "$($_.Service) $($_.StatusCode) $($_.StatusText)" } | Sort-Object -Unique)
Add-Result 'failed-access: the demo''s deliberate failures (blob and file)' (($failedServices -contains 'Blob') -and ($failedServices -contains 'File')) ($reasons -join '; ')

# 7 and 8. Who and what.
$summary = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query (Get-StorageQuery 'access-summary'))
$userServices = @($summary | Where-Object { $_.CallerType -eq 'User' -and $_.Caller -ieq $signedInUser } | ForEach-Object Service | Sort-Object -Unique)
Add-Result 'access-summary: the signed-in user (who) on blobs and files' (($userServices -contains 'Blob') -and ($userServices -contains 'File')) "services: $($userServices -join ', ')"

$identity = $app.identity.userAssignedIdentities.PSObject.Properties | Select-Object -First 1
$identityName = $identity.Name.Split('/')[-1]
$appRows = @($summary | Where-Object { $_.Caller -eq $identity.Value.clientId })
$appOperations = @($appRows | ForEach-Object { $_.Operations } | Sort-Object -Unique | Select-Object -First 4)
Add-Result "access-summary: the Function App identity (what), $identityName" ($appRows.Count -gt 0) "requests: $(($appRows | Measure-Object Requests -Sum).Sum); e.g. $($appOperations -join ', ')"

# 9. Timeline filtered by caller.
$timeline = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query (Get-StorageQuery 'access-timeline' @{ callerFilter = $signedInUser }) |
        Where-Object { $_.Path -like "*$RunId*" })
Add-Result 'access-timeline: the demo''s requests for the signed-in user' ($timeline.Count -gt 0) "rows: $($timeline.Count)"

# ---- Summary ------------------------------------------------------------------------------------------
$failedChecks = @($results | Where-Object Result -EQ 'FAIL')
Write-Host ''
if ($failedChecks.Count -gt 0) {
    Write-Host "Milestone 3: $($failedChecks.Count) of $($results.Count) checks FAILED" -ForegroundColor Red
    Write-Host '  The first storage logs after a new diagnostic setting can take up to an hour. Re-run with -SkipDemo -RunId <id> to recheck the same run.' -ForegroundColor Yellow
    exit 1
}
Write-Host "Milestone 3: all $($results.Count) checks passed (run $RunId)" -ForegroundColor Green
