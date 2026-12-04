# Installing flux

**macOS** — Homebrew:

```bash
brew tap bpeterme/flux
brew install bpeterme/flux/flux
```

**Linux and WSL** — from the repository (Homebrew on Linux is untested):

```bash
git clone https://github.com/bpeterme/flux.git ~/.local/share/flux-src
mkdir -p ~/.local/bin && ln -s ~/.local/share/flux-src/flux ~/.local/bin/flux
# update later: git -C ~/.local/share/flux-src pull
```

If your shell says `flux: command not found`, add
`export PATH="$HOME/.local/bin:$PATH"` to your `~/.zshrc` or `~/.bashrc`.

For tab completion in zsh, add to your `~/.zshrc`, before `compinit` runs (with
Oh My Zsh: before it is sourced):

```bash
fpath=(~/.local/share/flux-src/completions $fpath)
```

**DVC**, on both:

```bash
uv tool install "dvc[s3]"
# or: pip install "dvc[s3]"
```

Prerequisites: macOS or Linux (including WSL2), a Cloudflare R2 bucket with an
API token, and a Git remote configured on each repo you want to manage. On Linux,
see [Linux and WSL](#linux-and-wsl) for the keyring flux needs.

## Linux and WSL

flux keeps credentials in the desktop keyring (Secret Service: GNOME Keyring,
KWallet, KeePassXC) through `secret-tool`:

```bash
sudo apt install libsecret-tools        # Fedora: sudo dnf install libsecret
```

A Linux desktop runs a keyring already. WSL2 and servers usually don't; start one
per session before using flux:

```bash
sudo apt install gnome-keyring dbus-x11
[ -n "$DBUS_SESSION_BUS_ADDRESS" ] || eval "$(dbus-launch --sh-syntax)"
read -rsp "Keyring password: " pw; echo   # the first unlock creates the keyring with it
printf '%s' "$pw" | gnome-keyring-daemon --unlock --components=secrets >/dev/null; unset pw
```

If flux cannot write to the keyring, it stops and says so; it never falls back
to a file.
