# Pester tests for the shared CMTrace log functions.
# Run: Invoke-Pester .\CMTraceLog.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

    # The record grammar that CMTrace Open uses to read a CCM log.
    $script:Grammar = '^<!\[LOG\[(?<msg>[\s\S]*?)\]LOG\]!><time="[0-9]{1,2}:[0-9]{1,2}:[0-9]{1,2}\.[0-9]+(?:[+-][0-9]+)?"\s+date="[0-9]{1,2}-[0-9]{1,2}-[0-9]{4}"\s+component="[^"]*"\s+context="[^"]*"\s+type="[0-9]"\s+thread="[0-9]+"\s+file="[^"]*">$'
}

Describe 'Write-CMTraceLog' {
    BeforeEach { $script:Log = Join-Path $TestDrive "$([guid]::NewGuid()).log" }

    It 'writes every non-empty line as a record the viewer can parse' {
        "`n===== Started =====`r`nsecond", '', $null, 'odd ]LOG]!> "text" <x>' | Write-CMTraceLog -Path $Log -Component 'My "part"'
        $lines = @(Get-Content $Log)
        $lines.Count | Should -Be 3
        $lines | ForEach-Object { $_ | Should -Match $Grammar }
    }
    It 'stores the time with a signed offset in minutes' {
        Write-CMTraceLog -Message 'x' -Path $Log -Component 'c' -Time ([DateTimeOffset]'2026-12-28T04:44:20.123-06:00')
        Get-Content $Log | Should -BeLike '*time="04:44:20.123-360" date="12-28-2026"*'
    }
    It 'is read back unchanged' {
        $time = [DateTimeOffset]'2026-12-28T04:44:20.123-06:00'
        Write-CMTraceLog -Message '  - cURL (1 -> 2)' -Path $Log -Component 'WinGet' -Severity Warning -Time $time
        $record = Read-CMTraceLog $Log
        $record.Message | Should -Be '  - cURL (1 -> 2)'
        $record.Time | Should -Be $time
        $record.Component | Should -Be 'WinGet'
        $record.Severity | Should -Be 'Warning'
    }
}

Describe 'Get-CMTraceSeverity' {
    It 'rates "<Text>" as <Expected>' -ForEach @(
        @{ Text = 'ERROR: npm exited with code 1.'; Expected = 'Error' }
        @{ Text = '  - App [App.Id] (error: no update)'; Expected = 'Error' }
        @{ Text = 'WinGet module update failed: offline'; Expected = 'Error' }
        @{ Text = 'WARNING: cleanup failed: in use'; Expected = 'Warning' }
        @{ Text = 'Summary: 128 packages checked, 1 updated, 127 skipped.'; Expected = 'Information' }
    ) { Get-CMTraceSeverity $Text | Should -Be $Expected }
}
