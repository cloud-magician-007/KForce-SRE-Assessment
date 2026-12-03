#Requires -Version 7.4
<#
.SYNOPSIS
    Static checks for the Terraform configuration: fmt, init (no backend), validate, tflint.
.DESCRIPTION
    Used by the pre-commit hook and by CI so both run the same checks. Needs no Azure login.
.PARAMETER Fix
    Rewrite files with terraform fmt instead of only reporting differences.
#>
[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot '../../infra/terraform'),
    [switch]$Fix
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Path = (Resolve-Path $Path).Path
$failures = [System.Collections.Generic.List[string]]::new()

function Invoke-Step([string]$Name, [scriptblock]$Command) {
    Write-Host "== $Name" -ForegroundColor Cyan
    & $Command
    if ($LASTEXITCODE -ne 0) { $failures.Add($Name) }
}

$fmtArguments = if ($Fix) { @('fmt', '-recursive', $Path) } else { @('fmt', '-recursive', '-check', '-diff', $Path) }
Invoke-Step 'terraform fmt' { terraform @fmtArguments }
Invoke-Step 'terraform init (no backend)' {
    terraform "-chdir=$Path" init -backend=false -input=false -lockfile=readonly -no-color | Out-Null
}
Invoke-Step 'terraform validate' { terraform "-chdir=$Path" validate -no-color }
Invoke-Step 'tflint init' { tflint "--chdir=$Path" --init | Out-Null }
Invoke-Step 'tflint' { tflint "--chdir=$Path" --format=compact }

if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host 'Terraform checks passed.' -ForegroundColor Green
