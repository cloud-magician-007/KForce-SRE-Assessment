BeforeAll {
    $script:FunctionsRoot = Join-Path $PSScriptRoot '../../src/functions'
    Import-Module (Join-Path $script:FunctionsRoot 'Modules/ApiKey/ApiKey.psm1') -Force

    # Stand-ins for what the Functions PowerShell worker provides at run time.
    if (-not ('HttpResponseContext' -as [type])) {
        Add-Type -TypeDefinition @'
public class HttpResponseContext {
    public object StatusCode { get; set; }
    public System.Collections.IDictionary Headers { get; set; }
    public object Body { get; set; }
}
'@
    }
    # The stub must be global so run.ps1 can call it; it records into a list captured by closure.
    $script:Outputs = [System.Collections.Generic.List[hashtable]]::new()
    $outputs = $script:Outputs
    Set-Item -Path function:global:Push-OutputBinding -Value ({
            param([string]$Name, $Value)
            $outputs.Add(@{ Name = $Name; Value = $Value })
        }.GetNewClosure())

    function script:Invoke-Function([string]$Name, [hashtable]$Headers = @{}) {
        $script:Outputs.Clear()
        & (Join-Path $script:FunctionsRoot "$Name/run.ps1") -Request @{ Headers = $Headers } -TriggerMetadata @{} 6>$null
        $script:Outputs.Count | Should -Be 1
        $output = $script:Outputs[0]
        $output.Name | Should -Be 'Response'
        [pscustomobject]@{
            Status = [int]$output.Value.StatusCode
            Body   = $output.Value.Body | ConvertFrom-Json
            Raw    = [string]$output.Value.Body
        }
    }

    $script:SavedApiKey = $env:API_KEY
}

AfterAll {
    $env:API_KEY = $script:SavedApiKey
    Remove-Item function:global:Push-OutputBinding -ErrorAction SilentlyContinue
}

Describe 'Get-ApiKeyState' {
    It 'is Resolved for a plain value' { Get-ApiKeyState -Value 'abc123' | Should -Be 'Resolved' }
    It 'is Missing for null, empty or blank' {
        Get-ApiKeyState -Value $null | Should -Be 'Missing'
        Get-ApiKeyState -Value '' | Should -Be 'Missing'
        Get-ApiKeyState -Value '   ' | Should -Be 'Missing'
    }
    It 'is UnresolvedReference when App Service passes the reference text through' {
        Get-ApiKeyState -Value '@Microsoft.KeyVault(VaultName=kv-x;SecretName=API-KEY)' | Should -Be 'UnresolvedReference'
    }
}

Describe 'Test-ApiKey' {
    It 'matches identical keys' { Test-ApiKey -Presented 'k3y' -Expected 'k3y' | Should -BeTrue }
    It 'is case-sensitive' { Test-ApiKey -Presented 'K3Y' -Expected 'k3y' | Should -BeFalse }
    It 'rejects a prefix of the key' { Test-ApiKey -Presented 'k3' -Expected 'k3y' | Should -BeFalse }
    It 'never matches empty values' {
        Test-ApiKey -Presented '' -Expected '' | Should -BeFalse
        Test-ApiKey -Presented $null -Expected 'k3y' | Should -BeFalse
    }
}

Describe 'Get-RequestHeader' {
    It 'finds a header regardless of case' {
        Get-RequestHeader -Headers @{ 'X-Api-Key' = 'v' } -Name 'x-api-key' | Should -Be 'v'
    }
    It 'returns null when the header is absent' {
        Get-RequestHeader -Headers @{ other = 'v' } -Name 'x-api-key' | Should -BeNullOrEmpty
        Get-RequestHeader -Headers $null -Name 'x-api-key' | Should -BeNullOrEmpty
    }
}

Describe 'health function' {
    It 'returns 200 when the key resolved' {
        $env:API_KEY = 'test-value'
        $r = Invoke-Function 'health'
        $r.Status | Should -Be 200
        $r.Body.status | Should -Be 'healthy'
        $r.Body.checks.apiKey | Should -Be 'Resolved'
    }
    It 'returns 503 when Key Vault resolution failed' {
        $env:API_KEY = '@Microsoft.KeyVault(VaultName=kv-x;SecretName=API-KEY)'
        $r = Invoke-Function 'health'
        $r.Status | Should -Be 503
        $r.Body.checks.apiKey | Should -Be 'UnresolvedReference'
    }
    It 'never includes the key value in the response' {
        $env:API_KEY = 'super-secret-value'
        (Invoke-Function 'health').Raw | Should -Not -Match 'super-secret-value'
    }
}

Describe 'protected function' {
    BeforeEach { $env:API_KEY = 'test-value' }

    It 'returns 200 with the correct key' {
        (Invoke-Function 'protected' @{ 'x-api-key' = 'test-value' }).Status | Should -Be 200
    }
    It 'returns 401 with a wrong key' {
        (Invoke-Function 'protected' @{ 'x-api-key' = 'wrong' }).Status | Should -Be 401
    }
    It 'returns 401 without the header' {
        (Invoke-Function 'protected').Status | Should -Be 401
    }
    It 'returns 503 when the key is not configured' {
        $env:API_KEY = ''
        (Invoke-Function 'protected' @{ 'x-api-key' = 'anything' }).Status | Should -Be 503
    }
}

Describe 'function bindings' {
    It '<_> is an anonymous GET HTTP trigger on /api/<_>' -ForEach 'health', 'protected' {
        $binding = (Get-Content -Raw (Join-Path $script:FunctionsRoot "$_/function.json") | ConvertFrom-Json).bindings |
            Where-Object type -EQ 'httpTrigger'
        $binding.authLevel | Should -Be 'anonymous'
        $binding.methods | Should -Be @('get')
        $binding.route | Should -Be $_
    }
}
