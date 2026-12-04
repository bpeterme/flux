# Configuration

## Setup

### One-time per machine

```bash
flux config
```

Walks through three sections:

- **DVC remotes** — one or more Cloudflare R2 accounts (bucket + account ID + credentials).
  Add as many as you need (personal, work, client, …). If you have multiple remotes, one
  is marked as primary and used by default for new projects.
- **Routing** — global size cap and verbose flag.
- **Git accounts** — one or more hosting accounts (`ssh:github.com:yourname`,
  `https:gitlab.com:workaccount`, …). Used to propose git remote URLs during `flux add`.

Non-sensitive values are saved to `flux.env` as bash arrays: `~/.config/flux/flux.env`,
or `$XDG_CONFIG_HOME/flux/flux.env` if that is set. `flux doctor` shows the file in use.
Credentials go directly into the macOS Keychain (on Linux: the keyring), keyed per bucket.

On subsequent runs `flux config` shows a live summary and opens sub-menus to add,
edit, or remove individual DVC remotes and git accounts.

`flux.env` format:

```bash
FLUX_DVC_REMOTES=(
  "mybucket:abc123accountid"
  "workbucket:def456accountid"
)
FLUX_PRIMARY_DVC_REMOTE=mybucket  # active remote; must match an entry in FLUX_DVC_REMOTES
FLUX_SIZE_CAP_MB=5
FLUX_VERBOSE=false
FLUX_GIT_ACCOUNTS=(
  "ssh:github.com:yourname"
  "https:gitlab.com:workaccount"
)
```

To keep the credentials in a keychain other than your default one (e.g. one
shared across apps), add it to `flux.env` before running `flux config`:

```bash
FLUX_KEYCHAIN="$HOME/Library/Keychains/shared.keychain-db"  # or just its name
```

flux then writes credentials there and looks there first, then in the keychain
search list, so credentials stored before still work. macOS only; Linux uses
the keyring.

### One-time per repo

```bash
cd your-project
flux add
```

Initialises DVC, configures the R2 remote, installs the pre-commit hook, and sets
up the git remote.

- If you have multiple DVC remotes configured, `flux add` prompts you to pick one.
- The R2 folder name defaults to the current directory name (sanitized).
- If no `origin` remote exists, `flux add` proposes a URL from your configured git
  accounts (pre-filled with the repo name) and runs `git remote add origin` on
  confirmation. For GitHub repos, it can create the remote repo via `gh` if installed.

Config is split by sensitivity:

| Setting | Storage |
|---|---|
| DVC remotes (bucket, account ID) | `flux.env` |
| Git accounts | `flux.env` |
| DVC credentials (access key, secret) | macOS Keychain / Linux keyring (per bucket) |
| R2 folder, DVC remote bucket, size cap, verbose | per-repo `git config` |

> [!WARNING]
> **Do not place flux-managed project directories on iCloud Drive, Dropbox Smart Sync, Google Drive Stream, or any on-demand cloud storage.** These services evict file contents to stubs when not recently accessed. The pre-commit hook reads each staged file to detect its content type and size; an evicted stub will be misclassified as a tiny text file and routed to Git instead of DVC.
>
> **Do not run continuous sync tools (Syncthing, rsync daemons, etc.) on a flux-managed project directory.** They can write into the working tree or DVC cache while a pre-commit hook or `dvc push` is running, risking corrupt pointer files or lost remote data.

## Credentials and CI

For CI or headless environments, configure the DVC remote directly from your
CI secrets store:

```bash
dvc remote modify --local r2remote access_key_id     "$R2_ACCESS_KEY_ID"
dvc remote modify --local r2remote secret_access_key "$R2_SECRET_KEY"
```
