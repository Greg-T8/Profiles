# ---------------------------------------------------------------------------
# Description   : Configure profile aliases and Git shortcuts.
# Context       : Personal PowerShell profile feature initialization.
# Author        : Greg Tate, with help from a coding agent
# Last Modified : 2026-12-28
# Revision History:
#   2026-12-28 - Add the cmtraceopen alias for the CMTrace Open log viewer.
#   2026-12-21 - Add the gila alias and -Email switch to show committer email in the Git log.
#   2026-12-19 - Add aliases for manually starting and monitoring File History backups.
#   2026-12-13 - Rename the File History status alias to cfh.
#   2026-12-13 - Add the cfs alias for File History status.
#   2026-12-12 - Add the cc alias for Clear-Host.
#   2026-12-12 - Add a formatted Git reflog shortcut.
#   2026-12-12 - Add the gittip alias for on-demand tips.
#   2026-12-12 - Add examples for the Git session tip.
#   2026-12-12 - Allow the Git add shortcut to stage selected paths.
#   2026-12-12 - Make Git command previews opt-in and add explicit path filtering.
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
# cc = Clear-Host                    ll = Get-ChildItem
# cfj = ConvertFrom-Json             gim = Get-InstalledModule
# cfh = Check-FileHistoryStatus
# sfh = Start-FileHistoryBackup       wfh = Wait-FileHistoryBackup
# rdn = Resolve-DNSName              uap = Use-AzProfile
# ugp = Use-MgProfile                gcap = Get-CurrentAzProfile
# gcgp = Get-CurrentMgProfile        uaps = Use-AzProfileSubscription
# gbs = Get-BillingSubscriptions     td = Get-TimeDifference
# tf = terraform                     he = herdr
# nv = nvim
# gs = Invoke-GitStatus              ga = Invoke-GitAdd
# gd = Invoke-GitDiff                gco = Invoke-GitCommit
# gpu = Invoke-GitPush               gf = Invoke-GitFetch
# gca = Invoke-GitCommitAddPush      sgr = Set-GitRepoRoot
# gil = Invoke-GitLog                gilr = Invoke-GitReflog
# gila = Invoke-GitLogEmail
# gittip = Show-GitSessionTip
# gb = Invoke-GitBranch              gw = Invoke-GitWorktree
# gwl = Show-GitWorktreeInventory    gws = Show-GitWorktreeStatus
# ghel = Show-GhFailedRunLog         adel = Show-AdoFailedRunLog
# dex = DockerExec                   dil = DockerImageList
# dcl = DockerContainerList          regctl = RegCtlCmd
# sa = skills-atlas                  cmtraceopen = CMTrace Open

# Keep one pool of copyable Git examples for automatic and on-demand tips.
$script:ProfileGitSessionTips = @(
    'gs -sb  |  Show compact status with branch and tracking info.'
    'gd --staged  |  Review exactly what is staged for commit.'
    'gd --stat  |  Summarize unstaged changes by file.'
    'ga --dry-run .  |  See what would be staged under the current directory.'
    'gco --dry-run  |  Check what would be included in a commit.'
    'gil -5  |  Show up to five commits in the all-refs graph.'
    'gil -Plain -5 --oneline  |  Show the last five commits on the current branch.'
    'gb --merged  |  Show local branches already merged into HEAD.'
    'gwl --count=5  |  Show the five most recently committed local branches and their worktrees.'
    'gws  |  Check branch and working-tree status across worktrees.'
    'gilr -5  |  Show five recent moves of HEAD in this worktree.'
    'git show --stat HEAD  |  See which files the current commit changed.'
    'git stash list  |  List saved stashes without applying them.'
)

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
. $script:ProfileAliasWriter -ProfileAliasName cc -ProfileAliasValue Clear-Host
. $script:ProfileAliasWriter -ProfileAliasName ll -ProfileAliasValue Get-ChildItem -ProfileAliasForce
Write-ProfileTime ('After first alias (Utility loaded: {0})' -f [bool](Get-Module -Name Microsoft.PowerShell.Utility))
. $script:ProfileAliasWriter -ProfileAliasName cfj -ProfileAliasValue ConvertFrom-Json
. $script:ProfileAliasWriter -ProfileAliasName cfh -ProfileAliasValue Check-FileHistoryStatus
. $script:ProfileAliasWriter -ProfileAliasName sfh -ProfileAliasValue Start-FileHistoryBackup
. $script:ProfileAliasWriter -ProfileAliasName wfh -ProfileAliasValue Wait-FileHistoryBackup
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
. $script:ProfileAliasWriter -ProfileAliasName cmtraceopen -ProfileAliasValue "$env:ProgramFiles\CMTrace Open\cmtrace-open.exe"


# Git aliases
# Display a random Git example without running it.
function Show-GitSessionTip {
    $gitSessionTip = Get-Random -InputObject $script:ProfileGitSessionTips
    Write-Host "Git tip: $gitSessionTip" -ForegroundColor Yellow
}
. $script:ProfileAliasWriter -ProfileAliasName gittip -ProfileAliasValue Show-GitSessionTip

# Separate shortcut controls from native Git arguments without binding Git's short flags.
function Get-GitShortcutOption {
    param(
        [object[]]$InputArguments,
        [switch]$AllowPath,
        [switch]$AllowPlain,
        [switch]$AllowEmail
    )

    # Keep native arguments and requested pathspecs in their original order.
    $gitArguments = [System.Collections.Generic.List[object]]::new()
    $gitPaths     = [System.Collections.Generic.List[string]]::new()
    $previewStyle = ''
    $usePlainLog  = $false
    $showEmail    = $false
    $literalTail  = $false

    # Stop interpreting shortcut controls after the caller's explicit Git separator.
    for ($index = 0; $index -lt $InputArguments.Count; $index++) {
        $argument = $InputArguments[$index]
        if ($literalTail) {
            $gitArguments.Add($argument)
        }
        elseif ($argument -eq '--') {
            if ($gitPaths.Count) {
                throw "Use either -Path or '--', not both."
            }
            $gitArguments.Add($argument)
            $literalTail = $true
        }
        elseif ($argument -eq '-ShowCommand') {
            $previewStyle = 'PowerShell'
        }
        elseif ($argument -eq '-ShowShellCommand') {
            $previewStyle = 'Shell'
        }
        elseif ($AllowPlain -and $argument -eq '-Plain') {
            $usePlainLog = $true
        }
        elseif ($AllowEmail -and $argument -eq '-Email') {
            $showEmail = $true
        }
        elseif ($AllowPath -and $argument -eq '-Path') {
            # Refuse an empty path list so a scoped commit cannot fall back to a normal commit.
            $index++
            if ($index -ge $InputArguments.Count) {
                throw '-Path requires at least one path.'
            }
            $pathValues = @($InputArguments[$index])
            if (!$pathValues.Count) {
                throw '-Path requires at least one path.'
            }
            foreach ($pathValue in [string[]]$pathValues) {
                if ([string]::IsNullOrEmpty($pathValue) -or $pathValue.StartsWith('-')) {
                    throw "-Path requires a path. Prefix paths starting with a dash with './'."
                }
                $gitPaths.Add($pathValue)
            }
        }
        else {
            $gitArguments.Add($argument)
        }
    }

    # Append explicit pathspecs without checking whether they still exist on disk.
    if ($gitPaths.Count) {
        $gitArguments.Add('--')
        $gitArguments.AddRange([object[]]$gitPaths.ToArray())
    }
    [pscustomobject]@{
        GitArguments = $gitArguments.ToArray()
        PreviewStyle = $previewStyle
        UsePlainLog  = $usePlainLog
        ShowEmail    = $showEmail
    }
}

# Print a copyable command in the requested syntax, wrapping only between arguments.
function Show-GitShortcutCommand {
    param(
        [object[]]$GitArguments,
        [string]$PreviewStyle
    )

    # Keep previews off the success stream and disabled unless requested.
    if (!$PreviewStyle) { return }
    $continuation = [char]96
    $quotePattern = '[''\u2018-\u201B]'
    $quoteEscape  = '$0$0'
    if ($PreviewStyle -eq 'Shell') {
        $continuation = '\'
        $quotePattern = "'"
        $quoteEscape  = "'\''"
    }

    # Keep shell-sensitive characters literal in the printed command.
    $commandLine = 'git'
    foreach ($argument in $GitArguments) {
        $token = [string]$argument
        if ($token -notmatch '\A[a-zA-Z0-9_./:+=-]+\z') {
            $token = "'" + ($token -replace $quotePattern, $quoteEscape) + "'"
        }

        # Reserve room for the continuation marker on wrapped lines.
        if ($commandLine.Length + 1 + $token.Length -gt 98 -and $commandLine.Length -gt 4) {
            Write-Host "$commandLine $continuation"
            $commandLine = "    $token"
        }
        else {
            $commandLine += " $token"
        }
    }
    Write-Host $commandLine
}

# Run a native Git shortcut with its existing defaults and optional command preview.
function Invoke-GitShortcut {
    param(
        [string[]]$Prefix,
        [object[]]$InputArguments,
        [string[]]$Suffix = @(),
        [string[]]$DefaultArguments = @(),
        [switch]$AllowPath
    )

    # Pass native Git arguments through untouched after processing shortcut controls.
    $options = Get-GitShortcutOption -InputArguments $InputArguments -AllowPath:$AllowPath
    $shortcutArguments = $options.GitArguments
    if ($shortcutArguments.Count -eq 0) {
        $shortcutArguments = $DefaultArguments
    }
    $gitArguments = $Prefix + $shortcutArguments + $Suffix
    Show-GitShortcutCommand -GitArguments $gitArguments -PreviewStyle $options.PreviewStyle
    git @gitArguments
}

# Show Git status for the repository or an explicitly selected set of paths.
function Invoke-GitStatus {
    Invoke-GitShortcut -Prefix 'status' -InputArguments $args -AllowPath
}
. $script:ProfileAliasWriter -ProfileAliasName gs -ProfileAliasValue Invoke-GitStatus

# Stage the current directory by default, or stage only the paths supplied.
function Invoke-GitAdd {
    Invoke-GitShortcut -Prefix 'add' -InputArguments $args -DefaultArguments '.' -AllowPath
}
. $script:ProfileAliasWriter -ProfileAliasName ga -ProfileAliasValue Invoke-GitAdd

# Show a native Git diff, optionally limited to explicit paths.
function Invoke-GitDiff {
    Invoke-GitShortcut -Prefix 'diff' -InputArguments $args -AllowPath
}
. $script:ProfileAliasWriter -ProfileAliasName gd -ProfileAliasValue Invoke-GitDiff

# Run a native Git commit, with a file-scoped commit only when paths are supplied.
function Invoke-GitCommit {
    Invoke-GitShortcut -Prefix 'commit' -InputArguments $args -AllowPath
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

# Show Git history in the preferred 20-commit all-reference format by default.
function Invoke-GitLog {
    $options = Get-GitShortcutOption -InputArguments $args -AllowPath -AllowPlain -AllowEmail
    $gitLogCommandArguments = $options.GitArguments

    # Keep the graph format unless the caller requests plain Git log.
    if (!$options.UsePlainLog) {
        # Insert the committer email after the date only when -Email is requested.
        $gitLogEmailFormat = ''
        if ($options.ShowEmail) {
            $gitLogEmailFormat = '%C(#98C379)%ce%Creset  '
        }

        $gitLogCommandArguments = @(
            '--graph'
            '--all'
            '-20'
            "--date=format-local:%Y-%m-%d %I:%M %p"
            "--pretty=format:%C(#E5C07B)%h%Creset  %C(#61AFEF)%ad%Creset  $gitLogEmailFormat%C(#ABB2BF)%s%Creset %C(auto)%d%Creset"
        ) + $gitLogCommandArguments
    }

    # Restore Git's revision/path separator when PowerShell consumes the caller's -- token.
    if ($gitLogCommandArguments -notcontains '--') {
        for ($gitArgumentIndex = 0; $gitArgumentIndex -lt $gitLogCommandArguments.Count; $gitArgumentIndex++) {
            if (Test-Path -LiteralPath $gitLogCommandArguments[$gitArgumentIndex] -PathType Leaf) {
                $gitLogCommandArguments = @($gitLogCommandArguments | Select-Object -First $gitArgumentIndex) +
                    @('--') +
                    @($gitLogCommandArguments | Select-Object -Skip $gitArgumentIndex)
                break
            }
        }
    }

    # Keep the optional preview separate from Git's log output.
    Show-GitShortcutCommand -GitArguments (@('log') + $gitLogCommandArguments) -PreviewStyle $options.PreviewStyle
    git log @gitLogCommandArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gil -ProfileAliasValue Invoke-GitLog

# Show the Git log shortcut with the committer email included.
function Invoke-GitLogEmail {
    Invoke-GitLog -Email @args
}
. $script:ProfileAliasWriter -ProfileAliasName gila -ProfileAliasValue Invoke-GitLogEmail

# Show reflog entries using the Git log shortcut's colors and local date format.
function Invoke-GitReflog {
    $options = Get-GitShortcutOption -InputArguments $args
    $gitReflogArguments = @(
        '-20'
        '--date=format-local:%Y-%m-%d %I:%M %p'
        '--pretty=format:%C(#E5C07B)%h%Creset  %C(#61AFEF)%ad%Creset  %C(#ABB2BF)%gd: %gs%Creset %C(auto)%d%Creset'
    ) + $options.GitArguments

    # Keep the optional preview separate from Git's reflog output.
    Show-GitShortcutCommand -GitArguments (@('reflog') + $gitReflogArguments) -PreviewStyle $options.PreviewStyle
    git reflog @gitReflogArguments
}
. $script:ProfileAliasWriter -ProfileAliasName gilr -ProfileAliasValue Invoke-GitReflog

# Show branch tracking details and forward additional Git branch options.
function Invoke-GitBranch {
    Invoke-GitShortcut -Prefix @('branch', '-vv') -InputArguments $args
}
. $script:ProfileAliasWriter -ProfileAliasName gb -ProfileAliasValue Invoke-GitBranch

# Show worktree details and forward additional worktree list options.
function Invoke-GitWorktree {
    Invoke-GitShortcut -Prefix @('worktree', 'list', '--verbose') -InputArguments $args
}
. $script:ProfileAliasWriter -ProfileAliasName gw -ProfileAliasValue Invoke-GitWorktree

# Show local branches and their worktree paths in the Git log color palette.
function Show-GitWorktreeInventory {
    $inventoryArguments = @(
        'for-each-ref'
        '--sort=-committerdate'
        '--format=%(color:#E5C07B)%(objectname:short)%(color:reset)  %(color:#61AFEF)%(committerdate:format-local:%Y-%m-%d %I:%M %p)%(color:reset)  %(color:#C678DD)%(refname:short)%(color:reset)  %(worktreepath)'
    )
    Invoke-GitShortcut -Prefix $inventoryArguments -InputArguments $args -Suffix 'refs/heads'
}
. $script:ProfileAliasWriter -ProfileAliasName gwl -ProfileAliasValue Show-GitWorktreeInventory

# Show the compact Git status of each accessible worktree.
function Show-GitWorktreeStatus {
    $options = Get-GitShortcutOption -InputArguments $args
    $listArguments = @('-c', 'core.quotePath=false', 'worktree', 'list', '--porcelain')
    Show-GitShortcutCommand -GitArguments $listArguments -PreviewStyle $options.PreviewStyle
    $worktreeList = @(git @listArguments)
    if ($LASTEXITCODE -ne 0) { return }

    # Query each path reported by Git without changing the current location.
    foreach ($worktreeLine in $worktreeList) {
        if ($worktreeLine -like 'worktree *') {
            $worktreePath = $worktreeLine.Substring(9)
            if ($worktreePath.StartsWith('"')) {
                Write-Warning "Skipping Git-quoted worktree path: $worktreePath"
                continue
            }
            $statusArguments = @('-C', $worktreePath, 'status', '--short', '--branch')
            if (!$options.PreviewStyle) {
                Write-Host $worktreePath
            }
            Show-GitShortcutCommand -GitArguments $statusArguments -PreviewStyle $options.PreviewStyle
            git @statusArguments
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
