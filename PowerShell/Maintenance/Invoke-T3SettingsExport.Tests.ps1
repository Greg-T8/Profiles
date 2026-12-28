# Pester 5 tests for Invoke-T3SettingsExport.ps1, run against temporary folders.
# Run: Invoke-Pester .\Invoke-T3SettingsExport.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'CMTraceLog.ps1')
    $script:Script = Join-Path $PSScriptRoot 'Invoke-T3SettingsExport.ps1'

    # Run the export and return its exit code and log messages.
    function Invoke-TestExport {
        $env:MAINTENANCE_LOG_POINTER = Join-Path $Root 'pointer.txt'
        try { & (Get-Process -Id $PID).Path -NoProfile -File $Script -T3Path $T3 -SharePath $Share -ConfigPath $Config -LogDirectory (Join-Path $Root 'logs') *> $null }
        finally { $code = $LASTEXITCODE; $pointer = $env:MAINTENANCE_LOG_POINTER; $env:MAINTENANCE_LOG_POINTER = $null }
        [pscustomobject]@{ ExitCode = $code; Messages = @((Read-CMTraceLog (Get-Content $pointer)).Message) }
    }

    # Change one value in a T3 Code file.
    function Set-TestValue([string]$Name, [string]$Key, $Value) {
        $path = Join-Path $T3 $Name
        $data = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        $data[$Key] = $Value
        $data | ConvertTo-Json -Depth 20 | Set-Content $path
    }
}

Describe 'Invoke-T3SettingsExport' {
    BeforeEach {
        # Build a T3 Code folder, a Git repository, and an approved list.
        $script:Root   = Join-Path $TestDrive ([guid]::NewGuid())
        $script:T3     = Join-Path $Root 't3'
        $script:Share  = Join-Path $Root 'repo\T3 Code'
        $script:Config = Join-Path $Root 'config.json'
        $null = New-Item -ItemType Directory (Join-Path $T3 'themes'), $Share
        $null = git init --quiet (Join-Path $Root 'repo')
        '{"defaultTheme":"sea","providerInstances":{"x":{"token":"private-value"}}}' | Set-Content (Join-Path $T3 'settings.json')
        '{"fontSizeCode":13,"readAt":"2026-12-26T10:38:43.970Z","order":[],"one":["a"]}' | Set-Content (Join-Path $T3 'client-settings.json')
        '[{"key":"ctrl+j","command":"thread.next"}]' | Set-Content (Join-Path $T3 'keybindings.json')
        '{"name":"Sea","colors":{"text":"#fff"},"css":"a"}' | Set-Content (Join-Path $T3 'themes\sea.json')
        '{"settings.json":{"share":["defaultTheme"],"private":["providerInstances"]},"client-settings.json":{"share":["fontSizeCode","order","one"],"private":["readAt"]},"themes":["sea"]}' | Set-Content $Config
    }

    It 'copies approved settings and nothing else' {
        $result = Invoke-TestExport
        $result.ExitCode | Should -Be 0
        $result.Messages | Should -Contain 'Added: themes/sea.json'
        $result.Messages | Should -Contain 'Summary: T3 settings: 4 changes copied.'
        $result.Messages[-1] | Should -Be 'T3 settings export completed.'
        Get-Content (Join-Path $Share 'settings.json') -Raw | Should -Not -Match 'private-value|providerInstances'
        $client = Get-Content (Join-Path $Share 'client-settings.json') -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
        , $client.order | Should -BeOfType [array]
        , $client.one | Should -BeOfType [array]
    }
    It 'reports no changes on a second run but still lists files to review' {
        $null = Invoke-TestExport
        $result = Invoke-TestExport
        $result.Messages | Should -Contain 'Summary: T3 settings: 0 changes copied.'
        $result.Messages -match '4 uncommitted files to review' | Should -HaveCount 1
    }
    It 'names each changed value' {
        $null = Invoke-TestExport
        Set-TestValue 'client-settings.json' 'fontSizeCode' 14
        '[{"key":"ctrl+k","command":"thread.next"}]' | Set-Content (Join-Path $T3 'keybindings.json')
        $messages = (Invoke-TestExport).Messages
        $messages | Should -Contain 'Updated: client-settings.json: fontSizeCode 13 -> 14'
        $messages | Should -Contain 'Added: keybindings.json: {"key":"ctrl+k","command":"thread.next"}'
        $messages | Should -Contain 'Removed: keybindings.json: {"key":"ctrl+j","command":"thread.next"}'
    }
    It 'reports an unreviewed setting without copying it' {
        Set-TestValue 'settings.json' 'mcpServers' 'internal'
        (Invoke-TestExport).Messages -match 'not copied until added .*settings\.json mcpServers' | Should -HaveCount 1
        Get-Content (Join-Path $Share 'settings.json') -Raw | Should -Not -Match 'mcpServers'
    }
    It 'copies nothing when a value contains <Kind>' -ForEach @(
        @{ Kind = 'a token'; Value = 'ghp_abcdefghijklmnopqrstuvwxyz0123' }
        @{ Kind = 'random text'; Value = '45aecc795f7b4519052188430bcaecaec1903967' }
        @{ Kind = 'a URL credential'; Value = 'https://host/x?api_key=abc' }
        @{ Kind = 'an email address'; Value = 'someone@example.com' }
        @{ Kind = 'a user folder'; Value = 'D:\Users\someone\file' }
    ) {
        Set-TestValue 'client-settings.json' 'fontSizeCode' $Value
        $result = Invoke-TestExport
        $result.ExitCode | Should -Not -Be 0
        $result.Messages -match '^ERROR: client-settings\.json: fontSizeCode' | Should -HaveCount 1
        $result.Messages -join "`n" | Should -Not -Match ([regex]::Escape($Value))
        Get-ChildItem $Share | Should -BeNullOrEmpty
    }
    It 'keeps the shared copy when a T3 Code file is missing' {
        $null = Invoke-TestExport
        Remove-Item (Join-Path $T3 'keybindings.json')
        (Invoke-TestExport).Messages -match '^WARNING: keybindings\.json' | Should -HaveCount 1
        Join-Path $Share 'keybindings.json' | Should -Exist
    }
    It 'restores shared values, keeps private ones, and makes backups' {
        $null = Invoke-TestExport
        Set-TestValue 'client-settings.json' 'fontSizeCode' 20

        # Run in this process with T3 Code reported as closed.
        Mock Get-Process { }
        $restored = & $Script -Restore -T3Path $T3 -SharePath $Share -ConfigPath $Config
        $restored | Should -HaveCount 4
        $client = Get-Content (Join-Path $T3 'client-settings.json') -Raw
        $client | Should -Match '"fontSizeCode": 13'
        $client | Should -Match '2026-12-26T10:38:43\.970Z'
        Get-Content (Join-Path $T3 'settings.json') -Raw | Should -Match 'private-value'
        Get-Content ($restored.Backup -match 'client-settings') -Raw | Should -Match '20'
    }
}
