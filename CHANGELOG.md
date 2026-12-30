# Changelog

Notable changes to Fukuro are listed here.

## 0.9.2 Beta

First public version. 0.9.0 and 0.9.1 were internal builds and were never released.

### Features

- Menu bar monitoring of free disk space and of AI and developer tool caches (46 built-in rules, plus user rules).
- Suggestions for orphaned project data, abandoned git worktrees, old model revisions, unused Ollama blobs and stale dependency folders.
- Cleanup behind a confirmation sheet, with three safety tiers and partial cleanup by age.
- Background checks, 7-day growth tracking and alerts; notifications are off by default. Only rules measured at both points in time are compared, so adding or enabling a rule does not look like growth.
- Opt-in auto-clean that only moves selected safe-tier caches to the Trash, skips running tools, and does not cover tools it cannot check for running (such as npm, pip and Homebrew).
- Detection of large unclassified caches and duplicate model files.
- Home folder size scan.

### Safety

- Only safe-tier items of tools that are not running are preselected, and "safely reclaimable" shows exactly that amount.
- Every item is checked again right before cleaning and skipped if the reason it was listed no longer holds.
- Homebrew caches are moved to the Trash; `brew cleanup` is never run, because it also removes old versions of installed software.
- Permanent deletion (off by default) removes only items that are unchanged since Fukuro moved them to the Trash, and only those shown in the confirmation.
- Claude Code `memory/` is never cleaned.

### Known limitations

- The interface is Japanese only.
- Permanent deletion may not detect a change made while an item is being recorded or checked.
- A single file overwritten in place with the same size and modification date is not detected as changed.
- Files that share storage with other files (APFS clones, hard links) may free less space than shown.
- Items trashed by earlier development builds are not eligible for permanent deletion.
