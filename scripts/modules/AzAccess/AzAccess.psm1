#Requires -Version 7.4
Set-StrictMode -Version Latest

<#
    Helpers shared by the repo scripts:
      Invoke-AzCli            - run an Azure CLI command and return parsed JSON, throwing on failure
      Test-AzActionAllowed    - evaluate an action against Azure RBAC effective permissions
      ConvertTo-RedactedText  - replace environment identifiers with placeholders before output
      Get-AzRegionAbbreviation - short region name used in resource names (eastus -> eus)
#>

# Must match local.region_abbreviations in infra/terraform/main.tf (a unit test enforces this).
$script:RegionAbbreviations = [ordered]@{
    eastus         = 'eus'
    eastus2        = 'eus2'
    centralus      = 'cus'
    northcentralus = 'ncus'
    southcentralus = 'scus'
    westcentralus  = 'wcus'
    westus         = 'wus'
    westus2        = 'wus2'
    westus3        = 'wus3'
    canadacentral  = 'cac'
    uksouth        = 'uks'
    westeurope     = 'weu'
    northeurope    = 'neu'
}

function Get-OptionalProperty {
    # Returns the named property of an object, or an empty array when it does not exist
    # (StrictMode throws on missing properties).
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) { return @() }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return @() }
    return @($property.Value)
}

function Invoke-AzCli {
    <#
    .SYNOPSIS
        Runs an Azure CLI command and returns its JSON output as objects.
    .DESCRIPTION
        Adds "--only-show-errors --output json", captures stderr, and throws a terminating error
        that includes the CLI's message when the command exits non-zero.
    .EXAMPLE
        Invoke-AzCli group show --name my-rg
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromRemainingArguments)]
        [string[]]$Arguments
    )
    # Capture stderr in memory (no temp file, so -WhatIf in the caller cannot suppress it).
    $output = & az @Arguments --only-show-errors --output json 2>&1
    $exitCode = $LASTEXITCODE
    $stderr = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() })
    $stdout = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })

    if ($exitCode -ne 0) {
        $message = ($stderr -join ' ').Trim()
        if (-not $message) { $message = "exit code $exitCode" }
        $command = ($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3) -join ' '
        throw [System.InvalidOperationException]::new("az $command failed: $message")
    }
    $text = ($stdout -join [Environment]::NewLine)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    # JSON arrays are enumerated onto the pipeline; wrap the call in @() when an array is needed.
    return ($text | ConvertFrom-Json -Depth 50)
}

function Test-AzActionAllowed {
    <#
    .SYNOPSIS
        Returns $true when an Azure RBAC action is granted by a set of effective permissions.
    .DESCRIPTION
        Evaluates the output of the ARM "permissions" API
        (GET {scope}/providers/Microsoft.Authorization/permissions). An action is allowed when at
        least one permission entry matches it in actions (or dataActions) and the same entry does
        not exclude it in notActions (or notDataActions). Wildcards follow Azure semantics: '*'
        matches any sequence of characters, comparison is case-insensitive.
        Deny assignments are not part of that API and are not evaluated.
    .EXAMPLE
        Test-AzActionAllowed -Permission $perms -Action 'Microsoft.Authorization/roleAssignments/write'
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Permission,
        [Parameter(Mandatory)][string]$Action,
        [switch]$DataAction
    )
    $allowProperty = if ($DataAction) { 'dataActions' } else { 'actions' }
    $denyProperty = if ($DataAction) { 'notDataActions' } else { 'notActions' }

    foreach ($entry in $Permission) {
        $granted = @(Get-OptionalProperty -InputObject $entry -Name $allowProperty |
                Where-Object { $Action -like $_ })
        if ($granted.Count -eq 0) { continue }

        $excluded = @(Get-OptionalProperty -InputObject $entry -Name $denyProperty |
                Where-Object { $Action -like $_ })
        if ($excluded.Count -eq 0) { return $true }
    }
    return $false
}

function ConvertTo-RedactedText {
    <#
    .SYNOPSIS
        Replaces known identifiers in text with placeholders such as <subscription-id>.
    .EXAMPLE
        $json | ConvertTo-RedactedText -Replacement @{ $subId = '<subscription-id>' }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][hashtable]$Replacement
    )
    process {
        $result = $Text
        # Longest values first so a value that contains another is replaced whole.
        foreach ($key in ($Replacement.Keys | Where-Object { $_ } | Sort-Object { $_.Length } -Descending)) {
            $result = [regex]::Replace($result, [regex]::Escape([string]$key), [string]$Replacement[$key],
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
        $result
    }
}

function Get-AzRegionAbbreviation {
    <#
    .SYNOPSIS
        Returns the short name used for an Azure region in resource names, e.g. eastus -> eus.
    .DESCRIPTION
        Without -Region, returns the whole table (region -> short name).
    .EXAMPLE
        Get-AzRegionAbbreviation -Region eastus
    #>
    [CmdletBinding()]
    [OutputType([string], [System.Collections.Specialized.OrderedDictionary])]
    param([string]$Region)

    if (-not $PSBoundParameters.ContainsKey('Region')) { return $script:RegionAbbreviations }
    $key = ($Region -replace '\s', '').ToLowerInvariant()
    if (-not $script:RegionAbbreviations.Contains($key)) {
        throw [System.ArgumentException]::new("No short name is defined for region '$Region'. Add it to AzAccess.psm1 and infra/terraform/main.tf.")
    }
    return $script:RegionAbbreviations[$key]
}

function ConvertFrom-LogAnalyticsTable {
    <#
    .SYNOPSIS
        Converts a table from the Log Analytics query API (columns + rows) into objects.
    .EXAMPLE
        ConvertFrom-LogAnalyticsTable -Table $response.tables[0]
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][object]$Table)

    $columns = @($Table.columns)
    foreach ($row in @(Get-OptionalProperty $Table 'rows')) {
        $values = @($row)
        $item = [ordered]@{}
        for ($i = 0; $i -lt $columns.Count; $i++) {
            $value = $values[$i]
            # The API returns dynamic values (arrays, bags) as JSON text.
            if (@(Get-OptionalProperty $columns[$i] 'type') -contains 'dynamic' -and $value -is [string] -and $value -match '^\s*[\[{]') {
                $value = $value | ConvertFrom-Json -Depth 20 -NoEnumerate
            }
            $item[$columns[$i].name] = $value
        }
        [pscustomobject]$item
    }
}

function Invoke-LogAnalyticsQuery {
    <#
    .SYNOPSIS
        Runs a KQL query against a Log Analytics workspace and returns the rows as objects.
    .DESCRIPTION
        Uses the Log Analytics query API with the signed-in Azure CLI identity (Entra ID).
    .PARAMETER WorkspaceId
        The workspace (customer) ID, a GUID; not the ARM resource ID.
    .EXAMPLE
        Invoke-LogAnalyticsQuery -WorkspaceId $id -Query 'AppRequests | take 5'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$Query
    )
    $body = @{ query = $Query } | ConvertTo-Json -Compress
    $response = Invoke-AzCli rest --method post --url "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query" `
        --resource 'https://api.loganalytics.io' --headers 'Content-Type=application/json' --body $body
    ConvertFrom-LogAnalyticsTable -Table $response.tables[0]
}

function Invoke-KuduCommand {
    <#
    .SYNOPSIS
        Runs a command in a Windows App Service app's Kudu (Development Tools) console.
    .DESCRIPTION
        Uses the Kudu command API with an Entra ID token for the signed-in Azure CLI identity, so
        no publishing credentials are needed. The command runs in cmd.exe on the app's worker,
        inside the app's network context (VNet integration, DNS).
    .EXAMPLE
        Invoke-KuduCommand -AppName app-sre-lab-eus-01 -Command 'nameresolver example.com'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,60}$')][string]$AppName,
        [Parameter(Mandatory)][string]$Command,
        [ValidateRange(10, 600)][int]$TimeoutSec = 120
    )
    $token = (Invoke-AzCli account get-access-token --resource 'https://management.azure.com/').accessToken
    $body = @{ command = $Command; dir = 'C:\home' } | ConvertTo-Json -Compress
    $response = Invoke-RestMethod -Method Post -Uri "https://$AppName.scm.azurewebsites.net/api/command" `
        -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body $body -TimeoutSec $TimeoutSec
    [pscustomobject]@{ Output = [string]$response.Output; Error = [string]$response.Error; ExitCode = [int]$response.ExitCode }
}

function Format-KuduCurlCommand {
    <#
    .SYNOPSIS
        Builds a cmd.exe curl command line that prints the response body and then the HTTP status.
    .DESCRIPTION
        Rejects characters that cmd.exe would interpret, so values cannot change the command.
    .EXAMPLE
        Format-KuduCurlCommand -Uri 'https://example.com/api/health'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        [ValidateRange(1, 120)][int]$TimeoutSec = 30
    )
    $unsafe = '["%&|<>^`\r\n]'
    if ($Uri -notmatch '^https?://' -or $Uri -match $unsafe) { throw "Unsupported URL for a Kudu curl command: $Uri" }
    $headerArguments = foreach ($key in ($Headers.Keys | Sort-Object)) {
        $header = "${key}: $($Headers[$key])"
        if ($key -notmatch '^[A-Za-z0-9-]+$' -or $header -match $unsafe) { throw "Unsupported header for a Kudu curl command: $key" }
        "-H `"$header`""
    }
    $parts = @('curl', '-s', '-m', $TimeoutSec, '-w', '"\nHTTPSTATUS:%{http_code}"') + @($headerArguments) + @("`"$Uri`"")
    return ($parts -join ' ')
}

function ConvertFrom-KuduCurlOutput {
    <#
    .SYNOPSIS
        Splits the output of a Format-KuduCurlCommand command into status code and body.
    .EXAMPLE
        ConvertFrom-KuduCurlOutput -Output $result.Output
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][string]$Output)

    $match = [regex]::Match($Output, '(?s)^(.*?)\r?\n?HTTPSTATUS:(\d{3})\s*$')
    if (-not $match.Success) { return [pscustomobject]@{ Status = 0; Body = $Output.Trim() } }
    [pscustomobject]@{ Status = [int]$match.Groups[2].Value; Body = $match.Groups[1].Value.Trim() }
}

function Invoke-KuduHttpRequest {
    <#
    .SYNOPSIS
        Sends an HTTP GET from inside a Windows App Service app (through Kudu) and returns the status
        and body. Used to reach endpoints that are only reachable from the app's network.
    .EXAMPLE
        Invoke-KuduHttpRequest -AppName app-sre-lab-eus-01 -Uri https://func.azurewebsites.net/api/health
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{}
    )
    $result = Invoke-KuduCommand -AppName $AppName -Command (Format-KuduCurlCommand -Uri $Uri -Headers $Headers)
    ConvertFrom-KuduCurlOutput -Output $result.Output
}

function Get-WeeklyScheduleOccurrence {
    <#
    .SYNOPSIS
        Returns the next occurrences of a weekly schedule (days, hours, minute) in a time zone.
    .DESCRIPTION
        Computed independently of the Functions host, to check the host's own schedule log.
        Local times that do not exist (daylight saving gap) are skipped.
    .EXAMPLE
        Get-WeeklyScheduleOccurrence -Day Monday, Wednesday, Friday -Hour 3, 9, 15, 21 -Minute 30 -TimeZoneId 'Eastern Standard Time' -After ([datetimeoffset]::UtcNow)
    #>
    [CmdletBinding()]
    [OutputType([datetimeoffset[]])]
    param(
        [Parameter(Mandatory)][System.DayOfWeek[]]$Day,
        [Parameter(Mandatory)][ValidateRange(0, 23)][int[]]$Hour,
        [ValidateRange(0, 59)][int]$Minute = 0,
        [Parameter(Mandatory)][string]$TimeZoneId,
        [Parameter(Mandatory)][datetimeoffset]$After,
        [ValidateRange(1, 100)][int]$Count = 5
    )
    $zone = [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId)
    $date = [System.TimeZoneInfo]::ConvertTime($After, $zone).Date
    $found = [System.Collections.Generic.List[datetimeoffset]]::new()
    for ($guard = 0; $found.Count -lt $Count -and $guard -lt 400; $guard++) {
        if ($Day -contains $date.DayOfWeek) {
            foreach ($h in ($Hour | Sort-Object -Unique)) {
                $wall = $date.AddHours($h).AddMinutes($Minute)
                if ($zone.IsInvalidTime($wall)) { continue }
                $occurrence = [datetimeoffset]::new($wall, $zone.GetUtcOffset($wall))
                if ($occurrence -gt $After -and $found.Count -lt $Count) { $found.Add($occurrence) }
            }
        }
        $date = $date.AddDays(1)
    }
    return $found.ToArray()
}

function ConvertFrom-TimerScheduleLog {
    <#
    .SYNOPSIS
        Extracts the UTC times from the Functions host's "The next 5 occurrences of the ... schedule"
        log message.
    .EXAMPLE
        ConvertFrom-TimerScheduleLog -Message $trace.Message
    #>
    [CmdletBinding()]
    [OutputType([datetime[]])]
    param([AllowEmptyString()][string]$Message)

    $culture = [cultureinfo]::InvariantCulture
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    $times = foreach ($match in [regex]::Matches($Message, '\((\d{1,2}/\d{1,2}/\d{4} \d{1,2}:\d{2}:\d{2})Z\)')) {
        [datetime]::ParseExact($match.Groups[1].Value, 'M/d/yyyy H:mm:ss', $culture, $styles)
    }
    return @($times)
}

function Set-KuduFile {
    <#
    .SYNOPSIS
        Writes a file on a Windows App Service app through the Kudu VFS API (Entra ID token).
    .DESCRIPTION
        The content travels in the HTTPS request body, so it never appears on a command line.
    .PARAMETER Path
        Path under D:\home, with forward slashes, for example data/m5/headers.txt.
    .EXAMPLE
        Set-KuduFile -AppName app-sre-lab-eus-01 -Path data/example.txt -Content 'hello'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,60}$')][string]$AppName,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._/-]+$')][string]$Path,
        [Parameter(Mandatory)][string]$Content
    )
    if (-not $PSCmdlet.ShouldProcess("${AppName}:/home/$Path", 'Write file')) { return }
    $token = (Invoke-AzCli account get-access-token --resource 'https://management.azure.com/').accessToken
    $null = Invoke-RestMethod -Method Put -Uri "https://$AppName.scm.azurewebsites.net/api/vfs/$Path" `
        -Headers @{ Authorization = "Bearer $token"; 'If-Match' = '*' } -Body ([System.Text.Encoding]::UTF8.GetBytes($Content)) `
        -ContentType 'application/octet-stream' -TimeoutSec 60
}

function Remove-KuduFile {
    <#
    .SYNOPSIS
        Deletes a file written with Set-KuduFile. Missing files are ignored.
    .EXAMPLE
        Remove-KuduFile -AppName app-sre-lab-eus-01 -Path data/example.txt
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,60}$')][string]$AppName,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._/-]+$')][string]$Path
    )
    if (-not $PSCmdlet.ShouldProcess("${AppName}:/home/$Path", 'Delete file')) { return }
    $token = (Invoke-AzCli account get-access-token --resource 'https://management.azure.com/').accessToken
    $null = Invoke-WebRequest -Method Delete -Uri "https://$AppName.scm.azurewebsites.net/api/vfs/$Path" `
        -Headers @{ Authorization = "Bearer $token"; 'If-Match' = '*' } -SkipHttpErrorCheck -TimeoutSec 60
}

Export-ModuleMember -Function Get-OptionalProperty, Invoke-AzCli, Test-AzActionAllowed, ConvertTo-RedactedText, Get-AzRegionAbbreviation,
    ConvertFrom-LogAnalyticsTable, Invoke-LogAnalyticsQuery,
    Invoke-KuduCommand, Format-KuduCurlCommand, ConvertFrom-KuduCurlOutput, Invoke-KuduHttpRequest,
    Get-WeeklyScheduleOccurrence, ConvertFrom-TimerScheduleLog, Set-KuduFile, Remove-KuduFile
