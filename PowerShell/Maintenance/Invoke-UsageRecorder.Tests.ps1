# Pester tests for the pure arithmetic in Invoke-UsageRecorder.ps1.
# Run: Invoke-Pester .\Invoke-UsageRecorder.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-UsageRecorder.ps1') -HelpersOnly

    # Build a saved minute as it comes back from the CSV file.
    function New-TestMinute([string]$Time, [string]$Active, [double]$Cpu, [double]$Memory = 20) {
        $row = [ordered]@{ Time = $Time; Active = $Active; Displays = '3840x2160@120; 3840x2160@60' }
        foreach ($name in 'CpuPercent', 'MemoryGB', 'CommittedGB', 'GpuPercent', 'GpuMemoryGB', 'DiskMBs') { $row["$name.Average"] = "$Memory"; $row["$name.Peak"] = "$Memory" }
        $row['CpuPercent.Average'] = "$Cpu"
        $row['CpuPercent.Peak']    = "$($Cpu * 2)"
        [pscustomobject]$row
    }

    # Build a saved program row.
    function New-TestProgram([string]$Time, [string]$Program, [double]$MB) {
        [pscustomobject]@{ Time = $Time; Program = $Program; 'MemoryMB.Average' = "$MB"; 'MemoryMB.Peak' = "$MB"; 'CpuPercent.Peak' = '5'; 'GpuPercent.Peak' = '9'; 'GpuMemoryMB.Average' = '0' }
    }
}

Describe 'Get-Percentile' {
    It 'finds the middle, the busy level, and the highest value' {
        Get-Percentile (1..100) 50 | Should -Be 50
        Get-Percentile (1..100) 95 | Should -Be 95
        Get-Percentile (1..100) 100 | Should -Be 100
    }
    It 'handles one value and none' {
        Get-Percentile @(7) 95 | Should -Be 7
        Get-Percentile @() 95 | Should -Be 0
    }
    It 'sorts numbers by value, not as text' {
        Get-Percentile @(9, 100, 20) 100 | Should -Be 100
    }
}

Describe 'Get-MemoryTier' {
    It 'keeps a fifth free: <Need> GB needs <Tier> GB' -ForEach @(@{ Need = 12; Tier = 16 }, @{ Need = 13; Tier = 32 }, @{ Need = 27; Tier = 48 }, @{ Need = 45; Tier = 64 }) {
        Get-MemoryTier $Need | Should -Be $Tier
    }
}

Describe 'ConvertTo-MinuteRow' {
    It 'keeps both the average and a short peak' {
        $total = @{}
        10, 10, 100 | ForEach-Object { Add-Reading $total 'CpuPercent' $_ }
        $row = ConvertTo-MinuteRow $total 3 ([datetime]'2026-12-25 09:00') $true 'x'
        $row.'CpuPercent.Average' | Should -Be 40
        $row.'CpuPercent.Peak' | Should -Be 100
    }
}

Describe 'Measure-Usage' {
    It 'counts only active minutes' {
        $usage = Measure-Usage @((New-TestMinute '2026-12-25 09:00' 'True' 10), (New-TestMinute '2026-12-25 09:01' 'False' 90 60), (New-TestMinute '2026-12-26 09:00' 'True' 30))
        $usage.Days | Should -Be 2
        $usage.CpuPercent.Highest | Should -Be 60
        $usage.MemoryGB.Busy | Should -Be 20
        $usage.BusyCpuShare | Should -Be 50
    }
    It 'handles no data' {
        (Measure-Usage @()).ActiveHours | Should -Be 0
    }
}

Describe 'Measure-Program' {
    It 'names only approved programs and adds up those that share a label' {
        $rows = @((New-TestProgram 'a' 'snagitcapture' 1024), (New-TestProgram 'a' 'snagiteditor' 1024), (New-TestProgram 'a' 'private-app' 512))
        $result = @(Measure-Program $rows ([pscustomobject]@{ snagitcapture = 'Snagit'; snagiteditor = 'Snagit' }))
        $result.Name | Should -Be @('Snagit', 'Other programs')
        $result[0].MemoryGB | Should -Be 2
        ($result | ConvertTo-Json) | Should -Not -Match 'private-app'
    }
}

Describe 'ConvertTo-DisplayText' {
    It 'groups identical monitors' {
        ConvertTo-DisplayText '3840x2160@120; 3840x2160@120; 3840x2160@60' | Should -Be '2 x 3840x2160 at 120 Hz, 1 x 3840x2160 at 60 Hz'
    }
}
