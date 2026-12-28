# Pester tests for the pure decision logic in Invoke-FileHistoryMonitor.ps1.
# Run: Invoke-Pester .\Invoke-FileHistoryMonitor.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-FileHistoryMonitor.ps1') -HelpersOnly
    $script:Now = [datetime]::new(2026, 12, 19, 18, 0, 0, [DateTimeKind]::Utc)
}

Describe 'Get-FileHistoryStamp' {
    It 'parses a version name as UTC' {
        $stamp = Get-FileHistoryStamp 'Progress (2026_12_19 19_07_34 UTC).md' 'Progress' '.md'
        $stamp | Should -Be ([datetime]::new(2026, 12, 19, 19, 7, 34, [DateTimeKind]::Utc))
        $stamp.Kind | Should -Be 'Utc'
    }
    It 'rejects a different base name' {
        Get-FileHistoryStamp 'Other (2026_12_19 19_07_34 UTC).md' 'Progress' '.md' | Should -BeNullOrEmpty
    }
    It 'rejects a name with extra text before the stamp' {
        Get-FileHistoryStamp 'Progress (copy) (2026_12_19 19_07_34 UTC).md' 'Progress' '.md' | Should -BeNullOrEmpty
    }
}

Describe 'Get-CanaryGraceSeconds' {
    It 'is 25 minutes at a 600 second interval' { Get-CanaryGraceSeconds 600 | Should -Be 1500 }
    It 'grows with long intervals' { Get-CanaryGraceSeconds 3600 | Should -Be 7500 }
}

Describe 'Get-CanaryTarget' {
    It 'returns nothing when every write is too recent' {
        $history = @(@{ Id = 'a'; WrittenUtc = $Now.AddMinutes(-10).ToString('o') })
        Get-CanaryTarget $history $Now 1500 | Should -BeNullOrEmpty
    }
    It 'returns the newest write older than the grace period' {
        $history = @(
            @{ Id = 'old'; WrittenUtc = $Now.AddMinutes(-50).ToString('o') },
            @{ Id = 'mid'; WrittenUtc = $Now.AddMinutes(-30).ToString('o') },
            @{ Id = 'new'; WrittenUtc = $Now.AddMinutes(-10).ToString('o') })
        (Get-CanaryTarget $history $Now 1500).Id | Should -Be 'mid'
    }
}

Describe 'Get-CanaryDecision (F1 decision table)' {
    It 'is NotEvaluated without a target' { (Get-CanaryDecision $false $false $false $false).State | Should -Be 'NotEvaluated' }
    It 'is Healthy when a version exists, even after sleep' { (Get-CanaryDecision $true $true $false $true).State | Should -Be 'Healthy' }
    It 'is NotEvaluated while a pass runs' { (Get-CanaryDecision $true $false $true $false).State | Should -Be 'NotEvaluated' }
    It 'is NotEvaluated after a power event' { (Get-CanaryDecision $true $false $false $true).State | Should -Be 'NotEvaluated' }
    It 'is Failed with no version and no excuse' { (Get-CanaryDecision $true $false $false $false).State | Should -Be 'Failed' }
}

Describe 'Get-WorkerDecision (hung backup worker)' {
    BeforeAll {
        function New-Sample([string]$Id, [double]$Cpu, [long]$Io, [int]$MinutesAgo) {
            [pscustomobject]@{ Id = $Id; ProcessId = 1; CpuSeconds = $Cpu; IoCount = $Io; SampledUtc = $Now.AddMinutes(-$MinutesAgo).ToString('o') }
        }
    }

    It 'is Healthy and clears the sample when no worker runs' {
        $d = Get-WorkerDecision (New-Sample 'a' 1 1 10) $null $Now
        $d.State  | Should -Be 'Healthy'
        $d.Sample | Should -BeNullOrEmpty
    }
    It 'is NotEvaluated for the first sample' { (Get-WorkerDecision $null (New-Sample 'a' 9 9 0) $Now).State | Should -Be 'NotEvaluated' }
    It 'does not compare two different workers' { (Get-WorkerDecision (New-Sample 'a' 0 9 10) (New-Sample 'b' 600 9 0) $Now).State | Should -Be 'NotEvaluated' }
    It 'keeps the earlier sample when runs are close together' {
        $d = Get-WorkerDecision (New-Sample 'a' 0 9 2) (New-Sample 'a' 120 9 0) $Now
        $d.State          | Should -Be 'NotEvaluated'
        $d.Sample.CpuSeconds | Should -Be 0
    }
    It 'is Critical when it uses CPU without I/O' { (Get-WorkerDecision (New-Sample 'a' 0 43906 10) (New-Sample 'a' 594 43906 0) $Now).State | Should -Be 'Critical' }
    It 'is Healthy when it uses CPU with I/O' { (Get-WorkerDecision (New-Sample 'a' 0 9 10) (New-Sample 'a' 594 90000 0) $Now).State | Should -Be 'Healthy' }
    It 'is NotEvaluated while waiting for the service' { (Get-WorkerDecision (New-Sample 'a' 0 9 10) (New-Sample 'a' 18 9 0) $Now).State | Should -Be 'NotEvaluated' }
    It 'still works after the sample is saved and reloaded' {
        $saved = New-Sample 'a' 0 9 10 | ConvertTo-Json | ConvertFrom-Json -AsHashtable
        (Get-WorkerDecision $saved (New-Sample 'a' 594 9 0) $Now).State | Should -Be 'Critical'
    }
}

Describe 'Test-EditedFileAudit' {
    BeforeEach {
        # Build a source that looks like OneDrive and a matching File History repository.
        $script:Source = Join-Path $TestDrive 'OneDrive - Test'
        $script:Repo   = Join-Path $TestDrive 'Repo'
        Remove-Item $Source, $Repo -Recurse -Force -ErrorAction Ignore
        New-Item -ItemType Directory $Source, (Join-Path $Repo 'Data\$OF\1') -Force | Out-Null
        $script:File = Join-Path $Source 'note.txt'
        Set-Content -LiteralPath $File -Value 'content'
        (Get-Item -LiteralPath $File).LastWriteTimeUtc = $Now.AddHours(-3)
        $script:Config  = [pscustomobject]@{ AuditSeconds = 60; WatchedFolders = @($Source); RepositoryRoot = $Repo }
        $script:Setting = [pscustomobject]@{ Frequency = 600; Exclusions = @('C:\none') }
        Mock Get-PowerEvent { @() }
    }

    It 'warns when an edited OneDrive file has no version' {
        $result = Test-EditedFileAudit $Config $Setting $Now
        $result.State   | Should -Be 'Warning'
        $result.Message | Should -BeLike '*checked=1; without a version=1;*note.txt'
    }
    It 'accepts a version from the long-path store' {
        Copy-Item -LiteralPath $File -Destination (Join-Path $Repo 'Data\$OF\1\2 (2026_12_19 16_00_00 UTC)')
        (Test-EditedFileAudit $Config $Setting $Now).State | Should -Be 'Healthy'
    }
    It 'ignores desktop.ini' {
        Rename-Item -LiteralPath $File -NewName 'desktop.ini'
        (Test-EditedFileAudit $Config $Setting $Now).Message | Should -BeLike 'Edited files checked=0;*'
    }
}

Describe 'Compare-ExclusionSet' {
    It 'reports no drift for equal sets, ignoring case and trailing slash' {
        $diff = Compare-ExclusionSet @('C:\A\', 'C:\B') @('c:\a', 'C:\B')
        $diff.Added.Count + $diff.Removed.Count | Should -Be 0
    }
    It 'reports additions and removals' {
        $diff = Compare-ExclusionSet @('C:\A', 'C:\B') @('C:\B', 'C:\C')
        $diff.Added   | Should -Be 'C:\C'
        $diff.Removed | Should -Be 'C:\A'
    }
}

Describe 'Test-PathUnder' {
    It 'matches children and itself' {
        Test-PathUnder 'C:\Users\gregt\go\pkg' 'C:\Users\gregt\go' | Should -BeTrue
        Test-PathUnder 'C:\Users\gregt\go' 'C:\Users\gregt\go' | Should -BeTrue
    }
    It 'does not match a sibling sharing a prefix' { Test-PathUnder 'C:\Users\gregt\gopher' 'C:\Users\gregt\go' | Should -BeFalse }
}

Describe 'Get-AlertDecision (dedup state machine)' {
    It 'alerts on the first bad state' {
        $d = Get-AlertDecision $null 'Warning' $Now
        $d.Action | Should -Be 'Alert'
    }
    It 'stays quiet while unresolved inside the reminder window' {
        $prev = @{ State = 'Warning'; SinceUtc = $Now.AddHours(-1).ToString('o'); LastAlertUtc = $Now.AddHours(-1).ToString('o') }
        (Get-AlertDecision $prev 'Warning' $Now).Action | Should -Be 'None'
    }
    It 'reminds after 6 hours' {
        $prev = @{ State = 'Warning'; SinceUtc = $Now.AddHours(-7).ToString('o'); LastAlertUtc = $Now.AddHours(-7).ToString('o') }
        (Get-AlertDecision $prev 'Warning' $Now).Action | Should -Be 'Remind'
    }
    It 'alerts again on escalation to Critical' {
        $prev = @{ State = 'Warning'; SinceUtc = $Now.AddMinutes(-10).ToString('o'); LastAlertUtc = $Now.AddMinutes(-10).ToString('o') }
        (Get-AlertDecision $prev 'Critical' $Now).Action | Should -Be 'Alert'
    }
    It 'recovers and clears the record' {
        $prev = @{ State = 'Critical'; SinceUtc = $Now.AddHours(-1).ToString('o'); LastAlertUtc = $Now.AddHours(-1).ToString('o') }
        $d = Get-AlertDecision $prev 'Healthy' $Now
        $d.Action | Should -Be 'Recover'
        $d.Record | Should -BeNullOrEmpty
    }
    It 'keeps the record when NotEvaluated' {
        $prev = @{ State = 'Critical'; SinceUtc = $Now.ToString('o'); LastAlertUtc = $Now.ToString('o') }
        $d = Get-AlertDecision $prev 'NotEvaluated' $Now
        $d.Action | Should -Be 'None'
        $d.Record.State | Should -Be 'Critical'
    }
}

Describe 'Get-AlertIcon' {
    It 'marks each alert state' {
        Get-AlertIcon 'Warning'  | Should -Be "`u{26A0}`u{FE0F}"
        Get-AlertIcon 'Critical' | Should -Be "`u{274C}"
        Get-AlertIcon 'Healthy'  | Should -Be "`u{2705}"
        Get-AlertIcon 'NotEvaluated' | Should -BeNullOrEmpty
    }
}

Describe 'Send-MonitorAlert' {
    BeforeEach { Mock Show-FileHistoryMonitorToast { } }

    It 'marks the title with the worst state and each line with its own state' {
        $checks = @((New-CheckResult 'Edited' 'Warning' 'w'), (New-CheckResult 'Canary' 'Critical' 'c'))
        Send-MonitorAlert @{ Alerts = @{} } $checks $Now 6
        Should -Invoke Show-FileHistoryMonitorToast -Times 1 -Exactly -ParameterFilter {
            $Title -eq "`u{274C} File History: Critical" -and $Message -like "`u{26A0}`u{FE0F} Edited:*`n`u{274C} Canary:*"
        }
    }
    It 'marks a recovery with a check mark' {
        $state = @{ Alerts = @{ Canary = @{ State = 'Critical'; SinceUtc = $Now.ToString('o'); LastAlertUtc = $Now.ToString('o') } } }
        Send-MonitorAlert $state @(New-CheckResult 'Canary' 'Healthy' 'ok') $Now 6
        Should -Invoke Show-FileHistoryMonitorToast -Times 1 -Exactly -ParameterFilter { $Title -eq "`u{2705} File History: recovered" -and $Message -eq "`u{2705} Canary recovered." }
    }
}
