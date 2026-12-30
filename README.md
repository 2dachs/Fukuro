# Fukuro

**English** | [日本語](README.ja.md)

Fukuro is a lightweight, native menu bar app for macOS 14+ that watches your disk space and the caches of AI and developer tools — Claude Code, Codex, Cursor, Ollama, Hugging Face, npm, Homebrew and more. It tells you before they fill your drive, and helps you clean them up carefully.

> **Note:** the app's interface is currently **Japanese only**.

- **Platform**: macOS 14.0 (Sonoma) or later
- **Dependencies**: none (Swift / AppKit / SwiftUI, a single process)
- **Telemetry**: none. History and logs stay on your Mac.

## Screenshots

| AI cache list | Suggestions | Cleanup confirmation |
|---|---|---|
| ![AI cache list](docs/screenshots/popover.png) | ![Suggestion cards](docs/screenshots/suggestions.png) | ![Confirmation sheet](docs/screenshots/confirm-sheet.png) |

All data shown is fictitious sample data.

## Features

### Find and clean AI and developer tool caches (46 built-in rules)

- **Suggestion cards** group orphaned work data, abandoned git worktrees, old revisions and stale dependency folders, largest first (up to four).
- **Partial cleanup by age**: clean only conversation sessions and history older than 30, 90 or 180 days. Files modified after the scan are excluded.
- **Re-checked right before cleaning**: if the reason an item was listed no longer holds, it is left alone and the reason is shown.
- **Targeted detection**:
  - **Ollama**: measures only the space a model does not share, and removes models only with `ollama rm`. Unreferenced blobs are offered only while Ollama is not running.
  - **Hugging Face**: old revisions that no ref points to.
  - **Claude Code / Codex / Cursor / VS Code / Windsurf**: data whose project folder no longer exists. It can contain conversation history, so it is never selected by default or auto-cleaned. Claude Code's `memory/` is never touched.
  - **Abandoned git worktrees**: only idle linked worktrees on a branch with no uncommitted changes, removed with `git worktree remove` (no `--force`). Git-ignored files such as `.env` are deleted with the folder, and the confirmation says so.
  - **Project dependency folders** (`node_modules`, `.venv`, `target`, `.next`, `.build`, `Pods`, …): only inside project folders you approved, only when idle and re-creatable from a lockfile or manifest. Folders tracked by git cannot be cleaned.
- **Unclassified caches and duplicate models**: finds other caches of 500 MB or more (once a day), and identical model files across Ollama, Hugging Face, LM Studio and MLX (shown in Finder only).
- **"Safely reclaimable" is what the confirmation sheet preselects.** Caches of tools that are running are left out and shown separately.
- Commands whose savings cannot be known in advance (such as `pnpm store prune`) show the total size and are not counted as safely reclaimable.

### Growth monitoring and alerts

- Background checks of AI caches only: off, daily (default) or weekly.
- Shows the change over the last 7 days. Rules added, enabled or disabled in between are left out of the comparison.
- Alerts, with hysteresis and at most one repeat every 7 days until cleared:
  - Low disk space: under 20 GB or 10% free
  - AI cache growth: +5 GB or more in 7 days
  - Safely reclaimable: 10 GB or more
- Notifications are **off by default**. Alerts also appear in the popover.

### Auto-clean (off by default)

- Runs only if you turn it on and pick individual rules from the **safe** tier.
- **Only moves items to the Trash.** No official commands, no permanent deletion. Space is freed when you empty the Trash.
- Waits until at least 100 MB is eligible, and skips tools that are running. Rules whose tool Fukuro cannot check for running (npm, pip, Homebrew and other package managers, and user rules without `process`) are not offered for auto-clean.

### Home folder sizes

The Storage tab scans your home folder on demand, lists large folders and files, and can reveal them in Finder or move them to the Trash.

## Safety design

1. **Nothing is deleted without your consent.** Manual cleanup always goes through a confirmation sheet. Auto-clean is opt-in and limited as described above.
2. **Three safety tiers**:
   - **Safe**: caches and logs that are regenerated automatically. Only this tier is preselected (except for running tools).
   - **Needs re-download**: models, virtual machines, dependency folders. Not preselected.
   - **Loses history**: conversation history and workspace state. Not preselected, even if the project is gone.
3. **Path guard**: right before deleting, each target must be under an allowed root, must not escape through a symlink, and must not be a protected root itself.
4. **Official commands are manual only.** For caches whose rule declares an official cleanup command (such as npm or uv), confirmed manual cleanup prefers it. Homebrew is an exception: `brew cleanup` also removes old versions of installed software, so Fukuro never runs it and only moves re-downloadable cache folders to the Trash. What a command deletes does not go to the Trash and cannot be restored; the sheet says so. Outside the safe tier, a failed command never falls back to the Trash.
5. **Trash ledger**: Fukuro records what it moved to the Trash. Permanent deletion is off by default, and even when enabled it removes only items that still match the record. A different item with the same name, an item you put back and trashed again, or a folder whose contents changed is kept, as is anything whose date or contents cannot be read. Changes are detected from names, sizes, dates and similar metadata (Finder's `.DS_Store` is ignored). Just before deleting, the item is renamed and checked; if Fukuro is interrupted, it may remain in the Trash under a name starting with `Fukuro-`. Changes made during the check, such as writes through an already open file, may go undetected.
6. **Staged batch moves**: partial cleanups write a restore manifest, gather files in a staging folder and move it to the Trash in one step, so Finder's "Put Back" is not available. A failure rolls back; after a forced quit, the next launch asks whether to trash the files or restore them.
7. **Claude Code `memory/` is always protected**, along with the folders that contain it, even against user rules.
8. **Local only**: no Accessibility permission, no key monitoring, no network communication, no telemetry.

## Footprint

Measured with a Release build of 0.9.2 on an M1 Pro, macOS 26.7 (`make measure`, including a home folder scan of about 1.57 million items; the regular scan time is from two separate runs). Results vary with how much data your Mac holds.

| Item | Measured |
|---|---|
| App size | 4.1 MB (universal) |
| Memory after launch | 15 MB |
| Memory after an AI cache scan | 22 MB (peak 44 MB) |
| Memory with the popover open | 45 MB (peak 46 MB) |
| Memory idle, after closing the popover | 42 MB (peak 48 MB) |
| AI cache scan time | 1.6–2.3 s (14.0 s including the daily unclassified-cache search) |

Reproduce with `make measure`.

## Build from source

Requirements: macOS 14+, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
make build     # Release build
make run       # install to /Applications/Fukuro.app and launch
make install   # install only
make test      # run the tests
```

Launch at login requires the app to be in `/Applications`. To sign and notarize a build for distribution, see [scripts/sign_and_notarize.sh](scripts/sign_and_notarize.sh) and the [Japanese README](README.ja.md#gatekeeper--developer-id-署名公証について).

## Usage

1. Click the owl icon in the menu bar.
2. On the AI cache tab, review the suggestion cards or categories and clean up from the confirmation sheet.
3. Adjust check frequency, notifications, auto-clean and project folders in Settings (gear icon).
4. Add or override rules in `~/Library/Application Support/Fukuro/rules.json` (`schemaVersion: 1`, same format as [builtin.json](Resources/RulePacks/builtin.json); `"disabled": true` turns a built-in rule off). If the file is invalid, Fukuro warns you, pauses auto-clean and leaves the file unchanged.

## Uninstall

1. Turn off "ログイン時に起動" (Launch at login) in Settings, then quit Fukuro.
2. Check `~/Library/Application Support/Fukuro/staging/`. If it contains files, a cleanup was interrupted: launch Fukuro again and choose to trash or restore them before deleting anything.
3. Move `/Applications/Fukuro.app` to the Trash.
4. To remove settings and history too, delete `~/Library/Application Support/Fukuro/` and run `defaults delete io.github.2dachs.fukuro`. Back up your `rules.json` first if you want it. If you used the app under its old name, Sukima, also remove `~/Library/Application Support/Sukima/` (check its `staging/` too) and run `defaults delete com.local.sukima`.

Items Fukuro moved to the Trash stay there until you empty it.

## Pricing

The features available today will stay free. Paid add-on features may be offered in the future.

## Contributing and security

- Rule proposals and improvements: [CONTRIBUTING.md](CONTRIBUTING.md) (Japanese)
- Problems that could lead to unintended deletion: please follow [SECURITY.md](SECURITY.md) (Japanese)

## License

[MIT License](LICENSE)
