using namespace System.Net

# GET /api/protected
# 200 when the x-api-key header matches the API_KEY secret, 401 when it does not,
# 503 when the secret could not be loaded from Key Vault.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
    Justification = 'The Functions host passes both binding parameters to every HTTP function.')]
param($Request, $TriggerMetadata)

Import-Module (Join-Path $PSScriptRoot '../Modules/ApiKey/ApiKey.psm1')

$expected = $env:API_KEY
if ((Get-ApiKeyState -Value $expected) -ne 'Resolved') {
    $status = [HttpStatusCode]::ServiceUnavailable
    $body = @{ error = 'API key is not configured' }
}
elseif (Test-ApiKey -Presented (Get-RequestHeader -Headers $Request.Headers -Name 'x-api-key') -Expected $expected) {
    $status = [HttpStatusCode]::OK
    $body = @{ message = 'Access granted' }
}
else {
    $status = [HttpStatusCode]::Unauthorized
    $body = @{ error = 'Missing or invalid x-api-key header' }
}
Write-Information "protected: $([int]$status)" -InformationAction Continue

Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $status
        Headers    = @{ 'Content-Type' = 'application/json'; 'Cache-Control' = 'no-store' }
        Body       = $body | ConvertTo-Json -Compress
    })
