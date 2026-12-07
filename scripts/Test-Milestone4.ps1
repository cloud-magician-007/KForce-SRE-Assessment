#Requires -Version 7.4
<#
.SYNOPSIS
    Validates Milestone 4: the Function App is reachable only on its private network, and the Web
    App reaches it from a separate network.

.DESCRIPTION
    Configuration checks:
      1. The Function App's public network access is disabled
      2. Its private endpoint is approved, with an IP in the private endpoint subnet
      3. Private DNS records for the app and its scm site point to that IP
      4. Both networks are linked to the private DNS zone
      5. VNet peering is connected in both directions
      6. The Web App's outbound VNet integration uses a subnet in a different network
    Connectivity checks:
      7. From this machine (internet): /api/health is refused with 403
    From the Web App, through its Development Tools (Kudu) console, the same commands as the
    manual walkthrough in docs/milestones/M4-network-isolation.md:
      8. nameresolver: the Function App's name resolves to the private IP
      9. tcpping: port 443 on the Function App is reachable
     10. curl /api/health: 200 and the API key is resolved
     11. curl /api/protected without a key: 401

    Read-only apart from GET requests. Kudu is called with your Entra ID login.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
    pwsh ./scripts/Test-Milestone4.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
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

function Get-VnetId([string]$SubnetId) { ($SubnetId -split '/subnets/')[0] }

function Test-IpInCidr([string]$Ip, [string]$Cidr) {
    $network, $bits = $Cidr.Split('/')
    $toUInt = { param($a) $b = ([System.Net.IPAddress]::Parse($a)).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
    $mask = if ([int]$bits -eq 0) { [uint32]0 } else { [uint32]::MaxValue -shl (32 - [int]$bits) }
    return ((& $toUInt $Ip) -band $mask) -eq ((& $toUInt $network) -band $mask)
}

# ---- Context ------------------------------------------------------------------------------------------
Write-Host '== Reading Terraform outputs' -ForegroundColor Cyan
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$resourceGroup = $outputs.resource_group_name.value
$funcName = $outputs.function_app_name.value
$webName = $outputs.web_app_name.value
$funcHost = ([uri]$outputs.health_url.value).Host
Write-Host "  Function App $funcName, Web App $webName"

$func = Invoke-AzCli functionapp show --name $funcName --resource-group $resourceGroup
$web = Invoke-AzCli webapp show --name $webName --resource-group $resourceGroup
$endpoint = @(Invoke-AzCli network private-endpoint list --resource-group $resourceGroup) |
    Where-Object { @($_.privateLinkServiceConnections | Where-Object { $_.privateLinkServiceId -eq $func.id }).Count -gt 0 } |
    Select-Object -First 1
if (-not $endpoint) { throw "No private endpoint found for $funcName." }
$peSubnet = Invoke-AzCli network vnet subnet show --ids $endpoint.subnet.id
$zoneGroup = @(Invoke-AzCli network private-endpoint dns-zone-group list --endpoint-name $endpoint.name --resource-group $resourceGroup) | Select-Object -First 1

Write-Host '== Configuration' -ForegroundColor Cyan

# 1. Public access.
Add-Result 'Function App public network access is disabled' ($func.publicNetworkAccess -eq 'Disabled') "publicNetworkAccess: $($func.publicNetworkAccess)"

# 2. Private endpoint.
$connection = $endpoint.privateLinkServiceConnections[0]
$nic = Invoke-AzCli network nic show --ids $endpoint.networkInterfaces[0].id
$privateIp = [string]$nic.ipConfigurations[0].privateIPAddress
$subnetPrefix = @(@(Get-OptionalProperty $peSubnet 'addressPrefix') + @(Get-OptionalProperty $peSubnet 'addressPrefixes')) | Where-Object { $_ } | Select-Object -First 1
$endpointOk = ($connection.privateLinkServiceConnectionState.status -eq 'Approved') -and ($endpoint.provisioningState -eq 'Succeeded') -and (Test-IpInCidr $privateIp $subnetPrefix)
Add-Result 'Private endpoint approved, IP in the private endpoint subnet' $endpointOk "$($endpoint.name): $($connection.privateLinkServiceConnectionState.status), $privateIp in $($peSubnet.name) $subnetPrefix"

# 3. DNS records written by the zone group.
$zoneConfig = $zoneGroup.privateDnsZoneConfigs[0]
$recordSets = @($zoneConfig.recordSets)
$appRecord = $recordSets | Where-Object { $_.fqdn -like "$funcName.privatelink.azurewebsites.net*" } | Select-Object -First 1
$scmRecord = $recordSets | Where-Object { $_.fqdn -like "$funcName.scm.privatelink.azurewebsites.net*" } | Select-Object -First 1
$dnsOk = $appRecord -and $scmRecord -and (@($appRecord.ipAddresses) -contains $privateIp) -and (@($scmRecord.ipAddresses) -contains $privateIp)
Add-Result 'Private DNS records for the app and its scm site point to the private IP' ([bool]$dnsOk) "$funcName and $funcName.scm -> $privateIp"

# 4. Zone links.
$zoneId = $zoneConfig.privateDnsZoneId
$links = @((Invoke-AzCli rest --method get --url "https://management.azure.com$zoneId/virtualNetworkLinks?api-version=2024-06-01").value)
$webVnetId = Get-VnetId $web.virtualNetworkSubnetId
$funcVnetId = Get-VnetId $endpoint.subnet.id
$linked = @($links | Where-Object { $_.properties.virtualNetworkLinkState -eq 'Completed' } | ForEach-Object { $_.properties.virtualNetwork.id })
$linksOk = (@($linked | Where-Object { $_ -ieq $webVnetId }).Count -gt 0) -and (@($linked | Where-Object { $_ -ieq $funcVnetId }).Count -gt 0)
Add-Result 'Both networks are linked to the private DNS zone' $linksOk "zone $($zoneId.Split('/')[-1]): $($webVnetId.Split('/')[-1]), $($funcVnetId.Split('/')[-1])"

# 5. Peering both ways.
$peerings = @(
    @(Invoke-AzCli network vnet peering list --resource-group $resourceGroup --vnet-name $funcVnetId.Split('/')[-1]) | Where-Object { $_.remoteVirtualNetwork.id -ieq $webVnetId }
    @(Invoke-AzCli network vnet peering list --resource-group $resourceGroup --vnet-name $webVnetId.Split('/')[-1]) | Where-Object { $_.remoteVirtualNetwork.id -ieq $funcVnetId }
)
$peeringOk = ($peerings.Count -eq 2) -and (@($peerings | Where-Object peeringState -EQ 'Connected').Count -eq 2)
Add-Result 'VNet peering is connected in both directions' $peeringOk (($peerings | ForEach-Object { "$($_.name): $($_.peeringState)" }) -join ', ')

# 6. Web App outbound integration on a separate network.
$separate = [bool]$web.virtualNetworkSubnetId -and ($webVnetId -ine $funcVnetId)
Add-Result 'Web App outbound traffic uses a subnet in a separate network' $separate "$($web.virtualNetworkSubnetId.Split('/')[-1]) in $($webVnetId.Split('/')[-1]); Function App endpoint in $($funcVnetId.Split('/')[-1])"

Write-Host '== Connectivity' -ForegroundColor Cyan

# 7. Public access refused.
$public = Invoke-WebRequest -Uri $outputs.health_url.value -SkipHttpErrorCheck -TimeoutSec 30
Add-Result 'From the internet: /api/health is refused' ([int]$public.StatusCode -eq 403) "HTTP $([int]$public.StatusCode)"

# 8. DNS from the Web App.
$resolve = Invoke-KuduCommand -AppName $webName -Command "nameresolver $funcHost"
$viaPrivateLink = $resolve.Output -match 'privatelink\.azurewebsites\.net'
Add-Result 'From the Web App: the Function App name resolves to the private IP' ($resolve.Output -match [regex]::Escape($privateIp)) "nameresolver $funcHost -> $(if ($resolve.Output -match [regex]::Escape($privateIp)) { $privateIp } else { 'not the private IP' })$(if ($viaPrivateLink) { ' (via privatelink.azurewebsites.net)' })"

# 9. TCP from the Web App.
$ping = Invoke-KuduCommand -AppName $webName -Command "tcpping $($funcHost):443"
$pingLine = @($ping.Output -split "`r?`n" | Where-Object { $_ -match 'Complete|successful|Connected' }) | Select-Object -Last 1
Add-Result 'From the Web App: port 443 on the Function App is reachable' ($ping.Output -match 'Connected to') ([string]$pingLine).Trim()

# 10. Health from the Web App (retries while the app finishes starting).
$deadline = [datetime]::UtcNow.AddSeconds($WarmUpSeconds)
do {
    $health = Invoke-KuduHttpRequest -AppName $webName -Uri $outputs.health_url.value
    if ($health.Status -eq 200) { break }
    Start-Sleep -Seconds 15
} while ([datetime]::UtcNow -lt $deadline)
Add-Result 'From the Web App: GET /api/health returns 200, API key resolved' (($health.Status -eq 200) -and ($health.Body -match 'Resolved')) "HTTP $($health.Status) $($health.Body -replace '\s+', '')"

# 11. Protected endpoint without a key.
$protected = Invoke-KuduHttpRequest -AppName $webName -Uri $outputs.protected_url.value
Add-Result 'From the Web App: GET /api/protected without a key returns 401' ($protected.Status -eq 401) "HTTP $($protected.Status)"

# ---- Summary ------------------------------------------------------------------------------------------
$failed = @($results | Where-Object Result -EQ 'FAIL')
Write-Host ''
if ($failed.Count -gt 0) {
    Write-Host "Milestone 4: $($failed.Count) of $($results.Count) checks FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "Milestone 4: all $($results.Count) checks passed" -ForegroundColor Green
