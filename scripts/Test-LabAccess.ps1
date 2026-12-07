#Requires -Version 7.4
<#
.SYNOPSIS
    Read-only check of what the signed-in Azure identity can do in the target resource group.

.DESCRIPTION
    Run once before the first deployment into a new environment. Nothing is created or changed.
    Reports:
      - signed-in context and resource group (region, tags)
      - effective RBAC permissions for every action the deployment needs, at resource group and
        subscription scope
      - Azure Policy assignments that apply to the resource group
      - resource provider registration state
      - App Service plan SKU availability in the region
      - soft-deleted Key Vaults that could block a name
      - existing resources in the group
    and ends with the design decisions the results imply.

    Identifiers (subscription, tenant, user) are replaced with placeholders unless -NoRedact is
    given, so the output can be pasted into documentation safely.

.PARAMETER ResourceGroupName
    Resource group the solution deploys into.

.PARAMETER ReportPath
    Where to write the JSON report. Defaults to .local/lab-access-<timestamp>.json (git-ignored).

.PARAMETER NoRedact
    Show real identifiers in console output and report.

.EXAMPLE
    ./scripts/Test-LabAccess.ps1 -ResourceGroupName <resource-group>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [string]$ReportPath,
    [switch]$NoRedact
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force

$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $ReportPath) {
    $ReportPath = Join-Path $repoRoot (".local/lab-access-{0:yyyyMMdd-HHmmss}.json" -f (Get-Date))
}

# ---- What the deployment needs -----------------------------------------------------------------
# Scope 'rg' = evaluated on the resource group, 'sub' = on the subscription.
$requiredCapabilities = @(
    @{ Area = 'Deploy';     Scope = 'rg';  Action = 'Microsoft.Resources/deployments/write';                 Need = 'Required'; Why = 'ARM deployments (Terraform uses direct resource calls, portal/what-if uses this)' }
    @{ Area = 'Storage';    Scope = 'rg';  Action = 'Microsoft.Storage/storageAccounts/write';               Need = 'Required'; Why = 'M1 storage account, Terraform state account' }
    @{ Area = 'Storage';    Scope = 'rg';  Action = 'Microsoft.Storage/storageAccounts/listKeys/action';     Need = 'Fallback'; Why = 'Key-based auth fallback (D3) and state backend without Entra auth' }
    @{ Area = 'Storage';    Scope = 'rg';  Action = 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write'; DataAction = $true; Need = 'Optional'; Why = 'Entra-auth state backend and laptop script without a role assignment' }
    @{ Area = 'Key Vault';  Scope = 'rg';  Action = 'Microsoft.KeyVault/vaults/write';                       Need = 'Required'; Why = 'M1 Key Vault' }
    @{ Area = 'Key Vault';  Scope = 'rg';  Action = 'Microsoft.KeyVault/vaults/accessPolicies/write';        Need = 'Required'; Why = 'M1 access policies (requirement M1.6)' }
    @{ Area = 'App Service'; Scope = 'rg'; Action = 'Microsoft.Web/serverfarms/write';                       Need = 'Required'; Why = 'Hosting plans for Function App and Web App' }
    @{ Area = 'App Service'; Scope = 'rg'; Action = 'Microsoft.Web/sites/write';                             Need = 'Required'; Why = 'Function App (M1) and Web App (M4)' }
    @{ Area = 'Monitoring'; Scope = 'rg';  Action = 'Microsoft.OperationalInsights/workspaces/write';        Need = 'Required'; Why = 'M2 Log Analytics workspace' }
    @{ Area = 'Monitoring'; Scope = 'rg';  Action = 'Microsoft.Insights/components/write';                   Need = 'Required'; Why = 'M2 Application Insights' }
    @{ Area = 'Monitoring'; Scope = 'rg';  Action = 'Microsoft.Insights/diagnosticSettings/write';           Need = 'Required'; Why = 'M2/M3 diagnostic settings (storage, Key Vault, Function App logs)' }
    @{ Area = 'Monitoring'; Scope = 'rg';  Action = 'Microsoft.Insights/scheduledQueryRules/write';          Need = 'Optional'; Why = 'M2 log alerts' }
    @{ Area = 'Network';    Scope = 'rg';  Action = 'Microsoft.Network/virtualNetworks/write';               Need = 'Required'; Why = 'M4 virtual networks and subnets' }
    @{ Area = 'Network';    Scope = 'rg';  Action = 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings/write'; Need = 'Required'; Why = 'M4 VNet peering' }
    @{ Area = 'Network';    Scope = 'rg';  Action = 'Microsoft.Network/privateEndpoints/write';              Need = 'Required'; Why = 'M4 Function App private endpoint' }
    @{ Area = 'Network';    Scope = 'rg';  Action = 'Microsoft.Network/privateDnsZones/write';               Need = 'Required'; Why = 'M4 privatelink DNS zone' }
    @{ Area = 'Network';    Scope = 'rg';  Action = 'Microsoft.Network/networkSecurityGroups/write';         Need = 'Required'; Why = 'M4 subnet NSGs' }
    @{ Area = 'Identity';   Scope = 'rg';  Action = 'Microsoft.Authorization/roleAssignments/write';         Need = 'Decides D3'; Why = 'Managed identity + RBAC for storage; otherwise keys kept in Key Vault' }
    @{ Area = 'Identity';   Scope = 'rg';  Action = 'Microsoft.Authorization/locks/write';                   Need = 'Optional'; Why = 'Delete lock on the Terraform state account' }
    @{ Area = 'Subscription'; Scope = 'sub'; Action = 'Microsoft.Web/register/action';                       Need = 'Only if unregistered'; Why = 'Register resource providers' }
    @{ Area = 'Subscription'; Scope = 'sub'; Action = 'Microsoft.KeyVault/locations/deletedVaults/purge/action'; Need = 'Optional'; Why = 'Purge soft-deleted vaults (otherwise names stay reserved)' }
)
$requiredProviders = @(
    'Microsoft.Web', 'Microsoft.Storage', 'Microsoft.KeyVault', 'Microsoft.Insights',
    'Microsoft.OperationalInsights', 'Microsoft.Network', 'Microsoft.AlertsManagement'
)
$appServiceSkus = @('ElasticPremium', 'FlexConsumption', 'PremiumV3', 'Standard', 'Basic')

# ---- Helpers -------------------------------------------------------------------------------------
$report = [ordered]@{ generatedUtc = (Get-Date).ToUniversalTime().ToString('o') }
$warnings = [System.Collections.Generic.List[string]]::new()
$replacements = @{}   # identifier -> placeholder; filled once the signed-in context is known

function Hide-Identifier([string]$Text) {
    if ($replacements.Count -eq 0) { return $Text }
    return ($Text | ConvertTo-RedactedText -Replacement $replacements)
}

function Write-Section([string]$Title) {
    Write-Host ''
    Write-Host "== $Title" -ForegroundColor Cyan
}

function Invoke-Check {
    # Runs a check; on failure records it as UNKNOWN instead of stopping the whole report.
    param([string]$Name, [scriptblock]$Script)
    try { & $Script }
    catch {
        $message = Hide-Identifier $_.Exception.Message
        $warnings.Add("${Name}: $message")
        Write-Host "  UNKNOWN  $Name - $message" -ForegroundColor Yellow
        $null
    }
}

function Get-EffectivePermission([string]$Scope) {
    $result = Invoke-AzCli rest --method get --url "https://management.azure.com$Scope/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
    return @($result.value)
}

function Format-Status([bool]$Allowed, [string]$Need) {
    if ($Allowed) { return @{ Text = 'YES'; Color = 'Green' } }
    if ($Need -eq 'Required') { return @{ Text = 'NO'; Color = 'Red' } }
    return @{ Text = 'NO'; Color = 'Yellow' }
}

# ---- 1. Context ----------------------------------------------------------------------------------
Write-Section 'Signed-in context'
$account = Invoke-AzCli account show
$subscriptionId = $account.id
$tenantId = $account.tenantId
$userName = $account.user.name
$userType = $account.user.type
$userObjectId = Invoke-Check 'signed-in user object id' {
    if ($userType -eq 'user') { (Invoke-AzCli ad signed-in-user show).id } else { $null }
}
if (-not $NoRedact) {
    $replacements[$subscriptionId] = '<subscription-id>'
    $replacements[$tenantId] = '<tenant-id>'
    if ($userName) { $replacements[$userName] = '<signed-in-user>' }
    if ($userObjectId) { $replacements[$userObjectId] = '<user-object-id>' }
}

Write-Host "  Subscription : $(Hide-Identifier $account.name)"
Write-Host "  Identity type: $userType"
$report.context = [ordered]@{
    subscriptionName = $account.name; subscriptionId = $subscriptionId; tenantId = $tenantId
    tenantDomain = $account.tenantDefaultDomain; user = $userName; userType = $userType; userObjectId = $userObjectId
    azCliVersion = (Invoke-AzCli version).'azure-cli'
}

# ---- 2. Resource group ---------------------------------------------------------------------------
Write-Section 'Resource group'
$rg = Invoke-AzCli group show --name $ResourceGroupName
$location = $rg.location
$rgTags = if ($rg.PSObject.Properties['tags'] -and $rg.tags) { $rg.tags } else { [pscustomobject]@{} }
Write-Host "  Region       : $location"
Write-Host "  Tags         : $((@($rgTags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '))"
$report.resourceGroup = [ordered]@{ name = $rg.name; id = $rg.id; location = $location; tags = $rgTags }

# ---- 3. Effective permissions ----------------------------------------------------------------------
Write-Section 'Effective permissions'
$rgPermissions = Invoke-Check 'permissions on resource group' { Get-EffectivePermission $rg.id }
$subPermissions = Invoke-Check 'permissions on subscription' { Get-EffectivePermission "/subscriptions/$subscriptionId" }
$capabilityResults = foreach ($cap in $requiredCapabilities) {
    $permissions = if ($cap.Scope -eq 'sub') { $subPermissions } else { $rgPermissions }
    $isData = [bool]$cap['DataAction']
    $allowed = if ($null -eq $permissions) { $null } else {
        Test-AzActionAllowed -Permission @($permissions) -Action $cap.Action -DataAction:$isData
    }
    $status = if ($null -eq $allowed) { @{ Text = '?'; Color = 'Yellow' } } else { Format-Status $allowed $cap.Need }
    Write-Host ('  {0,-4} {1,-12} {2,-75} {3}' -f $status.Text, $cap.Area, $cap.Action, $cap.Need) -ForegroundColor $status.Color
    [ordered]@{ area = $cap.Area; scope = $cap.Scope; action = $cap.Action; dataAction = $isData; need = $cap.Need; why = $cap.Why; allowed = $allowed }
}
$report.capabilities = @($capabilityResults)
$report.rawPermissions = [ordered]@{ resourceGroup = $rgPermissions; subscription = $subPermissions }

# ---- 4. Role assignments for the signed-in identity -------------------------------------------------
Write-Section 'Role assignments (signed-in identity, including inherited)'
$roles = Invoke-Check 'role assignments' {
    $all = @(Invoke-AzCli role assignment list --scope $rg.id --include-inherited)
    if ($userObjectId) { $all = @($all | Where-Object { $_.principalId -eq $userObjectId }) }
    $all | ForEach-Object { [ordered]@{ role = $_.roleDefinitionName; scope = $_.scope } }
}
foreach ($r in @($roles)) { if ($r) { Write-Host "  $($r.role)  @ $(Hide-Identifier $r.scope)" } }
$report.roleAssignments = @($roles)

# ---- 5. Policy assignments ---------------------------------------------------------------------------
Write-Section 'Azure Policy assignments that apply to the resource group'
$policies = Invoke-Check 'policy assignments' {
    Invoke-AzCli policy assignment list --scope $rg.id --disable-scope-strict-match | ForEach-Object {
        [ordered]@{
            name = $_.displayName; enforcementMode = $_.enforcementMode
            definition = ($_.policyDefinitionId -split '/')[-1]; scope = $_.scope
            parameters = $_.PSObject.Properties['parameters'] ? $_.parameters : $null
        }
    }
}
if (@($policies).Count -eq 0 -or $null -eq $policies) { Write-Host '  none visible' }
foreach ($p in @($policies)) { if ($p) { Write-Host "  [$($p.enforcementMode)] $($p.name)" } }
$report.policyAssignments = @($policies)

# ---- 6. Resource providers -----------------------------------------------------------------------------
Write-Section 'Resource provider registration'
$providers = foreach ($ns in $requiredProviders) {
    $state = Invoke-Check "provider $ns" { (Invoke-AzCli provider show --namespace $ns).registrationState }
    $color = if ($state -eq 'Registered') { 'Green' } else { 'Yellow' }
    Write-Host ('  {0,-32} {1}' -f $ns, ($state ?? '?')) -ForegroundColor $color
    [ordered]@{ namespace = $ns; state = $state }
}
$report.providers = @($providers)

# ---- 7. App Service SKU availability in the region ---------------------------------------------------
Write-Section "App Service plan SKUs offered in $location"
# The geoRegions API accepts plan families (ElasticPremium, FlexConsumption, ...); `az appservice
# list-locations` only accepts individual Dedicated SKU codes, so it cannot answer this question.
$normalise = { param($s) ($s -replace '\s', '').ToLowerInvariant() }
$skus = foreach ($sku in $appServiceSkus) {
    $available = Invoke-Check "SKU $sku" {
        $url = "https://management.azure.com/subscriptions/$subscriptionId/providers/Microsoft.Web/geoRegions?api-version=2023-12-01&sku=$sku"
        $regions = @((Invoke-AzCli rest --method get --url $url).value | ForEach-Object { & $normalise $_.name })
        $regions -contains (& $normalise $location)
    }
    $text = if ($null -eq $available) { '?' } elseif ($available) { 'available' } else { 'NOT offered' }
    Write-Host ('  {0,-16} {1}' -f $sku, $text) -ForegroundColor ($available ? 'Green' : 'Yellow')
    [ordered]@{ sku = $sku; available = $available }
}
$report.appServiceSkus = @($skus)

# ---- 8. Soft-deleted Key Vaults -------------------------------------------------------------------------
Write-Section 'Soft-deleted Key Vaults in the subscription'
$deletedVaults = Invoke-Check 'deleted vaults' {
    Invoke-AzCli keyvault list-deleted --resource-type vault | ForEach-Object {
        [ordered]@{ name = $_.name; location = $_.properties.location; scheduledPurge = $_.properties.scheduledPurgeDate }
    }
}
if (@($deletedVaults | Where-Object { $_ }).Count -eq 0) { Write-Host '  none' }
foreach ($v in @($deletedVaults)) { if ($v) { Write-Host "  $($v.name)  purge on $($v.scheduledPurge)" } }
$report.deletedKeyVaults = @($deletedVaults)

# ---- 9. Existing resources ------------------------------------------------------------------------------
Write-Section 'Existing resources in the group'
$resources = Invoke-Check 'resources' {
    Invoke-AzCli resource list --resource-group $ResourceGroupName | ForEach-Object { [ordered]@{ name = $_.name; type = $_.type } }
}
if (@($resources | Where-Object { $_ }).Count -eq 0) { Write-Host '  none (empty group)' }
foreach ($r in @($resources)) { if ($r) { Write-Host "  $($r.type)  $($r.name)" } }
$report.existingResources = @($resources)

# ---- 10. What this means for the design -----------------------------------------------------------------
Write-Section 'Implications'
function Get-Capability([string]$Action) { ($capabilityResults | Where-Object { $_.action -eq $Action }).allowed }
$missingRequired = @($capabilityResults | Where-Object { $_.need -eq 'Required' -and $_.allowed -ne $true })
$canAssignRoles = Get-Capability 'Microsoft.Authorization/roleAssignments/write'
$canPurge = Get-Capability 'Microsoft.KeyVault/locations/deletedVaults/purge/action'
$unregistered = @($providers | Where-Object { $_.state -ne 'Registered' })
$epAvailable = ($skus | Where-Object { $_.sku -eq 'ElasticPremium' }).available

$implications = [System.Collections.Generic.List[string]]::new()
if ($missingRequired.Count -gt 0) {
    $implications.Add("BLOCKER: missing required permissions: $(($missingRequired | ForEach-Object action) -join ', '). Ask the environment owner before deploying.")
}
$implications.Add($(switch ($canAssignRoles) {
            $true { 'D3: role assignments allowed -> managed identity + RBAC for storage, Entra-auth Terraform backend.' }
            $false { 'D3: role assignments NOT allowed -> storage keys kept in Key Vault via Key Vault references; Terraform backend uses account key (listKeys).' }
            default { 'D3: role assignment permission UNKNOWN -> assume not allowed (keys in Key Vault) until confirmed.' }
        }))
$implications.Add($(switch ($canPurge) {
            $true { 'Key Vault: purge allowed -> soft-deleted vaults can be cleaned up.' }
            default { 'Key Vault: purge not allowed or unknown -> keep purge protection off until the final deploy; bump `instance` if a name is held by a deleted vault.' }
        }))
if ($unregistered.Count -gt 0) {
    $implications.Add("Providers not registered: $(($unregistered | ForEach-Object namespace) -join ', '). Ask the subscription owner to register them.")
}
$implications.Add($(switch ($epAvailable) {
            $true { "D4: Elastic Premium is offered in $location." }
            $false { "D4: Elastic Premium is NOT offered in $location -> fall back to a Dedicated plan (P0v3/S1)." }
            default { "D4: Elastic Premium availability in $location is UNKNOWN -> check before choosing the plan." }
        }))
if (@($policies | Where-Object { $_ }).Count -gt 0) {
    $implications.Add('Policy: review the assignments above for allowed regions, required tags, SKU or public-access restrictions; add required tags via var.tags.')
}
foreach ($line in $implications) { Write-Host "  - $line" }
$report.implications = @($implications)
$report.warnings = @($warnings)

# ---- Write report ---------------------------------------------------------------------------------------
$json = Hide-Identifier ($report | ConvertTo-Json -Depth 20)
New-Item -ItemType Directory -Path (Split-Path $ReportPath -Parent) -Force | Out-Null
Set-Content -Path $ReportPath -Value $json -Encoding utf8NoBOM
Write-Host ''
Write-Host "Report written to $ReportPath$(if (-not $NoRedact) { ' (identifiers redacted)' })" -ForegroundColor Cyan
if ($missingRequired.Count -gt 0) { exit 2 }
