# Pester tests for the pure comparison and impact rules in Invoke-StartupMonitor.ps1.
# Run: Invoke-Pester .\Invoke-StartupMonitor.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-StartupMonitor.ps1') -HelpersOnly

    # Build a row in the shape that Autoruns exports.
    function New-TestRow([string]$Category, [string]$Entry, [string]$Path, [string]$Signer = '(Verified) Example Corp', [string]$Enabled = 'enabled') {
        [pscustomobject]@{ Category = $Category; 'Entry Location' = 'Test'; Entry = $Entry; Enabled = $Enabled; Signer = $Signer; 'Image Path' = $Path }
    }

    # Build a process that started a number of seconds after sign-in.
    function New-TestProcess([int]$Id, [int]$ParentId, [string]$Path, [double]$MB, [int]$Second = $Id) {
        [pscustomobject]@{ Id = $Id; ParentId = $ParentId; Name = ($Path -split '\\')[-1]; Path = $Path; Started = ([datetime]'2026-12-25').AddSeconds($Second); Memory = $MB * 1MB; Cpu = 1; Disk = 0 }
    }

    $script:Windows = '(Verified) Microsoft Windows'
    $script:Config  = [pscustomobject]@{ MinimumSamples = 3; MemoryRiseMB = 300; MemoryRisePercent = 50; MemoryAlertExclude = @('chrome.exe') }
}

Describe 'Get-StableText' {
    It 'ignores <Why>' -ForEach @(
        @{ Why = 'version folders'; Category = 'Services'; A = 'C:\OneDrive\26.218.1108.0006\Sync.exe'; B = 'C:\OneDrive\26.220.1.2\Sync.exe' }
        @{ Why = 'task identifiers'; Category = 'Scheduled Tasks'; A = '\EdgeCore{2F577274-7369-4C89-869F-E8045E93C8CB}'; B = '\EdgeCore{962F465E-58C5-4B52-889D-8B0FB2010324}' }
        @{ Why = 'driver store folders'; Category = 'Drivers'; A = 'C:\R\u0206916.inf_amd64_723918264eea21ee\B026907\amdkmdag.sys'; B = 'C:\R\u0207000.inf_amd64_aaaa18264eea21ee\B027001\amdkmdag.sys' }
        @{ Why = 'driver build numbers'; Category = 'Drivers'; A = 'amduw23g-206916-769c9cb8'; B = 'amduw23g-207000-11112222' }
        @{ Why = 'numbered driver names'; Category = 'Drivers'; A = 'HWiNFO_218'; B = 'HWiNFO_219' }
        @{ Why = 'per-user service suffixes'; Category = 'Services'; A = 'CDPUserSvc_4a3f2'; B = 'CDPUserSvc_91bc07' }
    ) {
        Get-StableText $A $Category | Should -Be (Get-StableText $B $Category)
    }
    It 'keeps different names apart' {
        Get-StableText 'RzDev_00a7' 'Drivers' | Should -Be 'RzDev_00a7'
        Get-StableText 'edgeupdate' 'Services' | Should -Not -Be (Get-StableText 'edgeupdatem' 'Services')
    }
}

Describe 'Test-WatchedItem' {
    It 'watches third-party items that run by themselves' {
        Test-WatchedItem (New-TestRow 'Services' 'DPMService' 'C:\Dell\DPMService.exe') | Should -BeTrue
    }
    It 'does not watch Windows items or other categories' {
        Test-WatchedItem (New-TestRow 'Services' 'Spooler' 'C:\Windows\System32\spoolsv.exe' $Windows) | Should -BeFalse
        Test-WatchedItem (New-TestRow 'Codecs' 'Example' 'C:\Example\codec.dll') | Should -BeFalse
    }
    It 'watches added tasks that run through a Windows host program' {
        Test-WatchedItem (New-TestRow 'Scheduled Tasks' '\Custom Tasks\Example' 'C:\Windows\System32\conhost.exe' $Windows) | Should -BeTrue
        Test-WatchedItem (New-TestRow 'Scheduled Tasks' '\Microsoft\Windows\Example' 'C:\Windows\System32\rundll32.exe' $Windows) | Should -BeFalse
    }
    It 'watches third-party drivers that Microsoft signed for hardware compatibility' {
        Test-WatchedItem (New-TestRow 'Drivers' 'Example' 'C:\e.sys' '(Verified) Microsoft Windows Hardware Compatibility Publisher') | Should -BeTrue
    }
}

Describe 'Compare-StartupItem' {
    BeforeAll {
        $script:Base = @(ConvertTo-StartupItem @(
                New-TestRow 'Logon' 'App' 'C:\App\app.exe'
                New-TestRow 'Services' 'Sync' 'C:\Sync\1.2.3\sync.exe'
                New-TestRow 'Services' 'Off' 'C:\Off\off.exe' '(Verified) Example Corp' 'disabled'
            ))
    }

    It 'reports nothing when only a version changed' {
        $after = @(ConvertTo-StartupItem @(
                New-TestRow 'Logon' 'App' 'C:\App\app.exe'
                New-TestRow 'Services' 'Sync' 'C:\Sync\1.2.4\sync.exe'
                New-TestRow 'Services' 'Off' 'C:\Off\off.exe' '(Verified) Example Corp' 'disabled'
            ))
        Compare-StartupItem $Base $after | Should -BeNullOrEmpty
    }
    It 'notifies about new, re-enabled, and redirected items, and only logs removals' {
        $after = @(ConvertTo-StartupItem @(
                New-TestRow 'Services' 'Sync' 'C:\Other\sync.exe'
                New-TestRow 'Services' 'Off' 'C:\Off\off.exe'
                New-TestRow 'Drivers' 'New' 'C:\new.sys'
            ))
        $changes = @(Compare-StartupItem $Base $after)
        @($changes | Where-Object Notify | ForEach-Object Change | Sort-Object) | Should -Be @('Added', 'Enabled', 'Target changed')
        ($changes | Where-Object Name -eq 'App').Change | Should -Be 'Removed'
        ($changes | Where-Object Name -eq 'App').Notify | Should -BeFalse
    }
    It 'only logs new items in other categories' {
        $after = $Base + @(ConvertTo-StartupItem @(New-TestRow 'Explorer' 'Menu' 'C:\menu.dll'))
        $changes = @(Compare-StartupItem $Base $after)
        $changes.Count | Should -Be 1
        $changes[0].Notify | Should -BeFalse
    }
}

Describe 'Test-IncompleteScan' {
    It 'rejects empty and much smaller scans, and accepts a first or normal one' {
        Test-IncompleteScan 1500 0 | Should -BeTrue
        Test-IncompleteScan 1500 900 | Should -BeTrue
        Test-IncompleteScan 1500 1450 | Should -BeFalse
        Test-IncompleteScan 0 1500 | Should -BeFalse
    }
}

Describe 'Measure-StartupImpact' {
    BeforeAll {
        $script:Items = @(ConvertTo-StartupItem @(
                New-TestRow 'Logon' 'App' 'C:\App\app.exe'
                New-TestRow 'Packaged Apps' 'Store app' 'C:\Store\App'
                New-TestRow 'Scheduled Tasks' '\Custom Tasks\Mine' 'C:\Windows\System32\conhost.exe' $Windows
            ))
    }

    It 'credits child processes to the startup item that started them' {
        $impact = @(Measure-StartupImpact $Items @(
                New-TestProcess 10 1 'C:\App\app.exe' 100
                New-TestProcess 11 10 'C:\Web\webview.exe' 50
                New-TestProcess 12 1 'C:\Store\App\run.exe' 30
                New-TestProcess 13 1 'C:\Web\webview.exe' 20
            ))
        ($impact | Where-Object { $_.Startup -and $_.Name -eq 'app.exe' }).MemoryMB | Should -Be 150
        ($impact | Where-Object Name -eq 'Store app').MemoryMB | Should -Be 30
        ($impact | Where-Object { -not $_.Startup }).MemoryMB | Should -Be 20
    }
    It 'credits a program that its launcher runs from a version folder' {
        $impact = @(Measure-StartupImpact $Items @(New-TestProcess 10 1 'C:\App\app-1.2.3\app.exe' 100; New-TestProcess 11 1 'C:\App\other.exe' 20))
        ($impact | Where-Object Startup).MemoryMB | Should -Be 100
    }
    It 'does not credit a process whose parent id was reused' {
        $impact = @(Measure-StartupImpact $Items @(New-TestProcess 10 1 'C:\App\app.exe' 100 500; New-TestProcess 11 10 'C:\Web\webview.exe' 50 5))
        ($impact | Where-Object { $_.Startup -and $_.Name -eq 'app.exe' }).MemoryMB | Should -Be 100
    }
    It 'does not treat every console host as a startup item' {
        $impact = @(Measure-StartupImpact $Items @(New-TestProcess 10 1 'C:\Windows\System32\conhost.exe' 100))
        $impact[0].Startup | Should -BeFalse
    }
}

Describe 'Find-MemoryIncrease' {
    BeforeAll {
        # Build saved measurements as they come back from the CSV file.
        function New-TestHistory([string]$Name, [int[]]$MB) { $MB | ForEach-Object { [pscustomobject]@{ Name = $Name; Startup = 'True'; MemoryMB = "$_" } } }
        function New-TestImpact([string]$Name, [int]$MB) { [pscustomobject]@{ Name = $Name; Startup = $true; MemoryMB = $MB } }
    }

    It 'reports a large rise over the usual amount' {
        $found = @(Find-MemoryIncrease @(New-TestImpact 'app.exe' 900) @(New-TestHistory 'app.exe' 200, 210, 190) $Config)
        $found.UsualMB | Should -Be 200
    }
    It 'stays quiet for a small rise, too little history, or an excluded program' {
        Find-MemoryIncrease @(New-TestImpact 'app.exe' 450) @(New-TestHistory 'app.exe' 200, 210, 190) $Config | Should -BeNullOrEmpty
        Find-MemoryIncrease @(New-TestImpact 'app.exe' 900) @(New-TestHistory 'app.exe' 200, 210) $Config | Should -BeNullOrEmpty
        Find-MemoryIncrease @(New-TestImpact 'chrome.exe' 9000) @(New-TestHistory 'chrome.exe' 200, 210, 190) $Config | Should -BeNullOrEmpty
    }
}

Describe 'New-CollectionLogEntry' {
    BeforeAll { $script:Memory = [pscustomobject]@{ UsedGB = 16.8; TotalGB = 64 } }

    It 'names every change and memory alert, with the toast items first as warnings' {
        $changes = @(
            [pscustomobject]@{ Change = 'Removed'; Notify = $false; Category = 'Logon'; Name = 'Old'; Path = 'C:\old.exe' }
            [pscustomobject]@{ Change = 'Added'; Notify = $true; Category = 'Packaged Apps'; Name = 'New'; Path = 'C:\new.exe' }
        )
        $lines = @(New-CollectionLogEntry @() $changes @([pscustomobject]@{ Name = 'app.exe'; MemoryMB = 900; UsualMB = 200 }) $Memory)
        $lines.Severity | Should -Be @('Information', 'Warning', 'Information', 'Warning')
        $lines[0].Message | Should -Match '2 change\(s\), 1 for a toast; RAM in use at scan time: 16.8 of 64 GB'
        $lines[1].Message | Should -Be 'Added: New (Packaged Apps) - C:\new.exe'
        $lines[3].Message | Should -Match 'app.exe uses 900 MB'
    }
    It 'writes only the summary when nothing changed' {
        @(New-CollectionLogEntry @() @() @() $Memory).Count | Should -Be 1
    }
}

Describe 'New-AlertText' {
    It 'is empty when nothing needs attention' {
        New-AlertText @() @() | Should -BeNullOrEmpty
    }
    It 'shortens a long list' {
        $changes = 1..5 | ForEach-Object { [pscustomobject]@{ Change = 'Added'; Notify = $true; Name = "Item $_"; Category = 'Services' } }
        New-AlertText $changes @() | Should -Match '\.\.\.and 2 more$'
    }
}
