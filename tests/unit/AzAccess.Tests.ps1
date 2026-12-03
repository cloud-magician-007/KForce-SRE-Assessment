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
