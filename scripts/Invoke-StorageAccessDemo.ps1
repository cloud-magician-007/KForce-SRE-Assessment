#Requires -Version 7.4
<#
.SYNOPSIS
    Generates blob and file share activity on the storage account, as the signed-in user, so the
    M3 storage access queries have something to show.

.DESCRIPTION
    Calls the Storage REST API with an Entra ID token for the Azure CLI identity (shared keys are
    disabled on the account). Every object name contains a run ID, so one run can be found in the
    logs with the object history query.

    Successful requests: upload, read and delete one blob and one file.
    Deliberate failures (for troubleshooting practice):
      - read a blob that does not exist        -> 404 BlobNotFound
      - read a file that does not exist        -> 404 ResourceNotFound
      - read a file without the backup intent  -> refused: Entra ID access to file data over REST
        header that Entra ID file access needs    must declare it

    Needs Storage Blob Data Contributor and Storage File Data Privileged Contributor on the
    account (granted to the deployer by Terraform). Creates nothing that outlives the run.

.EXAMPLE
    export AZURE_CONFIG_DIR="$HOME/.azure-kforce-lab"
    pwsh ./scripts/Invoke-StorageAccessDemo.ps1
#>
[CmdletBinding()]
param(
    [string]$TerraformPath = (Join-Path $PSScriptRoot '../infra/terraform'),
    [ValidatePattern('^[a-z0-9-]{1,40}$')][string]$RunId = "run-$([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'modules/AzAccess/AzAccess.psm1') -Force

$apiVersion = '2023-11-03'
$userAgent = 'StorageAccessDemo/1.0'

$TerraformPath = (Resolve-Path $TerraformPath).Path
$outputJson = & terraform "-chdir=$TerraformPath" output -json
if ($LASTEXITCODE -ne 0) { throw 'terraform output failed. Run terraform init with the backend first.' }
$outputs = $outputJson | ConvertFrom-Json
$account = $outputs.storage_account_name.value
$container = $outputs.audit_container_name.value
$share = $outputs.audit_share_name.value

$blobUrl = "https://$account.blob.core.windows.net/$container/$RunId.txt"
$fileUrl = "https://$account.file.core.windows.net/$share/$RunId.txt"
$content = [System.Text.Encoding]::UTF8.GetBytes("Storage access demo $RunId at $([datetime]::UtcNow.ToString('o'))")

# Token for Azure Storage; held in memory only, never printed.
$token = (Invoke-AzCli account get-access-token --resource 'https://storage.azure.com/').accessToken
$results = [System.Collections.Generic.List[object]]::new()

function Invoke-StorageRequest {
    param(
        [Parameter(Mandatory)][string]$Step,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        [byte[]]$Body,
        [int[]]$Expected = @(200, 201, 202),
        [switch]$NoFileIntent
    )
    $allHeaders = @{
        Authorization  = "Bearer $token"
        'x-ms-version' = $apiVersion
        'x-ms-date'    = [datetime]::UtcNow.ToString('R')
    }
    # Entra ID access to file data over REST must declare the backup intent.
    if ($Uri -like '*.file.core.windows.net*' -and -not $NoFileIntent) { $allHeaders['x-ms-file-request-intent'] = 'backup' }
    foreach ($key in $Headers.Keys) { $allHeaders[$key] = $Headers[$key] }

    $request = @{ Method = $Method; Uri = $Uri; Headers = $allHeaders; UserAgent = $userAgent; SkipHttpErrorCheck = $true; TimeoutSec = 60 }
    if ($PSBoundParameters.ContainsKey('Body')) { $request.Body = $Body; $request.ContentType = 'application/octet-stream' }
    $response = Invoke-WebRequest @request

    $status = [int]$response.StatusCode
    $errorCode = [string]($response.Headers['x-ms-error-code'] | Select-Object -First 1)
    $asExpected = $Expected -contains $status
    $results.Add([pscustomobject]@{ Step = $Step; Status = $status; ErrorCode = $errorCode; AsExpected = $asExpected })
    Write-Host ('  {0,-4} {1,-48} {2} {3}' -f ($asExpected ? 'OK' : 'FAIL'), $Step, $status, $errorCode) -ForegroundColor ($asExpected ? 'Green' : 'Red')
}

Write-Host "== Storage access demo on $account (run ID $RunId)" -ForegroundColor Cyan

Write-Host '-- Blob' -ForegroundColor Cyan
Invoke-StorageRequest 'Upload blob' Put $blobUrl -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } -Body $content
Invoke-StorageRequest 'Read blob' Get $blobUrl
Invoke-StorageRequest 'Delete blob' Delete $blobUrl
Invoke-StorageRequest 'Read missing blob (expected 404)' Get "https://$account.blob.core.windows.net/$container/$RunId-missing.txt" -Expected 404

Write-Host '-- File share' -ForegroundColor Cyan
Invoke-StorageRequest 'Create file' Put $fileUrl -Headers @{ 'x-ms-type' = 'file'; 'x-ms-content-length' = "$($content.Length)" } -Body ([byte[]]::new(0))
Invoke-StorageRequest 'Write file content' Put "$fileUrl`?comp=range" -Headers @{ 'x-ms-range' = "bytes=0-$($content.Length - 1)"; 'x-ms-write' = 'update' } -Body $content
Invoke-StorageRequest 'Read file' Get $fileUrl
Invoke-StorageRequest 'Read file without backup intent (expected refusal)' Get $fileUrl -NoFileIntent -Expected 400, 401, 403
Invoke-StorageRequest 'Delete file' Delete $fileUrl
Invoke-StorageRequest 'Read missing file (expected 404)' Get "https://$account.file.core.windows.net/$share/$RunId-missing.txt" -Expected 404

$unexpected = @($results | Where-Object { -not $_.AsExpected })
Write-Host ''
if ($unexpected.Count -gt 0) {
    Write-Host "Demo finished with $($unexpected.Count) unexpected result(s)." -ForegroundColor Red
    exit 1
}
Write-Host "Demo finished. Logs arrive in Log Analytics within about 5 minutes; search for '$RunId'." -ForegroundColor Green
[pscustomobject]@{ RunId = $RunId; Account = $account; Steps = $results.Count }
