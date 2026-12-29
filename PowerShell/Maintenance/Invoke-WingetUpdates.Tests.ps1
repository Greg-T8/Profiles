# Pester 5 tests for the App Installer update in Invoke-WingetUpdates.ps1. Nothing is installed or closed.
# Run: Invoke-Pester .\Invoke-WingetUpdates.Tests.ps1

BeforeAll {
    # Load only the functions under test, without running the update script.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-WingetUpdates.ps1'), [ref]$null, [ref]$null)
    $names = 'Get-StagedWinGetUtilityVersion', 'Test-OtherWinGetClient', 'Update-WinGetUtility'
    $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $names }, $true) |
        ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

    # Stand in for the commands that the functions call.
    function Update-PackageWithRestart { param($Package, $WinGetLogPath) }
    function Get-InstalledWinGetUtility { }
    function Test-ElevatedSession { }
    function Write-CMTraceLog { param([Parameter(ValueFromPipeline)]$Message, $Path, $Component) }
    function Get-AppxPackage { param([switch]$AllUsers, $Name) }
    function Add-AppxPackage { param([switch]$RegisterByFamilyName, $MainPackage, [switch]$ForceTargetApplicationShutdown) }

    $script:WinGetClientConfig = @{ AppxPackageName = 'Microsoft.DesktopAppInstaller'; AppxFamilyName = 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' }
    $script:Package = [pscustomobject]@{ Name = 'App Installer'; Id = 'Microsoft.AppInstaller' }
}

Describe 'Update-WinGetUtility' {
    BeforeEach {
        # Reproduce a blocked update: the new version is staged and the old one is registered.
        $script:Registered = '1.30.319.0'
        Mock Update-PackageWithRestart { [pscustomobject]@{ Succeeded = $false; Line = '  - original (error: still old)' } }
        Mock Get-InstalledWinGetUtility { [pscustomobject]@{ Version = $script:Registered } }
        Mock Test-ElevatedSession { $true }
        Mock Get-AppxPackage { [pscustomobject]@{ Version = '1.30.319.0' }; [pscustomobject]@{ Version = '1.30.320.0' } }
        Mock Get-CimInstance { }
        Mock Add-AppxPackage { $script:Registered = '1.30.320.0' }
    }

    It 'registers the staged version and reports the update' {
        $result = Update-WinGetUtility -Package $Package -WinGetLogPath 'x'
        $result.Succeeded | Should -BeTrue
        $result.Line | Should -Be '  - App Installer [Microsoft.AppInstaller] (1.30.319.0 -> 1.30.320.0)'
        Should -Invoke Add-AppxPackage -Times 1 -Exactly -ParameterFilter { $RegisterByFamilyName -and $ForceTargetApplicationShutdown -and $MainPackage -eq 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' }
    }
    It 'does nothing more when the normal update succeeds' {
        Mock Update-PackageWithRestart { [pscustomobject]@{ Succeeded = $true; Line = 'ok' } }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Line | Should -Be 'ok'
        Should -Invoke Add-AppxPackage -Times 0 -Exactly
    }
    It 'keeps the original error when nothing newer is staged' {
        Mock Get-AppxPackage { [pscustomobject]@{ Version = '1.30.319.0' } }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Line | Should -Match '\(error:'
        Should -Invoke Add-AppxPackage -Times 0 -Exactly
    }
    It 'keeps the original error when it cannot list staged packages' {
        Mock Get-AppxPackage { throw 'Access is denied.' }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Line | Should -Match '\(error:'
    }
    It 'keeps the original error when not elevated' {
        Mock Test-ElevatedSession { $false }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Line | Should -Match '\(error:'
    }
    It 'leaves the registration pending while <Name> from another client runs' -ForEach @(
        @{ Name = 'winget.exe'; Offset = 1 }
        @{ Name = 'WindowsPackageManagerServer.exe'; Offset = -1 }
    ) {
        $script:Other = [pscustomobject]@{ Name = $Name; CreationDate = (Get-Process -Id $PID).StartTime.AddMinutes($Offset) }
        Mock Get-CimInstance { $script:Other }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Line | Should -Match '^WARNING: .*1\.30\.320\.0 is staged, registration pending'
        Should -Invoke Add-AppxPackage -Times 0 -Exactly
    }
    It 'closes the server that this run started' {
        $script:Own = [pscustomobject]@{ Name = 'WindowsPackageManagerServer.exe'; CreationDate = (Get-Process -Id $PID).StartTime.AddSeconds(5) }
        Mock Get-CimInstance { $script:Own }
        (Update-WinGetUtility -Package $Package -WinGetLogPath 'x').Succeeded | Should -BeTrue
    }
    It 'reports a warning, not an error, when registration <Case>' -ForEach @(
        @{ Case = 'fails'; Action = { throw 'error 0x80073D02: in use' } }
        @{ Case = 'has no effect'; Action = { } }
    ) {
        Mock Add-AppxPackage $Action
        $result = Update-WinGetUtility -Package $Package -WinGetLogPath 'x'
        $result.Succeeded | Should -BeFalse
        $result.Line | Should -Match '^WARNING: .*registration pending'
        $result.Line | Should -Not -Match '\(error:'
    }
}
