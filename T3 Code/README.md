# T3 Code

My T3 Code theme, keyboard shortcuts, and settings. You're welcome to use any of them.

## Use the theme

Sea Glass has a dark and a light version.

1. Copy [`themes/sea-glass.json`](themes/sea-glass.json) to `.t3\userdata\themes` in your user folder. Create the `themes` folder if it doesn't exist.
2. In T3 Code, open **Settings > Appearance** and select **Sea Glass**.

## Use the shortcuts

[`keybindings.json`](keybindings.json) is my complete list, including T3 Code's own defaults. Don't replace your file with it unless you want all of them. These are the ones I added:

| Shortcut | Action | Command |
|---|---|---|
| `Ctrl+Alt+J` / `Ctrl+Alt+K` | Next or previous thread | `thread.next`, `thread.previous` |
| `Ctrl+Alt+H` / `Ctrl+Alt+L` | Previous or next terminal, when the terminal has focus | `terminal.previous`, `terminal.next` |
| `Ctrl+Alt+H` / `Ctrl+Alt+L` | Back or forward, everywhere else | `navigation.back`, `navigation.forward` |
| `Ctrl+Alt+F` | Settle the thread, outside the terminal | `thread.settle` |
| `Alt+Shift+A` | Show or hide the sidebar | `sidebar.toggle` |
| `Alt+Shift+C` | Show or hide the terminal | `terminal.toggle` |
| `Alt+Shift+D` | Show or hide the right panel | `rightPanel.toggle` |
| `Alt+Shift+E` | Show or hide the thread panel | `threadPanel.toggle` |

## Use the settings

`settings.json` and `client-settings.json` hold only the settings I chose to share, so they are for reference. Don't replace your own files with them.

## How I maintain this folder

[`Invoke-T3SettingsExport.ps1`](../PowerShell/Maintenance/Invoke-T3SettingsExport.ps1) runs with my logon maintenance. It copies changes here and lists them in the maintenance log. I review the diff, then commit and push it myself.

- **Approved settings:** [`T3SettingsExport.json`](../PowerShell/Maintenance/T3SettingsExport.json) lists what is shared and what stays private. A setting or theme on neither list is named in the log and not copied.
- **Safety check:** nothing is copied if a value looks like a credential, an email address, or a user folder or name. The check can miss things, so the diff still needs a review.
- **Edits:** the next export overwrites changes made here to a settings, shortcut, or theme file. Change them in T3 Code instead.

```powershell
.\Invoke-T3SettingsExport.ps1                    # copy changes now
.\Invoke-T3SettingsExport.ps1 -Restore -WhatIf   # preview a restore
.\Invoke-T3SettingsExport.ps1 -Restore           # restore, with T3 Code closed
```

A restore merges the shared settings into T3 Code, and replaces the shortcuts and shared themes. It first saves the current files in `.t3\userdata\settings-backup-<date>`. Private settings, threads, and sign-ins are not in this repository, so it isn't a full backup.
