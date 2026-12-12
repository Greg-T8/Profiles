# ---------------------------------------------------------------------------
# Description   : Configure profile aliases and Git shortcuts.
# Context       : Personal PowerShell profile feature initialization.
# Author        : Greg Tate, with help from a coding agent
# Last Modified : 2026-12-12
# Revision History:
#   2026-12-12 - Rename worktree status and inventory aliases.
#   2026-12-12 - Rename branch and worktree shortcuts to gb and gw.
#   2026-12-12 - Add branch and worktree exploration shortcuts.
#   2026-12-12 - Preserve Git path arguments when PowerShell consumes --.
#   2026-12-12 - Remove author email from the Git log format.
#   2026-12-12 - Use the preferred 20-commit local-time Git log format.
#   2026-12-12 - Set the Git log shortcut to a seven-day custom graph view.
#   2026-12-12 - Add a configurable Git log shortcut.
#   2026-11-27 - Add the Git add-commit-push shortcut.
#   2026-11-27 - Add the Git fetch shortcut.
#   2026-11-24 - Add the skills-atlas CLI alias.
#   2026-11-11 - Use Set-Alias on Windows PowerShell for provider compatibility.
#   2026-11-11 - Extract feature from the PowerShell profile.
# ---------------------------------------------------------------------------

# Alias reference: alias = command
# ll = Get-ChildItem                 cfj = ConvertFrom-Json
# gim = Get-InstalledModule          rdn = Resolve-DNSName
# uap = Use-AzProfile                ugp = Use-MgProfile
# gcap = Get-CurrentAzProfile        gcgp = Get-CurrentMgProfile
# uaps = Use-AzProfileSubscription   gbs = Get-BillingSubscriptions
# td = Get-TimeDifference            tf = terraform
# he = herdr                         nv = nvim
# gs = Invoke-GitStatus              ga = Invoke-GitAdd
# gd = Invoke-GitDiff                gco = Invoke-GitCommit
# gpu = Invoke-GitPush               gf = Invoke-GitFetch
# gca = Invoke-GitCommitAddPush      sgr = Set-GitRepoRoot
# gil = Invoke-GitLog
# gb = Invoke-GitBranch              gw = Invoke-GitWorktree
# gwl = Show-GitWorktreeInventory    gws = Show-GitWorktreeStatus
# ghel = Show-GhFailedRunLog         adel = Show-AdoFailedRunLog
# dex = DockerExec                   dil = DockerImageList
# dcl = DockerContainerList          regctl = RegCtlCmd
# sa = skills-atlas

#region ALIASES

# Create profile aliases through the built-in Alias provider rather than Set-Alias.
$script:ProfileAliasWriter = {
    param(
        [Parameter(Mandatory)]
        [string]$ProfileAliasName,

        [Parameter(Mandatory)]
        [string]$ProfileAliasValue,

        [switch]$ProfileAliasForce,

        [System.Management.Automation.ScopedItemOptions]$ProfileAliasOptions = [System.Management.Automation.ScopedItemOptions]::None
    )

    # Use the alias cmdlet on Windows PowerShell, whose provider API differs.
    if ($PSVersionTable.PSEdition -ne 'Core') {
        $profileAliasParameters = @{
            Name  = $ProfileAliasName
            Value = $ProfileAliasValue
            Force = $ProfileAliasForce.IsPresent
        }
        if ($ProfileAliasOptions -ne [System.Management.Automation.ScopedItemOptions]::None) {
            $profileAliasParameters.Option = $ProfileAliasOptions
        }
        Set-Alias @profileAliasParameters
    }
    else {
        # Resolve the alias without loading a command-discovery module.
        $profileAliasProvider = $ExecutionContext.SessionState.InvokeProvider.Item
        $profileAliasPath = "Alias:$ProfileAliasName"
        $profileExistingAlias = if ($profileAliasProvider.Exists($profileAliasPath)) {
            $profileAliasProvider.Get($profileAliasPath)[0]
        }
        else {
            $null
        }

        # Create the alias when it does not already exist in this session.
        if ($null -eq $profileExistingAlias) {
            $profileAliasInfo = $profileAliasProvider.New($profileAliasPath, $null, $null, $ProfileAliasValue)[0]
            $profileExistingOptions = [System.Management.Automation.ScopedItemOptions]::None
        }
        else {
            $profileExistingOptions = $profileExistingAlias.Options
            $null = $profileAliasProvider.Set($profileAliasPath, $ProfileAliasValue, $ProfileAliasForce.IsPresent, $true)
            $profileAliasInfo = $profileAliasProvider.Get($profileAliasPath)[0]
        }

        # Apply a requested option or preserve the existing alias flags.
        if ($ProfileAliasOptions -ne [System.Management.Automation.ScopedItemOptions]::None) {
            $profileAliasInfo.Options = $ProfileAliasOptions
        }
        else {
            $profileAliasInfo.Options = $profileExistingOptions
        }
    }
}
Write-ProfileTime 'After alias helper definition'

# Dot-source the helper so its aliases remain in the profile scope.
Write-ProfileTime ('Before first alias (Utility loaded: {0})' -f [bool](Get-Module -Name Microsoft.PowerShell.Utility))
. $script:ProfileAliasWriter -ProfileAliasName ll -ProfileAliasValue Get-ChildItem -ProfileAliasForce
Write-ProfileTime ('After first alias (Utility loaded: {0})' -f [bool](Get-Module -Name Microsoft.PowerShell.Utility))
. $script:ProfileAliasWriter -ProfileAliasName cfj -ProfileAliasValue ConvertFrom-Json
. $script:ProfileAliasWriter -ProfileAliasName gim -ProfileAliasValue Get-InstalledModule
. $script:ProfileAliasWriter -ProfileAliasName rdn -ProfileAliasValue Resolve-DNSName
. $script:ProfileAliasWriter -ProfileAliasName uap -ProfileAliasValue Use-AzProfile
. $script:ProfileAliasWriter -ProfileAliasName ugp -ProfileAliasValue Use-MgProfile
. $script:ProfileAliasWriter -ProfileAliasName gcap -ProfileAliasValue Get-CurrentAzProfile
. $script:ProfileAliasWriter -ProfileAliasName gcgp -ProfileAliasValue Get-CurrentMgProfile
. $script:ProfileAliasWriter -ProfileAliasName uaps -ProfileAliasValue Use-AzProfileSubscription
. $script:ProfileAliasWriter -ProfileAliasName gbs -ProfileAliasValue Get-BillingSubscriptions
. $script:ProfileAliasWriter -ProfileAliasName td -ProfileAliasValue Get-TimeDifference
. $script:ProfileAliasWriter -ProfileAliasName tf -ProfileAliasValue terraform
. $script:ProfileAliasWriter -ProfileAliasName he -ProfileAliasValue herdr
. $script:ProfileAliasWriter -ProfileAliasName nv -ProfileAliasValue nvim -ProfileAliasOptions AllScope -ProfileAliasForce
. $script:ProfileAliasWriter -ProfileAliasName sa -ProfileAliasValue skills-atlas


# Git aliases
# Forward the Git status shortcut to git.exe while preserving optional arguments.
function Invoke-GitStatus {
	git status @args
}
. $script:ProfileAliasWriter -ProfileAliasName gs -ProfileAliasValue Invoke-GitStatus

# Stage the current directory with the Git add shortcut.
function Invoke-GitAdd {
	git add .
}
. $script:ProfileAliasWriter -ProfileAliasName ga -ProfileAliasValue Invoke-GitAdd

# Forward the Git diff shortcut to git.exe while preserving optional arguments.
function Invoke-GitDiff {
	git diff @args
}
. $script:ProfileAliasWriter -ProfileAliasName gd -ProfileAliasValue Invoke-GitDiff

# Forward the Git commit shortcut to git.exe while preserving optional arguments.
function Invoke-GitCommit {
	git commit @args
}
. $script:ProfileAliasWriter -ProfileAliasName gco -ProfileAliasValue Invoke-GitCommit

# Forward the Git push shortcut to git.exe while preserving optional arguments.
function Invoke-GitPush {
	git push @args
}
. $script:ProfileAliasWriter -ProfileAliasName gpu -ProfileAliasValue Invoke-GitPush

# Forward the Git fetch shortcut to git.exe while preserving optional arguments.
function Invoke-GitFetch {
	git fetch @args
}
. $script:ProfileAliasWriter -ProfileAliasName gf -ProfileAliasValue Invoke-GitFetch

# Display and run Git log with the preferred 20-commit all-reference format by default.
function Invoke-GitLog {
    $gitLogArguments = @($args)
    $usePlainLog = $false

    # Allow the caller to omit the default graph options for focused log queries.
    if ($gitLogArguments -contains '-Plain') {
        $usePlainLog = $true
        $gitLogArguments = @($gitLogArguments | Where-Object { $_ -ne '-Plain' })
    }

    if ($usePlainLog) {
        $gitLogCommandArguments = @($gitLogArguments)
    }
    else {
        $gitLogCommandArguments = @(
            '--graph'
            '--all'
            '-20'
            "--date=format-local:%Y-%m-%d %I:%M %p"
            "--pretty=format:%C(#E5C07B)%h%Creset  %C(#61AFEF)%ad%Creset  %C(#ABB2BF)%s%Creset %C(auto)%d%Creset"
        ) + @($gitLogArguments)
    }

    # Restore Git's revision/path separator when PowerShell consumes the caller's -- token.
    for ($gitArgumentIndex = 0; $gitArgumentIndex -lt $gitLogCommandArguments.Count; $gitArgumentIndex++) {
        if (Test-Path -LiteralPath $gitLogCommandArguments[$gitArgumentIndex] -PathType Leaf) {
            $gitLogCommandArguments = @($gitLogCommandArguments | Select-Object -First $gitArgumentIndex) +
                @('--') +
                @($gitLogCommandArguments | Select-Object -Skip $gitArgumentIndex)
            break
        }
    }

    # Show the effective command in reusable PowerShell-style quoting before Git output.
    $displayArguments = $gitLogCommandArguments | ForEach-Object { "'$(($_ -replace "'", "''"))'" }
    Write-Host ("git log {0}" -f ($displayArguments -join ' '))
    git log @gitLogCommandArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gil -ProfileAliasValue Invoke-GitLog

# Show branch tracking details and forward additional Git branch options.
function Invoke-GitBranch {
    $branchArguments = @('-vv') + @($args)
    $displayArguments = $branchArguments | ForEach-Object { "'$(($_ -replace "'", "''"))'" }
    Write-Host ("git branch {0}" -f ($displayArguments -join ' '))
    git branch @branchArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gb -ProfileAliasValue Invoke-GitBranch

# Show worktree details and forward additional worktree list options.
function Invoke-GitWorktree {
    $worktreeArguments = @('list', '--verbose') + @($args)
    $displayArguments = $worktreeArguments | ForEach-Object { "'$(($_ -replace "'", "''"))'" }
    Write-Host ("git worktree {0}" -f ($displayArguments -join ' '))
    git worktree @worktreeArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gw -ProfileAliasValue Invoke-GitWorktree

# Show local branches and their worktree paths in the Git log color palette.
function Show-GitWorktreeInventory {
    $inventoryArguments = @(
        '--sort=-committerdate'
        '--format=%(color:#E5C07B)%(objectname:short)%(color:reset)  %(color:#61AFEF)%(committerdate:format-local:%Y-%m-%d %I:%M %p)%(color:reset)  %(color:#C678DD)%(refname:short)%(color:reset)  %(worktreepath)'
    ) + @($args) + @('refs/heads')
    $displayArguments = $inventoryArguments | ForEach-Object { "'$(($_ -replace "'", "''"))'" }
    Write-Host ("git for-each-ref {0}" -f ($displayArguments -join ' '))
    git for-each-ref @inventoryArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gwl -ProfileAliasValue Show-GitWorktreeInventory

# Show the compact Git status of each accessible worktree.
function Show-GitWorktreeStatus {
    Write-Host "git -c core.quotePath=false worktree list --porcelain"
    $worktreeList = @(git -c core.quotePath=false worktree list --porcelain)
    if ($LASTEXITCODE -ne 0) { return }

    # Query each path reported by Git without changing the current location.
    foreach ($worktreeLine in $worktreeList) {
        if ($worktreeLine -like 'worktree *') {
            $worktreePath = $worktreeLine.Substring(9)
            if ($worktreePath.StartsWith('"')) {
                Write-Warning "Skipping Git-quoted worktree path: $worktreePath"
                continue
            }
            $displayPath = $worktreePath -replace "'", "''"
            Write-Host "git -C '$displayPath' status --short --branch"
            git -C $worktreePath status --short --branch
        }
    }
}
. $script:ProfileAliasWriter -ProfileAliasName gws -ProfileAliasValue Show-GitWorktreeStatus

# Stage changes, create a commit, and push it using native Git commands.
function Invoke-GitCommitAddPush {
	git add .
	git commit @args
	git push
}
. $script:ProfileAliasWriter -ProfileAliasName gca -ProfileAliasValue Invoke-GitCommitAddPush

. $script:ProfileAliasWriter -ProfileAliasName sgr -ProfileAliasValue Set-GitRepoRoot
. $script:ProfileAliasWriter -ProfileAliasName ghel -ProfileAliasValue Show-GhFailedRunLog

# Azure DevOps aliases
. $script:ProfileAliasWriter -ProfileAliasName adel -ProfileAliasValue Show-AdoFailedRunLog

# Docker aliases
. $script:ProfileAliasWriter -ProfileAliasName dex -ProfileAliasValue DockerExec
. $script:ProfileAliasWriter -ProfileAliasName dil -ProfileAliasValue DockerImageList
. $script:ProfileAliasWriter -ProfileAliasName dcl -ProfileAliasValue DockerContainerList
. $script:ProfileAliasWriter -ProfileAliasName regctl -ProfileAliasValue RegCtlCmd
Write-ProfileTime 'After aliases and Git shortcut functions'
#endregion
