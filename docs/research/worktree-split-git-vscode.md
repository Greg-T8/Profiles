# Worktree, Split Git Database, and VS Code Mechanics

Research notes for [Greg-T8/Profiles#3](https://github.com/Greg-T8/Profiles/issues/3).

Every claim below is followed by a link to the primary source that owns it: the Git
reference manual, the official Claude Code docs, the VS Code docs or the
`microsoft/vscode` git extension source, Neovim's own `runtime/doc`, and Microsoft
Learn for PowerShell, Windows Terminal and OneDrive.

Claims marked **(observed-local)** come from inspecting this machine or from a
throwaway repository built in the session scratchpad, not from documentation.
Anything that could not be grounded in a primary source is collected under
[Unverified / needs confirmation](#unverified--needs-confirmation).

## Summary

- **Claude Code CLI** creates worktrees at `<repo>/.claude/worktrees/<name>/` on a
  branch named `worktree-<name>`. The CLI has no setting for the location; only a
  `WorktreeCreate` hook replaces the placement. The **desktop app** defaults to the
  same path but exposes a **Worktree location** setting, which is what produced
  `C:\Users\gregt\LocalCode\_claude-worktrees` on this machine.
- **A split layout is fine for worktrees as long as `extensions.worktreeConfig`
  stays off.** Git applies a shared-config `core.worktree` to the main worktree
  only. Turning the extension on without moving `core.worktree` into the main
  worktree's `config.worktree` makes every linked worktree resolve its working tree
  to the main checkout — confirmed by experiment, and the exact failure Claude Code
  refuses a worktree for.
- **VS Code's setting is `git.detectWorktrees`** (default `false`), paired with
  `git.detectWorktreesLimit` (default `50`). Each worktree appears as its own
  repository in the Source Control Repositories view.
- **Every per-tool config override asked about exists and is documented**:
  `pwsh -NoProfile`, `code --user-data-dir` / `--extensions-dir` / `--profile`,
  `$NVIM_APPNAME`, and Windows Terminal portable mode via a `.portable` marker.

> This repository is **not** currently in a split layout. `.git` is a real
> directory inside OneDrive. See [Observed local state](#observed-local-state).

## 1. Where Claude Code creates worktrees, and whether that is configurable

### CLI

`--worktree` places the worktree inside the repository:

> `--worktree`, `-w` | Start Claude in an isolated git worktree at
> `<repo>/.claude/worktrees/<name>`. If you don't give a name, Claude Code
> generates one.

— [CLI reference](https://code.claude.com/docs/en/cli-reference)

The worktrees page repeats the path and names the branch:

> Pass `--worktree` or `-w` with a name to create a worktree and start Claude in
> it. By default, the worktree is created under `.claude/worktrees/<name>/` at your
> repository root, on a new branch named `worktree-<name>`.

It also gives the housekeeping advice this repo already follows:

> Add `.claude/worktrees/` to your `.gitignore` so worktree contents don't appear as
> untracked files in your main checkout.

— [Worktrees](https://code.claude.com/docs/en/worktrees)

**The CLI has no setting or environment variable for the location.** The documented
`worktree.*` settings are `baseRef`, `bgIsolation`, `location`, `sparsePaths` and
`symlinkDirectories`, and `worktree.location` is scoped to Desktop SSH sessions:

> `worktree.location`: "Choose where Desktop SSH sessions create their worktrees on
> a remote machine" (User only)

— [Settings reference](https://code.claude.com/docs/en/settings-reference)

The only documented way to move CLI worktrees is a hook:

> Configure a `WorktreeCreate` hook to replace the default `git worktree` logic
> entirely, including placing worktrees somewhere other than `.claude/worktrees/`.

— [Worktrees: Replace worktree creation with a hook](https://code.claude.com/docs/en/worktrees#replace-worktree-creation-with-a-hook)

Two constraints matter for a dotfiles repo under OneDrive:

- Symlinked paths are refused outright:
  > Claude Code refuses to create a worktree when `.claude`, `.claude/worktrees`, or
  > the worktree directory itself is a symlink, and the error names the symlinked
  > path.
- Removal does not follow links:
  > On Windows, removing a worktree doesn't delete files outside it. If a folder
  > inside the worktree is a link to somewhere else, such as an NTFS junction or a
  > directory symlink, Claude Code deletes only the link.

— [Worktrees](https://code.claude.com/docs/en/worktrees)

### Desktop app

The desktop app uses the same default but **is** configurable:

> Worktrees are stored in `<project-root>/.claude/worktrees/` by default. To store
> them in a custom directory instead, change the setting for your session type:
> - **Local sessions**: set **Worktree location** in **Settings > Code** or
>   **Settings > Claude Code**
> - **SSH sessions**: set **Worktree folder** on the SSH connection
>
> You can also set a **Branch prefix** in **Settings > Code** or **Settings >
> Claude Code**. Desktop prepends it to every worktree branch name.

— [Desktop: Run a session in its own worktree](https://code.claude.com/docs/en/desktop#run-a-session-in-its-own-worktree)

### Does `C:\Users\gregt\LocalCode\_claude-worktrees` match documented behaviour?

**(observed-local)** It does not match any *default*. The folder holds
per-project subfolders with randomly suffixed names:

```
C:\Users\gregt\LocalCode\_claude-worktrees\
├── Agent-Toolkit\wizardly-sammet-6727a5\
└── Deliverable_Accelerator\
    ├── 21-cleanup-archive-script-1d72e7\
    ├── 22-policy-wording-dbd309\
    ├── 3-exclude-people-image-010a8f\
    ├── accelerator-github-account-config-099bfa\
    └── release-notes-digest-34-24459a\
```

That `<root>\<project>\<name>-<hash>` shape is consistent with a desktop-app
**Worktree location** pointing at `C:\Users\gregt\LocalCode\_claude-worktrees`,
and inconsistent with the CLI default. The naming scheme itself is not documented
(see [Unverified](#unverified--needs-confirmation)).

For contrast, this repo's own CLI worktree sits at the documented default
**(observed-local)**:

```
C:/Users/gregt/OneDrive/Apps/Profiles/.claude/worktrees/agent-a214c59780c58710f
  branch worktree-agent-a214c59780c58710f, locked
```

The lock is documented behaviour:

> Claude Code takes a `git worktree lock` on the worktree it creates for an agent,
> so that concurrent cleanup can't remove it during the agent's first run.

— [Worktrees: Worktree locks and manual removal](https://code.claude.com/docs/en/worktrees#worktree-locks-and-manual-removal)

## 2. `git worktree` under a split layout (gitfile + `core.worktree`)

### How Git resolves the pieces

A `.git` **file** rather than a directory is the *gitfile* mechanism:

> Also you can have a plain text file `.git` at the root of your working tree,
> containing `gitdir: <path>` to point at the real directory that has the
> repository. This mechanism is called a *gitfile*.

— [gitrepository-layout](https://git-scm.com/docs/gitrepository-layout)

Each linked worktree gets its own private `$GIT_DIR` and a pointer back to the
shared one:

> Each linked worktree has a private sub-directory in the repository's
> `$GIT_DIR/worktrees` directory. […] Within a linked worktree, `$GIT_DIR` is set to
> point to this private directory […] and `$GIT_COMMON_DIR` is set to point back to
> the main worktree's `$GIT_DIR`. These settings are made in a `.git` file located
> at the top directory of the linked worktree.

— [git-worktree, DETAILS](https://git-scm.com/docs/git-worktree)

The two admin files:

> **worktrees/\<id\>/gitdir** — A text file containing the absolute path back to the
> .git file that points to here. This is used to check if the linked repository has
> been manually removed […]. The mtime of this file should be updated every time the
> linked repository is accessed.

> **commondir** — If this file exists, `$GIT_COMMON_DIR` will be set to the path
> specified in this file if it is not explicitly set. If the specified path is
> relative, it is relative to `$GIT_DIR`.

— [gitrepository-layout](https://git-scm.com/docs/gitrepository-layout)

So the resolution chain for a split layout is: worktree's `.git` gitfile →
`<real-git-dir>/worktrees/<id>` → its `commondir` (`../..`) → the real Git
directory. **Nothing in that chain passes through the main working tree**, which is
why the split layout is tolerated.

**(observed-local)** Confirmed in a throwaway repo: working tree at
`…/wtlab/tree`, real Git directory at `…/wtlab/gitdirs/repo.git`, `.git` gitfile
and `core.worktree` set. `git worktree add ../wt1 -b wt1` succeeded, and inside
`wt1`:

```
.git            -> gitdir: …/gitdirs/repo.git/worktrees/wt1
--git-dir        …/gitdirs/repo.git/worktrees/wt1
--git-common-dir …/gitdirs/repo.git
--show-toplevel  …/wtlab/wt1          <- correct, not the main tree
commondir        ../..
gitdir           …/wtlab/wt1/.git
```

### Does `core.worktree` in the shared config break worktrees?

**Not while `extensions.worktreeConfig` is off** — Git deliberately scopes it:

> By default, the repository `config` file is shared across all worktrees. If the
> config variables `core.bare` or `core.worktree` are present in the common config
> file and `extensions.worktreeConfig` is disabled, then they will be applied to the
> main worktree only.

**It breaks hard the moment you enable the extension without migrating:**

> Note that in this file, the exception for `core.bare` and `core.worktree` is gone.
> If they exist in `$GIT_DIR/config`, you must move them to the `config.worktree` of
> the main worktree. […] `core.worktree` should never be shared.

— [git-worktree, CONFIGURATION FILE](https://git-scm.com/docs/git-worktree)

Mechanics of the per-worktree file:

> `$GIT_DIR/config.worktree` — This is optional and is only searched when
> `extensions.worktreeConfig` is present in `$GIT_DIR/config`.

> `--worktree`: Similar to `--local` except that `$GIT_DIR/config.worktree` is read
> from or written to if `extensions.worktreeConfig` is enabled. If not it's the same
> as `--local`. Note that `$GIT_DIR` is equal to `$GIT_COMMON_DIR` for the main
> working tree, but is of the form `$GIT_DIR/worktrees/<id>/` for other working
> trees.

— [git-config](https://git-scm.com/docs/git-config)

> When `extensions.worktreeConfig` is enabled, the config file
> `.git/worktrees/<id>/config.worktree` is read after `.git/config` is.

— [git-worktree, DETAILS](https://git-scm.com/docs/git-worktree)

And a compatibility cost:

> Older Git versions will refuse to access repositories with this extension.

— [git-worktree, CONFIGURATION FILE](https://git-scm.com/docs/git-worktree)

**(observed-local)** The breakage reproduces exactly. With the split layout above,
running `git config extensions.worktreeConfig true` and leaving `core.worktree` in
the shared config:

```
main tree   --show-toplevel -> …/wtlab/tree   (expected)
worktree wt1 --show-toplevel -> …/wtlab/tree   (WRONG: the main tree)
worktree wt1 status           -> ## wt1 / M a.txt
```

The linked worktree now diffs the **main checkout's** files against its own index.
`git reset --hard` there would destroy the main working tree. Unsetting the
extension restored correct resolution immediately.

This is the same condition Claude Code explicitly guards against:

> In most cases the rest of the message says the directory's git metadata resolves
> into the main checkout: for example, its `.git` file points at the main
> repository's own `.git` directory, or git resolves its working tree to the main
> checkout through a `core.worktree` redirect. From such a directory, an ordinary
> git command such as `git reset --hard` would act on the main checkout instead of
> the worktree.

— [Worktrees: Claude Code refuses to use a worktree](https://code.claude.com/docs/en/worktrees#claude-code-refuses-to-use-a-worktree)

A split layout also trips Claude Code's filter-driver guard if the repository's own
config carries a conditional include:

> **`The repository git config has a conditional include (includeIf)`**: move the
> settings the `includeIf` in `.git/config` pulls in directly into that file, remove
> the `includeIf`, and retry. An `includeIf` in your global git config doesn't
> trigger this.

— [Worktrees: Git LFS files are pointer files](https://code.claude.com/docs/en/worktrees#git-lfs-files-are-pointer-files-in-a-worktree-claude-code-created)

### `git worktree repair`

> `git worktree repair [<path>...]`
>
> Repair worktree administrative files, if possible, if they have become corrupted or
> outdated due to external factors.
>
> For instance, if the main worktree (or bare repository) is moved, linked worktrees
> will be unable to locate it. Running `repair` in the main worktree will reestablish
> the connection from linked worktrees back to the main worktree.
>
> Similarly, if the working tree for a linked worktree is moved without using
> `git worktree move`, the main worktree (or bare repository) will be unable to
> locate it. Running `repair` within the recently-moved worktree will reestablish the
> connection. […]
>
> If both the main worktree and linked worktrees have been moved or copied manually,
> then running `repair` in the main worktree and specifying the new *\<path\>* of each
> linked worktree will reestablish all connections in both directions.

— [git-worktree, COMMANDS](https://git-scm.com/docs/git-worktree)

Manual equivalent, for reference:

> If you manually move a linked worktree, you need to update the `gitdir` file in
> the entry's directory. […] Better yet, run `git worktree repair` to reestablish the
> connection automatically.

— [git-worktree, DETAILS](https://git-scm.com/docs/git-worktree)

Relative-path linking is available and relevant to a sync-mounted tree whose drive
letter may differ between machines:

> `--relative-paths` / `--no-relative-paths`: Link worktrees using relative paths or
> absolute paths (default). Overrides the `worktree.useRelativePaths` config option.
> […] With `repair`, the linking files will be updated if there's an
> absolute/relative mismatch, even if the links are correct.

— [git-worktree, OPTIONS](https://git-scm.com/docs/git-worktree)

**(observed-local)** Moving the real Git directory from `gitdirs/repo.git` to
`gitdirs/moved.git` and rewriting the main `.git` gitfile left the linked worktree
dead:

```
fatal: gitfile does not point to a valid repository: …/wtlab/wt1/.git
```

`git worktree repair` from the main tree reported and fixed it:

```
repair: gitdir unreadable: …/gitdirs/moved.git/gitdir
repair: .git file broken: …/wtlab/wt1
```

and rewrote `wt1/.git` to the new path, after which `git status` worked again.
Note the knock-on effect: `git worktree list` then reported the **main** worktree's
path as the Git-directory path, because with the gitfile rewritten by hand there was
nothing left tying the main entry to `…/wtlab/tree`. Prefer `git worktree repair`
over hand-editing the gitfile.

Finally, a locked worktree is protected from pruning:

> **worktrees/\<id\>/locked** — If this file exists, the linked working tree may be on
> a portable device and not available. The presence of this file prevents
> `worktrees/<id>` from being pruned either automatically or manually by
> `git worktree prune`. The file may contain a string explaining why the repository
> is locked.

— [gitrepository-layout](https://git-scm.com/docs/gitrepository-layout)

### OneDrive pitfalls

Primary-source facts that bear on keeping a working tree (or worse, a Git
directory) inside OneDrive:

- Files On-Demand gives each file one of three states backed by a file attribute,
  and content is only materialised on demand:
  > With OneDrive Files On-Demand, files can be in one of three states. Each of
  > these states corresponds to a file attribute state. […] Pinning an online-only
  > file makes the sync app download the file contents, and unpinning a downloaded
  > file frees up space on the device by not storing the file contents locally.

  The states map to attributes as `Always available` → `attrib +p`,
  `Locally available` → `attrib -p`, `Online-only` → `attrib +u`. Enabling the
  feature requires the `Windows Cloud Files Filter Driver` (`CldFlt`) service.

  — [Set Files On-Demand states in Windows](https://learn.microsoft.com/en-us/sharepoint/files-on-demand-windows)

- OneDrive rejects names Git uses freely in some workflows:
  > The following characters aren't allowed in file and folder names […]: `" * : < > ? / \ |`

  and reserves specific names, the first of which is Git's own lock file:
  > These names aren't allowed for files or folders: `.lock`, `CON`, `PRN`, `AUX`,
  > `NUL`, `COM0 - COM9`, `LPT0 - LPT9`, `_vti_`, `desktop.ini`, any filename
  > starting with `~$`.

  — [Invalid file names and file types in OneDrive and SharePoint](https://support.microsoft.com/en-us/office/invalid-file-names-and-file-types-in-onedrive-and-sharepoint-64883a5d-228e-48f5-b3d2-eb39e07630fa)

  Git's own `index.lock`, `HEAD.lock` and `config.lock` are named `<thing>.lock`,
  not bare `.lock`, so the reserved-name rule does not hit them directly; but the
  `.lock` reservation is a documented hazard for any tool that writes a bare
  `.lock`. **This is the strongest documented argument for keeping the Git
  *database* outside OneDrive** even if the working tree stays in it.

- `.gitignore` in this repo already excludes `Desktop.ini` **(observed-local)**,
  which is on OneDrive's reserved list.

Claude Code adds one relevant refusal for synced or remote paths:

> **Says `its recorded path`**: if you can't open a folder on that path, restore
> your access to it. Otherwise recreate the worktree at a local path. Claude Code
> doesn't resume into a worktree at a network path.

— [Worktrees: Claude Code refuses to use a worktree](https://code.claude.com/docs/en/worktrees#claude-code-refuses-to-use-a-worktree)

## 3. How VS Code surfaces worktree status and diffs

### The real setting names

The setting asked about **does exist**. From the git extension's own manifest and
localisation file in `microsoft/vscode`:

| Setting | Type | Default | Description |
| :- | :- | :- | :- |
| `git.detectWorktrees` | `boolean` | `false` | "Controls whether to automatically detect Git worktrees." |
| `git.detectWorktreesLimit` | `number` | `50` | "Controls the limit of Git worktrees detected." |
| `git.worktreeIncludeFiles` | `array` | `[]` | "Configure patterns, using `.gitignore` syntax, for files and folders that are included when creating a new worktree. Only files and folders that match the patterns and are ignored by git […] will be copied to the newly created worktree." |
| `git.worktreeSymlinkFolders` | `array` | `[]` | "Configure patterns, using `.gitignore` syntax, for folders to symlink from the current checkout into newly created worktrees. Only folders that match the patterns and are ignored by git […] will be symlinked. Changes made through a symlink affect the folder in the current checkout." |
| `git.autoRepositoryDetection` | `boolean \| string` | `true` | "Configures when repositories should be automatically detected." |
| `git.repositoryScanMaxDepth` | `number` | `1` | "Controls the depth used when scanning workspace folders for Git repositories when `git.autoRepositoryDetection` is set to `true` or `subFolders`. Can be set to `-1` for no limit." |
| `git.repositoryScanIgnoredFolders` | `array` | `["node_modules"]` | "List of folders that are ignored while scanning for Git repositories when `git.autoRepositoryDetection` is set to `true` or `subFolders`." |
| `git.openRepositoryInParentFolders` | `string` | `"prompt"` | "Control whether a repository in parent folders of workspaces or open files should be opened." |
| `git.scanRepositories` | `array` | `[]` | "List of paths to search for Git repositories in." |
| `git.ignoredRepositories` | `array` | `[]` | "List of Git repositories to ignore." |

Sources:
[`extensions/git/package.json`](https://github.com/microsoft/vscode/blob/main/extensions/git/package.json)
for ids, types and defaults;
[`extensions/git/package.nls.json`](https://github.com/microsoft/vscode/blob/main/extensions/git/package.nls.json)
for the description strings (`package.json` stores `%config.<name>%` placeholders).

### Behaviour in the UI

The VS Code docs describe worktrees as first-class repositories in the Source
Control Repositories view:

- A worktree is "another working directory for the same repository"; worktrees share
  history but not working files or uncommitted changes, and Git will not allow the
  same local branch to be checked out in two worktrees at once.
- Creating one: "Open the **Source Control Repositories** view from the Source
  Control view", then the repository's **More Actions** menu → **Worktrees** →
  **Create Worktree**, which prompts for branch and location.
- Detection: by default VS Code lists only the worktrees you created from that view;
  enable `git.detectWorktrees` to pick up pre-existing ones, with
  `git.detectWorktreesLimit` capping how many ("The default value is 50.").
- Each worktree appears as its own repository entry in the view, and
  **Compare with Workspace** diffs a changed file in a worktree against the primary
  worktree.
- Removal: open the **primary** repository, not the worktree, and run
  **Git: Delete Worktree**. "Deleting a worktree removes its working directory, not
  its branch." Ignored files in it are deleted too; **Force Delete** discards
  modified or untracked files.
- `git.worktreeIncludeFiles` and `git.worktreeSymlinkFolders` are both marked
  experimental on this page. Of the symlink option: "A symlink shares the original
  folder", so changes through it affect every worktree linked to it.

— [Git branches and worktrees in VS Code](https://code.visualstudio.com/docs/sourcecontrol/branches-worktrees)

An experimental repository explorer with a dedicated **Worktrees** node, gated
behind `scm.repositories.explorer` and `scm.repositories.selectionMode`, shipped in
1.108 — [December 2025 (version 1.108) release notes](https://code.visualstudio.com/updates/v1_108).

### Multi-root workspaces

A multi-root workspace is a `.code-workspace` file with a `folders` array plus
workspace `settings`, and adding each worktree as a folder is the generic way to see
several checkouts at once —
[Multi-root Workspaces](https://code.visualstudio.com/docs/editing/workspaces/multi-root-workspaces).

Two interactions are worth noting for worktrees nested at
`.claude/worktrees/<name>`:

- `git.repositoryScanMaxDepth` defaults to `1`, so a nested worktree three levels
  down is **not** found by workspace scanning at the default depth; it is reached via
  `git.detectWorktrees` (worktree-aware) or by naming it in `git.scanRepositories`
  / adding it as a workspace folder.
- `git.openRepositoryInParentFolders` (default `"prompt"`) governs whether opening a
  worktree folder directly also opens the enclosing repository.

Both per
[`extensions/git/package.json`](https://github.com/microsoft/vscode/blob/main/extensions/git/package.json)
and the nls strings above.

**(observed-local)** `Profiles.code-workspace` is a single-folder workspace with an
empty settings block, and `*.code-workspace` is gitignored:

```json
{
	"folders": [ { "path": "." } ],
  "settings": {}
}
```

So no worktree-related VS Code setting is checked in today.

## 4. Loading each tool's config from a worktree without touching the live links

The goal: run a tool against the worktree's copy of a config file while the
machine's real symlinks keep pointing at the main checkout. All four mechanisms are
documented.

### PowerShell

Skip the installed profiles, then dot-source the worktree's profile by path:

> `-NoProfile | -nop` — Doesn't load the PowerShell profiles.

Related flags that help build a clean harness:

> `-NoExit | -noe` — Doesn't exit after running startup commands.

> `-File | -f` — […] The specified script runs in the local scope ("dot-sourced") of
> the new session, so that the functions and variables that the script creates are
> available in at new session.

> `-WorkingDirectory | -wd | -wo` — Sets the initial working directory by executing
> at startup. Any valid PowerShell file path is supported.

> `-SettingsFile | -settings` — Overrides the system-wide `powershell.config.json`
> settings file for the session. By default, system-wide settings are read from the
> `powershell.config.json` in the `$PSHOME` directory.

— [about_Pwsh](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_pwsh)

So a worktree test shell is:

```powershell
pwsh -NoProfile -NoExit -WorkingDirectory <worktree> -Command ". '<worktree>\PowerShell\Profile\<profile>.ps1'"
```

`-NoProfile` guarantees the live `$PROFILE` symlink is never read; the dot-source
loads the worktree copy into the session scope.

### VS Code

> `--user-data-dir <dir>` — "Specifies the directory that user data is kept in."
> "Can be used to run multiple isolated instances of VS Code with separate
> environments, settings, and extensions." "Also useful when running as root."
> "Overridden in Portable Mode by the `data` folder."

> `--extensions-dir <dir>` — "Set the root path for extensions." "Overridden in
> Portable Mode by the `data` folder."

> `--disable-extensions` — "Disable all installed extensions." "Extensions will
> still be visible in the **Disabled** section of the Extensions view but they will
> never be activated."

And for profiles:

> "You can launch VS Code with a specific profile via the `--profile` command-line
> interface option."

— [Command Line Interface (CLI)](https://code.visualstudio.com/docs/configure/command-line)

`--user-data-dir` is the right lever here: it relocates the whole `User/` tree
(which is where the live `settings.json` / `keybindings.json` symlinks live), so a
throwaway data dir seeded from the worktree leaves the real ones untouched.
`--profile` switches profiles **within** the normal user data dir, so it does not by
itself isolate you from the live files.

### Neovim

> The standard directories can be further configured by the `$NVIM_APPNAME`
> environment variable. This variable controls the sub-directory that Nvim will read
> from (and auto-create) in each of the base directories. For example, setting
> `$NVIM_APPNAME` to "foo" before starting will cause Nvim to look for configuration
> files in `$XDG_CONFIG_HOME/foo` instead of `$XDG_CONFIG_HOME/nvim`.
> `$NVIM_APPNAME` must be a name, such as "foo", or a relative path, such as
> "foo/bar".
>
> Note: In the help wherever `$XDG_CONFIG_…/nvim` is mentioned it is understood as
> `$XDG_CONFIG_…/$NVIM_APPNAME`.

— [`runtime/doc/starting.txt`, `$NVIM_APPNAME`](https://github.com/neovim/neovim/blob/master/runtime/doc/starting.txt)

Two consequences:

- `$NVIM_APPNAME` must be a **name or relative path**, not an absolute path. You
  cannot point it straight at `<worktree>/Neovim`; you need a directory (or link)
  under `$XDG_CONFIG_HOME` / `%LOCALAPPDATA%`, e.g. `NVIM_APPNAME=nvim-worktree`.
- It relocates data and state as well as config, so the throwaway instance will
  install its own plugins rather than reusing the live ones.

The same page documents a fully stateless invocation, useful for a smoke test:

> To run Nvim without creating any directories or data files:
> `NVIM_LOG_FILE=/dev/null nvim -n -i NONE`

### Windows Terminal

There is **no documented command-line flag or environment variable to point Windows
Terminal at an arbitrary settings file.** The documented paths are fixed per
distribution:

> - Terminal (stable / general release): `%LOCALAPPDATA%\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json`
> - Terminal (preview release): `%LOCALAPPDATA%\Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json`
> - Terminal (unpackaged: Scoop, Chocolatey, etc): `%LOCALAPPDATA%\Microsoft\Windows Terminal\settings.json`

— [Windows Terminal installation](https://learn.microsoft.com/en-us/windows/terminal/install)

Portable mode is the documented isolation mechanism:

> This officially supported mode of execution stores Windows Terminal settings in a
> `settings` folder next to `WindowsTerminal.exe`.
>
> The packaged or preinstallation kit distributions of Windows Terminal don't support
> portable mode. Portable mode runs only on Windows 10 version 2004 (10.019041) or
> higher.
>
> You need to enable portable mode manually. After you unzip the Windows Terminal
> download, create a file named `.portable` next to `WindowsTerminal.exe`.
>
> Windows Terminal automatically creates a directory named `settings` where it
> stores both settings and runtime state such as window layouts.
>
> You can restore the portable mode unpackaged installation to its original
> configuration, where settings are stored in
> `%LOCALAPPDATA%\Microsoft\Windows Terminal`, by removing the `.portable` marker
> file […].
>
> To refer to paths relative to the settings directory, use the environment variable
> `%WT_SETTINGS_DIR%`.

— [Windows Terminal Distribution Types](https://learn.microsoft.com/en-us/windows/terminal/distributions)

Also documented, and a lighter-weight option for splitting config:

> It is possible to create a JSON fragment extension in order to store profile data
> and color schemes in a separate file, which can be useful to prevent excessively
> large configuration files.

— [Windows Terminal installation](https://learn.microsoft.com/en-us/windows/terminal/install)

**Practical conclusion**: to test a worktree's `wt_settings.json` without touching
the live install, unzip an unpackaged Windows Terminal build into a scratch folder,
add `.portable`, and copy the worktree's settings into that build's `settings`
folder. The installed (packaged) Terminal on this machine is unaffected.

## Observed local state

All items here are **(observed-local)**, gathered from the repo and machine.

### Git layout — not split today

```
C:\Users\gregt\OneDrive\Apps\Profiles\.git     <- a real directory (hidden), not a gitfile
git rev-parse --git-dir          -> .git
git rev-parse --git-common-dir   -> .git
git rev-parse --show-toplevel    -> C:/Users/gregt/OneDrive/Apps/Profiles
```

The whole Git database therefore lives inside OneDrive. `.git/config` contains **no
`core.worktree`** and **no `extensions.worktreeConfig`**. Windows-relevant values it
does set: `core.filemode = false`, `core.symlinks = false`, `core.ignorecase = true`.

Note `core.symlinks = false`, which means Git in this clone will not create real
symlinks for symlink entries.

### Worktrees

```
C:/Users/gregt/OneDrive/Apps/Profiles                                            00f994b [main]
C:/Users/gregt/OneDrive/Apps/Profiles/.claude/worktrees/agent-a214c59780c58710f  00f994b [worktree-agent-…] locked
```

`.git/worktrees/agent-a214c59780c58710f/` contains `gitdir`, `commondir` (`../..`),
`locked`, `HEAD`, `index`, `logs/`, `refs/`, and a `CLAUDE_BASE` file.
There is **no `config.worktree`**, consistent with the extension being off.

`.gitignore` excludes `.claude/rules/personal/` (not `.claude/worktrees/`, which the
Claude Code docs recommend adding). `.worktreeinclude` carries two personal-rules
files into each new worktree, matching the documented
[`.worktreeinclude`](https://code.claude.com/docs/en/worktrees#copy-gitignored-files-into-worktrees)
behaviour.

That worktree already contains a sibling research note at
`.claude/worktrees/agent-a214c59780c58710f/docs/research/worktree-mechanics.md`,
which is where the only hits for "symlink" in the repo live, alongside `README.md`.

### Config directories

| Directory | Contents |
| :- | :- |
| `VSCode/` | `settings.json` (~49 KB), `keybindings.json` (~26 KB), `snippets/`, `.vscode/`, `.github/` |
| `PowerShell/` | `Profile/`, `RemoteProfile/`, `Modules/`, `Maintenance/`, `bootstrap.ps1`, `PSScriptAnalyzerSettings.psd1`, `PowerShell.code-workspace` |
| `Neovim/` | `init.lua`, `lua/`, `lazy-lock.nvim.json`, `lazy-lock.vscode.json` |
| `Windows Terminal/` | `wt_settings.json`, `wt_preview_settings.json` |
| `Git/` | `.gitconfig`, `.git-hooks/`, `README.md` |
| `docs/` | `agents/{domain,issue-tracker,triage-labels}.md` only — no `docs/research/` before this file |

The two Windows Terminal files are named for the stable and preview packages, which
matches the two documented package paths above.

### No symlink setup script found

A case-insensitive search for `symlink`, `New-Item … SymbolicLink` and `mklink`
across the repo matched only `README.md` and files inside the agent worktree — there
is **no checked-in script that creates the live links**. `PowerShell/bootstrap.ps1`
exists and is the likeliest place for that logic, but its contents were not read for
this note.

### Claude Code on this machine

- Version `2.1.341`.
- `~/.claude/settings.json` sets `model`, a `SessionStart` hook, a `statusLine`
  command, `enabledPlugins`, `extraKnownMarketplaces`, `modelSettings`, `theme` and
  `agentPushNotifEnabled`. It sets **no `worktree.*` key**, so the desktop
  **Worktree location** that produces `_claude-worktrees` is stored in desktop app
  settings rather than this file.
- `.claude/settings.local.json` in this repo is `{}`.

## Unverified / needs confirmation

- **The `_claude-worktrees` naming scheme.** The
  `<root>\<project>\<slug>-<6 hex>` layout observed under
  `C:\Users\gregt\LocalCode\_claude-worktrees` is not described in any Claude Code
  documentation page read for this note. The inference that it comes from the
  desktop app's **Worktree location** setting is consistent with
  [Desktop](https://code.claude.com/docs/en/desktop#run-a-session-in-its-own-worktree)
  but was not confirmed by reading the setting's current value. **Confirm by opening
  Settings > Code > Worktree location in the desktop app.**
- **`worktree.location` value format and whether it affects local sessions.** Only
  the one-line index description was retrieved from
  [Settings reference](https://code.claude.com/docs/en/settings-reference); that
  description scopes it to "Desktop SSH sessions", but the detailed section for the
  key was past the fetch limit. Whether a local desktop session's **Worktree
  location** writes this same key is **unverified**.
- **Whether the CLI honours any environment variable for worktree placement.** None
  was found in the CLI reference, worktrees page or settings-reference index.
  Treat "no such variable" as unverified-negative rather than proven.
- **OneDrive file locking vs. Git.** No Microsoft primary source was found stating
  that open or locked files fail to sync, or describing how the sync engine behaves
  toward a rapidly rewritten `index.lock`. The
  [invalid-names article](https://support.microsoft.com/en-us/office/invalid-file-names-and-file-types-in-onedrive-and-sharepoint-64883a5d-228e-48f5-b3d2-eb39e07630fa)
  does not mention it. The widely repeated advice to keep `.git` out of OneDrive is,
  as far as this research goes, **secondary-source only** — the documented hazards
  are the reserved `.lock` name, the invalid-character set, and Files On-Demand
  dehydration, not an explicit Microsoft statement about Git.
- **Known Folder Move / known-folder behaviour.** No Microsoft Learn page covering
  KFM was read for this note, so nothing is claimed about it.
- **Whether Files On-Demand dehydration can affect a `.git` directory in practice.**
  The three states and the `attrib` controls are documented; whether the sync engine
  ever dehydrates Git internals, and what Git does when it hits an online-only file,
  was **not verified**.
- **VS Code's exact behaviour with a worktree under a split layout.** No VS Code
  documentation or source was read describing how the git extension resolves a
  `core.worktree` redirect or a gitfile. Its worktree detection reads
  `git worktree list` output as far as the docs say, but this is **unverified**.
- **`git.detectWorktrees` default stated in prose.** The `false` default comes from
  [`extensions/git/package.json`](https://github.com/microsoft/vscode/blob/main/extensions/git/package.json)
  (authoritative); the
  [docs page](https://code.visualstudio.com/docs/sourcecontrol/branches-worktrees)
  only implies it.
- **`scm.repositories.explorer` / `scm.repositories.selectionMode`.** Reported from
  the [1.108 release notes](https://code.visualstudio.com/updates/v1_108) via search
  results; the settings' own descriptions and defaults in
  `extensions/scm/` or `src/vs/workbench/contrib/scm/` were not read.
- **`PowerShell/bootstrap.ps1`.** Not read. Whether it creates the live symlinks,
  and whether it can be pointed at a worktree, is unknown.
- **Nothing here was tested against the real split layout described in issue #3**,
  because this repo is not in that layout. The split-layout findings in
  [section 2](#2-git-worktree-under-a-split-layout-gitfile--coreworktree) come from a
  throwaway repository in the session scratchpad on the same machine and the same Git
  build, not from `Profiles` itself.
</content>
</invoke>
