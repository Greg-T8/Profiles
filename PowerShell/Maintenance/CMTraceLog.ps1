<#
.SYNOPSIS
    Shared log functions that write and read the CMTrace (CCM) log format.

.DESCRIPTION
    Dot-source this file to write logs that CMTrace Open, and Microsoft's own
    CMTrace, show in columns: severity, date and time, message, component,
    thread (the process ID), and source file (the script that wrote the line).

    Each line of text becomes one record:
      <![LOG[message]LOG]!><time="HH:mm:ss.fff-360" date="MM-dd-yyyy" component="..." context="" type="1" thread="123" file="...">

    The viewer picks its parser from the first 20 lines of a file, so every line
    of a log must use this format. Do not mix it with plain text.

.CONTEXT
    Windows maintenance automation - shared by the scripts in this folder

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Initial version
#>

# Infer the severity of a line from its wording, for text that comes from other programs.
function Get-CMTraceSeverity([string]$Message) {
    if ($Message -match '^\s*(WARNING|npm warn)\b|^Restart skipped|^Target not met|^Flags need an elevated|SKILL_SKIPPED|was not displayed|could not be') { return 'Warning' }
    if ($Message -match '^\s*(ERROR|FAILED|Stopped)\b|^\s*npm (error|ERR!)|\(error:|\bfailed( for [^:]+)?:|config: FAILED$|^Status: Needs attention') { return 'Error' }
    'Information'
}

# Append text to a log as CMTrace records, one per non-empty line.
function Write-CMTraceLog {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline)]
        [AllowNull()]
        [AllowEmptyString()]
        [object]$Message,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Component,

        [ValidateSet('Auto', 'Information', 'Warning', 'Error')]
        [string]$Severity = 'Auto',

        [DateTimeOffset]$Time
    )

    begin {
        $culture  = [Globalization.CultureInfo]::InvariantCulture
        $types    = @{ Information = 1; Warning = 2; Error = 3 }
        $source   = if ($MyInvocation.ScriptName) { Split-Path $MyInvocation.ScriptName -Leaf } else { '' }
        $safeName = $Component -replace '"', "'"
    }

    process {
        $stamp  = if ($PSBoundParameters.ContainsKey('Time')) { $Time } else { [DateTimeOffset]::Now }
        $offset = [int]$stamp.Offset.TotalMinutes

        # Give each line its own record, and keep text from closing a record early.
        foreach ($line in ("$Message" -split '\r?\n')) {
            if (-not $line.Trim()) { continue }

            $level = if ($Severity -eq 'Auto') { Get-CMTraceSeverity $line } else { $Severity }
            $text  = $line.TrimEnd().Replace(']LOG]!>', ']LOG] !>')
            '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="{4}" context="" type="{5}" thread="{6}" file="{7}">' -f `
                $text, $stamp.ToString('HH:mm:ss.fff', $culture), $offset.ToString('+000;-000', $culture),
                $stamp.ToString('MM-dd-yyyy', $culture), $safeName, $types[$level], $PID, $source |
                Add-Content -LiteralPath $Path -Encoding utf8
        }
    }
}

# Read a log back as objects; a line in another format is returned as its plain text.
function Read-CMTraceLog([string]$Path) {
    $pattern = '^<!\[LOG\[(?<Message>.*)\]LOG\]!><time="(?<Clock>[\d:.]+)(?<Offset>[+-]\d+)" date="(?<Date>[\d-]+)" component="(?<Component>[^"]*)" context="" type="(?<Type>\d)"'
    $names   = @{ '1' = 'Information'; '2' = 'Warning'; '3' = 'Error' }

    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match $pattern) {
            $local = [datetime]::ParseExact("$($Matches.Date) $($Matches.Clock)", 'MM-dd-yyyy HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture)
            [pscustomobject]@{
                Message   = $Matches.Message
                Time      = [DateTimeOffset]::new($local, [timespan]::FromMinutes([int]$Matches.Offset))
                Component = $Matches.Component
                Severity  = $names[$Matches.Type]
            }
        }
        elseif ($line.Trim()) {
            [pscustomobject]@{ Message = $line; Time = [DateTimeOffset]::Now; Component = ''; Severity = Get-CMTraceSeverity $line }
        }
    }
}
