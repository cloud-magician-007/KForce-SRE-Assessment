BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../scripts/modules/AzAccess/AzAccess.psm1') -Force

    # Shapes returned by the ARM permissions API for common built-in roles.
    $script:Contributor = [pscustomobject]@{
        actions        = @('*')
        notActions     = @(
            'Microsoft.Authorization/*/Delete',
            'Microsoft.Authorization/*/Write',
            'Microsoft.Authorization/elevateAccess/Action',
            'Microsoft.Blueprint/blueprintAssignments/write',
            'Microsoft.Blueprint/blueprintAssignments/delete'
        )
        dataActions    = @()
        notDataActions = @()
    }
    $script:Reader = [pscustomobject]@{ actions = @('*/read'); notActions = @() }
    $script:Owner = [pscustomobject]@{ actions = @('*'); notActions = @() }
    $script:BlobDataContributor = [pscustomobject]@{
        actions        = @('Microsoft.Storage/storageAccounts/blobServices/containers/*')
        notActions     = @()
        dataActions    = @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*')
        notDataActions = @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/move/action')
    }
}

Describe 'Test-AzActionAllowed' {
    Context 'Contributor' {
        It 'allows resource writes' {
            Test-AzActionAllowed -Permission @($Contributor) -Action 'Microsoft.Web/sites/write' | Should -BeTrue
        }
        It 'allows Key Vault access policy changes' {
            Test-AzActionAllowed -Permission @($Contributor) -Action 'Microsoft.KeyVault/vaults/accessPolicies/write' | Should -BeTrue
        }
        It 'blocks role assignment creation' {
            Test-AzActionAllowed -Permission @($Contributor) -Action 'Microsoft.Authorization/roleAssignments/write' | Should -BeFalse
        }
        It 'matches notActions case-insensitively' {
            Test-AzActionAllowed -Permission @($Contributor) -Action 'microsoft.authorization/ROLEASSIGNMENTS/WRITE' | Should -BeFalse
        }
        It 'grants no data actions' {
            Test-AzActionAllowed -Permission @($Contributor) -DataAction `
                -Action 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write' | Should -BeFalse
        }
    }

    Context 'Reader' {
        It 'allows reads' {
            Test-AzActionAllowed -Permission @($Reader) -Action 'Microsoft.Web/sites/read' | Should -BeTrue
        }
        It 'blocks writes' {
            Test-AzActionAllowed -Permission @($Reader) -Action 'Microsoft.Web/sites/write' | Should -BeFalse
        }
    }

    Context 'Multiple role assignments' {
        It 'allows an action excluded by one role but granted by another' {
            Test-AzActionAllowed -Permission @($Contributor, $Owner) -Action 'Microsoft.Authorization/roleAssignments/write' | Should -BeTrue
        }
        It 'combines data actions from a data-plane role' {
            Test-AzActionAllowed -Permission @($Contributor, $BlobDataContributor) -DataAction `
                -Action 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write' | Should -BeTrue
        }
        It 'honours notDataActions' {
            Test-AzActionAllowed -Permission @($BlobDataContributor) -DataAction `
                -Action 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/move/action' | Should -BeFalse
        }
    }

    Context 'Edge cases' {
        It 'returns false for an empty permission set' {
            Test-AzActionAllowed -Permission @() -Action 'Microsoft.Web/sites/write' | Should -BeFalse
        }
        It 'tolerates entries without data action properties' {
            Test-AzActionAllowed -Permission @($Reader) -DataAction -Action 'Microsoft.KeyVault/vaults/secrets/getSecret/action' | Should -BeFalse
        }
    }
}

Describe 'ConvertTo-RedactedText' {
    It 'replaces every occurrence, ignoring case' {
        $text = 'sub ABCDEF-1 and abcdef-1 again'
        $text | ConvertTo-RedactedText -Replacement @{ 'abcdef-1' = '<subscription-id>' } |
            Should -Be 'sub <subscription-id> and <subscription-id> again'
    }
    It 'replaces the longest value first' {
        'user@contoso.example' | ConvertTo-RedactedText -Replacement @{ 'contoso' = '<org>'; 'user@contoso.example' = '<user>' } |
            Should -Be '<user>'
    }
    It 'ignores empty keys' {
        'unchanged' | ConvertTo-RedactedText -Replacement @{ '' = '<x>' } | Should -Be 'unchanged'
    }
}

Describe 'Get-AzRegionAbbreviation' {
    It 'returns the short name for a region' {
        Get-AzRegionAbbreviation -Region 'eastus' | Should -Be 'eus'
    }
    It 'accepts display names and any case' {
        Get-AzRegionAbbreviation -Region 'East US 2' | Should -Be 'eus2'
    }
    It 'throws for a region without a short name' {
        { Get-AzRegionAbbreviation -Region 'mars' } | Should -Throw '*No short name*'
    }
    It 'matches local.region_abbreviations in the Terraform configuration' {
        $mainTf = Get-Content -Raw (Join-Path $PSScriptRoot '../../infra/terraform/main.tf')
        $block = [regex]::Match($mainTf, '(?s)region_abbreviations\s*=\s*\{(.*?)\}').Groups[1].Value
        $terraform = @{}
        foreach ($m in [regex]::Matches($block, '(?m)^\s*(\w+)\s*=\s*"(\w+)"')) {
            $terraform[$m.Groups[1].Value] = $m.Groups[2].Value
        }
        $powershell = Get-AzRegionAbbreviation
        $terraform.Count | Should -BeGreaterThan 0
        ($terraform.Keys | Sort-Object) | Should -Be ($powershell.Keys | Sort-Object)
        foreach ($region in $terraform.Keys) { $powershell[$region] | Should -Be $terraform[$region] }
    }
}

Describe 'ConvertFrom-LogAnalyticsTable' {
    It 'maps each row to an object using the column names' {
        $table = [pscustomobject]@{
            columns = @([pscustomobject]@{ name = 'Caller' }, [pscustomobject]@{ name = 'Requests' })
            rows    = @(, @('user@example.com', 3)) + @(, @('app-id', 7))
        }
        $rows = @(ConvertFrom-LogAnalyticsTable -Table $table)
        $rows.Count | Should -Be 2
        $rows[0].Caller | Should -Be 'user@example.com'
        $rows[1].Requests | Should -Be 7
    }

    It 'decodes dynamic columns returned as JSON text' {
        $table = [pscustomobject]@{
            columns = @([pscustomobject]@{ name = 'Operations'; type = 'dynamic' }, [pscustomobject]@{ name = 'Note'; type = 'string' })
            rows    = @(, @('["GetBlob","PutBlob"]', '[not json]'))
        }
        $row = ConvertFrom-LogAnalyticsTable -Table $table
        $row.Operations | Should -Be @('GetBlob', 'PutBlob')
        $row.Note | Should -Be '[not json]'
    }

    It 'returns nothing for an empty result' {
        $table = [pscustomobject]@{ columns = @([pscustomobject]@{ name = 'Caller' }); rows = @() }
        @(ConvertFrom-LogAnalyticsTable -Table $table).Count | Should -Be 0
    }
}

Describe 'Format-KuduCurlCommand' {
    It 'builds a curl command that prints the status after the body' {
        Format-KuduCurlCommand -Uri 'https://func.example.net/api/health' |
            Should -Be 'curl -s -m 30 -w "\nHTTPSTATUS:%{http_code}" "https://func.example.net/api/health"'
    }

    It 'adds headers in a stable order' {
        $command = Format-KuduCurlCommand -Uri 'https://func.example.net/api/protected' -Headers @{ 'x-b' = '2'; 'x-a' = '1' }
        $command | Should -BeLike '*-H "x-a: 1" -H "x-b: 2" "https://func.example.net/api/protected"'
    }

    It 'rejects characters that cmd.exe would interpret' -ForEach @(
        @{ Uri = 'https://func.example.net/api/health&del x' }
        @{ Uri = 'https://func.example.net/api/"health' }
        @{ Uri = 'https://func.example.net/api/%PATH%' }
        @{ Uri = 'ftp://func.example.net/' }
    ) {
        { Format-KuduCurlCommand -Uri $Uri } | Should -Throw
    }

    It 'rejects unsafe header names and values' {
        { Format-KuduCurlCommand -Uri 'https://a.example.net' -Headers @{ 'x-a' = 'v|calc' } } | Should -Throw
        { Format-KuduCurlCommand -Uri 'https://a.example.net' -Headers @{ 'bad name' = 'v' } } | Should -Throw
    }
}

Describe 'ConvertFrom-KuduCurlOutput' {
    It 'splits body and status' {
        $result = ConvertFrom-KuduCurlOutput -Output "{`"status`":`"ok`"}`r`nHTTPSTATUS:200`r`n"
        $result.Status | Should -Be 200
        $result.Body | Should -Be '{"status":"ok"}'
    }

    It 'handles an empty body' {
        (ConvertFrom-KuduCurlOutput -Output "`nHTTPSTATUS:401").Status | Should -Be 401
    }

    It 'returns status 0 when curl printed no status' {
        $result = ConvertFrom-KuduCurlOutput -Output 'curl: (6) Could not resolve host'
        $result.Status | Should -Be 0
        $result.Body | Should -Be 'curl: (6) Could not resolve host'
    }
}

Describe 'Get-WeeklyScheduleOccurrence' {
    BeforeAll {
        $script:Schedule = @{ Day = 'Monday', 'Wednesday', 'Friday'; Hour = 3, 9, 15, 21; Minute = 30; TimeZoneId = 'Eastern Standard Time' }
    }

    It 'returns Mon/Wed/Fri at 03:30, 09:30, 15:30 and 21:30 local time' {
        $after = [datetimeoffset]::Parse('2026-12-04T10:00:00-05:00')   # a Friday morning
        $times = @(Get-WeeklyScheduleOccurrence @script:Schedule -After $after -Count 5 | ForEach-Object { $_.ToString('ddd HH:mm zzz', [cultureinfo]::InvariantCulture) })
        $times | Should -Be @('Fri 15:30 -05:00', 'Fri 21:30 -05:00', 'Mon 03:30 -05:00', 'Mon 09:30 -05:00', 'Mon 15:30 -05:00')
    }

    It 'follows daylight saving time' {
        $after = [datetimeoffset]::Parse('2027-03-12T22:00:00-05:00')   # Friday before the March 2027 change
        $first = Get-WeeklyScheduleOccurrence @script:Schedule -After $after -Count 1
        $first.Offset | Should -Be ([timespan]::FromHours(-4))
        $first.UtcDateTime.ToString('yyyy-MM-dd HH:mm') | Should -Be '2027-03-15 07:30'
    }
}

Describe 'ConvertFrom-TimerScheduleLog' {
    It 'reads the UTC times from the host log message' {
        $message = "The next 5 occurrences of the 'Functions.random-number' schedule (Cron: '0 30 3,9,15,21 * * Mon,Wed,Fri') will be:`r`n" +
        "12/04/2026 15:30:00-05:00 (12/04/2026 20:30:00Z)`r`n12/04/2026 21:30:00-05:00 (12/05/2026 02:30:00Z)"
        $times = @(ConvertFrom-TimerScheduleLog -Message $message)
        $times.Count | Should -Be 2
        $times[1].ToString('o') | Should -Be '2026-12-05T02:30:00.0000000Z'
    }

    It 'returns nothing for an unrelated message' {
        @(ConvertFrom-TimerScheduleLog -Message 'Host started').Count | Should -Be 0
    }
}
