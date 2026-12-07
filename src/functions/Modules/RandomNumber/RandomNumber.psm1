Set-StrictMode -Version Latest

<#
    Writes a file containing a random 20-digit number to Azure Blob Storage.

    The same module runs in two places (M5):
      - on a laptop, from scripts/New-RandomNumberFile.ps1, with a token from the Azure CLI login
      - in the Function App, from the random-number timer function, with a managed identity token
    Only the way the Entra ID token is obtained differs; generating and writing the file is shared.
    Shared-key access is disabled on the storage account, so every request carries a bearer token.
#>

$script:StorageApiVersion = '2023-11-03'

function Get-RandomDigitString {
    <#
    .SYNOPSIS
        Returns a random number with exactly the given number of digits, as a string.
    .DESCRIPTION
        A 20-digit number does not fit in [long] (19 digits) and only partly in [ulong], and
        Get-Random cannot produce one. Building it digit by digit gives every 20-digit number the
        same chance. Digits come from the operating system's cryptographic random generator. The
        first digit is 1-9, so the result always has the full length.
    .EXAMPLE
        Get-RandomDigitString -Length 20
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateRange(1, 1000)][int]$Length = 20)

    $digits = [char[]]::new($Length)
    $digits[0] = [char](48 + [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(1, 10))
    for ($i = 1; $i -lt $Length; $i++) {
        $digits[$i] = [char](48 + [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(0, 10))
    }
    return [string]::new($digits)
}

function Get-RandomNumberBlobName {
    <#
    .SYNOPSIS
        Returns the blob name for a file: <source>/random-number-<UTC timestamp>Z.txt
    .DESCRIPTION
        The timestamp is rounded to the nearest second. The Functions host can fire a timer a few
        milliseconds before the scheduled time, so a 03:30 run is named 033000, not 032959.
    .EXAMPLE
        Get-RandomNumberBlobName -Source laptop -Timestamp ([datetimeoffset]::UtcNow)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{1,30}$')][string]$Source,
        [Parameter(Mandatory)][datetimeoffset]$Timestamp
    )
    $rounded = $Timestamp.UtcDateTime.AddMilliseconds(500)   # the format drops the fraction, so this rounds
    return "$Source/random-number-$($rounded.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture))Z.txt"
}

function Get-ManagedIdentityToken {
    <#
    .SYNOPSIS
        Gets an Entra ID access token for the App Service managed identity.
    .DESCRIPTION
        Uses the local identity endpoint that App Service provides (IDENTITY_ENDPOINT and
        IDENTITY_HEADER). ClientId selects a user-assigned identity.
    .EXAMPLE
        Get-ManagedIdentityToken -Resource 'https://storage.azure.com/' -ClientId $env:AZURE_CLIENT_ID
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Resource,
        [string]$ClientId
    )
    if (-not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        throw 'No managed identity endpoint (IDENTITY_ENDPOINT/IDENTITY_HEADER). This function only works inside App Service.'
    }
    $uri = "$($env:IDENTITY_ENDPOINT)?resource=$([uri]::EscapeDataString($Resource))&api-version=2019-08-01"
    if ($ClientId) { $uri += "&client_id=$([uri]::EscapeDataString($ClientId))" }
    $response = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER } -TimeoutSec 30
    return [string]$response.access_token
}

function New-RandomNumberFile {
    <#
    .SYNOPSIS
        Generates a random 20-digit number and writes it to a new blob.
    .DESCRIPTION
        The blob contains only the number. Metadata records the source and the generation time.
        An existing blob is never overwritten (If-None-Match: *).
    .EXAMPLE
        New-RandomNumberFile -StorageAccountName stsrelabeus01 -ContainerName random-numbers -Source laptop -AccessToken $token
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9]{3,24}$')][string]$StorageAccountName,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{3,63}$')][string]$ContainerName,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{1,30}$')][string]$Source,
        [Parameter(Mandatory)][string]$AccessToken,
        [datetimeoffset]$Timestamp = [datetimeoffset]::UtcNow
    )
    $number = Get-RandomDigitString -Length 20
    $blobName = Get-RandomNumberBlobName -Source $Source -Timestamp $Timestamp
    $url = "https://$StorageAccountName.blob.core.windows.net/$ContainerName/$blobName"

    if (-not $PSCmdlet.ShouldProcess($url, 'Write random number file')) { return }

    $headers = @{
        Authorization         = "Bearer $AccessToken"
        'x-ms-version'        = $script:StorageApiVersion
        'x-ms-date'           = [datetime]::UtcNow.ToString('R')
        'x-ms-blob-type'      = 'BlockBlob'
        'If-None-Match'       = '*'
        'x-ms-meta-source'    = $Source
        'x-ms-meta-generated' = $Timestamp.UtcDateTime.ToString('o')
    }
    $response = Invoke-WebRequest -Method Put -Uri $url -Headers $headers -Body ([System.Text.Encoding]::ASCII.GetBytes($number)) `
        -ContentType 'text/plain; charset=utf-8' -SkipHttpErrorCheck -TimeoutSec 60
    if ([int]$response.StatusCode -ne 201) {
        $errorCode = [string]($response.Headers['x-ms-error-code'] | Select-Object -First 1)
        throw "Writing $blobName failed: HTTP $([int]$response.StatusCode) $errorCode"
    }

    [pscustomobject]@{
        Number         = $number
        BlobName       = $blobName
        Url            = $url
        Source         = $Source
        GeneratedAtUtc = $Timestamp.UtcDateTime
    }
}

Export-ModuleMember -Function Get-RandomDigitString, Get-RandomNumberBlobName, Get-ManagedIdentityToken, New-RandomNumberFile
