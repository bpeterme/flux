# Daily workflow

## Every day

```bash
git add .
git commit -m "your message"   # hook fires, routes files automatically
flux                            # git pull + dvc pull + git push + dvc push
flux pull                       # download the latest (git pull + dvc pull)
```

Or broken out manually:

```bash
git push   # pre-push hook: dvc push → Cloudflare R2 first, then Git → GitLab / GitHub
git pull   # fetches Git content from remote
dvc pull   # fetches large/binary files from R2
```

If the DVC upload fails, the hook stops the push and shows DVC's error, so
the remote never gets pointers to data that is not in R2. Fix the cause and
push again — don't bypass it with `--no-verify`.

### Adjusting the size cap

```bash
flux cap           # show current cap (global and per-project)
flux cap 10        # set per-project cap to 10 MB
flux cap --reset   # revert to global default
```

The global default is set during `flux config`. The per-project cap overrides it for a specific repo and is stored in the repo's local `.git/config` — never committed.

```bash
git config dvc-router.verbose true   # enable verbose hook output for debugging
```

### Pinning directories

Sometimes automatic routing isn't what you want for a particular directory — for
example, forcing a `data/` tree to always land in DVC regardless of file size, or
keeping a `config/` tree in Git even if a file grows large.

Run `flux pin` from inside the directory you want to pin:

```bash
cd data/
flux pin dvc          # force everything in data/ (and subdirectories) to DVC

cd ../config/
flux pin git          # force everything in config/ to Git

flux pin reset        # remove the pin for the current directory
flux pin reset --all  # clear all pins in this project

flux pin              # show usage and current pins for this repo
```

Pins are stored in `.dvc/flux` (committed, so every machine routes the same
way) and take effect on the next `git commit`. Files that were already in Git
when you pinned their folder to DVC move to DVC with that commit too; the
files stay on disk. Files Git, DVC and flux need (`.gitignore`, `.dvcignore`,
`.gitattributes`, `.gitmodules`, `.dvc/`, `.github/`, `.cbox`) always stay in
Git, even under a pin. Run `flux list` from inside the project to see
active pins alongside the project summary:

```
PATH          DVC REMOTE          GIT REMOTE          CAP
-----------   ------------------  ------------------  ---
. (current)   my-bucket/project   git@github.com:x/y  5 MB

  Pinned:
    ✦  data                     → DVC
    ·  config                   → Git
```

`flux dry-run` also shows which files are routed by a pin (`[pinned]` annotation
in the file-details view).

### Previewing routing

```bash
flux dry-run   # preview how staged files (or all tracked files) would be routed
```

Shows a routing summary (→ Git / → DVC / already in DVC) and an optional file-level
breakdown. No changes are made.

### GitHub Desktop

The pre-commit hook fires normally when you commit from GitHub Desktop. The hook
finds DVC automatically regardless of Homebrew install location.

The one limitation: `dvc push` and `dvc pull` are not Git commands, so GitHub
Desktop has no concept of them. Use `flux` or `flux pull` from a terminal
for those steps.

## Setting up on another machine

```bash
brew tap bpeterme/flux && brew install bpeterme/flux/flux
pip install "dvc[s3]"
flux clone <remote-url>   # clones, wires up DVC, and pulls large files
cd <repo>
```

`flux clone` reads the bucket from the committed `.dvc/config` and the storage endpoint from `.dvc/flux`, looks up credentials in the Keychain (Linux: keyring), and prompts for them once if they are not found. After that, the repo is fully configured with no additional steps.

If you prefer to set up credentials globally first (so `flux clone` never prompts):

```bash
flux config   # stores credentials in the Keychain (Linux: keyring)
flux clone <remote-url>
cd <repo>
```
