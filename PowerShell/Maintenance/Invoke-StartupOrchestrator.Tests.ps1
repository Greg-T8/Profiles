# Pester tests for the pure tier rules in Invoke-StartupOrchestrator.ps1.
# Run: Invoke-Pester .\Invoke-StartupOrchestrator.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'Invoke-StartupOrchestrator.ps1') -HelpersOnly

    # Build a discovered startup entry.
    function New-TestPresent([string]$Key, [string]$State = 'Enabled', [bool]$Managed = $true, [bool]$Admin = $false) {
        [pscustomobject]@{ Key = $Key; Name = ($Key -split ':', 2)[1]; Source = ($Key -split ':', 2)[0]; Kind = 'RunKey'; State = $State; Managed = $Managed; Admin = $Admin }
    }

    # Build a config from tier delays and entry tuples.
    function New-TestConfig([object[]]$Entries) {
        [pscustomobject]@{
            Tiers   = @(
                [pscustomobject]@{ Tier = 0; Name = 'Priority'; DelaySeconds = 0 }
                [pscustomobject]@{ Tier = 1; Name = 'Essential'; DelaySeconds = 15 }
                [pscustomobject]@{ Tier = 2; Name = 'Later'; DelaySeconds = 30 }
            )
            Entries = $Entries
        }
    }
}

Describe 'Get-FlagState' {
    It 'treats a missing flag as enabled' {
        Get-FlagState $null | Should -Be 'Enabled'
    }
    It 'reads 02 and 06 as enabled' {
        Get-FlagState ([byte[]](2, 0, 0, 0)) | Should -Be 'Enabled'
        Get-FlagState ([byte[]](6, 0, 0, 0)) | Should -Be 'Enabled'
    }
    It 'reads 03 as disabled' {
        Get-FlagState ([byte[]](3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) | Should -Be 'Disabled'
    }
}

Describe 'New-FlagBytes' {
    It 'builds a 12-byte disabled value that round-trips' {
        $bytes = New-FlagBytes $true 133000000000000000
        $bytes.Count | Should -Be 12
        $bytes[0] | Should -Be 3
        Get-FlagState $bytes | Should -Be 'Disabled'
    }
    It 'builds an enabled value with a zero timestamp' {
        $bytes = New-FlagBytes $false
        $bytes[0] | Should -Be 2
        ($bytes[4..11] | Measure-Object -Sum).Sum | Should -Be 0
        Get-FlagState $bytes | Should -Be 'Enabled'
    }
}

Describe 'Split-CommandLine' {
    It 'splits a quoted path and its arguments' {
        $r = Split-CommandLine '"C:\Program Files\Razer\RazerAppEngine.exe" --autoStart=1 --launch-force-hidden=synapse'
        $r.Path | Should -Be 'C:\Program Files\Razer\RazerAppEngine.exe'
        $r.Arguments | Should -Be '--autoStart=1 --launch-force-hidden=synapse'
    }
    It 'handles an unquoted path with spaces and a switch' {
        $r = Split-CommandLine 'C:\Program Files (x86)\Browny02\Brother\BrStMonW.exe /AUTORUN'
        $r.Path | Should -Be 'C:\Program Files (x86)\Browny02\Brother\BrStMonW.exe'
        $r.Arguments | Should -Be '/AUTORUN'
    }
    It 'handles an unquoted path with no arguments and a trailing space' {
        $r = Split-CommandLine 'C:\Users\gregt\AppData\Local\OpenTokenUsage\opentokenusage.exe '
        $r.Path | Should -Be 'C:\Users\gregt\AppData\Local\OpenTokenUsage\opentokenusage.exe'
        $r.Arguments | Should -Be ''
    }
    It 'expands environment variables' {
        (Split-CommandLine '%SystemRoot%\system32\notepad.exe').Path | Should -Be (Join-Path $env:SystemRoot 'system32\notepad.exe')
    }
}

Describe 'Test-StartupConfig' {
    It 'accepts a valid config' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:one'; Tier = 0; OffsetSeconds = 3 }
            [pscustomobject]@{ Key = 'A:two'; Tier = 'Off' }
            [pscustomobject]@{ Key = 'A:three'; Tier = 'Leave' }
        )
        @(Test-StartupConfig $config).Count | Should -Be 0
    }
    It 'rejects an undefined tier, a bad word, a duplicate, and a negative offset' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:one'; Tier = 9 }
            [pscustomobject]@{ Key = 'A:two'; Tier = 'Maybe' }
            [pscustomobject]@{ Key = 'A:one'; Tier = 1 }
            [pscustomobject]@{ Key = 'A:four'; Tier = 1; OffsetSeconds = -1 }
        )
        @(Test-StartupConfig $config).Count | Should -Be 4
    }
    It 'rejects a negative MinimizeWindowSeconds' {
        $config = New-TestConfig @([pscustomobject]@{ Key = 'A:one'; Tier = 1; MinimizeWindowSeconds = -5 })
        @(Test-StartupConfig $config).Count | Should -Be 1
    }
}

Describe 'Get-LaunchProcessName' {
    It 'names the program a Run-key entry starts' {
        $entry = [pscustomobject]@{ Kind = 'RunKey'; Command = '"C:\Program Files\Bitwarden\Bitwarden.exe" --autostart' }
        Get-LaunchProcessName $entry | Should -Be 'Bitwarden'
    }
    It 'returns nothing for a Startup-folder shortcut' {
        $entry = [pscustomobject]@{ Kind = 'StartupFolder'; Command = 'C:\Users\x\Startup\Chrome.lnk' }
        Get-LaunchProcessName $entry | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-StartupConfigJson' {
    It 'round-trips tiers, entries, tier types, and notes' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:one'; Tier = 0; OffsetSeconds = 3; Note = 'first' }
            [pscustomobject]@{ Key = 'A:two'; Tier = 'Off' }
            [pscustomobject]@{ Key = 'A:three'; Tier = 'Leave'; Note = 'has "quotes" and \ slash' }
        )
        $config | Add-Member NotifyOnNewEntries $true
        $back = ConvertTo-StartupConfigJson $config | ConvertFrom-Json
        $back.NotifyOnNewEntries | Should -BeTrue
        @($back.Tiers).Count | Should -Be 3
        $back.Entries.Key | Should -Be @('A:one', 'A:two', 'A:three')
        $back.Entries[0].Tier | Should -Be 0
        $back.Entries[0].Tier | Should -Not -BeOfType [string]
        $back.Entries[1].Tier | Should -Be 'Off'
        $back.Entries[2].Note | Should -Be 'has "quotes" and \ slash'
    }
    It 'puts a blank line between tier groups and keeps one entry per line' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:one'; Tier = 0 }
            [pscustomobject]@{ Key = 'A:two'; Tier = 0 }
            [pscustomobject]@{ Key = 'A:three'; Tier = 1 }
        )
        $config | Add-Member NotifyOnNewEntries $false
        $text = ConvertTo-StartupConfigJson $config
        ($text -split '\r?\n' | Where-Object { $_ -match '"Key"' }).Count | Should -Be 3
        ($text -split '\r?\n' | Where-Object { $_ -eq '' }).Count | Should -Be 1
    }
}

Describe 'Get-LaunchPlan' {
    It 'orders by tier delay plus offset, then tier, then key' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:later'; Tier = 2 }
            [pscustomobject]@{ Key = 'A:wispr'; Tier = 0; OffsetSeconds = 3 }
            [pscustomobject]@{ Key = 'A:noise'; Tier = 0; OffsetSeconds = 0 }
            [pscustomobject]@{ Key = 'A:razer'; Tier = 1 }
        )
        $present = @('A:later', 'A:wispr', 'A:noise', 'A:razer' | ForEach-Object { New-TestPresent $_ })
        $plan = Get-LaunchPlan $config $present
        $plan.Key | Should -Be @('A:noise', 'A:wispr', 'A:razer', 'A:later')
        $plan.DueSeconds | Should -Be @(0, 3, 15, 30)
    }
    It 'skips Off, Leave, missing, and unmanaged entries' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:off'; Tier = 'Off' }
            [pscustomobject]@{ Key = 'A:leave'; Tier = 'Leave' }
            [pscustomobject]@{ Key = 'A:gone'; Tier = 1 }
            [pscustomobject]@{ Key = 'Task:x'; Tier = 1 }
            [pscustomobject]@{ Key = 'A:ok'; Tier = 1 }
        )
        $present = @(
            New-TestPresent 'A:off'; New-TestPresent 'A:leave'; New-TestPresent 'A:ok'
            New-TestPresent 'Task:x' -Managed $false
        )
        (Get-LaunchPlan $config $present).Key | Should -Be @('A:ok')
    }
    It 'carries MinimizeWindowSeconds into the plan, defaulting to zero' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:hide'; Tier = 1; MinimizeWindowSeconds = 120 }
            [pscustomobject]@{ Key = 'A:plain'; Tier = 1 }
        )
        $plan = Get-LaunchPlan $config @('A:hide', 'A:plain' | ForEach-Object { New-TestPresent $_ })
        ($plan | Where-Object Key -eq 'A:hide').MinimizeSeconds | Should -Be 120
        ($plan | Where-Object Key -eq 'A:plain').MinimizeSeconds | Should -Be 0
    }
}

Describe 'Format-RecentProcess' {
    It 'groups processes by name in start order, with seconds on the launch clock' {
        $start = [datetime]'2026-12-22T09:00:00'
        $processes = @(
            [pscustomobject]@{ Name = 'chrome'; StartTime = $start.AddSeconds(30.4) }
            [pscustomobject]@{ Name = 'Bitwarden'; StartTime = $start.AddSeconds(30.0) }
            [pscustomobject]@{ Name = 'chrome'; StartTime = $start.AddSeconds(30.9) }
        )
        Format-RecentProcess $processes $start | Should -Be 'Bitwarden x1 @30.0s; chrome x2 @30.4s'
    }
    It 'returns an empty string when nothing started' {
        Format-RecentProcess @() ([datetime]::Now) | Should -Be ''
    }
}

Describe 'Compare-StartupEntry' {
    It 'finds new entries and entries that disappeared' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:known'; Tier = 1 }
            [pscustomobject]@{ Key = 'A:removed'; Tier = 1 }
        )
        $present = @(New-TestPresent 'A:known'; New-TestPresent 'A:brandnew')
        $diff = Compare-StartupEntry $config $present
        $diff.Unassigned.Key | Should -Be @('A:brandnew')
        $diff.Missing | Should -Be @('A:removed')
    }
    It 'reports nothing when config and PC match' {
        $config = New-TestConfig @([pscustomobject]@{ Key = 'A:known'; Tier = 1 })
        $diff = Compare-StartupEntry $config @(New-TestPresent 'A:known')
        @($diff.Unassigned).Count | Should -Be 0
        @($diff.Missing).Count | Should -Be 0
    }
}

Describe 'Get-FlagAction' {
    It 'disables enabled entries in a tier or Off' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:tiered'; Tier = 1 }
            [pscustomobject]@{ Key = 'A:off'; Tier = 'Off' }
        )
        $present = @(New-TestPresent 'A:tiered'; New-TestPresent 'A:off')
        $actions = @(Get-FlagAction $config $present @())
        $actions.Action | Should -Be @('Disable', 'Disable')
    }
    It 'does nothing for entries that are already disabled' {
        $config = New-TestConfig @([pscustomobject]@{ Key = 'A:off'; Tier = 'Off' })
        @(Get-FlagAction $config @(New-TestPresent 'A:off' 'Disabled') @()).Count | Should -Be 0
    }
    It 'never touches Leave entries unless this script disabled them' {
        $config = New-TestConfig @(
            [pscustomobject]@{ Key = 'A:mine'; Tier = 'Leave' }
            [pscustomobject]@{ Key = 'A:users'; Tier = 'Leave' }
        )
        $present = @(New-TestPresent 'A:mine' 'Disabled'; New-TestPresent 'A:users' 'Disabled')
        $actions = @(Get-FlagAction $config $present @('A:mine'))
        $actions.Key | Should -Be @('A:mine')
        $actions.Action | Should -Be @('Enable')
    }
    It 'ignores unmanaged entries' {
        $config = New-TestConfig @([pscustomobject]@{ Key = 'Task:x'; Tier = 1 })
        @(Get-FlagAction $config @(New-TestPresent 'Task:x' -Managed $false) @()).Count | Should -Be 0
    }
}

Describe 'StartupOrchestrator.json' {
    It 'is valid and every numbered entry resolves to a tier' {
        $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'StartupOrchestrator.json') -Raw | ConvertFrom-Json
        @(Test-StartupConfig $config).Count | Should -Be 0
    }
    It 'starts Wispr Flow in the first tier, just after the noise filter' {
        $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'StartupOrchestrator.json') -Raw | ConvertFrom-Json
        $wispr = $config.Entries | Where-Object Key -eq 'Startup-User:Wispr Flow.lnk'
        $noise = $config.Entries | Where-Object Key -eq 'HKCU-Run:AMDNoiseSuppression'
        $wispr.Tier | Should -Be 0
        $wispr.OffsetSeconds | Should -BeGreaterThan $noise.OffsetSeconds
    }
}
