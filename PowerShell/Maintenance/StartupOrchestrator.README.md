# Startup orchestrator

Staggers logon startup apps into delay tiers so priority apps, such as Wispr Flow, start first. Windows starts Run-key and Startup-folder apps together, a few seconds after the desktop loads, in no guaranteed order. This replaces that launch with a timed one driven by `StartupOrchestrator.json`.

## Use

```powershell
.\Invoke-StartupOrchestrator.ps1                 # report: timeline, Off/Leave, unassigned, pending changes (read-only)
.\Invoke-StartupOrchestrator.ps1 -Apply          # disable Windows' own launch, register the logon task
sudo pwsh -File .\Invoke-StartupOrchestrator.ps1 -Apply   # same, elevated, to include machine-wide entries
.\Invoke-StartupOrchestrator.ps1 -Adopt          # add every unassigned entry to the JSON as Leave
.\Invoke-StartupOrchestrator.ps1 -Launch -WhatIf # print the launch timeline without starting anything
.\Invoke-StartupOrchestrator.ps1 -Unregister     # remove the task and re-enable what this script disabled
```

`-Apply` is safe to repeat. Run it again after editing the JSON.

Task: `\Custom Tasks\Startup Orchestrator`. Runs `-Launch` at logon as the current user, **not elevated**, through `conhost --headless` (no window). It stays unelevated on purpose: apps it starts would otherwise run as administrator. It has no time limit, because a limit would stop the apps it launched.

## How it works

Each entry is identified by `Source:Name`, for example `HKCU-Run:OneDrive` or `Startup-User:Wispr Flow.lnk`.

| Source | Where it lives | Enabled flag |
|---|---|---|
| `HKCU-Run` | `HKCU\...\Run` | `HKCU StartupApproved\Run` |
| `HKLM-Run` | `HKLM\...\Run` | `HKLM StartupApproved\Run` (admin) |
| `HKLM-Run32` | `HKLM\...\WOW6432Node\...\Run` | `HKLM StartupApproved\Run32` (admin) |
| `Startup-User` | your Startup folder | `HKCU StartupApproved\StartupFolder` |
| `Startup-All` | the all-users Startup folder | `HKLM StartupApproved\StartupFolder` (admin) |
| `Task:` | non-Microsoft logon tasks | report only |
| `Packaged:` | enabled Store-app startup tasks | report only |

The **StartupApproved** flag is the same switch as Settings > Apps > Startup. The script sets it to disabled for every entry in a tier or Off, so Windows skips the entry and the orchestrator launches it instead. **You do not need to turn off "launch at login" inside each app.** The command is read from the Run value or shortcut at launch time, so updated install paths keep working.

Each logon, before launching, the script re-sets the disabled flag on managed entries, so an app that resets its own flag is corrected. Machine-wide entries cannot be corrected without elevation; the log notes them.

## Settings

`StartupOrchestrator.json`:

- `Tiers`: `Tier` number, `Name`, `DelaySeconds` after the task starts.
- `Entries`: `Key`, `Tier`, optional `OffsetSeconds` (added to the tier delay), optional `MinimizeWindowSeconds`, optional `Note`.
- `MinimizeWindowSeconds`: after launching the entry, watch this long for the app's window and minimize it once, without taking focus. For apps that show a window despite a "start hidden" flag, such as Bitwarden. Run-key entries only. The watch runs while later launches wait, so the window is caught within a quarter second. The log records when the window opened, which window was in the foreground, and which processes started in the 20 seconds before it (name, count, first start in seconds on the launch clock).
- `Tier` is a tier number, `"Off"` (disabled, never launched), or `"Leave"` (unmanaged; Windows or the vendor keeps launching it).
- `NotifyOnNewEntries`: toast when an entry appears that is not in the file.

Every entry on the PC should appear in the file. To enable something that is Off, change its tier. Moving an entry to `Leave` re-enables it only if this script disabled it; an entry you had disabled yourself stays disabled.

`Task:` and `Packaged:` entries can only be `Leave`: their state is owned by the vendor or by Store apps, so toggle those in Settings > Apps > Startup.

## New entries

Every run compares the PC with the JSON. Anything not in the file is **Unassigned**: it keeps starting the way Windows starts it, the report lists it with the date it was first seen, and the logon task shows one toast per new entry. Run `-Adopt` to add them as `Leave`, then edit their tier and run `-Apply`.

## Elevation

Machine-wide entries (`HKLM-*`, `Startup-All`) need one elevated `-Apply`. Without it they are skipped and still start through Windows. Nothing else needs elevation, and the logon task never prompts.

## Evidence

`%LOCALAPPDATA%\_StartupOrchestrator\`: `launch.log` (one line per launch with the actual time) and `state.json` (first-seen dates, entries this script disabled, entries already announced). A `-WhatIf` run writes nothing.

## Tests

`Invoke-Pester .\Invoke-StartupOrchestrator.Tests.ps1` covers the flag bytes, command-line splitting, config validation, launch ordering and offsets, new and missing entry detection, which flags to change, the JSON writer, and checks the shipped JSON.
