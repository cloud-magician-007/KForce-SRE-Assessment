#Requires -Version 7.4
<#
.SYNOPSIS
    Validates Milestone 5: the laptop script and the random-number timer function both write a
    file with a random 20-digit number, and the timer runs Monday, Wednesday and Friday at 03:30,
    09:30, 15:30 and 21:30 in the configured time zone.

.DESCRIPTION
      1. Laptop: scripts/New-RandomNumberFile.ps1 writes a file containing exactly 20 digits
      2. The random-number function is deployed with a timer trigger bound to the schedule setting
      3. App settings: the expected NCRONTAB schedule and time zone
      4. The Functions host's own "next 5 occurrences" log matches the expected local times
      5. On-demand run of the timer function writes a new file containing exactly 20 digits
      6. That run is recorded in Application Insights as a successful execution

    Check 5 calls the Functions admin endpoint from the Web App's network (the Function App is
    private since M4). The master key is fetched with your Entra ID login and handed to curl in a
    temporary file on the Web App, deleted right after, so it never appears on a command line.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
    pwsh ./scripts/Test-Milestone5.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
    [string]$ExpectedSchedule = '0 30 3,9,15,21 * * Mon,Wed,Fri',
    [string]$ExpectedTimeZone = 'Eastern Standard Time',
    [ValidateRange(60, 1800)][int]$TimeoutSeconds = 600
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force

$TerraformPath = (Resolve-Path $TerraformPath).Path
$results = [System.Collections.Generic.List[object]]::new()
$functionName = 'random-number'

function Add-Result([string]$Check, [bool]$Passed, [string]$Detail) {
    $results.Add([pscustomobject]@{ Result = ($Passed ? 'PASS' : 'FAIL'); Check = $Check; Detail = $Detail })
    Write-Host ('  {0}  {1}  ({2})' -f ($Passed ? 'PASS' : 'FAIL'), $Check, $Detail) -ForegroundColor ($Passed ? 'Green' : 'Red')
}

function Get-BlobText([string]$Url) {
    $token = (Invoke-AzCli account get-access-token --resource 'https://storage.azure.com/').accessToken
    $response = Invoke-WebRequest -Uri $Url -Headers @{ Authorization = "Bearer $token"; 'x-ms-version' = '2023-11-03' } -SkipHttpErrorCheck -TimeoutSec 60
    if ([int]$response.StatusCode -ne 200) { return $null }
    $content = $response.Content
    return ($content -is [byte[]]) ? [System.Text.Encoding]::UTF8.GetString($content) : [string]$content
}

function Test-TwentyDigitNumber([string]$Text) { return [bool]($Text -cmatch '^[1-9][0-9]{19}$') }

# ---- Context ------------------------------------------------------------------------------------------
Write-Host '== Reading Terraform outputs' -ForegroundColor Cyan
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$resourceGroup = $outputs.resource_group_name.value
$appName = $outputs.function_app_name.value
$webName = $outputs.web_app_name.value
$accountName = $outputs.storage_account_name.value
$containerName = $outputs.random_number_container_name.value
$workspaceGuid = $outputs.log_analytics_workspace_id.value
Write-Host "  Function App $appName, storage $accountName/$containerName, Web App $webName"

# ---- 1. Laptop ----------------------------------------------------------------------------------------
Write-Host '== Laptop script' -ForegroundColor Cyan
$laptop = & (Join-Path $PSScriptRoot 'New-RandomNumberFile.ps1') -TerraformPath $TerraformPath 6>$null | Select-Object -Last 1
$laptopText = Get-BlobText $laptop.Url
Add-Result 'Laptop script writes a file with a random 20-digit number' ((Test-TwentyDigitNumber $laptopText) -and ($laptopText -eq $laptop.Number)) "$($laptop.BlobName): $laptopText"

# ---- 2 to 4. Function and schedule --------------------------------------------------------------------
Write-Host '== Timer function and schedule' -ForegroundColor Cyan

$functions = @(Invoke-AzCli functionapp function list --name $appName --resource-group $resourceGroup)
$timer = $functions | Where-Object { $_.name -eq "$appName/$functionName" } | Select-Object -First 1
$binding = if ($timer) { @($timer.config.bindings) | Where-Object type -EQ 'timerTrigger' | Select-Object -First 1 }
$bindingOk = [bool]$binding -and ($binding.schedule -eq '%RANDOM_NUMBER_SCHEDULE%')
Add-Result "Function '$functionName' is deployed with a timer trigger" $bindingOk "$(if ($binding) { "timerTrigger, schedule $($binding.schedule)" } else { 'not found' })"

$settings = @(Invoke-AzCli functionapp config appsettings list --name $appName --resource-group $resourceGroup)
$schedule = [string]($settings | Where-Object name -EQ 'RANDOM_NUMBER_SCHEDULE' | Select-Object -First 1).value
$timeZone = [string]($settings | Where-Object name -EQ 'WEBSITE_TIME_ZONE' | Select-Object -First 1).value
Add-Result 'Schedule and time zone settings' (($schedule -eq $ExpectedSchedule) -and ($timeZone -eq $ExpectedTimeZone)) "RANDOM_NUMBER_SCHEDULE '$schedule', WEBSITE_TIME_ZONE '$timeZone'"

# The host logs the next five occurrences when it starts; compare them with an independent calculation.
$scheduleQuery = "union isfuzzy=true AppTraces, FunctionAppLogs | where TimeGenerated > ago(7d) | where Message has 'next 5 occurrences' and Message has '$functionName' | top 1 by TimeGenerated desc | project Message"
$hostTimes = @()
$deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    $log = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query $scheduleQuery) | Select-Object -First 1
    if ($log) { $hostTimes = @(ConvertFrom-TimerScheduleLog -Message $log.Message) }
    if ($hostTimes.Count -ge 5) { break }
    Write-Host '  waiting for the host schedule log'
    Start-Sleep -Seconds 30
} while ([datetime]::UtcNow -lt $deadline)

$zone = [System.TimeZoneInfo]::FindSystemTimeZoneById($ExpectedTimeZone)
$scheduleMatches = $false
$shown = ''
if ($hostTimes.Count -ge 5) {
    $after = [datetimeoffset]::new($hostTimes[0]).AddSeconds(-1)
    $expected = @(Get-WeeklyScheduleOccurrence -Day Monday, Wednesday, Friday -Hour 3, 9, 15, 21 -Minute 30 -TimeZoneId $ExpectedTimeZone -After $after -Count $hostTimes.Count)
    $scheduleMatches = (($expected | ForEach-Object { $_.UtcDateTime.ToString('o') }) -join ',') -eq (($hostTimes | ForEach-Object { $_.ToString('o') }) -join ',')
    $shown = ($hostTimes | Select-Object -First 3 | ForEach-Object {
            [System.TimeZoneInfo]::ConvertTimeFromUtc($_, $zone).ToString('ddd HH:mm', [cultureinfo]::InvariantCulture)
        }) -join ', '
}
Add-Result 'Host schedule: Mon/Wed/Fri 03:30, 09:30, 15:30, 21:30 local' $scheduleMatches "next runs (Eastern): $shown ..."

# ---- 5 and 6. On-demand run ---------------------------------------------------------------------------
Write-Host '== On-demand run of the timer function (from the Web App)' -ForegroundColor Cyan
$runStart = [datetime]::UtcNow
$keyFile = 'data/m5-run/headers.txt'
$bodyFile = 'data/m5-run/body.json'
try {
    $masterKey = (Invoke-AzCli functionapp keys list --name $appName --resource-group $resourceGroup).masterKey
    Set-KuduFile -AppName $webName -Path $keyFile -Content "x-functions-key: $masterKey"
    Set-KuduFile -AppName $webName -Path $bodyFile -Content '{"input":""}'
    $masterKey = $null
    # %HOME% is expanded by cmd.exe on the Web App; the -w argument stays last so its single % is literal.
    $command = "curl -s -m 60 -X POST -H @%HOME%\data\m5-run\headers.txt -H ""Content-Type: application/json"" " +
    "--data-binary @%HOME%\data\m5-run\body.json https://$appName.azurewebsites.net/admin/functions/$functionName -w ""\nHTTPSTATUS:%{http_code}"""
    $trigger = ConvertFrom-KuduCurlOutput -Output (Invoke-KuduCommand -AppName $webName -Command $command).Output
}
finally {
    Remove-KuduFile -AppName $webName -Path $keyFile
    Remove-KuduFile -AppName $webName -Path $bodyFile
}
Write-Host "  admin endpoint: HTTP $($trigger.Status) (202 = run accepted)"

$newBlob = $null
$deadline = [datetime]::UtcNow.AddSeconds(180)
while (-not $newBlob -and [datetime]::UtcNow -lt $deadline) {
    Start-Sleep -Seconds 10
    $blobs = @(Invoke-AzCli storage blob list --account-name $accountName --container-name $containerName --prefix 'function/' --auth-mode login)
    # Compare in UTC: a [datetime] cast would convert the creation time to this machine's local time.
    $newBlob = $blobs | Where-Object { ([datetimeoffset]$_.properties.creationTime).UtcDateTime -ge $runStart.AddSeconds(-5) } |
        Sort-Object { ([datetimeoffset]$_.properties.creationTime).UtcDateTime } | Select-Object -Last 1
}
$functionText = if ($newBlob) { Get-BlobText "https://$accountName.blob.core.windows.net/$containerName/$($newBlob.name)" }
Add-Result 'Timer function run writes a file with a random 20-digit number' (($trigger.Status -eq 202) -and (Test-TwentyDigitNumber $functionText)) "$(if ($newBlob) { "$($newBlob.name): $functionText" } else { 'no new file' })"

$runQuery = if ($newBlob) {
    "let op = AppTraces | where TimeGenerated > ago(1h) | where Message contains '$($newBlob.name)' | project OperationId; " +
    "AppRequests | where TimeGenerated > ago(1h) | where OperationId in (op) | project Name, Success, ResultCode, DurationMs"
}
$run = $null
if ($runQuery) {
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $run = @(Invoke-LogAnalyticsQuery -WorkspaceId $workspaceGuid -Query $runQuery) | Select-Object -First 1
        if ($run) { break }
        Write-Host '  waiting for the run in Application Insights'
        Start-Sleep -Seconds 30
    } while ([datetime]::UtcNow -lt $deadline)
}
Add-Result 'The run is logged in Application Insights as successful' ([bool]$run -and $run.Success -eq $true) "$(if ($run) { "$($run.Name): success $($run.Success), $([math]::Round([double]$run.DurationMs)) ms" } else { 'not found' })"

# ---- Summary ------------------------------------------------------------------------------------------
$failed = @($results | Where-Object Result -EQ 'FAIL')
Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "Milestone 5: $($failed.Count) of $($results.Count) checks FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "Milestone 5: all $($results.Count) checks passed" -ForegroundColor Green
