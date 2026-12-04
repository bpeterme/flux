# flux with Claude Code and claudebox

## In a claudebox container

[claudebox](https://github.com/bpeterme/claudebox) (`cbox`) runs Claude Code inside an isolated container scoped to your current project directory. When claudebox is installed alongside flux, the container runs the host's flux version and reaches the project's storage through warden — `dvc pull` and a plain `git push` work inside the container, without R2 keys ever entering it.

```bash
brew tap bpeterme/claudebox && brew install bpeterme/claudebox/claudebox
cbox           # start Claude Code in a container for the current project
```

## Instructions for Claude Code

In a flux-managed repo, "commit and push" is plain `git commit` + `git push` — flux's pre-commit hook routes large files to DVC, and its pre-push hook uploads the DVC data before Git pushes. Left alone, Claude Code may still try to "help" by running `dvc push` separately or by bypassing a failed hook. Add this to your `CLAUDE.md` (global, or per-project) so it keeps to the plain workflow:

```markdown
- **Flux-managed repos need no special handling.** "Commit and push" is plain `git commit` + `git push`: flux's pre-commit hook routes large files to DVC, and its pre-push hook uploads the DVC data before Git pushes. If the pre-push hook stops the push because the upload failed, report its error to the user — never bypass it (no `--no-verify`, no `FLUX_DVC_PUSHED=1`), since that would publish pointers to data that is not uploaded.
- In flux repos, branch work (checkout, merge, pull, rebase) is plain git too: flux's post-checkout/-merge/-rewrite hooks update the DVC data. Read their `flux:` output — files listed as "not downloaded", "unsaved edits" or "left on disk" need attention before the next commit. After `git reset --hard`, `git stash`, `git restore` or `git cherry-pick` (no hooks), run `flux pull`.
```

This works the same with or without claudebox. Inside a claudebox container, storage access comes from warden; if a push fails there because `$AWS_CONFIG_FILE` is not set, run `flux` once in the project on the host and approve the warden prompt at the next `cbox` start.
