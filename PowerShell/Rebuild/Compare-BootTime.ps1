<#
.SYNOPSIS
    Compare boot times between the old and new Windows installations.

.DESCRIPTION
    Reads the boot records written by Invoke-BootTimeAnalysis.ps1 and compares
    the median time to reach each startup milestone. Medians limit the effect of
    a single unusual boot. Records that did not observe the whole startup are
    left out. Use -Process to compare CPU time by process instead.

.CONTEXT
    Workstation rebuild: review phase, run on the new installation after it has
    several boot records.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Compare-BootTime.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding()]
param(
    [string]$BaselinePath = 'D:\RebuildBackup\MaintenanceLogs\_BootTimeAnalysis\boots',

    [string]$CurrentPath = (Join-Path $env:LOCALAPPDATA '_BootTimeAnalysis\boots'),

    # Compare like with like, because a hybrid boot skips kernel work
    [string]$BootType = 'Cold boot',

    [switch]$Process
)

$Main = {
    . $Helpers

    $baseline = Get-BootMeasure -Path $BaselinePath
    $current  = Get-BootMeasure -Path $CurrentPath
    Compare-BootMeasure -Baseline $baseline -Current $current
}

$Helpers = {
    #region INPUT
    # Turn boot records into a flat list of named measurements.

    function Get-BootMeasure {
        # Return one measurement for each milestone or process in each boot
        param([string]$Path)

        $records = Get-ChildItem -Path $Path -Filter 'boot-*.json' -ErrorAction Stop |
            ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } |
            Where-Object { $_.BootType -eq $BootType -and -not $_.Late -and -not $_.Snapshot }

        foreach ($record in $records) {
            # Process rows can repeat a name, so add their CPU time together
            if ($Process) {
                $record.Processes.TopCpu |
                    Group-Object Process |
                    ForEach-Object {
                        [pscustomobject]@{ Name = $_.Name; Seconds = ($_.Group | Measure-Object CpuSeconds -Sum).Sum }
                    }
            }
            else {
                $record.Timeline |
                    Where-Object { $_.Key -ne 'Kernel' -and $null -ne $_.OffsetSeconds } |
                    ForEach-Object { [pscustomobject]@{ Name = $_.Name; Seconds = [double]$_.OffsetSeconds } }
            }
        }
    }
    #endregion

    #region COMPARISON
    # Summarize each installation and calculate the change.

    function Get-Median {
        # Return the middle value, or nothing when there are no values
        param([double[]]$Value)

        # Without values there is nothing to summarize
        if (-not $Value) { return }

        $sorted = @($Value | Sort-Object)
        $middle = [math]::Floor($sorted.Count / 2)
        $sorted.Count % 2 ? $sorted[$middle] : ($sorted[$middle - 1] + $sorted[$middle]) / 2
    }

    function Compare-BootMeasure {
        # Return one row per measurement, with medians and the number of boots
        param([object[]]$Baseline, [object[]]$Current)

        @($Baseline) + @($Current) |
            Where-Object Name |
            Select-Object -ExpandProperty Name -Unique |
            ForEach-Object {
                $name = $_
                $old  = @($Baseline | Where-Object Name -EQ $name).Seconds
                $new  = @($Current | Where-Object Name -EQ $name).Seconds
                $oldMedian = Get-Median -Value $old
                $newMedian = Get-Median -Value $new

                [pscustomobject]@{
                    Measure    = $name
                    OldSeconds = $null -ne $oldMedian ? [math]::Round($oldMedian, 1) : $null
                    NewSeconds = $null -ne $newMedian ? [math]::Round($newMedian, 1) : $null
                    Change     = $null -ne $oldMedian -and $null -ne $newMedian ? [math]::Round($newMedian - $oldMedian, 1) : $null
                    OldBoots   = @($old | Where-Object { $null -ne $_ }).Count
                    NewBoots   = @($new | Where-Object { $null -ne $_ }).Count
                }
            } |
            Sort-Object { $Process ? -$_.OldSeconds : $_.OldSeconds }
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
