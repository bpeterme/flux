# Changelog

What changed for you in each release. Newest first; releases are named by date.

## 2026-12-08

- **Works in git worktrees:** `flux doctor` and the other commands now find flux's hooks and settings from a worktree too (e.g. one Claude Code made), instead of saying the project is not set up. `flux remove` in a worktree stops and tells you to run it in the project's main folder, so it cannot take flux away from the other folders.

## 2026-12-04

- **Docs:** the README is short; setup, configuration, daily workflow and edge cases moved to docs/.
- **Clearer help:** `flux help` is grouped by purpose (sync, projects, routing rules, setup) and no longer clears the screen.
