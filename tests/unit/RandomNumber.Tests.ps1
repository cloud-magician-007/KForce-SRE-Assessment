BeforeAll {
    $script:FunctionsRoot = Join-Path $PSScriptRoot '../../src/functions'
    Import-Module (Join-Path $script:FunctionsRoot 'Modules/RandomNumber/RandomNumber.psm1') -Force
}

Describe 'Get-RandomDigitString' {
    It 'always returns exactly 20 digits with a non-zero first digit' {
        foreach ($i in 1..500) {
            Get-RandomDigitString -Length 20 | Should -MatchExactly '^[1-9][0-9]{19}$'
        }
    }

    It 'is larger than [long] can hold for some values (why it is built as a string)' {
        $values = 1..50 | ForEach-Object { [System.Numerics.BigInteger]::Parse((Get-RandomDigitString)) }
        @($values | Where-Object { $_ -gt [long]::MaxValue }).Count | Should -BeGreaterThan 0
    }

    It 'uses every digit in every position after the first' {
        $samples = 1..2000 | ForEach-Object { Get-RandomDigitString }
        foreach ($position in 1..19) {
            $seen = @($samples | ForEach-Object { $_[$position] } | Sort-Object -Unique)
            $seen.Count | Should -Be 10 -Because "position $position should see all ten digits"
        }
        @($samples | ForEach-Object { $_[0] } | Sort-Object -Unique).Count | Should -Be 9
    }

    It 'returns different values on each call' {
        @(1..100 | ForEach-Object { Get-RandomDigitString } | Sort-Object -Unique).Count | Should -Be 100
    }
}

Describe 'Get-RandomNumberBlobName' {
    It 'uses the source as folder and a UTC timestamp' {
        $time = [datetimeoffset]::Parse('2026-12-04T09:30:00-05:00')
        Get-RandomNumberBlobName -Source laptop -Timestamp $time | Should -Be 'laptop/random-number-20261204-143000Z.txt'
    }

    It 'rounds to the nearest second, so an early timer run keeps the scheduled time' {
        $early = [datetimeoffset]::Parse('2026-12-07T08:29:59.987Z')
        Get-RandomNumberBlobName -Source function -Timestamp $early | Should -Be 'function/random-number-20261207-083000Z.txt'
        $late = [datetimeoffset]::Parse('2026-12-07T08:30:00.400Z')
        Get-RandomNumberBlobName -Source function -Timestamp $late | Should -Be 'function/random-number-20261207-083000Z.txt'
    }

    It 'rejects unexpected source names' {
        { Get-RandomNumberBlobName -Source 'Bad/Name' -Timestamp ([datetimeoffset]::UtcNow) } | Should -Throw
    }
}

Describe 'New-RandomNumberFile' {
    BeforeEach {
        Mock -ModuleName RandomNumber Invoke-WebRequest {
            [pscustomobject]@{ StatusCode = 201; Headers = @{} }
        }
    }

    It 'writes only the number, never overwriting, with a bearer token' {
        $file = New-RandomNumberFile -StorageAccountName stexample01 -ContainerName random-numbers -Source laptop -AccessToken 'token-value' `
            -Timestamp ([datetimeoffset]::Parse('2026-12-04T14:30:00Z'))

        $file.Number | Should -MatchExactly '^[1-9][0-9]{19}$'
        $file.Url | Should -Be 'https://stexample01.blob.core.windows.net/random-numbers/laptop/random-number-20261204-143000Z.txt'
        Should -Invoke -ModuleName RandomNumber Invoke-WebRequest -Times 1 -ParameterFilter {
            $Method -eq 'Put' -and
            $Headers['Authorization'] -eq 'Bearer token-value' -and
            $Headers['If-None-Match'] -eq '*' -and
            $Headers['x-ms-blob-type'] -eq 'BlockBlob' -and
            $Headers['x-ms-meta-source'] -eq 'laptop' -and
            [System.Text.Encoding]::ASCII.GetString($Body) -ceq $file.Number
        }
    }

    It 'throws with the storage error code when the write fails' {
        Mock -ModuleName RandomNumber Invoke-WebRequest {
            [pscustomobject]@{ StatusCode = 409; Headers = @{ 'x-ms-error-code' = @('BlobAlreadyExists') } }
        }
        { New-RandomNumberFile -StorageAccountName stexample01 -ContainerName random-numbers -Source laptop -AccessToken 't' } |
            Should -Throw '*409 BlobAlreadyExists*'
    }

    It 'writes nothing with -WhatIf' {
        New-RandomNumberFile -StorageAccountName stexample01 -ContainerName random-numbers -Source laptop -AccessToken 't' -WhatIf
        Should -Invoke -ModuleName RandomNumber Invoke-WebRequest -Times 0
    }
}

Describe 'Get-ManagedIdentityToken' {
    AfterEach {
        Remove-Item Env:IDENTITY_ENDPOINT, Env:IDENTITY_HEADER -ErrorAction SilentlyContinue
    }

    It 'fails clearly outside App Service' {
        Remove-Item Env:IDENTITY_ENDPOINT, Env:IDENTITY_HEADER -ErrorAction SilentlyContinue
        { Get-ManagedIdentityToken -Resource 'https://storage.azure.com/' } | Should -Throw '*only works inside App Service*'
    }

    It 'asks the identity endpoint for the user-assigned identity' {
        $env:IDENTITY_ENDPOINT = 'http://localhost:4141/msi/token'
        $env:IDENTITY_HEADER = 'header-value'
        Mock -ModuleName RandomNumber Invoke-RestMethod { [pscustomobject]@{ access_token = 'abc' } }

        Get-ManagedIdentityToken -Resource 'https://storage.azure.com/' -ClientId '00000000-0000-0000-0000-000000000001' | Should -Be 'abc'
        Should -Invoke -ModuleName RandomNumber Invoke-RestMethod -Times 1 -ParameterFilter {
            $Uri -like 'http://localhost:4141/msi/token?resource=https%3A%2F%2Fstorage.azure.com%2F&api-version=2019-08-01&client_id=00000000-0000-0000-0000-000000000001' -and
            $Headers['X-IDENTITY-HEADER'] -eq 'header-value'
        }
    }
}

Describe 'random-number timer function' {
    It 'reads its schedule from the RANDOM_NUMBER_SCHEDULE app setting' {
        $definition = Get-Content -Raw (Join-Path $script:FunctionsRoot 'random-number/function.json') | ConvertFrom-Json
        $trigger = $definition.bindings | Where-Object type -EQ 'timerTrigger'
        $trigger.schedule | Should -Be '%RANDOM_NUMBER_SCHEDULE%'
        $trigger.runOnStartup | Should -BeFalse
    }

    It 'has the same default schedule in Terraform as the requirement' {
        $variables = Get-Content -Raw (Join-Path $PSScriptRoot '../../infra/terraform/variables.tf')
        $variables | Should -Match 'default\s*=\s*"0 30 3,9,15,21 \* \* Mon,Wed,Fri"'
    }
}
