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
