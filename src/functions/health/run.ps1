using namespace System.Net

# GET /api/health
# 200 when the API_KEY app setting resolved from Key Vault, 503 otherwise. Never returns the value.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
    Justification = 'The Functions host passes both binding parameters to every HTTP function.')]
param($Request, $TriggerMetadata)

Import-Module (Join-Path $PSScriptRoot '../Modules/ApiKey/ApiKey.psm1')

$apiKeyState = Get-ApiKeyState -Value $env:API_KEY
$healthy = $apiKeyState -eq 'Resolved'
Write-Information "health: apiKey=$apiKeyState" -InformationAction Continue

Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = if ($healthy) { [HttpStatusCode]::OK } else { [HttpStatusCode]::ServiceUnavailable }
        Headers    = @{ 'Content-Type' = 'application/json'; 'Cache-Control' = 'no-store' }
        Body       = [ordered]@{
            status = if ($healthy) { 'healthy' } else { 'unhealthy' }
            checks = [ordered]@{ apiKey = $apiKeyState }
        } | ConvertTo-Json -Compress
    })
