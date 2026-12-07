#Requires -Version 7.4
<#
.SYNOPSIS
    PSScriptAnalyzer lint and Pester unit tests for all PowerShell in the repo.
.DESCRIPTION
    Used by the pre-commit hooks and by CI so both run the same checks. Needs no Azure login.
.PARAMETER SkipLint
    Run only the unit tests.
.PARAMETER SkipTests
    Run only the linter.
.PARAMETER TestResultPath
    Optional NUnit XML output path for CI.
#>
[CmdletBinding()]
param(
    [switch]$SkipLint,
    [switch]$SkipTests,
    [string]$TestResultPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$failed = $false

if (-not $SkipLint) {
    Write-Host '== PSScriptAnalyzer' -ForegroundColor Cyan
    $findings = @(Invoke-ScriptAnalyzer -Path $repoRoot -Recurse -Settings (Join-Path $repoRoot 'PSScriptAnalyzerSettings.psd1'))
    if ($findings.Count -gt 0) {
        $findings | Format-Table Severity, RuleName, ScriptName, Line, Message -AutoSize -Wrap | Out-String -Width 200 | Write-Host
        $failed = $true
    }
    else { Write-Host 'No findings.' }
}

if (-not $SkipTests) {
    Write-Host '== Pester unit tests' -ForegroundColor Cyan
    $config = New-PesterConfiguration
    $config.Run.Path = Join-Path $repoRoot 'tests/unit'
    $config.Run.PassThru = $true
    $config.Output.Verbosity = 'Detailed'
    if ($TestResultPath) {
        $config.TestResult.Enabled = $true
        $config.TestResult.OutputFormat = 'NUnitXml'
        $config.TestResult.OutputPath = $TestResultPath
    }
    $result = Invoke-Pester -Configuration $config
    if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') { $failed = $true }
}

if ($failed) { exit 1 }
Write-Host 'PowerShell checks passed.' -ForegroundColor Green
