# Tracker views

Two surfaces track the same issues in `Greg-T8/Profiles`:

- **Issue list views** — saved searches on the Issues tab. Fast, no setup, good for "what can I pick up".
- **The project** — [Profiles workflow](https://github.com/users/Greg-T8/projects/7), for fields, grouping and the dependency chain.

## Issue list views

Paste a query into the Issues search box, or open the link. Save one with **Save view** (new issues experience) so it appears in the left sidebar.

| View | Query |
| --- | --- |
| Ready to start — open, nothing blocking it | [`is:issue state:open -is:blocked -label:wayfinder:map`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+-is%3Ablocked+-label%3Awayfinder%3Amap) |
| Unclaimed and ready — the frontier | [`is:issue state:open -is:blocked -label:wayfinder:map no:assignee`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+-is%3Ablocked+-label%3Awayfinder%3Amap+no%3Aassignee) |
| Blocked — waiting on another issue | [`is:issue state:open is:blocked`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+is%3Ablocked) |
| Critical path — open issues that block others | [`is:issue state:open is:blocking sort:created-asc`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+is%3Ablocking+sort%3Acreated-asc) |
| Maps and epics — issues with sub-issues | [`is:issue state:open has:sub-issue`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+has%3Asub-issue) |
| Open questions — grilling tickets | [`is:issue state:open label:wayfinder:grilling`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+label%3Awayfinder%3Agrilling) |
| Needs triage | [`is:issue state:open label:needs-triage`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+label%3Aneeds-triage) |
| Agent-ready | [`is:issue state:open label:ready-for-agent -is:blocked`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+label%3Aready-for-agent+-is%3Ablocked) |
| Stale — untouched for two weeks | [`is:issue state:open updated:<2026-11-29`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aopen+updated%3A%3C2026-11-29) |
| Newest first | [`is:issue sort:created-desc`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+sort%3Acreated-desc) |
| Recently closed | [`is:issue state:closed sort:updated-desc`](https://github.com/Greg-T8/Profiles/issues?q=is%3Aissue+state%3Aclosed+sort%3Aupdated-desc) |

The dependency qualifiers (`is:blocked`, `is:blocking`, `has:sub-issue`) read GitHub's native issue dependencies, so they stay correct as long as blockers are recorded with `gh issue edit <n> --add-blocked-by <m>`.

From the CLI, the same queries run through `gh`:

```bash
gh issue list --search "state:open -is:blocked no:assignee"
gh search issues 'repo:Greg-T8/Profiles is:issue state:open is:blocked' --json number,title
```

The relative date views (`updated:<...`, `created:>...`) need their date edited as time passes; the rest are stable.

## The project

[Profiles workflow](https://github.com/users/Greg-T8/projects/7) (`Greg-T8` project 7), linked to this repo.

### Fields

| Field | Use |
| --- | --- |
| Status | `Blocked` / `Ready` / `In Progress` / `Done` — the manual mirror of the dependency state |
| Area | Workflow model, Git & worktrees, Issue tracker, PowerShell, Linux & WSL, VS Code, Docs & ADRs |
| Work type | Map, Research, Grilling, Decision/ADR, Spec, Task |
| Priority | P0 Now, P1 Next, P2 Later |
| Size | XS, S, M, L |
| Blocked by / Unblocks | Plain-text copy of the native dependencies, so the chain is readable in a table |
| Start date / Target date | Fill in to place an item on the Roadmap view |
| Created / Updated / Closed | Built-in timestamps |

### Views

| View | Layout | Shows |
| --- | --- | --- |
| All work | Table | Everything, every field |
| Next up | Table | `status:Ready,"In Progress" -is:closed` |
| Blocked | Table | `status:Blocked -is:closed`, with the blockers |
| By area | Table | Open work; group by **Area** in the view menu |
| Board | Board | Columns by Status |
| Newest first | Table | Created / Updated / Closed; sort by **Created** descending |
| Dependency chain | Table | Parent issue, sub-issue progress, Blocked by, Unblocks |
| Roadmap | Roadmap | Start date → Target date |

Grouping, sorting and slicing are not settable through the API; set them once in the view menu and GitHub remembers them.

### Keeping it current

```bash
gh project item-add 7 --owner Greg-T8 --url <issue-url>
gh project item-list 7 --owner Greg-T8
gh issue edit <child> --add-blocked-by <blocker>   # native dependency
```

New issues are not added to the project automatically. Either add them with the command above, or turn on the project's built-in **Auto-add to project** workflow (Project → ⋯ → Workflows → Item added to repository) so every new issue in `Greg-T8/Profiles` lands in it.
