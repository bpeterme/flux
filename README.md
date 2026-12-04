# flux — Git + DVC auto-router

Keeps large files out of git, without decisions: small text files go to git,
binary and large files go to object storage through DVC. One `git commit` does
the routing. Works with any git remote; setup supports Cloudflare R2 today.

```
git commit  →  pre-commit hook  →  binary or larger than the cap?  →  DVC  →  object storage
                                                                no  →  git
```

## Key features

- **Zero routing decisions** — binary files and large text files go to object storage automatically
- **Directory pinning** — force entire directory trees to Git or DVC, overriding automatic routing
- **Any Git remote** — works with GitHub, GitLab, Forgejo, or any self-hosted remote
- **Credentials in your keychain** — the macOS Keychain, or the keyring on Linux; nothing secret ever touches a file on disk
- **`.dvcignore` stays in sync** — regenerated from `.gitignore` on every commit; never edit it manually
- **Automatic migration** — files that grow past or shrink below the threshold are re-routed in place
- **Orphan cleanup** — deleted or renamed DVC-tracked files are detected and cleaned up automatically
- **Data follows plain Git** — after `git checkout`, `merge`, `pull` or `rebase`, hooks put the matching DVC data on disk from the local cache; unsaved edits are never overwritten
- **No pointers without data** — a pre-push hook uploads DVC data before `git push` publishes the pointers, and stops the push if the upload fails
- **Mass-delete safety net** — a commit or push that would delete most of the tracked files is refused (override: `FLUX_ALLOW_MASS_DELETE=1`)

## Install

macOS:

```bash
brew tap bpeterme/flux
brew install bpeterme/flux/flux
uv tool install "dvc[s3]"      # or: pip install "dvc[s3]"
```

Linux and WSL: see [docs/install.md](docs/install.md).

## Start

```bash
flux config        # once per machine: storage and credentials
cd my-project
flux add           # once per project
flux               # sync both ways; from now on, plain git commit and push work too
flux help          # all commands
```

## Command reference

| Command | Description |
|---|---|
| `flux add` | Initialise flux in the current project |
| `flux list` | List flux-managed projects; shows pins when inside a single project |
| `flux clone <git-url>` | Clone a flux-managed repo and wire up DVC + credentials |
| `flux remove [git\|dvc]` | Remove all flux traces, or only git config, or only DVC (DVC removal also drops flux's section from `.cbox`) |
| `flux pull` | Download the latest (`git pull` + `dvc pull`) |
| `flux` | Sync both ways (pull then push) |
| `flux dry-run` | Preview routing without making changes |
| `flux cap [N\|--reset]` | Show, set, or reset per-project size cap |
| `flux pin [dvc\|git\|reset]` | Pin current directory to DVC or Git; `reset` removes pin |
| `flux pin reset --all` | Clear all directory pins |
| `flux config` | Configure or update global settings |
| `flux doctor` | Run environment diagnostics |
| `flux version` | Show version |

## Documentation

| Topic | |
|---|---|
| [Install](docs/install.md) | macOS, Linux, WSL, DVC |
| [Configuration](docs/configuration.md) | per machine, per repo, credentials in CI |
| [Daily workflow](docs/workflow.md) | size cap, pins, previews, GitHub Desktop, another machine |
| [How flux works](docs/how-it-works.md) | the routing, files flux adds to a repo |
| [Edge cases](docs/edge-cases.md) | what the hooks handle, what to handle by hand |
| [Claude Code and claudebox](docs/claude-code.md) | flux in containers, instructions for Claude |
| [Development](docs/development.md) | running the tests |

## Works with

- [claudebox](https://github.com/bpeterme/claudebox) (`cbox`): runs Claude Code in a container; flux projects reach their storage there through warden.
- [claudedot](https://github.com/bpeterme/claudedot) (`cdot`): syncs your Claude setup and project history across machines.

## License

MIT
