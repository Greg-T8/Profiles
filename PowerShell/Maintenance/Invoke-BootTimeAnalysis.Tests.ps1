# Pester tests for the pure measurement rules in Invoke-BootTimeAnalysis.ps1.
# Run: Invoke-Pester .\Invoke-BootTimeAnalysis.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-BootTimeAnalysis.ps1') -HelpersOnly

    $script:Boot = [datetime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc)

    # Build a fake Win32_Process row.
    function New-TestProcess([int]$Id, [string]$Name, [int]$Parent = 0, [double]$CpuSeconds = 0, [double]$IoBytes = 0, [double]$StartOffset = 10, [string]$CommandLine = '') {
        [pscustomobject]@{
            ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; CommandLine = $CommandLine
            CreationDate = $script:Boot.AddSeconds($StartOffset)
            KernelModeTime = [uint64]($CpuSeconds * 1e7 / 2); UserModeTime = [uint64]($CpuSeconds * 1e7 / 2)
            ReadTransferCount = [uint64]($IoBytes / 2); WriteTransferCount = [uint64]($IoBytes / 2)
        }
    }

    # Build a fake ledger entry.
    function New-TestEntry([int]$Id, [string]$Name, [double]$Cpu = 0, [double]$Io = 0, [double]$StartOffset = 10, [bool]$Excluded = $false, [string]$CommandLine = '', [int]$Parent = 0) {
        [pscustomobject]@{
            ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; Label = $Name; CommandLine = $CommandLine
            Start = $script:Boot.AddSeconds($StartOffset); CpuSeconds = $Cpu; IoBytes = $Io; Excluded = $Excluded
        }
    }

    # Build a fake sample interval.
    function New-TestSample([double]$Offset, [double]$Cpu, [double]$Disk, [double]$Duration = 5, [bool]$Maintenance = $false) {
        [pscustomobject]@{ OffsetSeconds = $Offset; DurationSeconds = $Duration; CpuPercent = $Cpu; DiskBusyPercent = $Disk; DiskMBPerSecond = 1; MaintenanceRunning = $Maintenance }
    }
}

Describe 'Get-BootTypeName' {
    It 'names the known boot types' {
        Get-BootTypeName 0 | Should -Be 'Cold boot'
        Get-BootTypeName 1 | Should -Be 'Fast startup (hybrid boot)'
        Get-BootTypeName 2 | Should -Be 'Resume from hibernation'
    }
    It 'reports an unknown code instead of failing' {
        Get-BootTypeName 9 | Should -BeLike 'Unknown*9*'
    }
}

Describe 'Format-Duration' {
    It 'shows seconds under a minute' { Format-Duration 12.34 | Should -Be '12.3s' }
    It 'shows minutes and seconds past a minute' { Format-Duration 125.5 | Should -Be '2m 05.5s' }
    It 'shows n/a for no value' { Format-Duration $null | Should -Be 'n/a' }
}

Describe 'ConvertTo-EventDataMap' {
    It 'reads named Data fields from namespaced event XML' {
        $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>100</EventID></System><EventData><Data Name="BootTime">61234</Data><Data Name="MainPathBootTime">40000</Data><Data>unnamed</Data></EventData></Event>'
        $map = ConvertTo-EventDataMap $xml
        $map['BootTime'] | Should -Be '61234'
        $map['MainPathBootTime'] | Should -Be '40000'
        $map.Count | Should -Be 2
    }
}

Describe 'Get-BootPerformance' {
    It 'converts milliseconds to seconds' {
        $map = [ordered]@{ BootTime = '61234'; MainPathBootTime = '40000'; BootPostBootTime = '21234'; BootNumStartupApps = '14' }
        $summary = Get-BootPerformance $map
        $summary.TotalBoot | Should -Be 61.2
        $summary.MainPath | Should -Be 40
        $summary.PostBoot | Should -Be 21.2
        $summary.StartupApps | Should -Be 14
    }
    It 'maps every field of a real event 100 (values from a 2025-08-27 boot on this PC)' {
        $map = [ordered]@{
            BootTime = '73195'; MainPathBootTime = '56995'; BootPostBootTime = '16200'; BootKernelInitTime = '113'
            BootDriverInitTime = '170'; BootDevicesInitTime = '2819'; BootSmssInitTime = '13844'; BootCriticalServicesInitTime = '360'
            BootUserProfileProcessingTime = '1957'; BootMachineProfileProcessingTime = '503'; BootExplorerInitTime = '35891'
            BootNumStartupApps = '7'; OSLoaderDuration = '416'; BootPNPInitDuration = '3677'; Session0InitDuration = '2912'
            Session1InitDuration = '172'; SessionInitOtherDuration = '10759'; WinLogonStartTimeMS = '17843'; UserLogonWaitDuration = '1296'
        }
        $s = Get-BootPerformance $map
        $s.TotalBoot | Should -Be 73.2
        $s.SessionManagerInit | Should -Be 13.8
        $s.ExplorerInit | Should -Be 35.9
        $s.OsLoader | Should -Be 0.4
        $s.PnpInit | Should -Be 3.7
        $s.SessionInitOther | Should -Be 10.8
        $s.WinlogonStart | Should -Be 17.8
        $s.UserLogonWait | Should -Be 1.3
        $s.StartupApps | Should -Be 7
        @($s.PSObject.Properties | Where-Object { $null -eq $_.Value }).Count | Should -Be 0
    }
    It 'leaves absent or non-numeric fields empty' {
        $summary = Get-BootPerformance ([ordered]@{ BootTime = 'abc' })
        $summary.TotalBoot | Should -BeNullOrEmpty
        $summary.KernelInit | Should -BeNullOrEmpty
    }
}

Describe 'Test-BootAnalysisStale' {
    It 'is stale when Windows never logged one' {
        Test-BootAnalysisStale $null $script:Boot | Should -BeTrue
    }
    It 'is stale when the last event is far older than this boot' {
        Test-BootAnalysisStale ([datetime]::new(2025, 8, 27, 8, 24, 0, [DateTimeKind]::Utc)) $script:Boot | Should -BeTrue
    }
    It 'is not stale when a recent boot was analyzed' {
        Test-BootAnalysisStale $script:Boot.AddDays(-2) $script:Boot | Should -BeFalse
    }
}

Describe 'Get-FlaggedItem' {
    It 'prefers the friendly name and converts times' {
        $item = Get-FlaggedItem 103 ([ordered]@{ Name = 'svc'; FriendlyName = 'Big Service'; TotalTime = '9000'; DegradationTime = '4500' })
        $item.Name | Should -Be 'Big Service'
        $item.TotalSeconds | Should -Be 9
        $item.DegradationSeconds | Should -Be 4.5
    }
    It 'handles an event with no name' {
        (Get-FlaggedItem 101 ([ordered]@{})).Name | Should -Be '(unnamed)'
    }
}

Describe 'Get-ExcludedProcessId' {
    It 'excludes matching processes and all their descendants only' {
        $snapshot = @(
            New-TestProcess 10 'pwsh.exe' 1 -CommandLine 'pwsh -File C:\x\Invoke-MaintenanceController.ps1'
            New-TestProcess 11 'pwsh.exe' 10
            New-TestProcess 12 'winget.exe' 11
            New-TestProcess 20 'explorer.exe' 1
            New-TestProcess 21 'Code.exe' 20
        )
        $excluded = Get-ExcludedProcessId $snapshot @('Invoke-MaintenanceController.ps1')
        @($excluded | Sort-Object) | Should -Be @(10, 11, 12)
    }
    It 'survives a parent loop' {
        $snapshot = @((New-TestProcess 5 'pwsh.exe' 6 -CommandLine 'pwsh -File C:\x\Invoke-BootTimeAnalysis.ps1'), (New-TestProcess 6 'b.exe' 5))
        (Get-ExcludedProcessId $snapshot @('Invoke-BootTimeAnalysis.ps1')).Count | Should -Be 2
    }
    It 'ignores processes that only mention the script name' {
        $snapshot = @(
            New-TestProcess 40 'rg.exe' 1 -CommandLine 'rg Invoke-MaintenanceController.ps1'
            New-TestProcess 41 'pwsh.exe' 1 -CommandLine 'pwsh -Command Get-Content C:\x\Invoke-MaintenanceController.ps1'
            New-TestProcess 42 'Code.exe' 1 -CommandLine 'Code.exe C:\x\Invoke-MaintenanceController.ps1'
        )
        (Get-ExcludedProcessId $snapshot @('Invoke-MaintenanceController.ps1')).Count | Should -Be 0
    }
    It 'recognizes the quoted and abbreviated -File forms used by scheduled tasks' {
        Test-ScriptProcess (New-TestProcess 1 'pwsh.exe' -CommandLine 'pwsh.exe -NoProfile -WindowStyle Hidden -File "C:\a b\Invoke-MaintenanceController.ps1"') 'Invoke-MaintenanceController.ps1' | Should -BeTrue
        Test-ScriptProcess (New-TestProcess 1 'pwsh.exe' -CommandLine 'pwsh -f C:\x\Invoke-MaintenanceController.ps1') 'Invoke-MaintenanceController.ps1' | Should -BeTrue
    }
    It 'always includes extra root ids and their children' {
        $snapshot = @((New-TestProcess 50 'pwsh.exe' 1), (New-TestProcess 51 'child.exe' 50), (New-TestProcess 52 'other.exe' 1))
        $excluded = Get-ExcludedProcessId $snapshot @() @(50)
        @($excluded | Sort-Object) | Should -Be @(50, 51)
    }
}

Describe 'Update-ProcessLedger' {
    BeforeEach { $script:Ledger = @{} }

    It 'returns nothing for the first snapshot' {
        $first = @(New-TestProcess 20 'explorer.exe' -CpuSeconds 4)
        Update-ProcessLedger $script:Ledger $first $script:Boot $null 4 | Should -BeNullOrEmpty
        $script:Ledger.Count | Should -Be 1
    }
    It 'computes CPU percent of all cores between snapshots' {
        $first  = @(New-TestProcess 20 'explorer.exe' -CpuSeconds 4)
        $second = @(New-TestProcess 20 'explorer.exe' -CpuSeconds 14)
        $null = Update-ProcessLedger $script:Ledger $first $script:Boot $null 4
        $activity = Update-ProcessLedger $script:Ledger $second $script:Boot.AddSeconds(10) $script:Boot 4
        # 10 CPU seconds over 10 seconds on 4 cores is 25%.
        $activity.CpuPercent | Should -Be 25
    }
    It 'leaves excluded trees and the WMI host out of the activity' {
        $snap1 = @(
            New-TestProcess 10 'pwsh.exe' 1 -CommandLine 'pwsh -File Invoke-MaintenanceController.ps1' -CpuSeconds 0
            New-TestProcess 30 'WmiPrvSE.exe' 1 -CpuSeconds 0
        )
        $snap2 = @(
            New-TestProcess 10 'pwsh.exe' 1 -CommandLine 'pwsh -File Invoke-MaintenanceController.ps1' -CpuSeconds 50
            New-TestProcess 30 'WmiPrvSE.exe' 1 -CpuSeconds 50
        )
        $null = Update-ProcessLedger $script:Ledger $snap1 $script:Boot $null 4
        $activity = Update-ProcessLedger $script:Ledger $snap2 $script:Boot.AddSeconds(10) $script:Boot 4
        $activity.CpuPercent | Should -Be 0
    }
    It 'reports whether the maintenance controller is running' {
        $quiet = @(New-TestProcess 20 'explorer.exe' -CpuSeconds 1)
        $busy  = @($quiet) + (New-TestProcess 10 'pwsh.exe' 1 -CommandLine 'pwsh -File C:\x\Invoke-MaintenanceController.ps1')
        $null = Update-ProcessLedger $script:Ledger $quiet $script:Boot $null 4
        (Update-ProcessLedger $script:Ledger $quiet $script:Boot.AddSeconds(5) $script:Boot 4).MaintenanceRunning | Should -BeFalse
        (Update-ProcessLedger $script:Ledger $busy $script:Boot.AddSeconds(10) $script:Boot.AddSeconds(5) 4).MaintenanceRunning | Should -BeTrue
    }
    It 'does not count this script as maintenance' {
        $self = @(New-TestProcess 30 'pwsh.exe' 1 -CommandLine 'pwsh -File C:\x\Invoke-BootTimeAnalysis.ps1 -Collect')
        $null = Update-ProcessLedger $script:Ledger $self $script:Boot $null 4
        (Update-ProcessLedger $script:Ledger $self $script:Boot.AddSeconds(5) $script:Boot 4).MaintenanceRunning | Should -BeFalse
    }
    It 'keeps the last seen values of a process that exited' {
        $null = Update-ProcessLedger $script:Ledger @(New-TestProcess 40 'setup.exe' -CpuSeconds 9 -IoBytes 5MB) $script:Boot $null 4
        $null = Update-ProcessLedger $script:Ledger @(New-TestProcess 20 'explorer.exe') $script:Boot.AddSeconds(5) $script:Boot 4
        $gone = $script:Ledger.Values | Where-Object Name -eq 'setup.exe'
        $gone.CpuSeconds | Should -Be 9
        $gone.IoBytes | Should -Be 5MB
    }
}

Describe 'Get-DiskActivity' {
    It 'computes busy percent and throughput from raw counters' {
        $a = [pscustomobject]@{ TimestampTicks = 0; IdleTicks = 0; Bytes = 0 }
        $b = [pscustomobject]@{ TimestampTicks = 50000000; IdleTicks = 40000000; Bytes = 10MB }
        $result = Get-DiskActivity $a $b
        # Idle for 80% of 5 seconds means busy 20%; 10 MB over 5 seconds is 2 MB/s.
        $result.BusyPercent | Should -Be 20
        $result.MBPerSecond | Should -Be 2
    }
    It 'clamps odd readings' {
        $a = [pscustomobject]@{ TimestampTicks = 0; IdleTicks = 0; Bytes = 0 }
        $b = [pscustomobject]@{ TimestampTicks = 10; IdleTicks = 50; Bytes = 0 }
        (Get-DiskActivity $a $b).BusyPercent | Should -Be 0
        (Get-DiskActivity $a $a).BusyPercent | Should -Be 0
    }
}

Describe 'Find-SettledOffset' {
    It 'returns the start of the first long enough quiet stretch' {
        $samples = @(
            New-TestSample 5 40 30; New-TestSample 10 30 20; New-TestSample 15 5 2
            New-TestSample 20 4 1;  New-TestSample 25 3 1;  New-TestSample 30 3 1
        )
        # Quiet starts at the beginning of the sample ending at 15, which is 10; 30 - 10 = 20 seconds.
        Find-SettledOffset $samples 10 10 20 | Should -Be 10
    }
    It 'restarts the stretch when a busy sample interrupts it' {
        $samples = @(New-TestSample 5 2 1; New-TestSample 10 50 1; New-TestSample 15 2 1; New-TestSample 20 2 1; New-TestSample 25 2 1)
        Find-SettledOffset $samples 10 10 15 | Should -Be 10
    }
    It 'treats a busy disk as not settled' {
        $samples = @(New-TestSample 5 1 90; New-TestSample 10 1 90; New-TestSample 15 1 90)
        Find-SettledOffset $samples 10 10 5 | Should -BeNullOrEmpty
    }
    It 'judges only CPU while maintenance runs, since disk busy cannot be split by process' {
        $samples = @(New-TestSample 5 2 90 -Maintenance $true; New-TestSample 10 2 90 -Maintenance $true; New-TestSample 15 2 90 -Maintenance $true)
        Find-SettledOffset $samples 10 10 10 | Should -Be 0
    }
    It 'still requires quiet CPU while maintenance runs' {
        $samples = @(New-TestSample 5 60 1 -Maintenance $true; New-TestSample 10 60 1 -Maintenance $true; New-TestSample 15 60 1 -Maintenance $true)
        Find-SettledOffset $samples 10 10 10 | Should -BeNullOrEmpty
    }
    It 'returns nothing when it never settles or there are no samples' {
        Find-SettledOffset @() 10 10 30 | Should -BeNullOrEmpty
        Find-SettledOffset @(New-TestSample 5 1 1) 10 10 30 | Should -BeNullOrEmpty
    }
}

Describe 'Milestones and phases' {
    It 'skips a milestone with no time' {
        New-Milestone 'X' 'Unknown' $null $script:Boot 'test' | Should -BeNullOrEmpty
    }
    It 'measures a milestone from kernel start' {
        $m = New-Milestone 'Explorer' 'Explorer started' $script:Boot.AddSeconds(24.7) $script:Boot 'test'
        $m.OffsetSeconds | Should -Be 24.7
    }
    It 'orders milestones and adds the gap before each' {
        $phases = Get-PhaseTable @(
            (New-Milestone 'B' 'Second' $script:Boot.AddSeconds(30) $script:Boot 'x')
            (New-Milestone 'A' 'First' $script:Boot.AddSeconds(4) $script:Boot 'x')
        )
        $phases[0].Name | Should -Be 'First'
        $phases[0].StepSeconds | Should -Be 4
        $phases[1].StepSeconds | Should -Be 26
    }
}

Describe 'Service labels' {
    It 'names the services behind a shared host' {
        $map = Get-ServiceMap @([pscustomobject]@{ Name = 'A'; ProcessId = 7 }, [pscustomobject]@{ Name = 'B'; ProcessId = 7 }, [pscustomobject]@{ Name = 'Off'; ProcessId = 0 })
        Get-ProcessLabel 'svchost.exe' 7 $map | Should -Be 'svchost.exe [A, B]'
    }
    It 'shortens a long list' {
        $services = 1..5 | ForEach-Object { [pscustomobject]@{ Name = "S$_"; ProcessId = 9 } }
        Get-ProcessLabel 'svchost.exe' 9 (Get-ServiceMap $services) | Should -Be 'svchost.exe [S1, S2, S3, +2]'
    }
    It 'leaves other processes alone' {
        Get-ProcessLabel 'explorer.exe' 7 @{ 7 = @('A') } | Should -Be 'explorer.exe'
    }
}

Describe 'Get-ProcessReport' {
    It 'ranks counted processes and lists real work after sign-in in launch order' {
        $entries = @(
            New-TestEntry 1 'early.exe' -Cpu 90 -StartOffset 3
            New-TestEntry 2 'late-heavy.exe' -Cpu 40 -StartOffset 30
            New-TestEntry 3 'late-light.exe' -Cpu 0.1 -Io 1MB -StartOffset 26
            New-TestEntry 4 'maintenance.exe' -Cpu 500 -StartOffset 125 -Excluded $true
            New-TestEntry 5 'late-io.exe' -Cpu 0.2 -Io 50MB -StartOffset 27
        )
        $report = Get-ProcessReport $entries $script:Boot 24
        $report.TopCpu[0].Process | Should -Be 'early.exe'
        $report.TopCpu.Process | Should -Not -Contain 'maintenance.exe'
        $report.TopIo[0].Process | Should -Be 'late-io.exe'
        $report.StartupWindow.Process | Should -Be @('late-io.exe', 'late-heavy.exe')
    }
    It 'names the parent process when it is known' {
        $entries = @((New-TestEntry 1 'parent.exe' -Cpu 1), (New-TestEntry 2 'child.exe' -Cpu 5 -Parent 1))
        (Get-ProcessReport $entries $script:Boot $null).TopCpu[0].Parent | Should -Be 'parent.exe'
    }
}

Describe 'Collection status' {
    BeforeEach {
        $script:Now = [datetime]::new(2026, 12, 21, 16, 40, 0, [DateTimeKind]::Utc)
        $StateRoot  = Join-Path $TestDrive 'state'
        $StatusPath = Join-Path $StateRoot 'status.json'
    }

    It 'writes a status file and creates the state folder' {
        Write-CollectionStatus 'Sampling' @{ CpuPercent = 12.5; SampleCount = 3 }
        $status = Get-Content $StatusPath -Raw | ConvertFrom-Json
        $status.State | Should -Be 'Sampling'
        $status.CpuPercent | Should -Be 12.5
        $status.ProcessId | Should -Be $PID
    }
    It 'overwrites the previous status' {
        Write-CollectionStatus 'Starting'
        Write-CollectionStatus 'Complete' @{ WindowsAnalysis = $false }
        (Get-Content $StatusPath -Raw | ConvertFrom-Json).State | Should -Be 'Complete'
    }
    It 'says nothing when the last collection completed or there is no status' {
        Format-CollectionStatus ([pscustomobject]@{ State = 'Complete'; UpdatedUtc = $script:Now.ToString('o') }) $script:Now | Should -BeNullOrEmpty
        Format-CollectionStatus $null $script:Now | Should -BeNullOrEmpty
    }
    It 'describes a run in progress with the latest sample' {
        $status = [pscustomobject]@{ State = 'Sampling'; UpdatedUtc = $script:Now.AddSeconds(-5).ToString('o'); CpuPercent = 23.4; DiskBusyPercent = 12; SampleCount = 40; MaintenanceRunning = $true }
        $text = Format-CollectionStatus $status $script:Now
        $text | Should -BeLike 'Collection Sampling (updated 5.0s ago): CPU 23.4%, disk 12% busy, maintenance running*40 samples so far'
        $text | Should -Not -BeLike '*may have stopped*'
    }
    It 'warns when a run stopped updating' {
        $status = [pscustomobject]@{ State = 'Sampling'; UpdatedUtc = $script:Now.AddMinutes(-20).ToString('o'); CpuPercent = 1; DiskBusyPercent = 1; SampleCount = 9 }
        Format-CollectionStatus $status $script:Now | Should -BeLike '*the task may have stopped*'
    }
    It 'shows why a run failed' {
        $status = [pscustomobject]@{ State = 'Failed'; UpdatedUtc = $script:Now.ToString('o'); Error = 'boom' }
        Format-CollectionStatus $status $script:Now | Should -BeLike 'Collection Failed*: boom'
    }
}

Describe 'Record, report, and history' {
    BeforeEach {
        $BootsPath   = Join-Path $TestDrive 'boots'
        $HistoryPath = Join-Path $TestDrive 'history.csv'
        $timeline    = Get-PhaseTable @(
            (New-Milestone 'Kernel' 'Kernel started' $script:Boot $script:Boot 'System log')
            (New-Milestone 'SignIn' 'Signed in' $script:Boot.AddSeconds(24) $script:Boot 'log')
            (New-Milestone 'Explorer' 'Explorer started' $script:Boot.AddSeconds(25) $script:Boot 'proc')
        )
        $script:Record = [pscustomobject]@{
            BootStartLocal = '2026-12-21 06:00:00'; BootType = 'Cold boot'; FastStartupEnabled = $false; Elevated = $true
            Late = $false; Snapshot = $false; CollectorStartSeconds = 20; SettledOffsetSeconds = 75.5
            Criteria = [pscustomobject]@{ CpuPercent = 10; DiskPercent = 10; StableSeconds = 30; MaxWaitSeconds = 900 }
            Timeline = $timeline
            Windows = [pscustomobject]@{ Summary = [pscustomobject]@{ TotalBoot = 80.1; MainPath = 50.2; PostBoot = 29.9 }; Flagged = @() }
            WindowsNote = ''
            Processes = [pscustomobject]@{ TopCpu = @(); TopIo = @(); StartupWindow = @() }
            Notes = @('A note.')
        }
    }

    It 'flattens a record into a history row' {
        $row = Get-HistoryRow $script:Record
        $row.SignedIn | Should -Be 24
        $row.Explorer | Should -Be 25
        $row.Settled | Should -Be 75.5
        $row.WindowsBoot | Should -Be 80.1
        $row.Complete | Should -BeTrue
    }
    It 'says how long the desktop took to settle' {
        (Format-BootReport $script:Record) -join "`n" | Should -BeLike '*Settled: 1m 15.5s after kernel start*'
    }
    It 'explains an unsettled, snapshot, and late record' {
        $script:Record.SettledOffsetSeconds = $null
        (Format-BootReport $script:Record) -join "`n" | Should -BeLike '*not reached within the wait limit*'
        $script:Record.Snapshot = $true
        (Format-BootReport $script:Record) -join "`n" | Should -BeLike '*single snapshot*'
        $script:Record.Late = $true
        (Format-BootReport $script:Record) -join "`n" | Should -BeLike '*too late to see the startup*'
    }
    It 'explains why Windows data is missing' {
        $script:Record.Windows = $null
        $script:Record.WindowsNote = 'needs elevation'
        (Format-BootReport $script:Record) -join "`n" | Should -BeLike '*needs elevation*'
    }
    It 'saves a record once and replaces its history row when saved again' {
        Save-BootRecord $script:Record
        $script:Record.SettledOffsetSeconds = 80
        Save-BootRecord $script:Record
        @(Get-ChildItem $BootsPath -Filter '*.json').Count | Should -Be 1
        @(Get-ChildItem $BootsPath -Filter '*.txt').Count | Should -Be 1
        $rows = @(Import-Csv $HistoryPath)
        $rows.Count | Should -Be 1
        $rows[0].Settled | Should -Be '80'
    }
}
