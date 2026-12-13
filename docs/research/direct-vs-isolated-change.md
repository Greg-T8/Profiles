# What separates a direct change from an isolated change in Profiles

Research for issue [#4](https://github.com/Greg-T8/Profiles/issues/4) (map: [#2](https://github.com/Greg-T8/Profiles/issues/2)). Evidence and mechanics only; the workflow decision belongs to the spec ticket.

Builds on [worktree-mechanics.md](./worktree-mechanics.md) (issue [#3](https://github.com/Greg-T8/Profiles/issues/3)), which established where worktrees land, how the split Git layout behaves, and how each area could be *loaded* from a worktree. This note does not repeat those findings; it cites them. Where this note re-verifies one of them, it says so.

Sources are cited inline. **Observed** means checked on this machine on 2026-12-13 (Windows 11 Pro 26300, Git 2.56.1.windows.2, PowerShell 7.7.1, Neovim 0.13.0). **Unverified** means no primary source was found. **Judgment** marks a conclusion the evidence does not settle.

## 1. The question, restated

A **direct change** is edited in the live checkout at `C:\Users\gregt\OneDrive\Apps\Profiles` and pushed straight to `main`. An **isolated change** is worked in a dedicated git worktree and merged through a pull request.

Three things need answering:

1. **What property separates them?** The issue's examples — a new PowerShell alias is direct, "a new type of service to the PowerShell profile that could interrupt it" is isolated — point at blast radius on the live environment, because this repo's files *are* the running configuration of the machine the author works on. Section 5 tests that hypothesis against the evidence and finds it needs one correction.
2. **Who makes the call?** Greg says, Claude proposes, or a rule decides.
3. **Does the threshold differ per profile area?** Section 6 goes area by area.

A note on the framing: the two labels bundle **four** independent choices — where the edit is made (live checkout vs. worktree), which branch it lands on (`main` vs. a topic branch), whether a human reviews before merge, and whether it is tried before going live. Today the repo treats these as one switch. Several findings below only make sense once they are separated, so this note keeps them apart and says which choice each piece of evidence bears on.

## 2. Evidence from this repo: what is actually live

### 2.1 The live surface, re-verified

The checkout is wired into the running machine by symlinks whose *targets* are repo files. Re-verified on 2026-12-13, extending the list in [worktree-mechanics.md §4](./worktree-mechanics.md):

| Live path | Link type | Repo target |
| --- | --- | --- |
| `Documents\PowerShell\profile.ps1` (`$PROFILE.CurrentUserAllHosts`) | SymbolicLink | `PowerShell\Profile\profile.ps1` |
| `~\.gitconfig` | SymbolicLink | `Git\.gitconfig` |
| `~\.git-hooks` (directory) | SymbolicLink | `Git\.git-hooks` |
| `%APPDATA%\Code\User\settings.json` | SymbolicLink | `VSCode\settings.json` |
| `%APPDATA%\Code\User\keybindings.json` | SymbolicLink | `VSCode\keybindings.json` |
| `%APPDATA%\Code\User\snippets` (directory) | SymbolicLink | `VSCode\snippets` |
| `%LOCALAPPDATA%\nvim` (directory) | SymbolicLink | `Neovim` |
| WT stable `LocalState\settings.json` | SymbolicLink | `Windows Terminal\wt_settings.json` |
| WT Preview `LocalState\settings.json` | SymbolicLink | `Windows Terminal\wt_preview_settings.json` |
| `%APPDATA%\Herdr\config.toml` | SymbolicLink | `Herdr\config.toml` |
| AgentDev WSL `~/.bashrc`, `~/.inputrc`, `~/.vimrc` | symlink | `Linux/.bashrc`, `Linux/.inputrc`, `Linux/.vimrc` |

Two entries are new relative to issue #3's note and both change the picture:

- **`~\.git-hooks` is a live symlink, and `core.hooksPath = ~/.git-hooks` is set in the global `~/.gitconfig`** — itself a symlink into the repo (observed; `git config --show-origin --get core.hooksPath` reports `file:C:/Users/gregt/.gitconfig`). `Git/.git-hooks/prepare-commit-msg` therefore runs on **every `git commit` in every repository on this machine**, not just in Profiles. Section 5.2 shows why this is the sharpest case in the repo.
- **The Linux area is live, not remote-only.** Issue #2 describes Linux areas as "tested only in the `AgentDev` WSL distribution"; observed, AgentDev's `~/.bashrc`, `~/.inputrc` and `~/.vimrc` are symlinks to `/mnt/c/Users/gregt/OneDrive/Apps/Profiles/Linux/…` (created 2026-12-07). Editing `Linux/.bashrc` in the live checkout changes AgentDev's next shell immediately. `Linux/.zshrc` and `Linux/.tmux.conf` are **not** linked there (observed).

### 2.2 What is inert

- **`draw.io`** — the live config is `%APPDATA%\draw.io\config.json`: a plain 52-byte file, not a link, last written 2025-08-08, and its content differs from `draw.io/draw.io.desktop.config.json` (observed). The repo copy is a **detached snapshot**. Editing it changes nothing on this machine until someone copies it over by hand. Last touched 2025-07-05 (`539d75b`).
- **`PowerShell/RemoteProfile/`, `Linux/bootstrap-linux.sh`, `Linux/init-linux.sh`** — not consumed locally. They are fetched from `raw.githubusercontent.com/Greg-T8/Profiles/main/...` by machines being bootstrapped (`Linux/bootstrap-linux.sh:21`, `PowerShell/RemoteProfile/bootstrap.ps1:20-22`, `Install-RemoteProfile.ps1:65` defaults `-Branch main`). They are inert *here* and production *there*: a push to `main` publishes them with no further step. This is the one place where the branch choice, not the edit location, carries the risk.
- **`PowerShell/Maintenance/`, `PowerShell/Modules/MSCloudProfile/`** — not loaded at shell start. `profile-cloud.ps1:114` imports the MSCloudProfile manifest lazily; the Maintenance scripts are invoked on demand.
- **`README.md`, `GLOSSARY.md`, `CLAUDE.md`, `docs/`, `PSScriptAnalyzerSettings.psd1`** — documentation and lint configuration; nothing executes them at shell start.
- **`OneMark/`** — gone from the tree; `.gitignore` still carries `OneMark/settings.config`. Last referenced 2026-11-07 (`3deff43`).

### 2.3 What executes at shell start, and what has side effects

`PowerShell/Profile/profile.ps1` (186 lines) sets `$ErrorActionPreference = 'Stop'` at line 37 and then dot-sources seven feature scripts in a fixed order: aliases, prompt, functions, cloud, readline, prompt-support, herdr (3,234 lines total). Within that:

- **Inert data, loaded but not run**: the alias table in `profile-aliases.ps1`, and `$script:ProfileGitSessionTips` — a 13-element array of literal strings (`profile-aliases.ps1:53-66`).
- **Interactive-session side effects**: `profile-readline.ps1` sets ~20 PSReadLine key handlers and Vi edit mode, all behind an interactivity gate (`profile-readline.ps1:19-26`). `profile-prompt.ps1:24` defines `function prompt`, which on every prompt writes an ANSI cursor sequence, probes for a Git work tree, and conditionally initialises Posh-Git and the AI-commit environment.
- **Process launches at load**: `profile-herdr.ps1` is the repo's own instance of the issue's "new type of service that could interrupt it." Under its gates it calls `Start-HerdrClient`, which does `Start-Process herdr.exe … -NoNewWindow -Wait` (lines 251, 254) — it **blocks the shell and hands the console to a TUI** during profile load, and can also replace `function global:prompt` (lines 333-345).
- **Network at load**: none. `profile-functions.ps1:583-586` has `Invoke-WebRequest`/`Invoke-RestMethod`, but inside a function body, not at load. `Get-AICommitMessage.ps1:227` calls OpenRouter — but from the Git hook, per commit (section 5.2).

The Herdr block is the single most instructive artefact in the repo, because of **how it was made safe**. It is wrapped in: a hard-coded Windows Terminal profile-ID gate (`$herdrPreviewProfileId`, line 17), `Test-HerdrAutostartEligibility` (host name, `UserInteractive`, `IsInputRedirected`, `HERDR_ENV`, an opt-out env var), a `$script:HerdrClientRunning` reentrancy guard, a bounded 50 × 100 ms readiness wait with the comment "Bound the wait so a failed server leaves PowerShell responsive," and a `catch` that downgrades any failure to `Write-Warning` with the comment "Keep the PowerShell prompt usable if integration initialization fails."

That is a precise, in-repo answer to "what makes this class of change different" — and the repo's existing answer was **defensive gating, not process isolation**. It was built directly: `2133dae` "Add Herdr client integration and testing framework for PowerShell" (4 files), then hardened over ~15 later direct commits (`c4551fc` disable on startup, `eabb95d` enable by default, `68a8289` limit to the Preview profile, `4abdae8` centralize the profile-ID gate).

### 2.4 What the history shows about current practice

Over 668 non-checkpoint commits (the `Agent host session … turn N` commits are an agent harness's checkpoints, not authored changes):

- **Zero merge commits** (`git log --merges` is empty). **One pull request ever** — [#1](https://github.com/Greg-T8/Profiles/pull/1), opened by Copilot from `copilot/fix-general-coding-guidelines` on 2025-11-12 and **closed, not merged** (observed via `gh`). Every authored change in this repo's history reached `main` directly.
- **Changes are small.** File counts per commit: 495 commits touch 1 file, 94 touch 2, 32 touch 3, 19 touch 4. Only 7 commits touch more than 9 files, and the largest (21 files) are the November 2026 profile refactors — `e70aa0f` "Refactor PowerShell profile scripts into a dedicated directory" (15 files), `659d8b3` (7), `811d091` (6).
- **Area touch counts** (files changed, all authored commits): PowerShell 421, VSCode 278, Linux 127, Neovim 150 (`Neovim` 71 + legacy `nvim` 79), Windows Terminal 43, OneMark 31, Herdr 15, Git 14, README 12, draw.io 4.
- **Cross-area commits are rare but real**: `68a8289` (PowerShell + Windows Terminal), `3737700` (Herdr + PowerShell + Windows Terminal), `6f1c4d6` (Neovim + PowerShell), `e34ef84` (VSCode + Windows Terminal).
- **Recovery is by fix-forward, not revert.** No `git revert` commits exist. Instead there are ~45 commits whose subject starts with `Fix`/`Restore`, several in tight arcs:
  - **The ble.sh arc, 2026-11-21.** `de6938c` "Add ble.sh for automatic history completion" → seven commits hardening it (`623b38f`, `47bf90d`, `73eca18`, `92821cd`, `baf871c`, `9fd1e7c`, `9903816`) → `a2cbc2a` "Remove ble.sh and restore Readline with fzf history search" — **all on the same day**. A whole third-party line-editor integration, exactly the "new type of service" class, was added to a live area, thrashed, and backed out within hours, directly on `main`.
  - **The bootstrap URL arc, 2026-09-26.** `2d93990` "Fix PowerShell bootstrap URL in README" → `99e47aa` "Restore legacy PowerShell bootstrap URL" — a break in the one surface that is published to other machines by a push.
  - Single-commit fixes to live loaders: `36410f2` "Fix UTF-8 BOM in profile script", `f592cc4` "Fix condition for loading custom functions in PowerShell profile", `75de370` "Fix personal configuration path in profile.ps1", `f82abcb` "Restore PSReadLine vi cursor after terminal apps", `cab1031` "Fix JSON formatting in settings.json".

So the de facto practice is: **everything is direct, changes are kept to one file, and breakage is absorbed by a same-day follow-up commit.** The ble.sh arc is the clearest evidence both *for* the issue's intuition (that class of change does thrash) and *against* the idea that the current process cannot survive it.

### 2.5 What the GitHub side can and cannot do today

Observed via `gh` on 2026-12-13:

- `main` is **not protected**: `GET /repos/Greg-T8/Profiles/branches/main/protection` returns `404 Branch not protected`.
- One ruleset exists, named **"Secure"**, with `enforcement: "disabled"`, created 2025-11-19, carrying only `deletion` and `non_fast_forward` rules. It has never been active and would not require a PR even if it were.
- **Zero GitHub Actions workflows** (`/actions/workflows` → `total_count: 0`).
- Repo is public, `allow_squash_merge: true`, `delete_branch_on_merge: false`, not a fork.

This matters for section 4: there is no automated check for a PR to gate on, so a PR today buys review and a staging commit, not verification.

## 3. Mechanics: what a worktree gives you

A linked worktree shares the repository and splits the working state. Per [git-worktree](https://git-scm.com/docs/git-worktree): "A git repository can support multiple working trees, allowing you to check out more than one branch at a time," and the new worktree is "linked to the current repository, sharing everything except per-worktree files such as `HEAD`, `index`, etc." On refs: "In general, all pseudo refs are per-worktree and all refs starting with `refs/` are shared," with the exceptions "refs inside `refs/bisect`, `refs/worktree` and `refs/rewritten` are not shared."

Three consequences for this repo:

1. **It isolates the file tree, which is exactly the live surface.** Because the live symlinks target paths *inside the primary checkout*, a worktree is the only mechanism that lets an edit exist on disk without being live. `git stash` does not: it "reverts the working directory to match the `HEAD` commit" ([git-stash](https://git-scm.com/docs/git-stash)) — the live files still change, just back to `HEAD`, and by default untracked files are not included (`-u`/`-a` add them, then "cleaned up with `git clean`"). Stash swaps which version is live; it does not stop a version being live.
2. **It does not isolate the object store or shared refs.** A commit made in a worktree is immediately present in the primary checkout's object database and `refs/heads/*`. Isolation is of the *working tree*, not of history.
3. **It is removable with a guard.** `git worktree remove` "refuses to remove an unclean worktree unless `--force` is used," and the main worktree cannot be removed. Claude Code locks agent worktrees ([worktree-mechanics.md §1](./worktree-mechanics.md)); per git-worktree, `lock` "prevents its administrative files from being pruned automatically. This also prevents it from being moved or deleted."

**The load-path caveat, which is decisive for PowerShell.** [worktree-mechanics.md §4](./worktree-mechanics.md) found that `profile.ps1` resolves its feature scripts from `$env:OneDriveConsumer/Apps/Profiles/PowerShell/Profile` *first*. Re-read at `profile.ps1:72-95`: confirmed, and the fallback to `$PSCommandPath`'s own directory only fires if that OneDrive path lacks `profile-aliases.ps1`. So **dot-sourcing a worktree's `profile.ps1` loads the worktree's entry point and the live feature scripts.** A worktree therefore isolates a PowerShell change from *being loaded by a new shell*, but does not yet let you *try* the worktree's version. That is issue [#5](https://github.com/Greg-T8/Profiles/issues/5)'s problem, and until it is solved, isolation for PowerShell buys containment without a trial.

## 4. Mechanics: what a PR gate buys on a solo repo

- **A PR can be required, but approval cannot be self-supplied.** "You can require that all changes to the target branch be associated with a pull request… The pull request doesn't necessarily have to be approved, but it must be opened" ([available rules for rulesets](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets)). But "Pull request authors cannot approve their own pull requests" ([approving a pull request with required reviews](https://docs.github.com/en/pull-requests/how-tos/review-pull-requests/approving-a-pull-request-with-required-reviews)). On a one-person repo, **required approvals ≥ 1 is unsatisfiable for anything Greg authors** — he would have to merge via the admin route, and the same page confirms "Repository owners and administrators can merge a pull request even if it hasn't received an approving review." Required approvals would be theatre; required-PR-with-zero-approvals would not.
  - A real asymmetry does exist: a PR **authored by Claude** can be approved by Greg. So "require a PR" is enforceable for agent-authored work and self-defeating for Greg's own. **Judgment:** this is the strongest argument for making the rule about *who authored it* as much as *what it touches*.
- **Status checks have nothing to check.** "all required status checks must pass before collaborators can merge changes into the branch" — but the repo has zero workflows (§2.5). A required check must be added before it can gate. **Judgment:** this is the highest-value missing piece; a workflow that runs PSScriptAnalyzer against `PSScriptAnalyzerSettings.psd1` and `pwsh -NoProfile -Command { [Parser]::ParseFile(...) }` over `PowerShell/Profile/*.ps1`, plus `jq`-style JSON parse checks on the VSCode and Windows Terminal settings, would catch most of the §2.4 fix-forward commits (`36410f2` BOM, `cab1031` JSON formatting) *before* they went live.
- **Bypass is always available to the owner.** "When you create a ruleset, you can allow certain users to bypass the rules in the ruleset." Combined with the admin-merge rule above, **no GitHub-side control is a hard constraint on Greg.** Rulesets here are a speed bump and a record, not a gate.
- **What branch protection cannot enforce at all**: it acts on refs on GitHub. It cannot stop an edit in the live checkout from taking effect, because the symlinks read the working tree, not `main`. **A direct edit is live before Git is involved at all.** This is the central mechanical fact of the whole question: the PR gate and the live surface are not in the same system.
- **Merge method matters for the fix-forward culture.** Squash "turns all commits in the pull request into one commit on the base branch"; merge "preserves every commit… and adds an explicit merge point" ([about pull request merges](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/incorporating-changes-from-a-pull-request/about-pull-request-merges)). The repo has `allow_squash_merge: true` and zero merge commits; squash would keep the existing one-commit-per-change shape of the log.

## 5. What recovery actually looks like when a direct change breaks the live environment

This is where the issue's hypothesis gets tested. Tested on this machine, 2026-12-13, using scratch files only.

### 5.1 PowerShell: the live shell survives its own broken profile

PowerShell profiles are scripts run at startup ([about_Profiles](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_profiles)), and `$PROFILE.CurrentUserAllHosts` on Windows is `$HOME\Documents\PowerShell\Profile.ps1`.

Observed, dot-sourcing a profile that sets `$ErrorActionPreference = 'Stop'`, defines one alias, then `throw`s:

- the alias defined **before** the throw survives;
- everything **after** the throw is lost;
- **the session is fully usable** (`2+2` evaluates).

Observed, a `prompt` function that throws: the session still runs commands.

And the documented escape hatch is unconditional: "To start PowerShell without profiles, use the **NoProfile** parameter of `pwsh.exe`" ([about_Profiles](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_profiles)). Verified: `pwsh -NoProfile` starts cleanly.

**So the issue's framing — "an edit to the live checkout can break the shell the author is using to fix it" — is not literally true for the PowerShell area.** A syntactically broken or throwing profile degrades the shell; it does not deny you one. The realistic worst cases are *degradation* (no aliases, no Vi mode, no prompt) and *hang* — the Herdr `Start-Process … -Wait` path, which can block a shell indefinitely waiting on a TUI, and which is bounded only by that hand-written 5-second readiness loop. **Unverified:** I did not induce a real Herdr hang, so the practical severity of that path is untested.

### 5.2 Git: the one area where a direct change blocks its own fix

`prepare-commit-msg` "is invoked by git-commit right after preparing the default log message, and before the editor is started," and "If the exit status is non-zero, `git commit` will abort" ([githooks](https://git-scm.com/docs/githooks)). Critically, the same page states the hook "is **not** suppressed by the `--no-verify` option" — unlike `pre-commit` and `commit-msg`, which it says "can be bypassed with the `--no-verify` option."

Verified empirically in a scratch repo (Git 2.56.1.windows.2) with a `prepare-commit-msg` that exits 1:

| Command | Result |
| --- | --- |
| `git commit -m …` | hook ran, **exit 1, no commit** |
| `git commit --no-verify -m …` | hook ran, **exit 1, no commit** |
| `git -c core.hooksPath= commit -m …` | **succeeded** |

Now apply that to this repo's actual hook. `Git/.git-hooks/prepare-commit-msg` runs `pwsh … -File Get-AICommitMessage.ps1`, which calls OpenRouter (`Get-AICommitMessage.ps1:177`, `:227`), and then:

```sh
if [ $AI_STATUS -ne 0 ] || [ -z "$MESSAGE" ]; then
    echo "AI failed to generate a commit message." >&2
    exit 1
fi
```

Because `core.hooksPath` is global and `~/.git-hooks` is a live symlink into the repo, a broken edit to either hook file **blocks `git commit` in every repository on the machine**, and `--no-verify` will not get you out. Recovery requires `git -c core.hooksPath= commit`, fixing the file, or unlinking — none of which an agent or a human would reach for without knowing this.

**This is the finding that corrects the hypothesis.** The discriminating property is not "blast radius on the live environment" in general — PowerShell has a large blast radius and a trivially available escape. It is narrower and sharper:

> **Does the changed code run inside the recovery path itself?**

For `Git/.git-hooks`, yes: committing the fix executes the broken thing. For PowerShell, no: `-NoProfile` sidesteps it. That distinction, not area size, is what makes Git the repo's genuinely dangerous area — and the history shows it has had **14 file-touches, ever**, with no gate of any kind.

A second-order case: a broken `Git/.gitconfig` is worse still, because it is parsed by every `git` invocation, including the one that would check it out again. **Unverified:** I did not corrupt `.gitconfig` to test, as the live file is the machine's global config. `git -c`/`GIT_CONFIG_GLOBAL=/dev/null` are the documented escapes but were not exercised here.

### 5.3 Neovim, VS Code, Windows Terminal

- **Neovim**: observed with a deliberately throwing `init.lua` under an isolated `XDG_CONFIG_HOME`/`NVIM_APPNAME` — Neovim prints `E5113: Lua chunk: … deliberate config break` with a stack traceback and **still starts and runs** (`NVIM STILL RUNNING`, exit 0). `nvim -u NONE` starts clean. Per [worktree-mechanics.md §4](./worktree-mechanics.md), Neovim is also the one area that can be fully run from a worktree via `XDG_CONFIG_HOME` + `NVIM_APPNAME`. A further wrinkle: `Neovim/lua/config/lazy.lua` derives its lockfile from `stdpath("config")`, so a worktree run with its own config path also writes its own lockfile — good for isolation, but it means a plugin change tried in a worktree updates the worktree's `lazy-lock.*.json`, which then has to come back through the branch.
- **VS Code**: a malformed `settings.json` is flagged, not fatal — the docs describe a write failure message, "Unable to write into user settings. Please open user settings to correct errors/warnings in it," and that "Errors due to incorrect setting names or JSON formatting are also highlighted" ([settings](https://code.visualstudio.com/docs/configure/settings)). **Unverified:** the docs do not state what VS Code does with an unparseable user settings file at startup, and I did not corrupt the live file to find out. Note the repo's `VSCode/settings.json` sets `security.workspace.trust.untrustedFiles: "open"` and `git.autofetch: true` (lines 844, 582) — settings with real effects beyond cosmetics.
- **Windows Terminal**: **Unverified.** Neither [install](https://learn.microsoft.com/en-us/windows/terminal/install) nor [troubleshooting](https://learn.microsoft.com/en-us/windows/terminal/troubleshooting) documents the behaviour on an invalid `settings.json`. Two documented facts do bear on recovery, and they cut against this area: the reset procedure is "delete your settings.json file. This action causes Windows Terminal to regenerate a `settings.json` file with the original default settings" — **which on this machine would delete the symlink and replace it with a real file, silently severing the link to the repo**; and `defaults.json` "is auto-generated and any changes to it will be ignored." Also relevant: the schema `https://aka.ms/terminal-profiles-schema` "is automatically injected," so VS Code validates the file during editing — a cheap pre-commit check already exists by accident.
- **Linux/AgentDev**: a broken `Linux/.bashrc` breaks AgentDev's interactive shells, but the recovery path is on the Windows side (`wsl -d AgentDev -- bash --norc`, or just editing from Windows). Blast radius is real but strictly contained to a distro the author is not working *from*.

## 6. Candidate dividing lines, as testable criteria

Each stated so it can be evaluated against a diff, with what the repo's own evidence says for and against.

### C1. "Does the changed file have a live symlink pointing at it?"

**Test:** path lookup against the table in §2.1. Fully deterministic; no judgment.
**For:** It is the only criterion that is both mechanically checkable and actually tracks whether an edit takes effect without any further action. It cleanly separates `draw.io` (inert, drifted since Aug 2025), `docs/`, `README.md`, `PowerShell/Maintenance/` from everything in §2.1.
**Against:** Far too coarse on its own. It puts a one-line alias addition (`bd1d713`, 1 file) and the Herdr service integration (`2133dae`) on the same side. 421 of the repo's PowerShell file-touches are to live files; a rule that isolates all of them isolates essentially the whole repo.
**Verdict:** necessary as a *gate on the gate* — a change that fails C1 should never be isolated — but not sufficient to classify the ones that pass.

### C2. "Does it execute at shell/editor start?"

**Test:** does the diff add or alter a *statement* in a start-time load path (`PowerShell/Profile/*.ps1` outside a function body; `Neovim/init.lua` and its `require` chain; `Linux/.bashrc`), as opposed to adding an element to a data structure or a function definition that nothing yet calls?
**For:** This is the criterion that actually separates the issue's two examples. An alias added to `profile-aliases.ps1`'s table, or a string pushed onto `$script:ProfileGitSessionTips`, is data consumed by code that already exists and is already exercised. `Start-HerdrClient`'s `Start-Process … -Wait` is a new statement on the load path with new failure modes. The repo's own commit shapes agree: the 495 single-file commits are overwhelmingly of the first kind.
**Against:** It is not decidable by pattern-matching in general. `3ed13a5` "Make Git alias previews opt-in and add explicit path filtering" touches one file in a live area and changes the *behaviour* of a Git wrapper the author uses constantly — data-shaped diff, behavioural blast radius. And `36410f2` "Fix UTF-8 BOM in profile script" broke a start path with a change that is invisible as a statement diff at all.
**Verdict:** the best discriminator of intent, and only partly automatable. An AST pass (`[System.Management.Automation.Language.Parser]::ParseFile`) can answer "did a statement appear at script scope?" deterministically; it cannot answer "could it interrupt the profile?"

### C3. "Is it reversible without a working shell / does the change run inside its own recovery path?"

**Test:** would fixing or reverting this change require executing it? Concretely: does it touch `Git/.git-hooks/*` or `Git/.gitconfig`?
**For:** This is the criterion §5 actually validated, and it is the one with a verified, surprising consequence (`--no-verify` does not save you). It is deterministic — a two-path allowlist. It correctly ranks the Git area above PowerShell despite PowerShell having 30× the churn.
**Against:** It is narrow. It isolates ~2% of the repo's history and says nothing about the other 98%. And it may be better solved by *mechanism* than by *process*: a `prepare-commit-msg` that failed open (exit 0 with a warning) instead of `exit 1` would remove the trap entirely, at the cost of the AI message. **Judgment:** fixing the hook's failure mode is probably a better investment than routing hook changes through PRs.
**Verdict:** a correct and cheap rule for a small, genuinely dangerous set.

### C4. "Does it touch more than one file or more than one area?"

**Test:** count paths and top-level folders in the diff. Fully deterministic.
**For:** It matches the observed grain perfectly — 495/668 commits are single-file — so a threshold of "≥2 areas" would have flagged only a handful of commits (`68a8289`, `3737700`, `6f1c4d6`, `e34ef84`) and the three November refactors. Cheap, legible, and it catches the refactors, which are the commits most likely to leave the live surface half-migrated.
**Against:** It is a proxy, and a weak one. `de6938c` "Add ble.sh for automatic history completion" — the single riskiest change in the history by outcome — touched **one file**. `e34ef84` touched two areas and was a cosmetic settings sync. Size correlates with blast radius only loosely here.
**Verdict:** useful as a secondary trigger for refactors, worthless as the primary test.

### C5. "Does it introduce a new external dependency or long-running process?"

**Test:** does the diff add an invocation of a binary, module, or network endpoint not already invoked by that area?
**For:** It is the generalisation of the issue's own second example and it catches the two worst arcs in the history — ble.sh (`de6938c`, a third-party line editor sourced into `.bashrc`) and Herdr (`2133dae`, an external TUI launched at profile load). Both were exactly "a new type of service that could interrupt it." Both thrashed.
**Against:** Partly detectable (a new `Start-Process`, `Import-Module`, `source`, `Invoke-RestMethod`, or `git clone` is greppable) but easy to evade and easy to false-positive on. And the repo's response to both was gating, not isolation — and the gating worked, in that Herdr still ships.
**Verdict:** **Judgment** — the single best predictor of thrash in this repo's history, and the one I would put most weight on, but it rests on two data points.

### C6. "Who authored it?"

**Test:** agent-authored vs. human-authored. Deterministic at the harness level.
**For:** It is the only criterion under which the PR gate has real force (§4: Greg cannot approve his own PR, but can approve Claude's). It also addresses the concurrency concern in issue #2 — parallel sessions editing the live checkout is a collision risk independent of blast radius, and worktrees solve it directly.
**Against:** It has nothing to do with risk. It would isolate an agent's one-line alias while letting a human push a new service straight to `main` — inverting the issue's own examples.
**Verdict:** orthogonal to the risk question, but probably the right *second* axis. Worth separating from the blast-radius rule rather than folding into it.

## 7. Per-area risk read

Ranked by the C3 question — does the change run inside its own recovery path — then by C1 and C2. "Thrash" is the §2.4 fix-forward evidence.

| Area | Live? | Runs at start? | In its own recovery path? | Churn | Read |
| --- | --- | --- | --- | --- | --- |
| `Git/.git-hooks/` | Yes (global `core.hooksPath`) | Per commit, machine-wide | **Yes** — verified | 14 | **Isolate by default.** Only area where `--no-verify` does not help. |
| `Git/.gitconfig` | Yes | Every `git` call | **Probably** (unverified) | 14 | **Isolate by default.** Parsed by the tooling that would recover it. |
| `PowerShell/Profile/` | Yes | Yes, 3,234 lines, incl. a blocking `Start-Process` | No — `-NoProfile` verified | 421 | **Split by C2/C5.** Alias/tip/data edits direct; new statements on the load path, new processes, new modules isolated. Worktree trial is blocked until the OneDrive-first lookup changes ([#5](https://github.com/Greg-T8/Profiles/issues/5)). |
| `Linux/.bashrc`, `.inputrc`, `.vimrc` | Yes, in AgentDev | Yes, per interactive shell | No — recovery is from Windows | 127 | **Mostly direct.** ble.sh shows the C5 class thrashes here too; `bash --norc` and a Windows-side editor keep it recoverable. |
| `Linux/bootstrap-*.sh`, `init-*.sh`, `PowerShell/RemoteProfile/` | No, locally | No | No | — | **Isolate on the branch axis, not the edit axis.** Inert here, but a push to `main` publishes them to every future bootstrap (`raw.githubusercontent.com/.../main/...`). `2d93990`→`99e47aa` is the precedent. This is the clearest case for requiring a PR while allowing a live edit. |
| `Neovim/` | Yes | Yes, but errors are non-fatal (verified) | No — `-u NONE` verified | 150 | **Direct, with worktree available.** The one area where a real trial already works today. Plugin/lockfile changes are the C5 case. |
| `VSCode/settings.json`, `keybindings.json` | Yes | At editor start | No — editor restart, or edit from any other tool | 278 | **Direct.** 1,355 + 757 lines of mostly declarative JSON. Main risk is a parse error (`cab1031`), which a cheap CI check would catch better than a PR would. |
| `Windows Terminal/*.json` | Yes (stable + Preview) | At terminal start | No, but **recovery is booby-trapped** — the documented reset deletes the file, severing the symlink | 43 | **Direct, with a caution.** Low complexity; the hazard is the recovery procedure, not the change. Worth documenting; isolation does not fix it. |
| `Herdr/config.toml` | Yes | At Herdr start | No | 15 | **Direct.** 86 lines of TOML, consumed by an app you can simply not start. |
| `draw.io/` | **No** — plain file, drifted since Aug 2025 | No | No | 4 | **Always direct.** Editing it is a no-op on this machine. If anything, the open question is whether to link it or drop it. |
| `docs/`, `README.md`, `GLOSSARY.md`, `CLAUDE.md`, `PSScriptAnalyzerSettings.psd1` | No | No | No | 15 | **Always direct.** |

Two cross-cutting notes:

- **The per-area threshold does differ, and not in proportion to size.** Git has 3% of PowerShell's churn and the highest risk. VSCode has 66% of PowerShell's churn and among the lowest. Any rule keyed on "how big is this area" or "how often do we change it" gets the ranking wrong.
- **A worktree is only worth its cost in an area where the change can actually be tried there.** Today that is Neovim (fully), Git hooks (a hook can be invoked directly against a scratch repo, as §5.2 did), and the bootstrap scripts (testable in a container). It is *not* PowerShell, VS Code, or Windows Terminal, per [worktree-mechanics.md §4](./worktree-mechanics.md). **Judgment:** isolating a PowerShell change today buys containment and a review point but no verification — which is a weaker case than the issue's framing assumes, and argues for fixing the feature-script lookup before leaning on worktrees for PowerShell.

## 8. Who decides

The issue offers three. They are not exclusive; the useful question is which *parts* of the decision each can own.

**Option A — Greg says.** Zero false positives on intent; he knows whether a change is exploratory. Matches the status quo exactly (668 direct commits). Costs: it is a decision per change, it does not scale to parallel agent sessions, and it leaves nothing for an agent to apply when working unattended. It also does not survive its own evidence — the ble.sh and bootstrap-URL arcs were authored under this regime.

**Option B — Claude proposes, Greg disposes.** An agent classifies and states its reasoning; Greg can override in one word. Fits the repo's existing agent-skill pattern (`CLAUDE.md` → `docs/agents/*.md`). Costs: an agent's risk judgment is exactly the thing least worth trusting on a machine it can break, and "Claude proposes" without a written criterion is just vibes with a confirmation step. It is only as good as the criteria in §6.

**Option C — a rule decides.** Deterministic, auditable, applies identically to a human and to three parallel sessions. Costs: every rule in §6 is either too coarse (C1, C4) or not fully decidable (C2, C5), so a pure rule either over-isolates (killing the one-file-direct grain that makes this repo pleasant to work in) or under-isolates (missing one-file changes like `de6938c`).

**What can be encoded deterministically**, with no judgment:

- **C1** — path → live/inert lookup. The table in §2.1 is the rule. Needs a committed manifest, because today it exists only as observed filesystem state; nothing in the repo records which paths are linked. *That manifest is probably the single most useful artefact this research implies.*
- **C3** — "touches `Git/.git-hooks/**` or `Git/.gitconfig`" → isolate. A two-path allowlist.
- **"Touches `PowerShell/RemoteProfile/**`, `Linux/bootstrap-linux.sh`, `Linux/init-*.sh`"** → must go through a PR regardless of where it was edited, because `main` publishes it.
- **C4** — path and area counts.
- **C6** — author.
- A **statement-level AST check** on `PowerShell/Profile/*.ps1`: did the diff add a statement at script scope (outside a `function` body)? `[System.Management.Automation.Language.Parser]::ParseFile` answers this exactly. Likewise a grep for newly introduced `Start-Process`, `Import-Module`, `Invoke-RestMethod`, `source`, `git clone` in a live start path. These are *triggers for a question*, not verdicts.

**What cannot be encoded:** C2's real question ("could it interrupt the profile?") and C5's ("is this dependency going to misbehave?"). Both require knowing what the new code *does*, and both of the repo's actual accidents were of this kind. A rule can reliably say "this diff adds a process launch to the profile load path — treat as isolated unless told otherwise"; it cannot say whether that launch is safe.

**Judgment, offered as such:** the shape that fits this evidence is a deterministic rule for the mechanical parts (C1 as a precondition, C3 and the publish-path rule as hard isolates, the AST/dependency triggers as automatic escalations), with Greg retaining a one-word override in both directions and Claude required to *state which rule fired* rather than to form its own risk opinion. That is option C for the decidable set and option A for the residue, with B reduced to reporting. But the evidence does not force this: 668 direct commits with no catastrophic loss is also a defensible argument that the current regime is correctly calibrated and the right fix is three CI checks, not a workflow.

## 9. Open questions and what the evidence cannot settle

1. **Severity of the Herdr hang path is untested.** I did not induce a failure in `Start-Process herdr.exe -NoNewWindow -Wait`. If that can hang a shell past its bounded wait, PowerShell's risk read in §7 is too generous.
2. **`Git/.gitconfig` corruption was not tested**, because the live file is the machine's global config. The §5.2 reasoning for it is inference from `core.hooksPath` behaviour, not observation.
3. **Windows Terminal's behaviour on invalid `settings.json` is undocumented** by Microsoft and untested here. The booby-trapped reset path (delete-to-restore severs the symlink) is documented and is the more actionable hazard.
4. **VS Code's startup behaviour on an unparseable user `settings.json`** is likewise undocumented on the settings page.
5. **No base rate for failure.** The history shows ~45 fix/restore commits in 668, but nothing records which of those were *noticed as a broken live environment* versus found later. Without that, "how often does a direct change actually hurt?" is unanswerable from the repo. A note in commit messages, or a label, would make the next version of this question answerable.
6. **The four bundled choices (§1) have never been varied independently here.** With one closed PR and zero merge commits, there is no local evidence at all about what a PR costs in friction or catches in practice. Everything in §4 is derived from GitHub's documentation, not from this repo's experience.
7. **Concurrency is a separate problem wearing this problem's clothes.** Issue #2 notes parallel sessions happen. Two sessions editing the live checkout collide regardless of blast radius, and worktrees fix that for reasons unrelated to risk. Whether "isolated" should mean "risky" or "concurrent" — or both, under one name — is a modelling decision this research cannot make; it may belong in `GLOSSARY.md`.
8. **Whether `draw.io` should be live at all** is unresolved. It is currently a drifted snapshot, which means neither direct nor isolated describes it usefully.
9. **The §2.1 manifest does not exist in the repo.** Every liveness claim in this note is observed filesystem state on one machine on one day. Nothing versions it, so nothing would notice if a link were severed — see the Windows Terminal reset path for exactly how that happens silently.
