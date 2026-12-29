# Changelog

Notable changes to Fukuro are listed here.

## Unreleased (planned as 0.9.0 Beta)

First public version.

### Features

- Menu bar monitoring of free disk space and of AI and developer tool caches (46 built-in rules, plus user rules).
- Suggestions for orphaned project data, abandoned git worktrees, old model revisions, unused Ollama blobs and stale dependency folders.
- Cleanup behind a confirmation sheet, with three safety tiers and partial cleanup by age.
- Background checks, 7-day growth tracking and alerts; notifications are off by default.
- Opt-in auto-clean that only moves selected safe-tier caches to the Trash.
- Detection of large unclassified caches and duplicate model files.
- Home folder size scan.

### Safety

- Permanent deletion (off by default) removes only items that are unchanged since Fukuro moved them to the Trash, and only those shown in the confirmation.
- Claude Code `memory/` is never cleaned.

### Known limitations

- The interface is Japanese only.
- Permanent deletion may not detect a change made while an item is being recorded or checked.
- A single file overwritten in place with the same size and modification date is not detected as changed.
- Items trashed by earlier development builds are not eligible for permanent deletion.
