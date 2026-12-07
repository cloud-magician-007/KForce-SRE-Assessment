Set-StrictMode -Version Latest

<#
    API key helpers shared by the HTTP functions. The key comes from the API_KEY app setting, which
    is a Key Vault reference: App Service resolves it to the secret value before the worker starts.
    When resolution fails, the setting still holds the literal "@Microsoft.KeyVault(...)" text.
#>

function Get-ApiKeyState {
    <#
    .SYNOPSIS
        Classifies the configured API key: Resolved, Missing or UnresolvedReference.
    .DESCRIPTION
        Never returns or logs the value itself.
    .EXAMPLE
        Get-ApiKeyState -Value $env:API_KEY
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return 'Missing' }
    if ($Value.TrimStart().StartsWith('@Microsoft.KeyVault(', [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'UnresolvedReference'
    }
    return 'Resolved'
}

function Test-ApiKey {
    <#
    .SYNOPSIS
        Returns $true when the presented key matches the expected key.
    .DESCRIPTION
        Compares SHA-256 hashes with a fixed-time comparison, so response timing reveals nothing
        about how much of the key was correct. Empty values never match.
    .EXAMPLE
        Test-ApiKey -Presented $header -Expected $env:API_KEY
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Presented,
        [AllowNull()][AllowEmptyString()][string]$Expected
    )
    if ([string]::IsNullOrEmpty($Presented) -or [string]::IsNullOrEmpty($Expected)) { return $false }

    $presentedHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Presented))
    $expectedHash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Expected))
    return [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($presentedHash, $expectedHash)
}

function Get-RequestHeader {
    <#
    .SYNOPSIS
        Returns a request header value by name, ignoring case, or $null when it is absent.
    .EXAMPLE
        Get-RequestHeader -Headers $Request.Headers -Name 'x-api-key'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][System.Collections.IDictionary]$Headers,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Headers) { return $null }
    foreach ($key in $Headers.Keys) {
        if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [string]$Headers[$key]
        }
    }
    return $null
}

Export-ModuleMember -Function Get-ApiKeyState, Test-ApiKey, Get-RequestHeader
