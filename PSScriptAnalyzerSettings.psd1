@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # Interactive scripts (access check, deploy, validation) render coloured console reports.
        # In PowerShell 7 Write-Host writes to the information stream, so output stays capturable.
        'PSAvoidUsingWriteHost'
    )

    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('7.4')
        }
    }
}
