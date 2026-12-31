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

Describe 'ConvertFrom-WbadminVersion' {
    It 'reads every version identifier and ignores the other lines' {
        $text = 'Backup time: 12/24/2026 4:20 PM', 'Backup target: Fixed Disk labeled Image Backup(L:)', 'Version identifier: 12/24/2026-22:20', 'Can recover: Volume(s), File(s)', '', 'Version identifier: 12/27/2026-12:00'
        $versions = @(ConvertFrom-WbadminVersion $text)
        $versions.Id | Should -Be @('12/24/2026-22:20', '12/27/2026-12:00')
        $versions[0].Stamp | Should -Be ([datetime]::new(2026, 12, 24, 22, 20, 0))
    }
    It 'returns nothing when no version is listed' {
        @(ConvertFrom-WbadminVersion @('There are no backups.')).Count | Should -Be 0
    }
}

Describe 'Get-BackupProblem' {
    BeforeAll {
        $script:Now = [datetime]::new(2026, 12, 31, 11, 0, 0, [DateTimeKind]::Utc)
        $script:Fresh = @([pscustomobject]@{ Stamp = $Now.AddHours(-22) }, [pscustomobject]@{ Stamp = $Now.AddDays(-9) })

        # Build events in record order, one minute apart, from the given age.
        function New-TestEvent([int[]]$Id, [double]$HoursAgo = 22) {
            $record = 0
            foreach ($item in $Id) { $record++; [pscustomobject]@{ Id = $item; RecordId = $record; TimeCreated = $Now.AddHours(-$HoursAgo).AddMinutes($record).ToLocalTime(); Message = "event $item" } }
        }
    }
    It 'reports nothing after a success, even when an earlier run failed' {
        Get-BackupProblem (New-TestEvent 4097, 4104, 4097, 4098) $Fresh $Now 48 | Should -BeNullOrEmpty
    }
    It 'reports result event <_>' -ForEach 4099, 4100, 4101, 4102, 4103, 4104 {
        Get-BackupProblem (New-TestEvent 4097, 4098, 4097, $_) $Fresh $Now 48 | Should -BeLike "Last backup failed*event $_"
    }
    It 'reports skipped files on either side of the success event' {
        Get-BackupProblem (New-TestEvent 4097, 4106, 4098) $Fresh $Now 48 | Should -BeLike 'Last backup is incomplete*'
        Get-BackupProblem (New-TestEvent 4097, 4098, 4106) $Fresh $Now 48 | Should -BeLike 'Last backup is incomplete*'
    }
    It 'reports an unfinished run only after six hours' {
        Get-BackupProblem (New-TestEvent 4097, 4098, 4097) $Fresh $Now 48 | Should -BeLike '*never finished.'
        Get-BackupProblem (New-TestEvent 4097 1) $Fresh $Now 48 | Should -BeNullOrEmpty
    }
    It 'reports an old or missing image, unless the limit is 0' {
        Get-BackupProblem @() @($Fresh[1]) $Now 48 | Should -BeLike 'The newest system image is 216 hours old*'
        Get-BackupProblem @() @() $Now 48 | Should -BeLike 'No system image*'
        Get-BackupProblem @() @() $Now 0 | Should -BeNullOrEmpty
    }
}

Describe 'Test-SpaceNearTarget' {
    It 'is true only from the target up to the warning line' {
        Test-SpaceNearTarget 25 20 25 | Should -BeFalse
        Test-SpaceNearTarget 24.9 20 25 | Should -BeTrue
        Test-SpaceNearTarget 20 20 25 | Should -BeTrue
        Test-SpaceNearTarget 19.9 20 25 | Should -BeFalse
    }
    It 'is false when no warning line is set' {
        Test-SpaceNearTarget 21 20 $null | Should -BeFalse
    }
}

Describe 'Send-SpaceWarning' {
    BeforeEach {
        # Set it in the local scope: a script-scoped value is hidden by the dot-sourced one, which is the real path.
        $WarningPath = Join-Path $TestDrive 'space-warning.txt'
        Remove-Item $WarningPath -ErrorAction SilentlyContinue
        $script:Config = [pscustomobject]@{ TargetDrive = 'L:'; MinimumFreePercent = 20; WarningFreePercent = 25 }
        Mock Show-BackupSpaceTrimToast {}
        Mock Write-TrimLog {}
    }
    It 'warns once, then again only after space recovers' {
        Send-SpaceWarning 24 $Config $false
        Send-SpaceWarning 23 $Config $false
        Should -Invoke Show-BackupSpaceTrimToast -Times 1 -Exactly
        Send-SpaceWarning 30 $Config $false
        Send-SpaceWarning 24 $Config $false
        Should -Invoke Show-BackupSpaceTrimToast -Times 2 -Exactly
    }
    It 'stays quiet when a deletion was already reported' {
        Send-SpaceWarning 21 $Config $true
        $WarningPath | Should -BeLike "$TestDrive*"
        $WarningPath | Should -Exist
        Send-SpaceWarning 21 $Config $false
        Should -Invoke Show-BackupSpaceTrimToast -Times 0 -Exactly
    }
}

Describe 'Get-ImageTrimReason' {
    It 'names low space or the image limit' {
        Get-ImageTrimReason 19.9 20 0 | Should -Be 'low space: 19.9% free, target 20%'
        Get-ImageTrimReason 83.9 20 2 | Should -Be 'image limit: more than 2 images, 83.9% free'
    }
}

Describe 'Get-NextImageToTrim' {
    BeforeAll {
        # Out of order on purpose, across a year boundary.
        $script:Images = @(ConvertFrom-WbadminVersion @('Version identifier: 01/03/2027-12:00', 'Version identifier: 12/24/2026-22:20', 'Version identifier: 12/27/2026-12:00'))
    }
    It 'deletes the oldest image when there are more than the maximum' {
        (Get-NextImageToTrim $Images 80 40 2 1).Id | Should -Be '12/24/2026-22:20'
    }
    It 'keeps the maximum when space is fine' {
        Get-NextImageToTrim @($Images | Where-Object Id -ne '12/24/2026-22:20') 40 40 2 1 | Should -BeNullOrEmpty
    }
    It 'goes down to the minimum when space is low' {
        (Get-NextImageToTrim @($Images | Where-Object Id -ne '12/24/2026-22:20') 39.9 40 2 1).Id | Should -Be '12/27/2026-12:00'
    }
    It 'deletes nothing without a maximum when space is fine' {
        Get-NextImageToTrim $Images 83.9 20 0 2 | Should -BeNullOrEmpty
        Get-NextImageToTrim $Images 20 20 $null 2 | Should -BeNullOrEmpty
    }
    It 'deletes the oldest without a maximum when space is low, down to the minimum' {
        (Get-NextImageToTrim $Images 19.9 20 0 2).Id | Should -Be '12/24/2026-22:20'
        Get-NextImageToTrim @($Images | Where-Object Id -ne '12/24/2026-22:20') 19.9 20 0 2 | Should -BeNullOrEmpty
    }
    It 'never deletes the only image, even with a minimum of zero' {
        Get-NextImageToTrim @($Images[0]) 1 40 0 0 | Should -BeNullOrEmpty
        Get-NextImageToTrim @() 1 40 2 1 | Should -BeNullOrEmpty
    }
}
