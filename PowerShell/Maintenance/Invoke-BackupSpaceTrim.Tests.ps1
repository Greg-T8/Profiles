# Pester tests for the pure trim rules in Invoke-BackupSpaceTrim.ps1.
# Run: Invoke-Pester .\Invoke-BackupSpaceTrim.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-BackupSpaceTrim.ps1') -HelpersOnly

    # Build a backup set record sized in GB.
    function New-TestSet([string]$Name, [double]$GB) {
        [pscustomobject]@{ Name = $Name; Path = "L:\GT-100821\$Name"; Stamp = Get-BackupSetStamp $Name; Bytes = $GB * 1GB }
    }

    $script:Total = 1000GB
    $script:Sets  = @(
        New-TestSet 'Backup Set 2026-11-21 085026' 180
        New-TestSet 'Backup Set 2026-09-27 060003' 235
        New-TestSet 'Backup Set 2026-11-19 055257' 123
    )
}

Describe 'Get-BackupSetStamp' {
    It 'parses a backup set folder name' {
        Get-BackupSetStamp 'Backup Set 2026-09-27 060003' | Should -Be ([datetime]::new(2026, 9, 27, 6, 0, 3))
    }
    It 'rejects other folders' {
        Get-BackupSetStamp 'Catalogs' | Should -BeNullOrEmpty
        Get-BackupSetStamp 'Backup Files 2026-09-27 060003' | Should -BeNullOrEmpty
        Get-BackupSetStamp 'Backup Set 2026-09-27 060003 (copy)' | Should -BeNullOrEmpty
    }
}

Describe 'Test-RecentBackupWrite' {
    It 'is true when a set was written inside the window' {
        $now = [datetime]::new(2026, 12, 20, 6, 30, 0, [DateTimeKind]::Utc)
        $sets = @([pscustomobject]@{ LastWriteUtc = $now.AddMinutes(-5) }, [pscustomobject]@{ LastWriteUtc = $now.AddDays(-30) })
        Test-RecentBackupWrite $sets $now 15 | Should -BeTrue
    }
    It 'is false when every set is older than the window' {
        $now = [datetime]::new(2026, 12, 20, 6, 30, 0, [DateTimeKind]::Utc)
        $sets = @([pscustomobject]@{ LastWriteUtc = $now.AddMinutes(-20) })
        Test-RecentBackupWrite $sets $now 15 | Should -BeFalse
    }
}

Describe 'Get-TrimPlan' {
    It 'deletes nothing when the target is already met' {
        $plan = Get-TrimPlan $Sets $Total 850GB 80 1
        $plan.Delete.Count | Should -Be 0
        $plan.TargetMet | Should -BeTrue
    }
    It 'deletes the oldest set first and stops once the target is met' {
        $plan = Get-TrimPlan $Sets $Total 600GB 80 1
        $plan.Delete.Name | Should -Be @('Backup Set 2026-09-27 060003')
        $plan.ProjectedFreePercent | Should -Be 83.5
        $plan.TargetMet | Should -BeTrue
    }
    It 'deletes several sets in age order when one is not enough' {
        $plan = Get-TrimPlan $Sets $Total 500GB 80 1
        $plan.Delete.Name | Should -Be @('Backup Set 2026-09-27 060003', 'Backup Set 2026-11-19 055257')
    }
    It 'never deletes the newest set, and reports an unmet target' {
        $plan = Get-TrimPlan $Sets $Total 100GB 80 1
        $plan.Delete.Name | Should -Not -Contain 'Backup Set 2026-11-21 085026'
        $plan.Delete.Count | Should -Be 2
        $plan.TargetMet | Should -BeFalse
    }
    It 'treats a keep count below one as one' {
        $plan = Get-TrimPlan $Sets $Total 100GB 80 0
        $plan.Delete.Name | Should -Not -Contain 'Backup Set 2026-11-21 085026'
    }
    It 'keeps the newest N sets' {
        $plan = Get-TrimPlan $Sets $Total 100GB 80 2
        $plan.Delete.Name | Should -Be @('Backup Set 2026-09-27 060003')
    }
    It 'deletes nothing when only the kept sets exist' {
        $plan = Get-TrimPlan @($Sets[0]) $Total 100GB 80 1
        $plan.Delete.Count | Should -Be 0
        $plan.TargetMet | Should -BeFalse
    }
}
