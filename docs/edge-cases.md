# Edge cases

## Handled automatically by the hook

**File grows past threshold (Git → DVC)**
If a file was previously in Git and then grows above the threshold (or becomes
binary), the hook detects the transition, removes it from the Git index cleanly,
and hands it off to DVC. The old small version remains in Git history — run
`git filter-repo` to scrub it if needed.

**File shrinks below threshold (DVC → Git)**
At the start of every commit the hook reads the full list of DVC-tracked files
from `git ls-files '*.dvc'`. For each, it checks the current on-disk size and
binary status. If a file is now text and below the threshold it is automatically
migrated back to Git in the same commit. The old copy stays on R2: flux never
deletes R2 data from a hook (see the cleanup note below).

**File deleted**
The hook scans all tracked `.dvc` pointers at the start of every commit, detects
missing targets, and stages the pointer for deletion automatically. The stale
entry in `.gitignore` is also cleaned up.

A missing file only counts as deleted if it was on this machine before (its data
is in the local DVC cache). A file that was never downloaded here — for example
after a plain `git checkout` or `git merge` without `flux pull` — is kept, and the
commit lists it with a hint to run `flux pull`. To delete such a file on purpose,
run `git rm <file>.dvc`.

**File renamed**
Same mechanism as deletion — the old pointer's target is gone so the hook removes
it. The file at its new name gets staged normally, routed fresh, and a new `.dvc`
pointer is created. One commit handles both the cleanup and the re-routing.

**Branch switch, merge, pull, rebase**
Git only moves the `.dvc` pointers; the data files are git-ignored. flux's
post-checkout, post-merge and post-rewrite hooks (one script, installed by
`flux add` under all three names) then update the data on disk from the local
DVC cache — no network involved:

- Changed or new pointer → the matching data is restored. Data that never
  reached this machine is listed with a hint to run `flux pull`.
- Pointer the new branch does not have → its file is removed, but only if it is
  unmodified and safe in the cache (so it comes back when you switch back).
  Edited files are left in place and listed.
- Unsaved edits to DVC-tracked files are never overwritten; they are listed with
  how to keep (commit) or discard (`dvc checkout --force <file>.dvc`) them.

Git has no hook for `git reset --hard`, `git stash`, `git restore` and
`git cherry-pick`. After those, run `flux pull` (or `dvc checkout`).

**New branches**
A branch that does not track a branch on origin yet is set up by flux: if
origin already has it, `flux` and `flux pull` link the two; if not, `flux`
publishes it (`flux pull` never pushes). Inside a claudebox container git
settings are read-only, so a branch created there gets linked on the next
`flux` run on the host.

## Handle manually if needed

**Pre-existing large/binary files**
Files already committed to Git before `flux add` are never touched by the hook.
Migrate them manually:

```bash
git ls-files | while read -r f; do
  size=$(wc -c < "$f" | tr -d ' ')
  if ! grep -qI . "$f" 2>/dev/null || (( size > 5242880 )); then
    dvc add "$f"
    git rm --cached "$f"
    git add "${f}.dvc"
  fi
done
dvc push
git commit -m "migrate pre-existing large/binary files to DVC"
```

**Merge conflicts on DVC-tracked files**
Both versions exist safely in R2. To resolve the pointer conflict:

```bash
git checkout --ours footage/clip.mp4.dvc    # keep your local version
# or
git checkout --theirs footage/clip.mp4.dvc  # keep the remote version
dvc pull
git add footage/clip.mp4.dvc
git commit -m "resolve DVC merge conflict"
```

**Common troubleshooting**

```bash
# Hook not firing
ls -la .git/hooks/pre-commit   # must exist and be executable
chmod +x .git/hooks/pre-commit

# DVC not found by hook — enable verbose to see path resolution
git config dvc-router.verbose true

# "dvc ... is broken: the Python it was installed with is gone"
uv tool install --reinstall "dvc[s3]"   # or: pip install --force-reinstall "dvc[s3]"

# DVC push/pull failing
dvc remote list   # verify remote
flux doctor       # reports missing storage credentials
flux config       # re-enter them (kept in the Keychain or keyring, never in .dvc/config)

# "this commit deletes N of M tracked files — stopped"
git status                                   # check the deletions are intended
FLUX_ALLOW_MASS_DELETE=1 git commit ...      # only for a deliberate mass deletion

# File ended up in Git that should be in DVC
dvc add path/to/bigfile
git rm --cached path/to/bigfile
git add path/to/bigfile.dvc .gitignore
git commit -m "move bigfile to DVC"
dvc push

# Check what DVC is tracking
dvc status      # local vs cache
dvc status -c   # local vs R2

# Clean up unreferenced R2 data (never automatic). Careful: dvc gc keeps only
# data that local branches/commits reference. Run it on a machine that has every
# branch checked out locally, or data of other branches is deleted from R2.
dvc gc --cloud --all-branches --all-commits
```
