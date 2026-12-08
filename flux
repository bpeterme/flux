#!/usr/bin/env bash
# flux — Git + DVC auto-router for Cloudflare R2
# Runs on macOS and Linux (incl. WSL). Credentials live in the macOS Keychain,
# on Linux in the desktop keyring via secret-tool (libsecret).
# Install via Homebrew:
#   brew tap bpeterme/flux && brew install bpeterme/flux/flux

set -euo pipefail

VERSION="dev"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
# One spinner per command: _flux_spin_start starts it (or, if it already
# runs, only changes its label); it keeps spinning until _flux_spin_stop.
# It owns the bottom line of the terminal: everything printed meanwhile goes
# through ok/warn/_flux_relay, which clear that line in the same write, so
# output lands at column 0 and the spinner redraws below it. The frame sits
# in column 0, where ✔/⚠ appear. The cursor is hidden while it spins.
_FLUX_SPINNER_PID=""
_FLUX_SPINNER_MSG=""
ok()   { local c=''; [[ -n "${_FLUX_SPINNER_PID:-}" && -t 1 ]] && c='\r\033[K'; echo -e "${c}${GREEN}✔${NC} $*"; }
warn() { local c=''; [[ -n "${_FLUX_SPINNER_PID:-}" && -t 1 ]] && c='\r\033[K'; echo -e "${c}${YELLOW}⚠${NC}  $*"; }
fail() { _flux_spin_stop 2>/dev/null; echo -e "${RED}✘${NC} $*"; exit 1; }
# Pipe a child's output through this while the spinner runs: each line
# clears the spinner line first. Without a spinner it passes lines through.
_flux_relay() {
  local c='' l; [[ -n "${_FLUX_SPINNER_PID:-}" && -t 1 ]] && c=$'\r\033[K'
  while IFS= read -r l || [[ -n "$l" ]]; do printf '%s%s\n' "$c" "$l"; done
}

_flux_spin_start() {
  [[ -t 1 ]] || return 0
  local msg="${1:-flux syncing...}"
  if [[ -n "${_FLUX_SPINNER_PID:-}" ]]; then
    printf '%s\n' "$msg" > "$_FLUX_SPINNER_MSG"
    return 0
  fi
  _FLUX_SPINNER_MSG=$(mktemp)
  printf '%s\n' "$msg" > "$_FLUX_SPINNER_MSG"
  printf '\033[?25l'
  trap '_flux_spin_stop' EXIT
  ( local f=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 m="$msg"
    while true; do
      IFS= read -r m < "$_FLUX_SPINNER_MSG" 2>/dev/null || true
      printf '\r\033[K%s %s' "${f[$i]}" "$m"
      i=$(( (i+1) % 10 ))
      sleep 0.1
    done ) &
  _FLUX_SPINNER_PID=$!
}
_flux_spin_stop() {
  [[ -n "${_FLUX_SPINNER_PID:-}" ]] || return 0
  kill "$_FLUX_SPINNER_PID" 2>/dev/null || true
  wait "$_FLUX_SPINNER_PID" 2>/dev/null || true
  printf '\r\033[K\033[?25h'
  rm -f "$_FLUX_SPINNER_MSG"
  _FLUX_SPINNER_PID=""; _FLUX_SPINNER_MSG=""
}

FLUX_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/flux/flux.env"

# ---------------------------------------------------------------------------
# Host guard
# ---------------------------------------------------------------------------

# Inside a claudebox container. CBOX_CONTAINER is set by claudebox; WARDEN_URL
# also marks sessions of claudebox versions from before that variable.
_flux_in_container() { [[ -n "${CBOX_CONTAINER:-}" || -n "${WARDEN_URL:-}" ]]; }

_flux_on_host() { ! _flux_in_container; }

_flux_on_macos() { [[ "$(uname -s)" == "Darwin" ]]; }

# Setup commands keep credentials, so they run on the host — macOS, or Linux
# with a keyring — never inside a container.
_flux_require_host() {
  _flux_in_container && fail "Run this on the host, not inside a claudebox container: storage access here comes from warden."
  _flux_on_macos && return 0
  command -v secret-tool >/dev/null 2>&1 \
    || fail "flux keeps credentials in your keyring and needs secret-tool: sudo apt install libsecret-tools (Fedora: libsecret). Then see docs/install.md → Linux and WSL."
  return 0
}

# ---------------------------------------------------------------------------
# Locate DVC — checks all common Homebrew install locations before PATH
# ---------------------------------------------------------------------------

# Places dvc may be, in order of preference, one per line.
_flux_dvc_candidates() {
  printf '%s\n' \
    "/opt/homebrew/bin/dvc" \
    "/usr/local/bin/dvc" \
    "${HOME}/.homebrew/bin/dvc" \
    "${HOME}/homebrew/bin/dvc"
  type -ap dvc 2>/dev/null || true
}

# A dvc installed with `uv tool` or pip is a script whose first line names its
# Python. When that Python is removed (a uv or Homebrew upgrade), the script
# still looks executable but fails with "bad interpreter".
_flux_dvc_runs() {
  local first interp
  [[ -x "$1" && ! -d "$1" ]] || return 1
  IFS= read -r first < "$1" 2>/dev/null || return 0  # binary: trust the -x
  [[ "$first" == '#!'* ]] || return 0
  interp=${first#\#!}
  interp=${interp#"${interp%%[! ]*}"}
  interp=${interp%% *}
  [[ -x "$interp" ]]
}

_flux_find_dvc() {
  local candidate
  while IFS= read -r candidate; do
    _flux_dvc_runs "$candidate" && echo "$candidate" && return 0
  done < <(_flux_dvc_candidates)
  return 1
}

# Why no dvc was found: a broken install, or none at all.
_flux_dvc_missing() {
  local candidate
  while IFS= read -r candidate; do
    if [[ -x "$candidate" ]] && ! _flux_dvc_runs "$candidate"; then
      [[ "$candidate" == "$HOME"/* ]] && candidate="~${candidate#"$HOME"}"
      echo "dvc at $candidate is broken: the Python it was installed with is gone. Reinstall: uv tool install --reinstall \"dvc[s3]\"  (or: pip install --force-reinstall \"dvc[s3]\")"
      return 0
    fi
  done < <(_flux_dvc_candidates)
  echo 'dvc not found. Install: pip install "dvc[s3]"  or  uv tool install "dvc[s3]"'
}

_flux_require_dvc() {
  DVC=$(_flux_find_dvc) || fail "$(_flux_dvc_missing)"
}

_flux_require_dvc_repo() {
  [[ -d ".dvc" ]] \
    || fail "Not a flux-managed project. Run 'flux add' to initialise."
}

_flux_is_repo_initialized() {
  git rev-parse --git-dir &>/dev/null || return 1
  [[ -d ".dvc" ]] || return 1
  [[ -n "$(git config --get flux.r2-folder 2>/dev/null)" ]] || return 1
  local _hook; _hook="$(_flux_git_dir)/hooks/pre-commit"
  [[ -f "$_hook" ]] && grep -q 'dvc-router\|flux' "$_hook" 2>/dev/null || return 1
  grep -q 'r2remote' .dvc/config 2>/dev/null || return 1
}

# ---------------------------------------------------------------------------
# Registry — tracks what flux has written to this repo for clean removal
# Location: .git/flux-registry (not tracked by git, local to repo)
# Format:   one "key:value" per line
# ---------------------------------------------------------------------------

# The repo's own .git, as an absolute path, also from a worktree (there
# --git-dir is .git/worktrees/<name>): hooks and the registry live here.
_flux_git_dir() { git rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }

# Whether the current folder is a worktree of a repo, not its main folder.
_flux_in_worktree() {
  local d; d=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  [[ "$d" != "$(_flux_git_dir)" ]]
}

_flux_registry_write() {
  local key="$1" value="$2"
  local reg; reg="$(_flux_git_dir)" || return 0
  reg="${reg}/flux-registry"
  grep -qxF "${key}:${value}" "$reg" 2>/dev/null || echo "${key}:${value}" >> "$reg"
}

_flux_registry_read() {
  local key="$1"
  local reg; reg="$(_flux_git_dir)/flux-registry"
  [[ -f "$reg" ]] || return 0
  grep "^${key}:" "$reg" | sed "s/^${key}://" || true
}

_flux_registry_delete() {
  local key="$1" value="$2"
  local reg; reg="$(_flux_git_dir)/flux-registry"
  [[ -f "$reg" ]] || return 0
  local tmp; tmp=$(mktemp)
  grep -vxF "${key}:${value}" "$reg" > "$tmp" || true
  mv "$tmp" "$reg"
}

# Read/write flux config from .dvc/flux — a separate committed file that DVC
# never reads.  Storing in .dvc/config caused DVC to reject the commit with
# "extra keys not allowed" because DVC validates its own config schema.

_flux_dvc_config_read() {
  local key="$1" file="${2:-.dvc/flux}"  # key = "flux.size-cap-mb"
  local section="${key%%.*}" option="${key#*.}"
  [[ -f "$file" ]] || return 1
  local in_sec=false
  while IFS= read -r _line; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true
    elif [[ "$_line" =~ ^\[ ]]; then
      in_sec=false
    elif [[ "$in_sec" == true && "$_line" =~ ^[[:space:]]*"$option"[[:space:]]*=[[:space:]]*(.*) ]]; then
      echo "${BASH_REMATCH[1]}"
      return 0
    fi
  done < "$file"
  return 1
}

_flux_dvc_config_write() {
  local key="$1" value="$2" file="${3:-.dvc/flux}"
  local section="${key%%.*}" option="${key#*.}"
  [[ -f "$file" ]] || touch "$file"
  local tmp; tmp=$(mktemp)
  local in_sec=false replaced=false
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true; replaced=false
      printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$in_sec" == true && "$_line" =~ ^\[ ]]; then
      [[ "$replaced" == false ]] && printf '    %s = %s\n' "$option" "$value" >> "$tmp" && replaced=true
      in_sec=false
      printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$in_sec" == true && "$_line" =~ ^[[:space:]]*"$option"[[:space:]]*= ]]; then
      printf '    %s = %s\n' "$option" "$value" >> "$tmp"
      replaced=true
    else
      printf '%s\n' "$_line" >> "$tmp"
    fi
  done < "$file"
  [[ "$in_sec" == true && "$replaced" == false ]] && printf '    %s = %s\n' "$option" "$value" >> "$tmp"
  [[ "$replaced" == false && "$in_sec" == false ]] && printf '\n[%s]\n    %s = %s\n' "$section" "$option" "$value" >> "$tmp"
  mv "$tmp" "$file"
}

_flux_dvc_config_unset() {
  local key="$1" file="${2:-.dvc/flux}"
  local section="${key%%.*}" option="${key#*.}"
  [[ -f "$file" ]] || return 0
  local tmp; tmp=$(mktemp)
  local in_sec=false
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true; printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$_line" =~ ^\[ ]]; then
      in_sec=false; printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$in_sec" == true && "$_line" =~ ^[[:space:]]*"$option"[[:space:]]*= ]]; then
      true  # drop this line
    else
      printf '%s\n' "$_line" >> "$tmp"
    fi
  done < "$file"
  mv "$tmp" "$file"
}

# Read all values for a multi-value key (e.g. flux.pin-dvc may appear multiple times).
_flux_dvc_config_read_all() {
  local key="$1" file="${2:-.dvc/flux}"
  local section="${key%%.*}" option="${key#*.}"
  [[ -f "$file" ]] || return 0
  local in_sec=false
  while IFS= read -r _line; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true
    elif [[ "$_line" =~ ^\[ ]]; then
      in_sec=false
    elif [[ "$in_sec" == true && "$_line" =~ ^[[:space:]]*"$option"[[:space:]]*=[[:space:]]*(.*) ]]; then
      echo "${BASH_REMATCH[1]}"
    fi
  done < "$file"
}

# Append one value for a key without touching existing values (multi-value support).
_flux_dvc_config_add() {
  local key="$1" value="$2" file="${3:-.dvc/flux}"
  local section="${key%%.*}" option="${key#*.}"
  mkdir -p "$(dirname "$file")"
  [[ -f "$file" ]] || touch "$file"
  local tmp; tmp=$(mktemp)
  local in_sec=false appended=false
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true
      printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$in_sec" == true && "$_line" =~ ^\[ ]]; then
      printf '    %s = %s\n' "$option" "$value" >> "$tmp"
      appended=true
      in_sec=false
      printf '%s\n' "$_line" >> "$tmp"
    else
      printf '%s\n' "$_line" >> "$tmp"
    fi
  done < "$file"
  if [[ "$appended" == false ]]; then
    if grep -q "^\[${section}\]" "$file" 2>/dev/null; then
      printf '    %s = %s\n' "$option" "$value" >> "$tmp"
    else
      printf '\n[%s]\n    %s = %s\n' "$section" "$option" "$value" >> "$tmp"
    fi
  fi
  mv "$tmp" "$file"
}

# Remove one specific value from a multi-value key, leaving other values intact.
_flux_dvc_config_unset_value() {
  local key="$1" value="$2" file="${3:-.dvc/flux}"
  local section="${key%%.*}" option="${key#*.}"
  [[ -f "$file" ]] || return 0
  local tmp; tmp=$(mktemp)
  local in_sec=false
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    if [[ "$_line" =~ ^\["$section"\] ]]; then
      in_sec=true
      printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$_line" =~ ^\[ ]]; then
      in_sec=false
      printf '%s\n' "$_line" >> "$tmp"
    elif [[ "$in_sec" == true && "$_line" =~ ^[[:space:]]*"$option"[[:space:]]*=[[:space:]]*(.*) ]]; then
      [[ "${BASH_REMATCH[1]}" == "$value" ]] || printf '%s\n' "$_line" >> "$tmp"
    else
      printf '%s\n' "$_line" >> "$tmp"
    fi
  done < "$file"
  mv "$tmp" "$file"
}

# Read per-project size cap: .dvc/flux → .dvc/config (legacy) → git config (legacy) → ""
_flux_cap_read() {
  local v
  v=$(_flux_dvc_config_read flux.size-cap-mb 2>/dev/null || true)
  [[ -n "$v" ]] && { echo "$v"; return; }
  # Legacy: flux used to store cap in .dvc/config (rejected by DVC 3.x schema)
  v=$(_flux_dvc_config_read flux.size-cap-mb .dvc/config 2>/dev/null || true)
  [[ -n "$v" ]] && { echo "$v"; return; }
  git config --get dvc-router.size-cap-mb 2>/dev/null || true
}

_flux_format_size() {
  local bytes=$1
  if   (( bytes >= 1024*1024 )); then printf '%d MB' $(( bytes / 1024 / 1024 ))
  elif (( bytes >= 1024 ));      then printf '%d KB' $(( bytes / 1024 ))
  else                                printf '%d B'  "$bytes"
  fi
}

# Returns 0 if FILE starts with any of the directory paths passed as arguments.
# "." matches all files; paths are normalised by stripping trailing slashes.
_flux_in_dir_override() {
  local file="$1"; shift
  local dir
  for dir in "$@"; do
    [[ "$dir" == "." ]] && return 0
    local prefix="${dir%/}/"
    [[ "$file" == "$prefix"* || "$file" == "${dir%/}" ]] && return 0
  done
  return 1
}

# Files Git, DVC and flux need in Git; never routed to DVC, even under a
# root pin. Same list as _is_bookkeeping_file in the pre-commit hook.
_flux_is_bookkeeping_file() {
  case "$1" in
    .dvc/*|.github/*|.cbox|.warden) return 0 ;;
  esac
  case "${1##*/}" in
    .gitignore|.dvcignore|.gitattributes|.gitmodules) return 0 ;;
  esac
  return 1
}

# ---------------------------------------------------------------------------
# Credential store: the macOS Keychain, or on Linux the desktop keyring
# (Secret Service: GNOME Keyring, KWallet, KeePassXC) through secret-tool.
# Items are named flux.<name> for the account $USER on both.
# On macOS, FLUX_KEYCHAIN (flux.env) picks the keychain flux writes to; reads
# try it first, then the keychain search list, so older items are still found.
# ---------------------------------------------------------------------------

# FLUX_KEYCHAIN as set, read from flux.env when the caller has not loaded it
# (e.g. the credential helper boto3 runs).
_flux_keychain_setting() {
  if [[ -n "${FLUX_KEYCHAIN+x}" || ! -f "$FLUX_CONFIG" ]]; then
    printf '%s' "${FLUX_KEYCHAIN:-}"
  else
    # shellcheck source=/dev/null
    ( source "$FLUX_CONFIG" >/dev/null 2>&1; printf '%s' "${FLUX_KEYCHAIN:-}" )
  fi
}

# The keychain to use, with a leading ~ expanded (empty: the default keychain).
_flux_keychain() { local _k; _k=$(_flux_keychain_setting); echo "${_k/#\~/$HOME}"; }

# What the store is called in messages.
_flux_store_name() {
  local _k
  if ! _flux_on_macos; then echo "keyring"; return; fi
  _k=$(_flux_keychain_setting)
  if [[ -n "$_k" ]]; then echo "keychain $_k"; else echo "Keychain"; fi
}

# Quotes a word for the command line of `security -i`: in double quotes, with
# backslash and double quote escaped.
_flux_security_quote() {
  local _s="${1//\\/\\\\}"
  printf '"%s"' "${_s//\"/\\\"}"
}

_flux_secret_get() {
  local _acct="${USER:-$(id -un)}"
  if _flux_on_macos; then
    local _kc _v=""
    _kc=$(_flux_keychain)
    if [[ -n "$_kc" ]]; then
      _v=$(security find-generic-password -a "$_acct" -s "$1" -w "$_kc" 2>/dev/null) || true
    fi
    [[ -n "$_v" ]] || _v=$(security find-generic-password -a "$_acct" -s "$1" -w 2>/dev/null) || true
    printf '%s\n' "$_v"
  else
    secret-tool lookup service "$1" account "$_acct" 2>/dev/null || true
  fi
}

# $1 item, $2 value, $3 label. The value never goes on a command line, where
# the process list would show it: secret-tool reads it from stdin, and on macOS
# `security -i` reads the whole command from stdin. `security -i` need not
# report a failed command, so the value is read back.
_flux_secret_set() {
  local _acct="${USER:-$(id -un)}"
  if _flux_on_macos; then
    local _kc _line
    _kc=$(_flux_keychain)
    [[ "$2" != *$'\n'* ]] || fail "'$1' contains a line break — the $(_flux_store_name) cannot take it from flux."
    _line="add-generic-password -U -a $(_flux_security_quote "$_acct") -s $(_flux_security_quote "$1")"
    _line+=" -l $(_flux_security_quote "$3") -w $(_flux_security_quote "$2")"
    if [[ -n "$_kc" ]]; then _line+=" $(_flux_security_quote "$_kc")"; fi
    printf '%s\n' "$_line" | security -i >/dev/null 2>&1
    [[ "$(security find-generic-password -a "$_acct" -s "$1" -w ${_kc:+"$_kc"} 2>/dev/null)" == "$2" ]] \
      || fail "Failed to write '$1' to the $(_flux_store_name).${_kc:+ Check FLUX_KEYCHAIN in $FLUX_CONFIG and that the keychain is unlocked.}"
  else
    command -v secret-tool >/dev/null 2>&1 \
      || fail "secret-tool not found: sudo apt install libsecret-tools (Fedora: libsecret)."
    printf '%s' "$2" | secret-tool store --label="$3" service "$1" account "$_acct" 2>/dev/null \
      || fail "Failed to write '$1' to the keyring — is one running? See docs/install.md → Linux and WSL."
  fi
}

# Removes the item from every keychain in the search list (and FLUX_KEYCHAIN):
# an item may have been stored before FLUX_KEYCHAIN was set.
_flux_secret_del() {
  local _acct="${USER:-$(id -un)}"
  if _flux_on_macos; then
    local _kc _i
    _kc=$(_flux_keychain)
    if [[ -n "$_kc" ]]; then
      security delete-generic-password -a "$_acct" -s "$1" "$_kc" >/dev/null 2>&1 || true
    fi
    for _i in 1 2 3 4 5; do
      security delete-generic-password -a "$_acct" -s "$1" >/dev/null 2>&1 || break
    done
    return 0
  else
    secret-tool clear service "$1" account "$_acct" 2>/dev/null || true
  fi
}

_kc_get()     { _flux_secret_get "flux.$1"; }
_kc_set()     { _flux_secret_set "flux.$1" "$2" "flux: $1"; }
_kc_del()     { _flux_secret_del "flux.$1"; }
_kc_get_dvc() { _flux_secret_get "flux.dvc.$1.$2"; }
_kc_set_dvc() { _flux_secret_set "flux.dvc.$1.$2" "$3" "flux: dvc $1 $2"; }
_kc_del_dvc() { _flux_secret_del "flux.dvc.$1.$2"; }

# ---------------------------------------------------------------------------
# DVC credential-process helpers
# ---------------------------------------------------------------------------

# Per-bucket names: the AWS profile flux writes on the host (claudebox's
# warden creates the same profile inside containers), and the warden resource.
_flux_profile_name() { echo "flux-dvc-$1"; }

_flux_warden_name() {
  local _n
  _n="dvc-$(printf '%s' "$1" | tr 'A-Z.' 'a-z-' | tr -cd 'a-z0-9_-')"
  echo "${_n:0:32}"
}

_flux_aws_config_file() { echo "${FLUX_AWS_CONFIG_FILE:-$HOME/.aws/config}"; }

# Body of [profile $1] in the AWS config file (empty when absent).
_flux_profile_section() {
  awk -v s="[profile $1]" '$0==s{f=1;next} /^\[/{f=0} f && NF' "$(_flux_aws_config_file)" 2>/dev/null || true
}

_flux_profile_endpoint() {
  _flux_profile_section "$1" | sed -n 's/^[[:space:]]*endpoint_url[[:space:]]*=[[:space:]]*//p' | head -1
}

# Called by boto3 via credential_process — reads the credential store, outputs JSON.
# The bucket comes from the profile line; older profiles omit it, then the
# project's git config flux.dvc-remote-bucket is used.
_flux_credential_helper() {
  local _bucket="${1:-}"
  [[ -n "$_bucket" ]] || _bucket=$(git config --get flux.dvc-remote-bucket 2>/dev/null || true)
  if [[ -z "$_bucket" ]]; then
    echo "flux _credential-helper: not inside a flux-managed project" >&2
    exit 1
  fi
  local _ak _sk
  _ak=$(_kc_get_dvc "$_bucket" "access-key-id")
  _sk=$(_kc_get_dvc "$_bucket" "secret-key")
  if [[ -z "$_ak" || -z "$_sk" ]]; then
    echo "flux _credential-helper: no credentials for bucket '${_bucket}' — run: flux config" >&2
    exit 1
  fi
  printf '{"Version":1,"AccessKeyId":"%s","SecretAccessKey":"%s"}\n' "$_ak" "$_sk"
}

# Write (or update) [profile $1] for bucket $2 with endpoint $3 in the AWS
# config file: credential_process (credential store) + endpoint_url. Idempotent.
# Uses FLUX_AWS_CONFIG_FILE when set, otherwise the default ~/.aws/config.
# Refuses a file that a claudebox container can see: editing it from there
# could make the host run any command (credential_process) or send data
# elsewhere (endpoint_url).
_flux_setup_aws_credential_process() {
  local _profile="$1" _bucket="$2" _endpoint="$3"
  local _cfg_file; _cfg_file=$(_flux_aws_config_file)
  local _flux_bin
  # type -P: an executable on PATH only. `command -v` would name this script's
  # own flux() function, and DVC could then not run the helper at all.
  _flux_bin=$(type -P flux 2>/dev/null || true)
  [[ -z "$_flux_bin" ]] \
    && _flux_bin="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  local _want
  _want=$(printf 'credential_process = %s _credential-helper %s\nendpoint_url = %s' "$_flux_bin" "$_bucket" "$_endpoint")

  if command -v cbox >/dev/null 2>&1; then
    local _mount
    if _mount=$(cbox warden _exposed "$_cfg_file" 2>/dev/null); then
      warn "${_cfg_file} is visible inside claudebox containers (via ${_mount}) — AWS profile not written."
      warn "  Set FLUX_AWS_CONFIG_FILE and AWS_CONFIG_FILE to a path no container mounts."
      return 1
    fi
  fi

  mkdir -p "$(dirname "$_cfg_file")"
  [[ -f "$_cfg_file" ]] || touch "$_cfg_file"
  [[ "$(_flux_profile_section "$_profile")" == "$_want" ]] && return 0

  # Remove the existing section (if any), then append a fresh one.
  local _tmp; _tmp=$(mktemp)
  awk -v s="[profile $_profile]" '$0==s{skip=1;next} skip && /^\[/{skip=0} !skip{print}' \
    "$_cfg_file" > "$_tmp" || true
  printf '\n[profile %s]\n%s\n' "$_profile" "$_want" >> "$_tmp"
  cp "$_tmp" "$_cfg_file"
  rm -f "$_tmp"
}

# Wire the project's DVC remote to its per-bucket AWS profile flux-dvc-<bucket>
# and keep the storage endpoint out of the committed .dvc/config. DVC lets a
# repo endpointurl override the profile, and the repo is writable from inside
# a container; so the host trusts only its own profile for where data goes.
#   $2 (optional): endpoint chosen by the user (flux add, flux clone).
# Otherwise, in order: the profile's endpoint, a legacy endpointurl in
# .dvc/config (moved out once), the committed record in .dvc/flux.
# Outside macOS (a claudebox container) the profile comes from claudebox's
# warden, so nothing is written there.
_flux_apply_dvc_profile() {
  local _dvc="${1:-}" _endpoint="${2:-}"
  [[ -n "$_dvc" ]] || _dvc=$(_flux_find_dvc 2>/dev/null || true)
  [[ -x "$_dvc" ]] || return 0
  _flux_on_host || return 0

  local _url _bucket _folder=""
  _url=$(sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*s3:\/\///p' .dvc/config 2>/dev/null | head -1 | tr -d ' ')
  _bucket=$(git config --get flux.dvc-remote-bucket 2>/dev/null || true)
  [[ -n "$_bucket" ]] || _bucket="${_url%%/*}"
  [[ "$_url" == */* ]] && _folder="${_url#*/}"
  [[ -n "$_bucket" ]] || return 0

  local _profile _repo_endpoint
  _profile=$(_flux_profile_name "$_bucket")
  _repo_endpoint=$(sed -n 's/^[[:space:]]*endpointurl[[:space:]]*=[[:space:]]*//p' .dvc/config 2>/dev/null | head -1 | tr -d ' ')
  [[ -n "$_endpoint" ]] || _endpoint=$(_flux_profile_endpoint "$_profile")
  [[ -n "$_endpoint" ]] || _endpoint="$_repo_endpoint"
  [[ -n "$_endpoint" ]] || _endpoint=$(_flux_dvc_config_read remote.endpoint 2>/dev/null || true)
  if [[ -z "$_endpoint" ]]; then
    warn "No storage endpoint known for bucket '${_bucket}' — run: flux add"
    return 0
  fi

  _flux_setup_aws_credential_process "$_profile" "$_bucket" "$_endpoint" || return 0
  "$_dvc" remote modify --local r2remote profile "$_profile" --quiet 2>/dev/null || true
  # Strip legacy plaintext credentials written by older flux versions
  local _cfg=".dvc/config.local"
  if [[ -f "$_cfg" ]]; then
    local _tmp; _tmp=$(mktemp)
    grep -vE '^\s*(access_key_id|secret_access_key)\s*=' "$_cfg" > "$_tmp" || true
    mv "$_tmp" "$_cfg"
  fi

  # Committed record of the endpoint, so 'flux clone' works on a new machine.
  [[ "$(_flux_dvc_config_read remote.endpoint 2>/dev/null || true)" == "$_endpoint" ]] \
    || _flux_dvc_config_write remote.endpoint "$_endpoint"
  if [[ -n "$_repo_endpoint" ]]; then
    local _tmp2; _tmp2=$(mktemp)
    grep -vE '^\s*endpointurl\s*=' .dvc/config > "$_tmp2" || true
    mv "$_tmp2" .dvc/config
    ok "Storage endpoint moved from .dvc/config to the AWS profile '${_profile}'."
  fi

  _flux_warden_setup "$_bucket" "$_folder" "$_profile" "$_endpoint"
}

# claudebox (optional): let its containers reach this project's DVC storage
# through warden, the host-side broker — containers never hold the R2 keys.
# Writes a [warden "<resource>"] section into the tracked .cbox (approved on
# the host at the next cbox session) and registers the bucket as a warden
# resource the first time. .cbox is in git's config format: git config writes it.
_flux_warden_setup() {
  local _bucket="$1" _folder="$2" _profile="$3" _endpoint="$4"
  command -v cbox >/dev/null 2>&1 || return 0
  [[ -n "$_folder" ]] || return 0
  local _name; _name=$(_flux_warden_name "$_bucket")
  [[ "$(git config -f .cbox --get "warden.${_name}.prefix" 2>/dev/null || true)" == "$_folder" ]] && return 0
  if ! git config -f .cbox "warden.${_name}.prefix" "$_folder" 2>/dev/null; then
    warn "claudebox: could not add storage access to .cbox (older layout?) — start cbox once in this project, then run flux again."
    return 0
  fi
  ok "claudebox: .cbox lets this project's containers use bucket '${_bucket}' (prefix ${_folder})."
  local _out _spec
  _spec=$(printf '%s\n' \
    "type         = http" \
    "upstream     = ${_endpoint}" \
    "auth         = sigv4" \
    "key-id       = flux.dvc.${_bucket}.access-key-id" \
    "secret       = flux.dvc.${_bucket}.secret-key" \
    "policy       = dvc" \
    "bucket       = ${_bucket}" \
    "availability = project" \
    "profile      = ${_profile}")
  if _out=$(printf '%s\n' "$_spec" | cbox warden _ensure "$_name" 2>&1); then
    [[ "$_out" == *added* ]] && ok "claudebox: ${_out#✔ }"
  else
    warn "claudebox: could not register warden resource '${_name}' — update claudebox (brew upgrade claudebox)."
  fi
  return 0
}

# Undoes _flux_warden_setup in the project: drops flux's section from .cbox,
# and .cbox itself once nothing else is left in it. Other sections (container
# settings, the user's own resources) stay. The warden resource on the host
# stays too — other projects in the same bucket use it.
_flux_warden_remove() {
  [[ -f .cbox ]] || return 0
  local _url _bucket
  _url=$(sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*s3:\/\///p' .dvc/config 2>/dev/null | head -1 | tr -d ' ')
  _bucket=$(git config --get flux.dvc-remote-bucket 2>/dev/null || true)
  [[ -n "$_bucket" ]] || _bucket="${_url%%/*}"
  [[ -n "$_bucket" ]] || return 0
  local _name; _name=$(_flux_warden_name "$_bucket")
  git config -f .cbox --remove-section "warden.${_name}" 2>/dev/null || return 0
  if sed -e 's/[#;].*//' .cbox | grep -q '[^[:space:]]'; then
    ok "claudebox: removed this project's storage access from .cbox."
  else
    git rm --cached -q -f .cbox 2>/dev/null || true
    rm -f .cbox
    ok "claudebox: .cbox removed (it held only this project's storage access)."
  fi
}

# In a claudebox container, storage access comes from warden's AWS profile.
# Without it DVC can only fail, so say why up front.
_flux_storage_hint() {
  _flux_on_host && return 0
  [[ -n "${AWS_CONFIG_FILE:-}" ]] && return 0
  warn "No storage access in this container — DVC pull/push will fail."
  warn "  On the host: run 'flux' once in this project, then approve it with 'cbox warden approve'."
  return 0
}

# ---------------------------------------------------------------------------
# Write non-sensitive global config to flux.env
# ---------------------------------------------------------------------------

_flux_write_config() {
  # $1: newline-separated "bucket:account_id" DVC remote entries
  # $2: size cap MB
  # $3: verbose
  # $4: newline-separated "proto:host:account" git account entries
  # $5: primary DVC remote bucket name
  # $6: FLUX_AWS_CONFIG_FILE value (empty = leave commented out)
  # FLUX_KEYCHAIN comes from the loaded flux.env (unset = leave commented out)
  local dvc_str="$1" cap="$2" verbose="$3" git_str="$4" primary_dvc="${5:-}" aws_cfg="${6:-}"
  # Normalize aws_cfg to $HOME-relative so flux.env stays machine-independent
  [[ -n "$aws_cfg" ]] && aws_cfg="\$HOME${aws_cfg#"$HOME"}"
  local _kc_cfg="${FLUX_KEYCHAIN:-}"
  if [[ "$_kc_cfg" == "$HOME"/* ]]; then _kc_cfg="\$HOME${_kc_cfg#"$HOME"}"; fi
  mkdir -p "$(dirname "$FLUX_CONFIG")"
  local tmp; tmp=$(mktemp)
  {
    echo "# flux configuration"
    echo "# This file is managed by 'flux config' — you normally don't edit it by hand."
    echo "# Sensitive credentials (access key, secret key) are stored in the $(_flux_store_name),"
    echo "# keyed per bucket as flux.dvc.{bucket}.{access-key-id|secret-key}."
    echo ""
    echo "# ── DVC remotes ───────────────────────────────────────────────────────────────"
    echo "# One or more Cloudflare R2 accounts. Format: \"bucket:account_id\""
    echo "# Credentials are stored in the $(_flux_store_name) — not here."
    echo "FLUX_DVC_REMOTES=("
    if [[ -n "$dvc_str" ]]; then
      while IFS= read -r entry; do
        [[ -n "$entry" ]] && printf '  "%s"\n' "$entry"
      done <<< "$dvc_str"
    fi
    echo ")"
    echo "FLUX_PRIMARY_DVC_REMOTE=${primary_dvc}  # active remote bucket; must match an entry in FLUX_DVC_REMOTES"
    echo ""
    echo "# ── routing ───────────────────────────────────────────────────────────────────"
    echo "FLUX_SIZE_CAP_MB=${cap}        # files larger than this go to R2; smaller stay in Git"
    echo "FLUX_VERBOSE=${verbose}        # verbose hook output (true/false)"
    echo ""
    echo "# ── DVC credential process ────────────────────────────────────────────────────"
    echo "# AWS config file that holds one [profile flux-dvc-<bucket>] per bucket: the R2"
    echo "# endpoint and the credential_process. Leave commented to use \$HOME/.aws/config;"
    echo "# set a path of its own to keep flux apart from your personal AWS setup."
    if [[ -n "$aws_cfg" ]]; then
      echo "FLUX_AWS_CONFIG_FILE=${aws_cfg}"
    else
      echo "# FLUX_AWS_CONFIG_FILE=${FLUX_CONFIG%/*}/aws.conf"
    fi
    echo ""
    echo "# ── credential store (macOS) ──────────────────────────────────────────────────"
    echo "# Keychain for flux's credentials: a name in ~/Library/Keychains or a path."
    echo "# Leave commented to use your default keychain (usually login). flux looks in"
    echo "# this keychain first, then in the keychain search list."
    if [[ -n "${FLUX_KEYCHAIN:-}" ]]; then
      echo "FLUX_KEYCHAIN=\"${_kc_cfg}\""
    else
      echo "# FLUX_KEYCHAIN=\"\$HOME/Library/Keychains/shared.keychain-db\""
    fi
    echo ""
    echo "# ── git accounts ──────────────────────────────────────────────────────────────"
    echo "# One or more hosting accounts used to propose git remote URLs during 'flux add'."
    echo "# Format: \"protocol:host:account\"  (protocol: ssh or https)"
    echo "FLUX_GIT_ACCOUNTS=("
    if [[ -n "$git_str" ]]; then
      while IFS= read -r entry; do
        [[ -n "$entry" ]] && printf '  "%s"\n' "$entry"
      done <<< "$git_str"
    fi
    echo ")"
  } > "$tmp"
  chmod 600 "$tmp"
  # cp follows symlinks — writes to the real file, preserving any symlink at $FLUX_CONFIG
  cp "$tmp" "$FLUX_CONFIG"
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# Prompt for a value, showing current as default. Sets global FLUX_VALUE.
# secret=true → hidden input, shows "****" hint.
# ---------------------------------------------------------------------------

_flux_prompt_value() {
  local label="$1" current="${2:-}" secret="${3:-false}"
  local hint value

  if [[ -n "$current" ]]; then
    [[ "$secret" == "true" ]] \
      && hint=" [current: ****]" \
      || hint=" [current: $current]"
  else
    hint=""
  fi

  if [[ "$secret" == "true" ]]; then
    read -rsp "  ${label}${hint}: " value || true; echo
  else
    read -rp  "  ${label}${hint}: " value || true
  fi

  [[ -z "$value" ]] && value="$current"
  FLUX_VALUE="$value"
}

# ---------------------------------------------------------------------------
# Return 0 if flux is fully configured, 1 otherwise.
# Sources flux.env as a side effect, making FLUX_DVC_REMOTES, FLUX_GIT_ACCOUNTS
# etc. available to the caller.
# ---------------------------------------------------------------------------

_flux_is_configured() {
  # In a claudebox container there is no credential store and usually no flux.env:
  # project settings come from the repo, storage access from warden.
  if _flux_in_container; then
    # shellcheck source=/dev/null
    [[ -f "$FLUX_CONFIG" ]] && source "$FLUX_CONFIG" 2>/dev/null
    return 0
  fi
  [[ -f "$FLUX_CONFIG" ]] || return 1
  FLUX_DVC_REMOTES=()
  FLUX_GIT_ACCOUNTS=()
  FLUX_PRIMARY_DVC_REMOTE=""
  # shellcheck source=/dev/null
  source "$FLUX_CONFIG" 2>/dev/null || return 1
  [[ "${#FLUX_DVC_REMOTES[@]}" -gt 0 ]] || return 1
  local _bucket
  if [[ -n "$FLUX_PRIMARY_DVC_REMOTE" ]]; then
    _bucket="$FLUX_PRIMARY_DVC_REMOTE"
  else
    _bucket="${FLUX_DVC_REMOTES[0]%%:*}"
  fi
  [[ -n "$(_kc_get_dvc "$_bucket" 'access-key-id')" ]] || return 1
  [[ -n "$(_kc_get_dvc "$_bucket" 'secret-key')" ]]    || return 1
}

# Makes sure the current branch tracks a branch on origin, and sets that up
# when it is missing. A branch created inside a claudebox container never has
# one: there .git/config is read-only. On the host flux links the branch to
# origin/<branch>, or — with "publish" (sync) — pushes it there first.
_flux_require_git_remote() {
  local _mode="${1:-}"
  git remote get-url origin &>/dev/null \
    || fail "No git remote configured. Run: git remote add origin <url>"
  git rev-parse --abbrev-ref --symbolic-full-name '@{u}' &>/dev/null && return 0

  local _branch
  _branch=$(git branch --show-current 2>/dev/null)
  [[ -n "$_branch" ]] \
    || fail "No branch checked out. Run: git switch <branch>"
  # In claudebox .git/config is a read-only mount (CBOX_PROTECT_GIT).
  [[ -w "$(git rev-parse --git-path config)" ]] \
    || fail "Branch '${_branch}' is not linked to origin yet, and git settings are read-only here (claudebox). Run flux once on the host; it links the branch."

  git fetch --quiet origin "$_branch" 2>/dev/null || true
  if git show-ref --verify --quiet "refs/remotes/origin/${_branch}"; then
    git branch --quiet --set-upstream-to="origin/${_branch}" "$_branch" \
      || fail "Could not link '${_branch}' to origin/${_branch}. Run: git branch -u origin/${_branch}"
    ok "Branch linked: ${_branch} → origin/${_branch}"
    return 0
  fi

  [[ "$_mode" == "publish" ]] \
    || fail "Branch '${_branch}' is not on origin yet. Run: flux (a sync publishes it)"
  local _err
  _err=$(git push --quiet -u origin "$_branch" 2>&1) \
    || fail "Could not publish '${_branch}' to origin: ${_err}"
  ok "Branch published: ${_branch} → origin/${_branch}"
}

# ---------------------------------------------------------------------------
# help
# ---------------------------------------------------------------------------

_flux_help() {
  cat <<'EOF'
flux — keeps large files out of git: small ones go to git, large ones to object storage

Sync
  flux                         sync both ways (pull, then push)
  flux "note"                  sync, with a note on the commit
  flux pull                    download only (git pull and dvc pull)
  flux dry-run                 show where each file would go, without syncing

Projects
  flux add                     make this project a flux project
  flux clone <git-url>         clone a flux project, with storage access set up
  flux list                    all flux projects (inside one: also its pins)
  flux remove                  remove flux from this project
  flux remove git | dvc        remove only flux's git settings, or only DVC

Routing rules
  flux cap                     the size limit for git (larger files go to storage)
  flux cap <MB>                set this project's limit
  flux cap --reset             back to the global limit
  flux pin dvc | git           this folder always goes to storage, or always to git
  flux pin reset               remove this folder's pin
  flux pin reset --all         remove all pins

Setup and checks
  flux config                  set up storage, change global settings
  flux doctor                  check the setup
  flux version                 show the version

Works with: cbox, cdot
Docs: https://github.com/bpeterme/flux
EOF
}

# ---------------------------------------------------------------------------
# Sanitize a folder name into a valid git repo name
# ---------------------------------------------------------------------------

_flux_sanitize_repo_name() {
  echo "$1" | tr ' ' '-' | tr -cd '[:alnum:]._-'
}

# ---------------------------------------------------------------------------
# config — set up if unconfigured, manage if configured
# ---------------------------------------------------------------------------

_flux_config() {
  _flux_require_host
  clear 2>/dev/null || true

  # ── helpers (defined globally when _flux_config runs) ─────────────────────

  _cfg_dvc_str() {
    local _s=""
    for _e in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do _s+="${_e}"$'\n'; done
    echo "$_s"
  }

  _cfg_git_str() {
    local _s=""
    for _e in ${FLUX_GIT_ACCOUNTS[@]+"${FLUX_GIT_ACCOUNTS[@]}"}; do _s+="${_e}"$'\n'; done
    echo "$_s"
  }

  _cfg_save() {
    if [[ -z "$FLUX_PRIMARY_DVC_REMOTE" ]] && [[ "${#FLUX_DVC_REMOTES[@]}" -gt 0 ]]; then
      FLUX_PRIMARY_DVC_REMOTE="${FLUX_DVC_REMOTES[0]%%:*}"
    fi
    _flux_write_config "$(_cfg_dvc_str)" "${FLUX_SIZE_CAP_MB:-5}" "${FLUX_VERBOSE:-false}" "$(_cfg_git_str)" "$FLUX_PRIMARY_DVC_REMOTE" "${FLUX_AWS_CONFIG_FILE:-}"
    ok "Config saved: $FLUX_CONFIG"
  }

  _cfg_show_dvc() {
    echo "  DVC remotes:"
    if [[ "${#FLUX_DVC_REMOTES[@]}" -eq 0 ]]; then
      echo "    (none)"
    else
      local _i=1
      for _e in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do
        local _b="${_e%%:*}" _cred_badge _primary_mark=""
        local _ak _sk
        _ak=$(_kc_get_dvc "$_b" "access-key-id")
        _sk=$(_kc_get_dvc "$_b" "secret-key")
        if [[ -n "$_ak" && -n "$_sk" ]]; then
          _cred_badge="${GREEN}[✔]${NC}"
        else
          _cred_badge="${YELLOW}[✘ credentials missing]${NC}"
        fi
        if [[ "${#FLUX_DVC_REMOTES[@]}" -gt 1 ]] && \
           { [[ "$_b" == "$FLUX_PRIMARY_DVC_REMOTE" ]] || \
             [[ -z "$FLUX_PRIMARY_DVC_REMOTE" && $_i -eq 1 ]]; }; then
          _primary_mark="  [← primary]"
        fi
        printf "    %d. %s  " "$_i" "$_e"
        echo -e "${_cred_badge}${_primary_mark}"
        (( _i++ ))
      done
    fi
  }

  _cfg_show_git() {
    echo "  Git accounts:"
    if [[ "${#FLUX_GIT_ACCOUNTS[@]}" -eq 0 ]]; then
      echo "    (none)"
    else
      local _i=1
      for _e in ${FLUX_GIT_ACCOUNTS[@]+"${FLUX_GIT_ACCOUNTS[@]}"}; do
        local _proto="${_e%%:*}" _rest="${_e#*:}"
        local _host="${_rest%%:*}" _account="${_rest#*:}"
        local _badge
        if [[ ( "$_proto" == "ssh" || "$_proto" == "https" ) && \
              -n "$_host" && -n "$_account" ]]; then
          _badge="${GREEN}[✔]${NC}"
        else
          _badge="${YELLOW}[✘ incomplete]${NC}"
        fi
        printf "    %d. %s  " "$_i" "$_e"
        echo -e "${_badge}"
        (( _i++ ))
      done
    fi
  }

  _cfg_prompt_dvc() {
    # Prompts for a DVC remote entry. Uses $1 $2 as current bucket/account_id.
    # Sets globals: _DVC_BUCKET _DVC_ACCOUNT_ID _DVC_ACCESS_KEY _DVC_SECRET_KEY
    _flux_prompt_value "Bucket"        "${1:-}" false; _DVC_BUCKET="$FLUX_VALUE"
    _flux_prompt_value "Account ID"    "${2:-}" false; _DVC_ACCOUNT_ID="$FLUX_VALUE"
    _flux_prompt_value "Access Key ID" ""       false; _DVC_ACCESS_KEY="$FLUX_VALUE"
    _flux_prompt_value "Secret Key"    ""       true;  _DVC_SECRET_KEY="$FLUX_VALUE"
  }

  _cfg_prompt_git() {
    # Prompts for a git account entry. Uses $1 $2 $3 as current proto/host/account.
    # Sets global: _GIT_ENTRY
    local _p
    while true; do
      _flux_prompt_value "Protocol (ssh/https)" "${1:-ssh}" false; _p="$FLUX_VALUE"
      [[ "$_p" == "ssh" || "$_p" == "https" ]] && break
      warn "Protocol must be 'ssh' or 'https'."
    done
    _flux_prompt_value "Host"    "${2:-github.com}" false; local _h="$FLUX_VALUE"
    _flux_prompt_value "Account" "${3:-}"           false; local _a="$FLUX_VALUE"
    _GIT_ENTRY="${_p}:${_h}:${_a}"
  }

  # ── load current state ────────────────────────────────────────────────────

  FLUX_DVC_REMOTES=()
  FLUX_GIT_ACCOUNTS=()
  FLUX_PRIMARY_DVC_REMOTE=""
  FLUX_SIZE_CAP_MB=5
  FLUX_VERBOSE=false

  if [[ -f "$FLUX_CONFIG" ]]; then
    # shellcheck source=/dev/null
    source "$FLUX_CONFIG" 2>/dev/null || true
  fi

  # ── detect legacy format ──────────────────────────────────────────────────

  local _legacy=false
  if [[ -n "${FLUX_R2_BUCKET:-}" ]] && [[ "${#FLUX_DVC_REMOTES[@]}" -eq 0 ]]; then
    _legacy=true
  fi

  # ── decide: setup or manage ───────────────────────────────────────────────

  local _has_creds=false
  if [[ "${#FLUX_DVC_REMOTES[@]}" -gt 0 ]]; then
    local _b="${FLUX_DVC_REMOTES[0]%%:*}"
    [[ -n "$(_kc_get_dvc "$_b" 'access-key-id')" ]] && _has_creds=true
  fi

  if [[ "$_legacy" == "true" ]] || [[ "${#FLUX_DVC_REMOTES[@]}" -eq 0 ]] || [[ "$_has_creds" == "false" ]]; then

    # ── not configured (or legacy): full setup ────────────────────────────
    echo ""
    if [[ "$_legacy" == "true" ]]; then
      warn "Legacy config detected. Re-configuring in new multi-account format."
      echo ""
      FLUX_DVC_REMOTES=()
      FLUX_GIT_ACCOUNTS=()
    else
      echo "  flux is not configured. Let's set it up:"
      echo ""
    fi

    # Stash existing entries before resetting; they are preserved below and
    # never silently discarded — only missing credentials are prompted for.
    local _preset_dvc=(${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}) _preset_git=(${FLUX_GIT_ACCOUNTS[@]+"${FLUX_GIT_ACCOUNTS[@]}"})
    FLUX_DVC_REMOTES=()
    FLUX_GIT_ACCOUNTS=()

    echo "  ── DVC remotes (Cloudflare R2) ──────────────────────────────────────────"
    echo ""

    if [[ "${#_preset_dvc[@]}" -gt 0 ]]; then
      # Preserve all existing entries; only prompt for missing credentials or new entries.
      FLUX_DVC_REMOTES=(${_preset_dvc[@]+"${_preset_dvc[@]}"})
      echo "  Existing DVC remotes:"
      local _pi=0
      for _pe in ${_preset_dvc[@]+"${_preset_dvc[@]}"}; do
        local _pb="${_pe%%:*}" _pa="${_pe#*:}"
        local _cst; [[ -n "$(_kc_get_dvc "$_pb" 'access-key-id')" ]] && _cst="credentials OK" || _cst="credentials MISSING"
        printf "    %d. %-28s account: %s  (%s)\n" "$(( _pi + 1 ))" "$_pb" "$_pa" "$_cst"
        (( ++_pi ))
      done
      echo ""
      _pi=0
      for _pe in ${_preset_dvc[@]+"${_preset_dvc[@]}"}; do
        local _pb="${_pe%%:*}"
        if [[ -z "$(_kc_get_dvc "$_pb" 'access-key-id')" ]]; then
          local _fix; read -rp "  Entry $(( _pi + 1 )) ('$_pb') is missing credentials. Enter them now? [Y/n]: " _fix || true
          if [[ ! "${_fix:-Y}" =~ ^[Nn]$ ]]; then
            echo ""
            _flux_prompt_value "Access Key ID" "" false; local _ak="$FLUX_VALUE"
            _flux_prompt_value "Secret Key"    "" true;  local _sk="$FLUX_VALUE"
            if [[ -n "$_ak" && -n "$_sk" ]]; then
              _kc_set_dvc "$_pb" "access-key-id" "$_ak"
              _kc_set_dvc "$_pb" "secret-key"    "$_sk"
              ok "Credentials saved for '${_pb}'."
            else
              warn "Credentials not updated — both fields are required."
            fi
            echo ""
          fi
        fi
        (( ++_pi ))
      done
      local _more; read -rp "  Add another DVC remote? [y/N]: " _more || true
      if [[ "${_more:-N}" =~ ^[Yy]$ ]]; then
        echo ""
        while true; do
          _cfg_prompt_dvc
          if [[ -z "$_DVC_BUCKET" ]]; then
            warn "Bucket is required."; continue
          fi
          [[ -n "$_DVC_ACCOUNT_ID"  ]] || { warn "Account ID is required."; continue; }
          [[ -n "$_DVC_ACCESS_KEY"  ]] || { warn "Access Key ID is required."; continue; }
          [[ -n "$_DVC_SECRET_KEY"  ]] || { warn "Secret Key is required."; continue; }
          FLUX_DVC_REMOTES+=("${_DVC_BUCKET}:${_DVC_ACCOUNT_ID}")
          _kc_set_dvc "$_DVC_BUCKET" "access-key-id" "$_DVC_ACCESS_KEY"
          _kc_set_dvc "$_DVC_BUCKET" "secret-key"    "$_DVC_SECRET_KEY"
          ok "DVC remote '${_DVC_BUCKET}' saved."
          echo ""
          local _more2; read -rp "  Add another DVC remote? [y/N]: " _more2 || true
          [[ "${_more2:-N}" =~ ^[Yy]$ ]] || break
          echo ""
        done
      fi
    else
      while true; do
        _cfg_prompt_dvc
        if [[ -z "$_DVC_BUCKET" ]]; then
          warn "Bucket is required."; continue
        fi
        [[ -n "$_DVC_ACCOUNT_ID"  ]] || { warn "Account ID is required."; continue; }
        [[ -n "$_DVC_ACCESS_KEY"  ]] || { warn "Access Key ID is required."; continue; }
        [[ -n "$_DVC_SECRET_KEY"  ]] || { warn "Secret Key is required."; continue; }
        FLUX_DVC_REMOTES+=("${_DVC_BUCKET}:${_DVC_ACCOUNT_ID}")
        _kc_set_dvc "$_DVC_BUCKET" "access-key-id" "$_DVC_ACCESS_KEY"
        _kc_set_dvc "$_DVC_BUCKET" "secret-key"    "$_DVC_SECRET_KEY"
        ok "DVC remote '${_DVC_BUCKET}' saved."
        echo ""
        local _more; read -rp "  Add another DVC remote? [y/N]: " _more || true
        [[ "${_more:-N}" =~ ^[Yy]$ ]] || break
        echo ""
      done
    fi

    echo ""
    echo "  ── Routing ──────────────────────────────────────────────────────────────"
    echo ""
    while true; do
      _flux_prompt_value "Size cap MB" "${FLUX_SIZE_CAP_MB:-5}" false
      [[ "$FLUX_VALUE" =~ ^[1-9][0-9]*$ ]] && { FLUX_SIZE_CAP_MB="$FLUX_VALUE"; break; }
      warn "Size cap must be a positive integer."
    done
    while true; do
      _flux_prompt_value "Verbose (true/false)" "${FLUX_VERBOSE:-false}" false
      [[ "$FLUX_VALUE" == "true" || "$FLUX_VALUE" == "false" ]] && { FLUX_VERBOSE="$FLUX_VALUE"; break; }
      warn "Verbose must be 'true' or 'false'."
    done

    echo ""
    echo "  ── Git accounts (optional) ──────────────────────────────────────────────"
    echo "  Used to propose git remote URLs during 'flux add'."
    echo ""

    if [[ "${#_preset_git[@]}" -gt 0 ]]; then
      # Preserve all existing entries; offer to add new ones.
      FLUX_GIT_ACCOUNTS=(${_preset_git[@]+"${_preset_git[@]}"})
      echo "  Existing git accounts (all preserved):"
      local _gi=1
      for _ge in ${_preset_git[@]+"${_preset_git[@]}"}; do
        printf "    %d. %s\n" "$_gi" "$_ge"
        (( _gi++ ))
      done
      echo ""
      local _more; read -rp "  Add another git account? [y/N]: " _more || true
      if [[ "${_more:-N}" =~ ^[Yy]$ ]]; then
        echo ""
        while true; do
          _cfg_prompt_git
          local _acct="${_GIT_ENTRY##*:}"
          [[ -z "$_acct" ]] && break
          FLUX_GIT_ACCOUNTS+=("$_GIT_ENTRY")
          ok "Git account '${_GIT_ENTRY}' added."
          echo ""
          local _more2; read -rp "  Add another git account? [y/N]: " _more2 || true
          [[ "${_more2:-N}" =~ ^[Yy]$ ]] || break
          echo ""
        done
      fi
    else
      while true; do
        _cfg_prompt_git
        local _acct="${_GIT_ENTRY##*:}"
        [[ -z "$_acct" ]] && break
        FLUX_GIT_ACCOUNTS+=("$_GIT_ENTRY")
        ok "Git account '${_GIT_ENTRY}' added."
        echo ""
        local _more; read -rp "  Add another git account? [y/N]: " _more || true
        [[ "${_more:-N}" =~ ^[Yy]$ ]] || break
        echo ""
      done
    fi

    echo ""
    _cfg_save
    echo ""

  else

    # ── already configured: manage ────────────────────────────────────────
    local _subcmd _subarg _idx _entry _old _bucket

    while true; do
      clear 2>/dev/null || true
      echo ""
      echo "  flux config  —  ${FLUX_CONFIG}"
      echo ""
      _cfg_show_dvc
      echo ""
      _cfg_show_git
      echo ""
      printf "  Routing: %s MB  verbose: %s\n" "${FLUX_SIZE_CAP_MB:-5}" "${FLUX_VERBOSE:-false}"
      echo ""
      local _choice
      read -rp "  [d] DVC remotes   [g] Git accounts   [o] Routing   [r] Remove all   Enter to exit: " _choice || true
      echo ""

      case "${_choice:-}" in

        d|D)
          while true; do
            clear 2>/dev/null || true
            echo ""
            _cfg_show_dvc
            echo ""
            local _sub _dvc_n="${#FLUX_DVC_REMOTES[@]}"
            if (( _dvc_n == 0 )); then
              read -rp "  [a] Add   Enter to go back: " _sub || true
            elif (( _dvc_n == 1 )); then
              read -rp "  [a] Add   [e] Edit   [r] Remove   Enter to go back: " _sub || true
            else
              read -rp "  [a] Add   [e #] Edit   [r #] Remove   [p #] Set primary   Enter to go back: " _sub || true
            fi
            echo ""
            _subcmd="${_sub%% *}"; _subarg="${_sub#* }"
            [[ "$_subcmd" == "$_subarg" ]] && _subarg=""
            case "$_subcmd" in
              a|A)
                echo ""
                _cfg_prompt_dvc
                if [[ -n "$_DVC_BUCKET" && -n "$_DVC_ACCESS_KEY" ]]; then
                  FLUX_DVC_REMOTES+=("${_DVC_BUCKET}:${_DVC_ACCOUNT_ID}")
                  _kc_set_dvc "$_DVC_BUCKET" "access-key-id" "$_DVC_ACCESS_KEY"
                  _kc_set_dvc "$_DVC_BUCKET" "secret-key"    "$_DVC_SECRET_KEY"
                  _cfg_save
                else
                  warn "Skipped — bucket and credentials required."
                fi ;;
              e|E)
                [[ -z "$_subarg" && _dvc_n -eq 1 ]] && _subarg="1"
                if [[ "$_subarg" =~ ^[0-9]+$ ]]; then
                  _idx=$(( _subarg - 1 ))
                  if (( _idx >= 0 && _idx < ${#FLUX_DVC_REMOTES[@]} )); then
                    _old="${FLUX_DVC_REMOTES[$_idx]}"
                    echo ""
                    _cfg_prompt_dvc "${_old%%:*}" "${_old#*:}"
                    if [[ -n "$_DVC_BUCKET" ]]; then
                      if [[ "${_old%%:*}" != "$_DVC_BUCKET" ]]; then
                        _kc_del_dvc "${_old%%:*}" "access-key-id"
                        _kc_del_dvc "${_old%%:*}" "secret-key"
                        [[ "$FLUX_PRIMARY_DVC_REMOTE" == "${_old%%:*}" ]] && FLUX_PRIMARY_DVC_REMOTE="$_DVC_BUCKET"
                      fi
                      FLUX_DVC_REMOTES[$_idx]="${_DVC_BUCKET}:${_DVC_ACCOUNT_ID}"
                      [[ -n "$_DVC_ACCESS_KEY" ]] && _kc_set_dvc "$_DVC_BUCKET" "access-key-id" "$_DVC_ACCESS_KEY"
                      [[ -n "$_DVC_SECRET_KEY" ]] && _kc_set_dvc "$_DVC_BUCKET" "secret-key"    "$_DVC_SECRET_KEY"
                      _cfg_save
                    fi
                  else warn "Invalid index."; fi
                else warn "Usage: e #  (e.g. 'e 2')"; fi ;;
              r|R)
                [[ -z "$_subarg" && _dvc_n -eq 1 ]] && _subarg="1"
                if [[ "$_subarg" =~ ^[0-9]+$ ]]; then
                  _idx=$(( _subarg - 1 ))
                  if (( _idx >= 0 && _idx < ${#FLUX_DVC_REMOTES[@]} )); then
                    _bucket="${FLUX_DVC_REMOTES[$_idx]%%:*}"
                    FLUX_DVC_REMOTES=( "${FLUX_DVC_REMOTES[@]:0:$_idx}" "${FLUX_DVC_REMOTES[@]:$((_idx+1))}" )
                    _kc_del_dvc "$_bucket" "access-key-id"
                    _kc_del_dvc "$_bucket" "secret-key"
                    [[ "$FLUX_PRIMARY_DVC_REMOTE" == "$_bucket" ]] && FLUX_PRIMARY_DVC_REMOTE=""
                    _cfg_save
                    ok "Removed DVC remote '${_bucket}'."
                  else warn "Invalid index."; fi
                else warn "Usage: r #  (e.g. 'r 2')"; fi ;;
              p|P)
                if [[ "$_subarg" =~ ^[0-9]+$ ]]; then
                  _idx=$(( _subarg - 1 ))
                  if (( _idx >= 0 && _idx < ${#FLUX_DVC_REMOTES[@]} )); then
                    FLUX_PRIMARY_DVC_REMOTE="${FLUX_DVC_REMOTES[$_idx]%%:*}"
                    _cfg_save
                    ok "Primary DVC remote set to '${FLUX_PRIMARY_DVC_REMOTE}'."
                  else warn "Invalid index."; fi
                else warn "Usage: p #  (e.g. 'p 2')"; fi ;;
              "") break ;;
              *) warn "Unknown command." ;;
            esac
          done ;;

        g|G)
          while true; do
            clear 2>/dev/null || true
            echo ""
            _cfg_show_git
            echo ""
            local _sub _git_n="${#FLUX_GIT_ACCOUNTS[@]}"
            if (( _git_n == 0 )); then
              read -rp "  [a] Add   Enter to go back: " _sub || true
            elif (( _git_n == 1 )); then
              read -rp "  [a] Add   [e] Edit   [r] Remove   Enter to go back: " _sub || true
            else
              read -rp "  [a] Add   [e #] Edit   [r #] Remove   Enter to go back: " _sub || true
            fi
            echo ""
            _subcmd="${_sub%% *}"; _subarg="${_sub#* }"
            [[ "$_subcmd" == "$_subarg" ]] && _subarg=""
            case "$_subcmd" in
              a|A)
                echo ""
                _cfg_prompt_git
                if [[ -n "${_GIT_ENTRY##*:}" ]]; then
                  FLUX_GIT_ACCOUNTS+=("$_GIT_ENTRY")
                  _cfg_save
                else
                  warn "Skipped — account is required."
                fi ;;
              e|E)
                [[ -z "$_subarg" && _git_n -eq 1 ]] && _subarg="1"
                if [[ "$_subarg" =~ ^[0-9]+$ ]]; then
                  _idx=$(( _subarg - 1 ))
                  if (( _idx >= 0 && _idx < ${#FLUX_GIT_ACCOUNTS[@]} )); then
                    _old="${FLUX_GIT_ACCOUNTS[$_idx]}"
                    local _op="${_old%%:*}" _or="${_old#*:}"
                    echo ""
                    _cfg_prompt_git "$_op" "${_or%%:*}" "${_or#*:}"
                    if [[ -n "${_GIT_ENTRY##*:}" ]]; then
                      FLUX_GIT_ACCOUNTS[$_idx]="$_GIT_ENTRY"
                      _cfg_save
                    fi
                  else warn "Invalid index."; fi
                else warn "Usage: e #  (e.g. 'e 2')"; fi ;;
              r|R)
                [[ -z "$_subarg" && _git_n -eq 1 ]] && _subarg="1"
                if [[ "$_subarg" =~ ^[0-9]+$ ]]; then
                  _idx=$(( _subarg - 1 ))
                  if (( _idx >= 0 && _idx < ${#FLUX_GIT_ACCOUNTS[@]} )); then
                    local _removed="${FLUX_GIT_ACCOUNTS[$_idx]}"
                    FLUX_GIT_ACCOUNTS=( "${FLUX_GIT_ACCOUNTS[@]:0:$_idx}" "${FLUX_GIT_ACCOUNTS[@]:$((_idx+1))}" )
                    _cfg_save
                    ok "Removed git account '${_removed}'."
                  else warn "Invalid index."; fi
                else warn "Usage: r #  (e.g. 'r 2')"; fi ;;
              "") break ;;
              *) warn "Unknown command." ;;
            esac
          done ;;

        o|O)
          clear 2>/dev/null || true
          echo ""
          while true; do
            _flux_prompt_value "Size cap MB" "${FLUX_SIZE_CAP_MB:-5}" false
            [[ "$FLUX_VALUE" =~ ^[1-9][0-9]*$ ]] && { FLUX_SIZE_CAP_MB="$FLUX_VALUE"; break; }
            warn "Size cap must be a positive integer."
          done
          while true; do
            _flux_prompt_value "Verbose (true/false)" "${FLUX_VERBOSE:-false}" false
            [[ "$FLUX_VALUE" == "true" || "$FLUX_VALUE" == "false" ]] && { FLUX_VERBOSE="$FLUX_VALUE"; break; }
            warn "Verbose must be 'true' or 'false'."
          done
          echo ""
          _cfg_save ;;

        r|R)
          clear 2>/dev/null || true
          local _confirm
          read -rp "  Remove all flux config and credentials? [y/N]: " _confirm || true
          if [[ "${_confirm:-}" =~ ^[Yy]$ ]]; then
            for _entry in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do
              _bucket="${_entry%%:*}"
              _kc_del_dvc "$_bucket" "access-key-id"
              _kc_del_dvc "$_bucket" "secret-key"
            done
            rm -f "$FLUX_CONFIG"
            ok "Config and all credentials removed."
          else
            echo "  Cancelled."
          fi
          break ;;

        "") break ;;
      esac
    done
    echo ""
  fi
}

# ---------------------------------------------------------------------------
# Sub-repo management — detect nested git repos and maintain .gitignore exclusions
# ---------------------------------------------------------------------------

_flux_scan_subrepos() {
  # Outputs newline-separated relative paths to top-level nested git repo roots.
  # "Top-level" means not nested inside another discovered sub-repo.
  local root_dir
  root_dir=$(git rev-parse --show-toplevel 2>/dev/null) || return 0

  local all=()
  while IFS= read -r gitdir; do
    [[ -n "$gitdir" ]] && all+=("${gitdir%/.git}")
  done < <(find "$root_dir" -mindepth 2 -name ".git" -type d \
             -not -path '*/.git/*' 2>/dev/null | sort)

  # Keep only paths not nested inside another found sub-repo
  local result=()
  for path in "${all[@]+"${all[@]}"}"; do
    local nested=false
    for other in "${all[@]+"${all[@]}"}"; do
      [[ "$path" == "$other" ]] && continue
      [[ "$path" == "$other/"* ]] && nested=true && break
    done
    [[ "$nested" == "false" ]] && result+=("${path#${root_dir}/}")
  done

  (( ${#result[@]} > 0 )) && printf '%s\n' ${result[@]+"${result[@]}"}
  return 0
}

_flux_subrepo_sync() {
  # Diffs live sub-repo scan against registry; adds/removes .gitignore entries.
  # Sets FLUX_SUBREPO_CHANGED=true when any modification is made.
  FLUX_SUBREPO_CHANGED=false
  git rev-parse --show-toplevel &>/dev/null || return 0
  local root_dir
  root_dir=$(git rev-parse --show-toplevel)

  local current=()
  while IFS= read -r p; do [[ -n "$p" ]] && current+=("$p"); done \
    < <(_flux_scan_subrepos)

  local previous=()
  while IFS= read -r p; do [[ -n "$p" ]] && previous+=("$p"); done \
    < <(_flux_registry_read subrepo_exclusion)

  local appeared=()
  for p in "${current[@]+"${current[@]}"}"; do
    local found=false
    for q in "${previous[@]+"${previous[@]}"}"; do [[ "$p" == "$q" ]] && found=true && break; done
    [[ "$found" == "false" ]] && appeared+=("$p")
  done

  local disappeared=()
  for p in "${previous[@]+"${previous[@]}"}"; do
    local found=false
    for q in "${current[@]+"${current[@]}"}"; do [[ "$p" == "$q" ]] && found=true && break; done
    [[ "$found" == "false" ]] && disappeared+=("$p")
  done

  local gitignore="${root_dir}/.gitignore"

  for path in "${appeared[@]+"${appeared[@]}"}"; do
    local tracked
    tracked=$(git ls-files -- "$path" 2>/dev/null || true)
    if [[ -n "$tracked" ]]; then
      git rm --cached -r --quiet -- "$path" 2>/dev/null || true
      warn "Un-tracked '${path}/' from workspace git (new sub-repo detected)."
    fi
    touch "$gitignore"
    grep -qxF "${path}/" "$gitignore" 2>/dev/null || echo "${path}/" >> "$gitignore"
    _flux_registry_write subrepo_exclusion "$path"
    ok "Sub-repo detected: ${path}/ → excluded from workspace git."
    FLUX_SUBREPO_CHANGED=true
  done

  for path in "${disappeared[@]+"${disappeared[@]}"}"; do
    if [[ -f "$gitignore" ]] && grep -qxF "${path}/" "$gitignore" 2>/dev/null; then
      local tmp; tmp=$(mktemp)
      grep -vxF "${path}/" "$gitignore" > "$tmp" || true
      mv "$tmp" "$gitignore"
    fi
    _flux_registry_delete subrepo_exclusion "$path"
    warn "Sub-repo removed: ${path}/ → files now visible to workspace git."
    FLUX_SUBREPO_CHANGED=true
  done
}

# ---------------------------------------------------------------------------
# push upstream — probe remote, create if needed, set tracking branch
# ---------------------------------------------------------------------------

_flux_try_push_upstream() {
  local _remote_url="$1"
  local _branch
  _branch=$(git branch --show-current 2>/dev/null || echo "main")

  local _is_github=false _has_gh=false
  local _is_gitlab=false _has_glab=false
  [[ "$_remote_url" == *"github.com"* ]] && _is_github=true
  [[ "$_remote_url" == *"gitlab.com"* ]] && _is_gitlab=true
  command -v gh   &>/dev/null && _has_gh=true
  command -v glab &>/dev/null && _has_glab=true

  echo ""
  if ! git ls-remote origin &>/dev/null 2>&1; then
    if [[ "$_is_github" == "true" && "$_has_gh" == "true" ]]; then
      local _slug
      _slug=$(echo "$_remote_url" | sed 's|.*github\.com[:/]\(.*\)\.git$|\1|; s|.*github\.com[:/]\(.*\)$|\1|')
      local _vis
      read -rp "  Create GitHub repo '${_slug}' as private or public? [private]: " _vis || true
      local _vis_flag="--private"
      [[ "${_vis:-}" == "public" ]] && _vis_flag="--public"
      local _gh_err=""
      if _gh_err=$(gh repo create "$_slug" "$_vis_flag" 2>&1); then
        ok "GitHub repo created: ${_slug}"
      else
        warn "Could not create GitHub repo: ${_gh_err}"
        warn "  Check: gh auth status"
        warn "  Then run: git push -u origin ${_branch}"
        return
      fi
    elif [[ "$_is_github" == "true" && "$_has_gh" == "false" ]]; then
      warn "Remote repo not found. Create it on GitHub first, then:"
      warn "  git push -u origin ${_branch}"
      warn "  Tip: install the GitHub CLI (gh) to automate repo creation."
      return
    elif [[ "$_is_gitlab" == "true" && "$_has_glab" == "true" ]]; then
      local _slug
      _slug=$(echo "$_remote_url" | sed 's|.*gitlab\.com[:/]\(.*\)\.git$|\1|; s|.*gitlab\.com[:/]\(.*\)$|\1|')
      local _vis
      read -rp "  Create GitLab repo '${_slug}' as private or public? [private]: " _vis || true
      local _vis_flag="--private"
      [[ "${_vis:-}" == "public" ]] && _vis_flag="--public"
      local _glab_err=""
      if _glab_err=$(glab repo create "$_slug" "$_vis_flag" 2>&1); then
        ok "GitLab repo created: ${_slug}"
      else
        warn "Could not create GitLab repo: ${_glab_err}"
        warn "  Check: glab auth status"
        warn "  Then run: git push -u origin ${_branch}"
        return
      fi
    elif [[ "$_is_gitlab" == "true" && "$_has_glab" == "false" ]]; then
      warn "Remote repo not reachable. Create it on GitLab first, then:"
      warn "  git push -u origin ${_branch}"
      warn "  Tip: install the GitLab CLI (glab) to automate repo creation."
      return
    else
      warn "Remote repo not reachable. Create it, then: git push -u origin ${_branch}"
      return
    fi
  fi

  if git push -u origin HEAD 2>/dev/null; then
    ok "Upstream set: ${_branch} → origin/${_branch}"
  else
    warn "Push failed. Set upstream manually: git push -u origin ${_branch}"
  fi
}

# ---------------------------------------------------------------------------
# add — add flux to the current repository
# ---------------------------------------------------------------------------

_flux_add() {
  _flux_require_host
  clear 2>/dev/null || true

  echo ""
  echo "  flux ${VERSION} — add"
  echo ""

  _flux_is_configured \
    || fail "Not configured. Run 'flux config' to set up."

  # ── already-initialized check ──────────────────────────────────────────────
  if _flux_is_repo_initialized; then
    local _r2_folder _bucket _remote
    _r2_folder=$(git config --get flux.r2-folder 2>/dev/null || echo "")
    _bucket=$(git config --get flux.dvc-remote-bucket 2>/dev/null || echo "")
    _remote=$(git remote get-url origin 2>/dev/null || echo "(none)")
    echo ""
    ok "This project is already managed by flux."
    echo ""
    [[ -n "$_r2_folder" ]] && echo "  R2 folder:   ${_r2_folder}"
    [[ -n "$_bucket"    ]] && echo "  DVC bucket:  ${_bucket}"
    echo "  Git remote:  ${_remote}"
    echo ""

    # Always refresh the pre-commit hook so 'flux add' picks up new hook
    # versions without requiring 'flux remove' (which would wipe directory pins).
    local _HOOKS_DIR _script_dir _HOOK_SOURCE
    _HOOKS_DIR="$(_flux_git_dir)/hooks"
    _script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    _HOOK_SOURCE="${_script_dir}/../share/flux/pre-commit"
    [[ -f "$_HOOK_SOURCE" ]] || _HOOK_SOURCE="${_script_dir}/pre-commit"
    if [[ -f "$_HOOK_SOURCE" && -w "$_HOOKS_DIR" ]]; then
      if [[ -f "${_HOOKS_DIR}/pre-commit" ]] && grep -q 'dvc-router\|flux' "${_HOOKS_DIR}/pre-commit" 2>/dev/null; then
        cp "$_HOOK_SOURCE" "${_HOOKS_DIR}/pre-commit"
        chmod +x "${_HOOKS_DIR}/pre-commit"
        ok "Pre-commit hook updated."
      elif [[ ! -f "${_HOOKS_DIR}/pre-commit" ]]; then
        cp "$_HOOK_SOURCE" "${_HOOKS_DIR}/pre-commit"
        chmod +x "${_HOOKS_DIR}/pre-commit"
        ok "Pre-commit hook installed."
      fi
    fi
    _flux_install_hooks "$_HOOKS_DIR"

    _flux_subrepo_sync
    if [[ "${FLUX_SUBREPO_CHANGED}" == "true" ]]; then
      git add -A 2>/dev/null || true
      if ! git diff --cached --quiet 2>/dev/null; then
        git commit --quiet -m "chore: sync sub-repo exclusions"
      fi
    fi
    echo "  Run 'flux remove' to detach, or 'flux doctor' to check the setup."
    echo ""
    return 0
  fi
  # ───────────────────────────────────────────────────────────────────────────

  local DVC; _flux_require_dvc

  # Values available after _flux_is_configured sourced flux.env
  local cap="${FLUX_SIZE_CAP_MB:-5}"
  local verbose="${FLUX_VERBOSE:-false}"

  # Select DVC remote
  local chosen_bucket chosen_account_id chosen_access_key chosen_secret_key
  if [[ "${#FLUX_DVC_REMOTES[@]}" -eq 1 ]]; then
    local _e="${FLUX_DVC_REMOTES[0]}"
    chosen_bucket="${_e%%:*}"; chosen_account_id="${_e#*:}"
  else
    echo "  Available DVC remotes:"
    local _i=1
    for _e in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do
      printf "    %d. %s\n" "$_i" "${_e%%:*}"
      (( _i++ ))
    done
    echo ""
    local _pick _n="${#FLUX_DVC_REMOTES[@]}"
    while true; do
      read -rp "  Select DVC remote [1]: " _pick || true
      _pick="${_pick:-1}"
      if [[ "$_pick" =~ ^[0-9]+$ ]] && (( _pick >= 1 && _pick <= _n )); then
        break
      fi
      warn "Invalid selection — enter a number between 1 and ${_n}."
    done
    local _sel="${FLUX_DVC_REMOTES[$(( _pick - 1 ))]}"
    chosen_bucket="${_sel%%:*}"; chosen_account_id="${_sel#*:}"
    echo ""
  fi
  chosen_access_key=$(_kc_get_dvc "$chosen_bucket" "access-key-id")
  chosen_secret_key=$(_kc_get_dvc "$chosen_bucket" "secret-key")
  [[ -n "$chosen_access_key" ]] \
    || fail "No credentials found for DVC remote '${chosen_bucket}'. Run 'flux config'."

  ok "Config: $FLUX_CONFIG"
  ok "DVC remote: ${chosen_bucket}"

  if ! git rev-parse --git-dir &>/dev/null; then
    git init --quiet
    _flux_registry_write git_initialized true
    ok "Git repository initialised."
  else
    ok "Git repository found."
  fi

  # Capture pre-staged files before subrepo sync so that git rm --cached
  # operations performed by subrepo cleanup do not appear as user-staged changes.
  local _pre_staged
  _pre_staged=$(git diff --cached --name-only 2>/dev/null || true)

  _flux_subrepo_sync

  if [[ ! -d .dvc ]]; then
    "$DVC" init --quiet
    _flux_registry_write dvc_initialized true
    ok "DVC initialised."
  else
    ok "DVC already initialised."
  fi

  local FLUX_R2_FOLDER
  FLUX_R2_FOLDER=$(git config --get flux.r2-folder 2>/dev/null || true)
  if [[ -z "$FLUX_R2_FOLDER" ]]; then
    local derived
    derived=$(_flux_sanitize_repo_name "$(basename "$(pwd)")")
    local override
    read -rp "  R2 folder${derived:+ [${derived}]}: " override || true
    if [[ -n "$override" ]]; then
      local _sanitized; _sanitized=$(_flux_sanitize_repo_name "$override")
      [[ "$_sanitized" != "$override" ]] && warn "Name adjusted to: ${_sanitized}"
      FLUX_R2_FOLDER="$_sanitized"
    else
      FLUX_R2_FOLDER="$derived"
    fi
  fi
  [[ -n "$FLUX_R2_FOLDER" ]] \
    || fail "Cannot derive R2 folder — run: git config flux.r2-folder <name>"
  ok "R2 folder: ${FLUX_R2_FOLDER}"

  local R2_ENDPOINT _jur_pick
  read -rp "  R2 jurisdiction: [1] Default  [2] EU  [3] FedRAMP [1]: " _jur_pick || true
  case "${_jur_pick:-1}" in
    2) R2_ENDPOINT="https://${chosen_account_id}.eu.r2.cloudflarestorage.com"
       ok "R2 jurisdiction: EU" ;;
    3) R2_ENDPOINT="https://${chosen_account_id}.fedramp.r2.cloudflarestorage.com"
       ok "R2 jurisdiction: FedRAMP" ;;
    *) R2_ENDPOINT="https://${chosen_account_id}.r2.cloudflarestorage.com"
       ok "R2 jurisdiction: Default (global)" ;;
  esac

  local remote_verb="added"
  grep -q 'r2remote' .dvc/config 2>/dev/null && remote_verb="updated"
  "$DVC" remote add    -f      r2remote "s3://${chosen_bucket}/${FLUX_R2_FOLDER}" --quiet
  "$DVC" remote default        r2remote                                            --quiet
  "$DVC" remote modify         r2remote region      auto                          --quiet
  # The endpoint goes to the host's AWS profile, not the committed .dvc/config.
  _flux_apply_dvc_profile "$DVC" "$R2_ENDPOINT"
  _flux_registry_write dvc_remote r2remote
  ok "DVC remote ${remote_verb}: s3://${chosen_bucket}/${FLUX_R2_FOLDER}"

  local existing_project_cap
  existing_project_cap=$(_flux_cap_read)
  if [[ -z "$existing_project_cap" ]]; then
    _flux_dvc_config_write flux.size-cap-mb "$cap"
  else
    cap="$existing_project_cap"
    _flux_dvc_config_write flux.size-cap-mb "$cap"
  fi
  git add .dvc/flux 2>/dev/null || true
  # Migrate legacy locations if present
  git config --unset dvc-router.size-cap-mb 2>/dev/null || true
  git config dvc-router.verbose      "$verbose"
  git config flux.r2-folder          "$FLUX_R2_FOLDER"
  git config flux.dvc-remote-bucket  "$chosen_bucket"
  _flux_registry_write git_config dvc-router.verbose
  _flux_registry_write git_config flux.r2-folder
  _flux_registry_write git_config flux.dvc-remote-bucket

  touch .gitignore
  for entry in ".dvc/config.local" ".dvc/tmp/" ".dvc/cache/" ".DS_Store"; do
    if ! grep -qF "$entry" .gitignore; then
      echo "$entry" >> .gitignore
    fi
    _flux_registry_write gitignore "$entry"
  done
  ok ".gitignore updated."

  git add .dvc/config .gitignore 2>/dev/null || true
  [[ -f .cbox ]] && git add .cbox 2>/dev/null || true

  if ! git diff --cached --quiet 2>/dev/null; then
    # Check for files the user staged themselves (not DVC/flux-created files)
    local _user_staged=""
    if [[ -n "$_pre_staged" ]]; then
      _user_staged=$(echo "$_pre_staged" | grep -v '^\.dvc/' | grep -v '^\.dvcignore$' || true)
    fi
    local _do_commit=true
    if [[ -n "$_user_staged" ]]; then
      echo ""
      warn "Your staged changes will be included in this commit:"
      echo "$_user_staged" | sed 's/^/    /'
      echo ""
      local confirm
      read -rp "  Commit now? [Y/n]: " confirm || true
      [[ "${confirm:-Y}" =~ ^[Yy]?$ ]] || _do_commit=false
    fi
    if [[ "$_do_commit" == "true" ]]; then
      git commit --quiet -m "chore: initialise DVC with Cloudflare R2 remote"
      ok "DVC configuration committed."
    else
      git rm --cached .dvc/config .gitignore 2>/dev/null || true
      warn "Skipped commit — stage and commit .dvc/config and .gitignore manually before using flux."
    fi
  else
    ok "Nothing new to commit."
  fi

  local HOOKS_DIR _script_dir HOOK_SOURCE
  HOOKS_DIR="$(_flux_git_dir)/hooks"
  _script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  HOOK_SOURCE="${_script_dir}/../share/flux/pre-commit"
  [[ -f "$HOOK_SOURCE" ]] || HOOK_SOURCE="${_script_dir}/pre-commit"
  [[ -f "$HOOK_SOURCE" ]] || fail "pre-commit hook not found (expected at $HOOK_SOURCE)."

  if [[ -f "${HOOKS_DIR}/pre-commit" ]]; then
    if grep -q 'dvc-router\|flux' "${HOOKS_DIR}/pre-commit" 2>/dev/null; then
      cp "$HOOK_SOURCE" "${HOOKS_DIR}/pre-commit"
      chmod +x "${HOOKS_DIR}/pre-commit"
      ok "Pre-commit hook updated."
    else
      warn "A pre-commit hook already exists and does not belong to flux."
      warn "  Inspect: ${HOOKS_DIR}/pre-commit"
      fail "Aborting — remove or merge the existing hook manually, then re-run 'flux add'."
    fi
  else
    cp "$HOOK_SOURCE" "${HOOKS_DIR}/pre-commit"
    chmod +x "${HOOKS_DIR}/pre-commit"
    ok "Pre-commit hook installed."
  fi
  _flux_registry_write hook pre-commit
  _flux_install_hooks "$HOOKS_DIR"
  local _entry
  for _entry in ${_FLUX_EXTRA_HOOKS[@]+"${_FLUX_EXTRA_HOOKS[@]}"}; do _flux_registry_write hook "${_entry%%:*}"; done

  # Git remote setup
  local _existing_remote
  _existing_remote=$(git remote get-url origin 2>/dev/null || true)
  if [[ -n "$_existing_remote" ]]; then
    ok "Git remote: ${_existing_remote}"
    if ! git rev-parse --abbrev-ref --symbolic-full-name '@{u}' &>/dev/null; then
      _flux_try_push_upstream "$_existing_remote"
    fi
  else
    local _repo_name; _repo_name="${FLUX_R2_FOLDER}"
    local _proposed_url=""
    if [[ "${#FLUX_GIT_ACCOUNTS[@]}" -eq 0 ]]; then
      local _input
      read -rp "  Git remote URL (optional, Enter to skip): " _input || true
      _proposed_url="${_input:-}"
    elif [[ "${#FLUX_GIT_ACCOUNTS[@]}" -eq 1 ]]; then
      local _e="${FLUX_GIT_ACCOUNTS[0]}"
      local _proto="${_e%%:*}" _rest="${_e#*:}"
      local _host="${_rest%%:*}" _account="${_rest#*:}"
      if [[ "$_proto" == "ssh" ]]; then
        _proposed_url="git@${_host}:${_account}/${_repo_name}.git"
      else
        _proposed_url="https://${_host}/${_account}/${_repo_name}.git"
      fi
      local _override
      read -rp "  Git remote URL [${_proposed_url}]: " _override || true
      [[ -n "$_override" ]] && _proposed_url="$_override"
    else
      echo "  Proposed git remotes:"
      local _i=1
      for _e in ${FLUX_GIT_ACCOUNTS[@]+"${FLUX_GIT_ACCOUNTS[@]}"}; do
        local _proto="${_e%%:*}" _rest="${_e#*:}"
        local _host="${_rest%%:*}" _account="${_rest#*:}" _url
        if [[ "$_proto" == "ssh" ]]; then
          _url="git@${_host}:${_account}/${_repo_name}.git"
        else
          _url="https://${_host}/${_account}/${_repo_name}.git"
        fi
        printf "    %d. %s\n" "$_i" "$_url"
        (( _i++ ))
      done
      echo ""
      local _pick
      read -rp "  Select [1-${#FLUX_GIT_ACCOUNTS[@]}], paste a custom URL, or Enter to skip: " _pick || true
      if [[ -z "$_pick" ]]; then
        _proposed_url=""
      elif [[ "$_pick" =~ ^[0-9]+$ ]] && (( _pick >= 1 && _pick <= ${#FLUX_GIT_ACCOUNTS[@]} )); then
        local _e="${FLUX_GIT_ACCOUNTS[$(( _pick - 1 ))]}"
        local _proto="${_e%%:*}" _rest="${_e#*:}"
        local _host="${_rest%%:*}" _account="${_rest#*:}"
        if [[ "$_proto" == "ssh" ]]; then
          _proposed_url="git@${_host}:${_account}/${_repo_name}.git"
        else
          _proposed_url="https://${_host}/${_account}/${_repo_name}.git"
        fi
      else
        _proposed_url="$_pick"
      fi
    fi
    if [[ -n "$_proposed_url" ]]; then
      git remote add origin "$_proposed_url"
      _flux_registry_write git_remote "$_proposed_url"
      ok "Git remote added: ${_proposed_url}"
      _flux_try_push_upstream "$_proposed_url"
    else
      warn "No git remote set — add later with: git remote add origin <url>"
    fi
  fi

  echo ""
  echo "  flux added. Your workflow:"
  echo ""
  echo "    flux        # commit any changes and push to all remotes"
  echo "    flux pull   # pull the latest from all remotes"
  echo ""
  echo "  For a named commit: git commit -m 'message'  then flux to push."
  echo "  The pre-commit hook routes files automatically on every commit:"
  echo "  large or binary → Cloudflare R2 (DVC), small text → Git."
  echo ""
  echo "  Preview routing before committing: flux dry-run"
  echo ""
}

# ---------------------------------------------------------------------------
# remove git — remove flux's git integration (hook + git config keys)
# ---------------------------------------------------------------------------

_flux_remove_git() {
  git rev-parse --git-dir &>/dev/null || fail "Not inside a Git repository."

  local HOOKS_DIR
  HOOKS_DIR="$(_flux_git_dir)/hooks"

  if [[ -f "${HOOKS_DIR}/pre-commit" ]]; then
    if grep -q 'dvc-router\|flux' "${HOOKS_DIR}/pre-commit" 2>/dev/null; then
      rm "${HOOKS_DIR}/pre-commit"
      _flux_registry_delete hook pre-commit
      ok "Pre-commit hook removed."
    else
      warn "Pre-commit hook exists but does not appear to belong to flux — not removed."
      warn "  Inspect and remove manually: ${HOOKS_DIR}/pre-commit"
    fi
  else
    warn "No pre-commit hook found."
  fi
  local _entry _name
  for _entry in ${_FLUX_EXTRA_HOOKS[@]+"${_FLUX_EXTRA_HOOKS[@]}"}; do
    _name="${_entry%%:*}"
    if [[ -f "${HOOKS_DIR}/${_name}" ]] && grep -q 'flux' "${HOOKS_DIR}/${_name}" 2>/dev/null; then
      rm "${HOOKS_DIR}/${_name}"
      _flux_registry_delete hook "$_name"
      ok "${_name} hook removed."
    fi
  done

  # Remove per-project cap and pins from .dvc/flux
  rm -f .dvc/flux
  git rm --cached .dvc/flux 2>/dev/null || true

  local -a keys=()
  while IFS= read -r line; do [[ -n "$line" ]] && keys+=("$line"); done \
    < <(_flux_registry_read git_config)
  if (( ${#keys[@]} == 0 )); then
    keys=(flux.r2-folder flux.dvc-remote-bucket dvc-router.size-cap-mb dvc-router.verbose \
          dvc-router.force-dvc dvc-router.force-git)
  fi
  local removed=0
  for key in ${keys[@]+"${keys[@]}"}; do
    if [[ "$key" == dvc-router.force-dvc || "$key" == dvc-router.force-git ]]; then
      if git config --unset-all "$key" 2>/dev/null; then
        _flux_registry_delete git_config "$key"
        (( removed++ )) || true
      fi
    elif git config --unset "$key" 2>/dev/null; then
      _flux_registry_delete git_config "$key"
      (( removed++ )) || true
    fi
  done
  (( removed > 0 )) && ok "Git config entries removed (${removed})." || warn "No flux git config entries found."

  # Remove git remote if flux added it
  local _added_remote
  _added_remote=$(_flux_registry_read git_remote | tail -1)
  if [[ -n "$_added_remote" ]]; then
    local _current_remote
    _current_remote=$(git remote get-url origin 2>/dev/null || true)
    if [[ "$_current_remote" == "$_added_remote" ]]; then
      git remote remove origin
      _flux_registry_delete git_remote "$_added_remote"
      ok "Git remote 'origin' removed."
    else
      warn "Git remote 'origin' was changed after flux added it — not removing."
    fi
  fi

  # Remove sub-repo exclusions flux added to .gitignore
  local excl_paths=()
  while IFS= read -r p; do [[ -n "$p" ]] && excl_paths+=("$p"); done \
    < <(_flux_registry_read subrepo_exclusion)
  local removed_excl=0
  for path in "${excl_paths[@]+"${excl_paths[@]}"}"; do
    if [[ -f ".gitignore" ]] && grep -qxF "${path}/" .gitignore 2>/dev/null; then
      local tmp; tmp=$(mktemp)
      grep -vxF "${path}/" .gitignore > "$tmp" || true
      mv "$tmp" .gitignore
    fi
    _flux_registry_delete subrepo_exclusion "$path"
    (( removed_excl++ )) || true
  done
  (( removed_excl > 0 )) && ok "Sub-repo exclusions removed (${removed_excl})."

  if [[ -f ".gitignore" ]] && [[ ! -s ".gitignore" ]]; then
    rm ".gitignore"
    ok ".gitignore removed (empty)."
  fi

  if [[ ! -f "${HOOKS_DIR}/pre-commit" ]] && (( removed == 0 )) && (( removed_excl == 0 )); then
    echo -e "${RED}✘${NC} Not a flux-managed project."
  fi
}

# ---------------------------------------------------------------------------
# remove dvc — thoroughly remove all DVC traces from the current repo
# ---------------------------------------------------------------------------

_flux_remove_dvc() {
  git rev-parse --git-dir &>/dev/null || fail "Not inside a Git repository."
  local force="${1:-}"
  clear 2>/dev/null || true

  if [[ ! -d ".dvc" ]]; then
    warn "No .dvc/ directory found — nothing to remove."
    return 0
  fi

  local DVC; _flux_require_dvc

  # Guard: non-flux DVC remotes
  local other_remotes
  other_remotes=$(grep '^\[remote "' .dvc/config 2>/dev/null \
    | grep -v '"r2remote"' | sed 's/.*"\(.*\)".*/\1/' || true)
  if [[ -n "$other_remotes" ]] && [[ "$force" != "--force" ]]; then
    warn "Other DVC remotes are configured (not managed by flux):"
    echo "$other_remotes" | sed 's/^/    /'
    warn "Removing .dvc/ would destroy these too. Pass --force to proceed anyway."
    return 1
  fi

  # Guard: DVC-tracked files whose data is not on disk
  local missing_data=()
  while IFS= read -r -d '' ptr; do
    local data_file="${ptr%.dvc}"
    [[ -e "$data_file" ]] || missing_data+=("$ptr")
  done < <(find . -type f -name "*.dvc" -not -path "./.git/*" -not -path "./.dvc/*" -print0 2>/dev/null)

  if (( ${#missing_data[@]} > 0 )); then
    warn "The following DVC-tracked files are not present on disk."
    warn "Run 'dvc pull' first, or their data will only exist on R2:"
    for f in ${missing_data[@]+"${missing_data[@]}"}; do printf "    %s\n" "$f"; done
    echo ""
    local confirm
    read -rp "  Continue anyway? [y/N]: " confirm || true
    [[ "${confirm:-N}" =~ ^[Yy]$ ]] || return 1
  fi

  # Before .dvc/config goes: it names the bucket of flux's .cbox section
  _flux_warden_remove

  # Remove DVC remote and local config
  "$DVC" remote remove r2remote 2>/dev/null && ok "DVC remote 'r2remote' removed." || true
  if [[ -f ".dvc/config.local" ]]; then
    rm ".dvc/config.local"
    ok ".dvc/config.local removed."
  fi
  _flux_registry_delete dvc_remote r2remote

  # Remove *.dvc pointer files from git index and disk.
  # Use git ls-files (not find) so we never touch files inside gitignored
  # sub-repos. Staged-but-uncommitted pointers are included because git ls-files
  # reads the index, not just committed history.
  # Also clean the DVC-written entry from the sibling .gitignore for each pointer,
  # and remove the sibling .gitignore entirely if it becomes empty.
  local -a ptrs=()
  while IFS= read -r line; do [[ -n "$line" ]] && ptrs+=("$line"); done \
    < <(git ls-files | grep '\.dvc$')
  if (( ${#ptrs[@]} > 0 )); then
    for ptr in ${ptrs[@]+"${ptrs[@]}"}; do
      local _target_rel _ptr_dir _target_name _gi_entry _tmp
      _target_rel=$(grep '^\s*path:' "$ptr" 2>/dev/null \
        | head -1 | sed 's/.*path:[[:space:]]*//' | tr -d '"' | tr -d "'" || true)
      [[ -z "$_target_rel" ]] && continue
      _ptr_dir=$(dirname "$ptr")
      _target_name=$(basename "$_target_rel")
      # Root-level files: DVC writes /basename; non-root: flux writes subdir/file.
      if [[ "$_ptr_dir" == "." ]]; then
        _gi_entry="/$_target_name"
      else
        _gi_entry="${_ptr_dir}/${_target_rel}"
      fi
      if [[ -f ".gitignore" ]] && grep -qxF "$_gi_entry" .gitignore 2>/dev/null; then
        _tmp=$(mktemp)
        grep -vxF "$_gi_entry" .gitignore > "$_tmp" || true
        mv "$_tmp" .gitignore
      fi
    done
    git rm --cached -q ${ptrs[@]+"${ptrs[@]}"} 2>/dev/null || true
    rm -f ${ptrs[@]+"${ptrs[@]}"}
    ok "Removed ${#ptrs[@]} .dvc pointer file(s)."
  fi

  # Remove .dvcignore files from git index and disk
  local -a dvcignores=()
  while IFS= read -r line; do [[ -n "$line" ]] && dvcignores+=("$line"); done \
    < <(find . -type f -name ".dvcignore" -not -path "./.git/*" -not -path "./.dvc/*" 2>/dev/null)
  if (( ${#dvcignores[@]} > 0 )); then
    git rm --cached -q ${dvcignores[@]+"${dvcignores[@]}"} 2>/dev/null || true
    rm -f ${dvcignores[@]+"${dvcignores[@]}"}
    ok "Removed ${#dvcignores[@]} .dvcignore file(s)."
  fi

  git rm -r --cached -q .dvc/ 2>/dev/null || true
  rm -rf .dvc/
  _flux_registry_delete dvc_initialized true
  ok ".dvc/ directory removed."

  # Clean flux-written .gitignore entries
  if [[ -f ".gitignore" ]]; then
    local -a entries=()
    while IFS= read -r line; do [[ -n "$line" ]] && entries+=("$line"); done \
      < <(_flux_registry_read gitignore)
    local removed_gi=0
    if (( ${#entries[@]} > 0 )); then
      for entry in ${entries[@]+"${entries[@]}"}; do
        if grep -qxF "$entry" .gitignore 2>/dev/null; then
          local tmp; tmp=$(mktemp)
          grep -vxF "$entry" .gitignore > "$tmp" || true
          mv "$tmp" .gitignore
          _flux_registry_delete gitignore "$entry"
          (( removed_gi++ )) || true
        fi
      done
    fi
    (( removed_gi > 0 )) && ok "Removed ${removed_gi} flux .gitignore entr(ies)." || true
    if [[ ! -s ".gitignore" ]]; then
      rm ".gitignore"
      ok ".gitignore removed (empty)."
    fi
  fi
}

# ---------------------------------------------------------------------------
# maybe remove .git — offer to remove the repo if flux created it
# ---------------------------------------------------------------------------

_flux_maybe_remove_git_repo() {
  local _gitdir
  _gitdir=$(git rev-parse --git-dir 2>/dev/null) || return 0

  local _remove=false
  if [[ "$(_flux_registry_read git_initialized)" == "true" ]]; then
    _remove=true
  else
    local _extra_branches _stash_count _commit_count
    _extra_branches=$(git branch 2>/dev/null | grep -v '^\* ' | wc -l | tr -d ' ') || true
    _stash_count=$(git stash list 2>/dev/null | wc -l | tr -d ' ')
    _commit_count=$(git rev-list --count HEAD 2>/dev/null || echo 0)

    echo ""
    if (( _extra_branches > 0 )); then warn "Other branches: ${_extra_branches}"; fi
    if (( _stash_count > 0 ));    then warn "Stashed changes: ${_stash_count}"; fi
    if (( _commit_count > 1 ));   then warn "Commits in history: ${_commit_count}"; fi

    local _confirm
    read -rp "  Remove .git/ and .gitignore? [y/N]: " _confirm || true
    if [[ "${_confirm:-N}" =~ ^[Yy]$ ]]; then _remove=true; fi
  fi

  if [[ "$_remove" == "true" ]]; then
    rm -rf "$_gitdir"
    ok "Git repository removed."
    if [[ -f ".gitignore" ]]; then
      rm ".gitignore"
      ok ".gitignore removed."
    fi
  fi
}

# ---------------------------------------------------------------------------
# remove — detach flux from the current repository (git + dvc)
# ---------------------------------------------------------------------------

_flux_remove() {
  local sub="${1:-}"
  # Hooks, settings and .git are shared with the main folder: removing flux
  # here would take them from every worktree.
  _flux_in_worktree && fail "This is a worktree: run flux remove in the project's main folder."

  case "$sub" in
    git)   _flux_remove_git ;;
    dvc)   shift || true; _flux_remove_dvc "$@" ;;
    "")
      git rev-parse --git-dir &>/dev/null || fail "Not inside a Git repository."
      [[ -d ".dvc" ]] \
        || fail "Not a flux-managed project (no .dvc/ found). Run 'flux add' to initialise."
      echo ""
      echo "  flux remove — full detach"
      echo ""
      _flux_remove_dvc "$@"
      echo ""
      _flux_remove_git
      _flux_maybe_remove_git_repo
      echo ""
      warn "Global config and credentials were not touched."
      warn "To remove them too (optional): flux config → [r]"
      echo ""
      ;;
    *)
      fail "Unknown remove target '${sub}'. Usage: flux remove [git|dvc]"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# hook update — silently refresh the pre-commit hook if it is outdated
# Called during sync so repos stay current after brew upgrade flux.
# ---------------------------------------------------------------------------

# Packaged hook file: Homebrew's share/flux/<name>, or next to this script.
_flux_hook_source() {
  # Follow symlinks (e.g. ~/.local/bin/flux -> a git checkout): the hooks sit
  # next to the real file. Plain readlink, for macOS' too.
  local _self="${BASH_SOURCE[0]}" _t _n=0
  while [[ -L "$_self" ]] && (( _n++ < 10 )); do
    _t=$(readlink "$_self")
    [[ "$_t" == /* ]] && _self="$_t" || _self="$(dirname "$_self")/$_t"
  done
  local _dir; _dir="$(cd "$(dirname "$_self")" && pwd)"
  if [[ -f "${_dir}/../share/flux/$1" ]]; then echo "${_dir}/../share/flux/$1"
  elif [[ -f "${_dir}/$1" ]]; then echo "${_dir}/$1"
  else return 1
  fi
}

# Hooks next to pre-commit, as "<installed name>:<packaged file>":
#   pre-push                         uploads DVC data before git push
#   post-checkout/-merge/-rewrite    keep DVC data in step after a branch
#                                    switch, merge, pull or rebase (one file)
_FLUX_EXTRA_HOOKS=(pre-push:pre-push post-checkout:post-checkout
  post-merge:post-checkout post-rewrite:post-checkout)

# Install or refresh the hooks in _FLUX_EXTRA_HOOKS. A hook that does not
# belong to flux is left alone, with a warning.
_flux_install_hooks() {
  local _entry _name _dst _src
  # Read-only inside a claudebox container; the Mac side keeps them current.
  [[ -w "$1" ]] || return 0
  for _entry in ${_FLUX_EXTRA_HOOKS[@]+"${_FLUX_EXTRA_HOOKS[@]}"}; do
    _name="${_entry%%:*}" _dst="$1/${_entry%%:*}"
    _src=$(_flux_hook_source "${_entry#*:}") || continue
    if [[ -f "$_dst" ]] && ! grep -q 'flux' "$_dst" 2>/dev/null; then
      if [[ "$_name" == pre-push ]]; then
        warn "A pre-push hook already exists and does not belong to flux — git push will not upload DVC data."
      else
        warn "A ${_name} hook already exists and does not belong to flux — DVC data is not updated after git ${_name#post-}."
      fi
      warn "  Inspect: ${_dst}"
      continue
    fi
    cmp -s "$_src" "$_dst" && continue
    cp "$_src" "$_dst"
    chmod +x "$_dst"
  done
}

# On the Mac, git must not run the repo's own hooks: .git/hooks is writable
# from inside a claudebox container, so a planted hook would run here with
# your Keychain and SSH keys. flux therefore points git at its own hooks (the
# packaged ones, copied to a folder no container mounts) via environment
# config, which also reaches git processes started by dvc. Plain git outside
# flux keeps using .git/hooks, where flux installs the same hooks.
_flux_protect_git() {
  _flux_on_host || return 0
  local _dir="${XDG_DATA_HOME:-$HOME/.local/share}/flux/hooks" _h _src
  mkdir -p "$_dir"
  for _h in pre-commit:pre-commit ${_FLUX_EXTRA_HOOKS[@]+"${_FLUX_EXTRA_HOOKS[@]}"}; do
    _src=$(_flux_hook_source "${_h#*:}") || continue
    _h="${_h%%:*}"
    cmp -s "$_src" "${_dir}/${_h}" || { cp "$_src" "${_dir}/${_h}"; chmod +x "${_dir}/${_h}"; }
  done
  local _n="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${_n}=core.hooksPath" "GIT_CONFIG_VALUE_${_n}=${_dir}"
  export "GIT_CONFIG_KEY_$((_n + 1))=core.fsmonitor" "GIT_CONFIG_VALUE_$((_n + 1))=false"
  export GIT_CONFIG_COUNT=$((_n + 2))
}

_flux_hook_update() {
  local _hooks_dir _installed _script_dir _hook_source
  _hooks_dir="$(_flux_git_dir)/hooks"
  _installed="${_hooks_dir}/pre-commit"

  [[ -f "$_installed" ]] || return 0
  # Read-only inside a claudebox container; the Mac side keeps them current.
  [[ -w "$_hooks_dir" ]] || return 0
  grep -q 'dvc-router\|flux' "$_installed" 2>/dev/null || return 0

  _script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _hook_source="${_script_dir}/../share/flux/pre-commit"
  [[ -f "$_hook_source" ]] || _hook_source="${_script_dir}/pre-commit"
  [[ -f "$_hook_source" ]] || return 0

  if ! cmp -s "$_hook_source" "$_installed"; then
    cp "$_hook_source" "$_installed"
    chmod +x "$_installed"
    warn "Pre-commit hook updated to latest version."
  fi
  _flux_install_hooks "$_hooks_dir"
}

# ---------------------------------------------------------------------------
# pull — download the latest (git pull + dvc pull)
# ---------------------------------------------------------------------------

_flux_pull() {
  git rev-parse --git-dir &>/dev/null \
    || fail "Not inside a Git repository."
  _flux_require_dvc_repo
  _flux_require_git_remote
  _flux_is_configured \
    || fail "Not configured. Run 'flux config' to set up."
  local DVC; _flux_require_dvc
  clear 2>/dev/null || true
  _flux_spin_start "flux pulling..."

  _flux_subrepo_sync
  if [[ "${FLUX_SUBREPO_CHANGED}" == "true" ]]; then
    git add -A 2>/dev/null || true
    if ! git diff --cached --quiet 2>/dev/null; then
      git commit --quiet -m "chore: sync sub-repo exclusions" 2>&1 | _flux_relay
    fi
  fi

  _flux_on_host && [[ -n "${FLUX_AWS_CONFIG_FILE:-}" ]] && export AWS_CONFIG_FILE="$FLUX_AWS_CONFIG_FILE"
  _flux_apply_dvc_profile "$DVC"
  _flux_storage_hint
  # dvc pull follows right away, so the post-merge hook stays out of it.
  _flux_spin_start "pulling from Git..."
  FLUX_DVC_PULLING=1 git pull "$@" 2>&1 | _flux_relay
  ok "Pulled from Git remote."
  _flux_spin_start "pulling DVC data..."
  "$DVC" pull 2>&1 | _flux_relay
  ok "Pulled DVC data from R2."
  _flux_spin_stop
}

# ---------------------------------------------------------------------------
# _flux_repair_dvcignore — remove DVC-tracked file patterns from .dvcignore
#
# The pre-commit hook keeps .dvcignore in sync, but on a fresh project or when
# no commit is made, stale patterns can linger. DVC refuses to push files that
# appear in .dvcignore, so this runs defensively before every dvc push.
# ---------------------------------------------------------------------------
_flux_repair_dvcignore() {
  local -a _patterns=()
  while IFS= read -r _ptr; do
    [[ -z "$_ptr" ]] && continue
    local _tracked _dir _base
    _tracked="${_ptr%.dvc}"
    _dir=$(dirname "$_tracked")
    _base=$(basename "$_tracked")
    if [[ "$_dir" == "." ]]; then
      _patterns+=("$_tracked" "/$_tracked")
    else
      _patterns+=("$_tracked" "/$_base" "$_base")
    fi
  done < <(git -c core.quotepath=false ls-files 2>/dev/null | grep -E '\.dvc$' || true)

  (( ${#_patterns[@]} == 0 )) && return 0

  local _fixed=false
  while IFS= read -r _dvcignore; do
    [[ -z "$_dvcignore" || ! -f "$_dvcignore" ]] && continue
    local _before _after
    _before=$(cat "$_dvcignore")
    for _pat in ${_patterns[@]+"${_patterns[@]}"}; do
      local _tmp; _tmp=$(mktemp)
      grep -vxF "$_pat" "$_dvcignore" > "$_tmp" || true
      mv "$_tmp" "$_dvcignore"
    done
    _after=$(cat "$_dvcignore")
    if [[ "$_before" != "$_after" ]]; then
      git add "$_dvcignore"
      _fixed=true
    fi
  done < <(find . -name ".dvcignore" \
    -not -path "./.git/*" -not -path "./.dvc/*" 2>/dev/null)

  if [[ "$_fixed" == "true" ]]; then
    if ! git diff --cached --quiet 2>/dev/null; then
      git commit --quiet -m "fix: remove DVC-tracked file patterns from .dvcignore"
      warn ".dvcignore had stale entries — fixed automatically."
    fi
  fi
}

# ---------------------------------------------------------------------------
# _flux_git_pull_smart — pull with automatic rebase fallback on merge conflict
#
# Sequence:
#   1. Try a regular merge pull.
#   2. If git left the repo in a conflicted merge state, abort and retry with
#      --rebase (handles the common "two sync commits diverged" case cleanly).
#   3. If rebase also produces conflicts, abort and list the files that need
#      manual resolution — those are genuinely non-trivial.
#   4. For any other pull failure (network, no upstream) show the raw error.
# ---------------------------------------------------------------------------
_flux_git_pull_smart() {
  local _err _rc
  _err=$(mktemp)
  # Callers run dvc pull next, so the post-merge/-rewrite hook stays out of it.
  local FLUX_DVC_PULLING=1; export FLUX_DVC_PULLING

  git pull --quiet 2>"$_err"
  _rc=$?

  if [[ $_rc -eq 0 ]]; then
    ok "Pulled from Git remote."
    rm -f "$_err"; return 0
  fi

  # Detect a conflicted merge state (MERGE_HEAD exists = merge in progress)
  if git rev-parse MERGE_HEAD &>/dev/null; then
    git merge --abort 2>/dev/null || true
    if git pull --rebase --quiet 2>/dev/null; then
      ok "Pulled from Git remote (auto-resolved via rebase)."
      rm -f "$_err"; return 0
    fi
    # Rebase also conflicted — collect files and abort cleanly
    local _conflicted
    _conflicted=$(git diff --name-only --diff-filter=U 2>/dev/null)
    git rebase --abort 2>/dev/null || true
    rm -f "$_err"
    warn "Git pull failed — these files have conflicts that need manual resolution:"
    [[ -n "$_conflicted" ]] && printf '%s\n' "$_conflicted" | sed 's/^/    /' | _flux_relay >&2
    return 1
  fi

  # Non-conflict failure (network error, no upstream, etc.)
  local _msg
  _msg=$(cat "$_err")
  rm -f "$_err"
  warn "Git pull failed — check remote."
  [[ -n "$_msg" ]] && printf '%s\n' "$_msg" | sed 's/^/    /' | _flux_relay >&2
  return 1
}

# ---------------------------------------------------------------------------
# sync — pull then push (git + dvc)
# ---------------------------------------------------------------------------

# Stage any locally-modified DVC-tracked files and commit anything dirty in
# git. Shared by `flux sync` (interactive) and `_flux_push_internal` (the
# session-close hook cbox runs automatically) so neither path can leave a
# repo with uncommitted work. Requires $DVC to already be set by the caller
# (via _flux_require_dvc).
_flux_stage_and_commit_if_dirty() {
  local _description="${1:-}"

  # Auto-stage locally modified DVC-tracked files before committing.
  # Without this, dvc pull refuses to overwrite them and the local version
  # is never pushed to R2.
  local _dvc_st _dvc_modified=() _dvc_f
  _dvc_st=$("$DVC" status 2>/dev/null || true)
  if [[ -n "$_dvc_st" ]]; then
    while IFS= read -r _dvc_f; do
      [[ -n "$_dvc_f" ]] && _dvc_modified+=("$_dvc_f")
    done < <(printf '%s\n' "$_dvc_st" \
      | grep -E '[[:space:]]modified:[[:space:]]' \
      | sed 's/.*modified:[[:space:]]*//' | sed 's/[[:space:]]*$//')
  fi
  if (( ${#_dvc_modified[@]} > 0 )); then
    for _dvc_f in ${_dvc_modified[@]+"${_dvc_modified[@]}"}; do
      ok "Staging local change: $_dvc_f"
      "$DVC" add "$_dvc_f" 2>/dev/null | _flux_relay || warn "Could not stage: $_dvc_f"
    done
  fi

  if [[ -n "$(git status --porcelain 2>/dev/null | head -1)" ]]; then
    git add -A
    # Only relabel a running spinner — the cbox session-close path has none.
    [[ -z "${_FLUX_SPINNER_PID:-}" ]] || _flux_spin_start "committing..."
    local _commit_msg="sync: $(date '+%Y-%m-%d %H:%M')"
    if [[ -n "$_description" ]]; then
      _commit_msg+=$'\n\n'"$_description"
    fi
    # Hook output is relayed so it prints above a running spinner.
    git commit --quiet -m "$_commit_msg" 2>&1 | _flux_relay
  fi
}

# Internal: the session-close hook cbox runs automatically for flux-managed
# repos. Auto-commits any dirty work (same rule as `flux sync`), then pushes
# git and DVC as independent steps — a DVC/R2 failure must never block the
# git push, and vice versa. Always warns on failure so callers must not
# silence this; returns non-zero if either push failed.
_flux_push_internal() {
  local DVC; _flux_require_dvc
  _flux_stage_and_commit_if_dirty

  _flux_hook_update

  # Data first: Git must never publish pointers whose data is not uploaded.
  local _failed=0
  if "$DVC" push; then
    FLUX_DVC_PUSHED=1 git push || { warn "Git push failed — check remote."; _failed=1; }
  else
    warn "DVC push failed — run 'dvc push' to see the full error."
    warn "  Git push skipped: it would publish pointers to data that is not uploaded."
    _failed=1
  fi
  return "$_failed"
}

_flux_sync() {
  local _description="${1:-}"
  git rev-parse --git-dir &>/dev/null \
    || fail "Not inside a Git repository."
  clear 2>/dev/null || true
  _flux_spin_start "flux syncing..."
  _flux_require_dvc_repo
  git remote get-url origin &>/dev/null \
    || fail "No git remote configured. Run: git remote add origin <url>"
  _flux_is_configured \
    || fail "Not configured. Run 'flux config' to set up."
  local DVC; _flux_require_dvc
  _flux_require_git_remote publish

  _flux_hook_update
  _flux_subrepo_sync
  # Repo-side setup changes (endpoint moved out of .dvc/config, .cbox) go
  # into this sync's commit instead of staying behind uncommitted.
  _flux_on_host && [[ -n "${FLUX_AWS_CONFIG_FILE:-}" ]] && export AWS_CONFIG_FILE="$FLUX_AWS_CONFIG_FILE"
  _flux_apply_dvc_profile "$DVC"

  _flux_stage_and_commit_if_dirty "$_description"

  _flux_spin_start "scanning repository..."
  _flux_sync_summary

  _flux_spin_start "pulling from Git..."
  _flux_git_pull_smart || true

  _flux_on_host && [[ -n "${FLUX_AWS_CONFIG_FILE:-}" ]] && export AWS_CONFIG_FILE="$FLUX_AWS_CONFIG_FILE"
  _flux_apply_dvc_profile "$DVC"
  _flux_storage_hint

  local _dvc_out
  _flux_spin_start "pulling DVC data..."
  _dvc_out=$(mktemp)
  # Remove macOS metadata files before pulling — they can cause DVC to report
  # conflicts for DVC-tracked directories without needing --force on real data.
  find . -name ".DS_Store" -not -path "./.git/*" -delete 2>/dev/null || true
  # --quiet suppresses error output in some DVC versions, so omit it and rely
  # on &> redirect to keep terminal clean while still capturing all output.
  if "$DVC" pull &>"$_dvc_out"; then
    ok "Pulled DVC data from R2."
  elif grep -qiE 'AccessDenied|Access Denied' "$_dvc_out" 2>/dev/null; then
    warn "DVC pull failed — access denied. Check R2 API token permissions (Admin Read & Write required)."
  elif grep -qiE 'Checkout failed|missing-files|do not exist neither' "$_dvc_out" 2>/dev/null; then
    warn "DVC pull failed — some files missing from remote. Run 'dvc pull' for details."
  elif grep -qiE "unsaved files|Can't remove|exists locally|not empty|already exists" "$_dvc_out" 2>/dev/null; then
    warn "DVC pull skipped locally modified file(s) — your local versions are preserved."
    grep -oE '[^ ]+\.pdf|[^ ]+\.dvc' "$_dvc_out" 2>/dev/null | sort -u | sed 's/^/    /' | _flux_relay >&2 || true
    warn "  • To keep your local version and push it:  dvc add <file> then flux sync"
    warn "  • To accept the remote version:            dvc pull --force <file>.dvc"
  elif grep -q . "$_dvc_out" 2>/dev/null; then
    warn "DVC pull failed — run 'dvc pull' for details:"
    sed 's/^/    /' "$_dvc_out" | _flux_relay >&2
  else
    warn "DVC pull failed — run 'dvc pull' to diagnose."
  fi
  rm -f "$_dvc_out"

  _flux_repair_dvcignore

  # Data first: Git must never publish pointers whose data is not uploaded.
  local _dvc_pushed=false
  _flux_spin_start "pushing DVC data..."
  _dvc_err=$(mktemp)
  if "$DVC" push --quiet 2>"$_dvc_err" | _flux_relay; then
    ok "Pushed DVC data to R2."; _dvc_pushed=true
  elif grep -qiE 'AccessDenied|Access Denied' "$_dvc_err" 2>/dev/null; then
    warn "DVC push failed — access denied. Check R2 API token permissions (Admin Read & Write required)."
  else
    warn "DVC push failed — run 'dvc push' to see the full error."
  fi
  rm -f "$_dvc_err"

  if [[ "$_dvc_pushed" == true ]]; then
    _flux_spin_start "pushing to Git..."
    if FLUX_DVC_PUSHED=1 git push --quiet 2>/dev/null | _flux_relay; then
      ok "Pushed to Git remote."
    else
      warn "Git push failed — check remote."
    fi
  else
    warn "Git push skipped: it would publish pointers to data that is not uploaded."
  fi
  _flux_spin_stop
}

_flux_sync_summary() {
  local git_count=0 git_bytes=0 dvc_count=0 dvc_bytes=0 skip_count=0

  local all_files
  all_files=$(git ls-files 2>/dev/null || true)

  while IFS= read -r file; do
    [[ -z "$file" || "$file" == *.dvc ]] && continue
    [[ ! -f "$file" ]] && continue
    local sz; sz=$(wc -c < "$file" | tr -d ' ')
    git_bytes=$(( git_bytes + sz ))
    git_count=$(( git_count + 1 ))
  done <<< "$all_files"

  local dvc_pointers
  dvc_pointers=$(git ls-files "*.dvc" 2>/dev/null || true)

  while IFS= read -r ptr; do
    [[ -z "$ptr" || ! -f "$ptr" ]] && continue
    local sz
    sz=$(grep -m1 'size:' "$ptr" 2>/dev/null | awk '{print $2}')
    [[ -z "$sz" || ! "$sz" =~ ^[0-9]+$ ]] && sz=0
    dvc_bytes=$(( dvc_bytes + sz ))
    dvc_count=$(( dvc_count + 1 ))
  done <<< "$dvc_pointers"

  skip_count=$(git ls-files --others --ignored --exclude-standard --directory 2>/dev/null | wc -l | tr -d ' ')

  {
  echo ""
  echo "  flux sync — repository contents"
  echo ""

  local count_digits=1 max_c
  max_c=$(( git_count > dvc_count ? git_count : dvc_count ))
  max_c=$(( max_c > skip_count ? max_c : skip_count ))
  while (( max_c >= 10 )); do count_digits=$(( count_digits + 1 )); max_c=$(( max_c / 10 )); done

  printf "  Git   %*d file(s)   %s\n"       "$count_digits" "$git_count"  "$(_flux_size_unit "$git_bytes")"
  printf "  DVC   %*d file(s)   %s\n"       "$count_digits" "$dvc_count"  "$(_flux_size_unit "$dvc_bytes")"
  printf "  Skip  %*d file(s)   gitignored\n" "$count_digits" "$skip_count"
  echo ""
  } | _flux_relay
}

# ---------------------------------------------------------------------------
# Histogram helpers for dry-run size distribution
# ---------------------------------------------------------------------------

_flux_size_unit() {
  local bytes=$1
  if   (( bytes >= 1073741824 )); then printf '%d GB' $(( bytes / 1073741824 ))
  elif (( bytes >= 1048576 ));    then printf '%d MB' $(( bytes / 1048576 ))
  elif (( bytes >= 1024 ));       then printf '%d KB' $(( bytes / 1024 ))
  else                                 printf '%d B'  "$bytes"
  fi
}

# Generic histogram renderer called multiple times by _flux_dry_run.
# $1 = section title   $2 = cap_bytes (0 = no separator line)
# Reads _H_GIT[] and _H_DVC[] globals (byte sizes for ░ and █ bars).
_flux_render_histogram() {
  local section_title="$1" cap_bytes="${2:-0}"
  local BAR_WIDTH=20

  local total=$(( ${#_H_GIT[@]} + ${#_H_DVC[@]} ))
  [[ $total -eq 0 ]] && return 0

  local fixed_thresholds=(1024 10240 102400 1048576 10485760 104857600 1073741824)
  local boundaries=(0) cap_added=false t last_idx

  if (( cap_bytes > 0 )); then
    for t in ${fixed_thresholds[@]+"${fixed_thresholds[@]}"}; do
      if [[ "$cap_added" == "false" ]] && (( cap_bytes <= t )); then
        last_idx=$(( ${#boundaries[@]} - 1 ))
        (( cap_bytes > boundaries[last_idx] )) && boundaries+=("$cap_bytes")
        cap_added=true
      fi
      last_idx=$(( ${#boundaries[@]} - 1 ))
      (( t != boundaries[last_idx] )) && boundaries+=("$t")
    done
    if [[ "$cap_added" == "false" ]]; then
      last_idx=$(( ${#boundaries[@]} - 1 ))
      (( cap_bytes > boundaries[last_idx] )) && boundaries+=("$cap_bytes")
    fi
  else
    for t in ${fixed_thresholds[@]+"${fixed_thresholds[@]}"}; do
      last_idx=$(( ${#boundaries[@]} - 1 ))
      (( t != boundaries[last_idx] )) && boundaries+=("$t")
    done
  fi
  boundaries+=(0)

  local nbrackets=$(( ${#boundaries[@]} - 1 ))
  local i counts=() sizes=() git_in=() dvc_in=()
  for (( i=0; i<nbrackets; i++ )); do counts+=( 0 ); sizes+=( 0 ); git_in+=( 0 ); dvc_in+=( 0 ); done

  local sz lo hi
  for sz in "${_H_GIT[@]+"${_H_GIT[@]}"}"; do
    for (( i=0; i<nbrackets; i++ )); do
      lo="${boundaries[$i]}"; hi="${boundaries[$((i+1))]}"
      if (( sz >= lo )) && (( hi == 0 || sz < hi )); then
        counts[$i]=$(( counts[$i] + 1 )); sizes[$i]=$(( sizes[$i] + sz ))
        git_in[$i]=$(( git_in[$i] + 1 )); break
      fi
    done
  done
  for sz in "${_H_DVC[@]+"${_H_DVC[@]}"}"; do
    for (( i=0; i<nbrackets; i++ )); do
      lo="${boundaries[$i]}"; hi="${boundaries[$((i+1))]}"
      if (( sz >= lo )) && (( hi == 0 || sz < hi )); then
        counts[$i]=$(( counts[$i] + 1 )); sizes[$i]=$(( sizes[$i] + sz ))
        dvc_in[$i]=$(( dvc_in[$i] + 1 )); break
      fi
    done
  done

  local non_empty=0
  for (( i=0; i<nbrackets; i++ )); do
    if (( counts[$i] > 0 )); then non_empty=$(( non_empty + 1 )); fi
  done
  if (( non_empty == 0 )); then return 0; fi

  local sep_after=-1
  if (( cap_bytes > 0 )); then
    for (( i=0; i<nbrackets; i++ )); do
      (( boundaries[$((i+1))] == cap_bytes )) && { sep_after=$i; break; }
    done
  fi

  # Display range: with cap → full git zone + trimmed dvc zone; without → trim both ends
  local display_first=0 display_last
  if (( sep_after >= 0 )); then
    display_first=0
    local dvc_first=$(( sep_after + 1 )) dvc_last=$(( sep_after + 1 ))
    for (( i=dvc_first; i<nbrackets; i++ )); do (( counts[$i] > 0 )) && dvc_last=$i; done
    display_last=$dvc_last
  else
    display_last=$(( nbrackets - 1 ))
    for (( i=0; i<nbrackets; i++ )); do
      if (( counts[$i] > 0 )); then display_first=$i; break; fi
    done
    for (( i=nbrackets-1; i>=0; i-- )); do
      if (( counts[$i] > 0 )); then display_last=$i; break; fi
    done
  fi

  local max_count=0
  for (( i=display_first; i<=display_last; i++ )); do
    (( counts[$i] > max_count )) && max_count=${counts[$i]}
  done
  (( max_count == 0 )) && return 0
  (( ${_FLUX_BAR_MAX:-0} > max_count )) && max_count=${_FLUX_BAR_MAX:-0}
  _FLUX_BAR_MAX=$max_count

  local count_digits=${#max_count}
  local max_lo_width=0 max_right_width=0 lw rw lo_str hi_str
  for (( i=display_first; i<=display_last; i++ )); do
    lo="${boundaries[$i]}"; hi="${boundaries[$((i+1))]}"
    if (( lo != 0 && hi != 0 )); then
      lo_str=$(_flux_size_unit "$lo"); hi_str=$(_flux_size_unit "$hi")
      lw=${#lo_str}; rw=${#hi_str}
      (( lw > max_lo_width ))    && max_lo_width=$lw
      (( rw > max_right_width )) && max_right_width=$rw
    elif (( lo == 0 )); then
      hi_str=$(_flux_size_unit "$hi"); rw=${#hi_str}
      (( rw > max_right_width )) && max_right_width=$rw
    else
      lo_str=$(_flux_size_unit "$lo"); lw=${#lo_str}
      (( lw > max_right_width )) && max_right_width=$lw
    fi
  done

  local label_width=$(( max_lo_width + 3 + max_right_width ))
  local sep_width=$(( label_width + 2 + BAR_WIDTH ))
  _FLUX_HIST_LABEL_WIDTH=$label_width

  echo ""
  echo "  $section_title"
  echo ""

  local bar bar_len bar_pad j count size_str git_chars dvc_chars
  for (( i=display_first; i<=display_last; i++ )); do
    lo="${boundaries[$i]}"; hi="${boundaries[$((i+1))]}"; count="${counts[$i]}"

    if (( lo == 0 )); then
      printf "    %*s < %-*s" "$max_lo_width" "" "$max_right_width" "$(_flux_size_unit "$hi")"
    elif (( hi == 0 )); then
      printf "    %*s > %-*s" "$max_lo_width" "" "$max_right_width" "$(_flux_size_unit "$lo")"
    else
      printf "    %*s - %-*s" "$max_lo_width" "$(_flux_size_unit "$lo")" "$max_right_width" "$(_flux_size_unit "$hi")"
    fi

    bar=""; bar_len=0
    if (( count > 0 )); then
      bar_len=$(( count * BAR_WIDTH / max_count ))
      (( bar_len < 1 )) && bar_len=1
      git_chars=$(( git_in[$i] * bar_len / count ))
      dvc_chars=$(( bar_len - git_chars ))
      for (( j=0; j<git_chars; j++ )); do bar="${bar}░"; done
      for (( j=0; j<dvc_chars; j++ )); do bar="${bar}█"; done
    fi
    bar_pad=""; for (( j=bar_len; j<BAR_WIDTH; j++ )); do bar_pad="${bar_pad} "; done

    (( count > 0 )) && size_str="  ($(_flux_size_unit "${sizes[$i]}"))" || size_str=""
    printf "  %s%s  %*d%s\n" "$bar" "$bar_pad" "$count_digits" "$count" "$size_str"

    if (( i == sep_after )); then
      local sep_line=""
      for (( j=0; j<sep_width; j++ )); do sep_line="${sep_line}─"; done
      printf "    %s  cap: %s\n" "$sep_line" "$(_flux_size_unit "$cap_bytes")"
    fi
  done

  echo ""
}

# Summary row rendered below the text histogram — one bar line per category.
# $1=label  $2=bar-char  $3=count  $4=total-bytes  $5=count-field-width
# Uses _FLUX_BAR_MAX (shared scale) and _FLUX_HIST_LABEL_WIDTH (label padding).
# Skipped silently when count==0.
_flux_render_summary_row() {
  local label="$1" char="$2" count="$3" total_bytes="$4" count_w="${5:-1}"
  (( count == 0 )) && return 0
  local BAR_WIDTH=20
  local bar_len=$(( count * BAR_WIDTH / _FLUX_BAR_MAX ))
  (( bar_len < 1 )) && bar_len=1
  local bar="" bar_pad="" j
  for (( j=0; j<bar_len; j++ )); do bar="${bar}${char}"; done
  for (( j=bar_len; j<BAR_WIDTH; j++ )); do bar_pad="${bar_pad} "; done
  printf "    %-*s  %s%s  %*d  (%s)\n" \
    "${_FLUX_HIST_LABEL_WIDTH:-10}" "$label" "$bar" "$bar_pad" \
    "$count_w" "$count" "$(_flux_size_unit "$total_bytes")"
}

# ---------------------------------------------------------------------------
# dry-run — preview staged file routing without executing any changes
# ---------------------------------------------------------------------------

_flux_dry_run() {
  git rev-parse --git-dir &>/dev/null \
    || fail "Not inside a Git repository."

  clear 2>/dev/null || true

  local SIZE_CAP_MB SIZE_CAP_BYTES
  SIZE_CAP_MB=$(_flux_cap_read)
  SIZE_CAP_MB="${SIZE_CAP_MB:-${FLUX_SIZE_CAP_MB:-5}}"
  SIZE_CAP_BYTES=$(( SIZE_CAP_MB * 1024 * 1024 ))

  local -a FORCE_DVC_DIRS=() FORCE_GIT_DIRS=()
  while IFS= read -r line; do [[ -n "$line" ]] && FORCE_DVC_DIRS+=("$line"); done \
    < <(_flux_pins_read flux.pin-dvc dvc-router.force-dvc)
  while IFS= read -r line; do [[ -n "$line" ]] && FORCE_GIT_DIRS+=("$line"); done \
    < <(_flux_pins_read flux.pin-git dvc-router.force-git)

  _flux_spin_start "scanning files..."
  local staged_files scan_mode="all files"
  staged_files=$(
    { git ls-files 2>/dev/null; git ls-files --others --exclude-standard 2>/dev/null; } | sort -u
  )

  if [[ -z "$staged_files" ]]; then
    _flux_spin_stop
    echo ""
    echo "  No files to preview."
    echo ""
    return 0
  fi

  local git_files=() git_bytes=0 git_notes=() git_file_sizes=()
  local dvc_files=() dvc_bytes=0 dvc_notes=() dvc_file_sizes=() dvc_file_is_binary=()
  local skip_files=()
  local dvc_ptr_files=()

  while IFS= read -r file; do
    [[ ! -f "$file" ]] && continue

    if [[ -f "${file}.dvc" ]]; then
      skip_files+=("$file")
      continue
    fi

    # .dvc pointer files are git-tracked bookkeeping — collect them separately
    # so they are excluded from counts and shown as real data paths instead.
    if [[ "$file" == *.dvc ]]; then
      dvc_ptr_files+=("$file")
      continue
    fi

    local is_binary=false
    grep -qI . "$file" 2>/dev/null || is_binary=true
    local file_size
    file_size=$(wc -c < "$file" | tr -d ' ')

    if _flux_is_bookkeeping_file "$file"; then
      git_files+=("$file")
      git_notes+=("")
      git_file_sizes+=("$file_size")
      git_bytes=$(( git_bytes + file_size ))
    elif _flux_in_dir_override "$file" "${FORCE_DVC_DIRS[@]+"${FORCE_DVC_DIRS[@]}"}"; then
      dvc_files+=("$file")
      dvc_notes+=("[pinned]")
      dvc_file_sizes+=("$file_size")
      dvc_file_is_binary+=(0)
      dvc_bytes=$(( dvc_bytes + file_size ))
    elif _flux_in_dir_override "$file" "${FORCE_GIT_DIRS[@]+"${FORCE_GIT_DIRS[@]}"}"; then
      git_files+=("$file")
      git_notes+=("[pinned]")
      git_file_sizes+=("$file_size")
      git_bytes=$(( git_bytes + file_size ))
    elif [[ "$is_binary" == "true" ]] || (( file_size > SIZE_CAP_BYTES )); then
      dvc_files+=("$file")
      dvc_notes+=("")
      dvc_file_sizes+=("$file_size")
      dvc_file_is_binary+=("$( [[ "$is_binary" == "true" ]] && echo 1 || echo 0 )")
      dvc_bytes=$(( dvc_bytes + file_size ))
    else
      git_files+=("$file")
      git_notes+=("")
      git_file_sizes+=("$file_size")
      git_bytes=$(( git_bytes + file_size ))
    fi
  done <<< "$staged_files"

  # Extract real data paths from all .dvc pointer files (pinned and non-pinned).
  # These are shown in the DVC section instead of the pointer files themselves.
  local dvc_managed_paths=() dvc_managed_sizes=() dvc_managed_notes=() dvc_managed_total=0
  local _pm _pp _ps _pd _line
  for _pm in "${dvc_ptr_files[@]+"${dvc_ptr_files[@]}"}"; do
    _pp=""; _ps=0
    while IFS= read -r _line; do
      if [[ -z "$_pp" ]] && [[ "$_line" =~ ^[[:space:]]*path:[[:space:]]+(.+)$ ]]; then
        _pp="${BASH_REMATCH[1]#\"}" ; _pp="${_pp%\"}"
        _pp="${_pp#\'}"             ; _pp="${_pp%\'}"
      elif [[ "$_line" =~ ^[[:space:]]*size:[[:space:]]*([0-9]+) ]]; then
        _ps=$(( _ps + BASH_REMATCH[1] ))
      fi
    done < "$_pm"
    [[ -z "$_pp" ]] && continue
    _pd=$(dirname "$_pm")
    [[ "$_pd" != "." ]] && _pp="${_pd}/${_pp}"
    dvc_managed_paths+=("$_pp")
    dvc_managed_sizes+=("$_ps")
    dvc_managed_total=$(( dvc_managed_total + _ps ))
    if _flux_in_dir_override "$_pm" "${FORCE_DVC_DIRS[@]+"${FORCE_DVC_DIRS[@]}"}"; then
      dvc_managed_notes+=("[pinned]")
    else
      dvc_managed_notes+=("")
    fi
  done

  # Files that belong in DVC but are committed to Git and not staged. The
  # hook moves those inside a pin-dvc folder on the next commit; any others
  # (binary or oversized, committed with --no-verify) stay until re-added.
  local _stuck=() _pending=() _sf
  if (( ${#dvc_files[@]} > 0 )) && git rev-parse --verify -q HEAD >/dev/null; then
    while IFS= read -r _sf; do
      [[ -z "$_sf" ]] && continue
      if _flux_in_dir_override "$_sf" "${FORCE_DVC_DIRS[@]+"${FORCE_DVC_DIRS[@]}"}"; then
        _pending+=("$_sf")
      else
        _stuck+=("$_sf")
      fi
    done < <(
      LC_ALL=C comm -12 \
        <(printf '%s\n' "${dvc_files[@]+"${dvc_files[@]}"}" | LC_ALL=C sort) \
        <(LC_ALL=C comm -23 \
            <(git -c core.quotepath=false ls-tree -r --name-only HEAD | LC_ALL=C sort) \
            <(git -c core.quotepath=false diff --cached --name-only --no-renames | LC_ALL=C sort))
    )
  fi

  local _pin_count=$(( ${#FORCE_DVC_DIRS[@]} + ${#FORCE_GIT_DIRS[@]} ))
  local _pin_note=""
  (( _pin_count > 0 )) && _pin_note=", ${_pin_count} pin(s) active"

  _flux_spin_stop
  echo ""
  echo "  flux dry-run — routing preview (cap: ${SIZE_CAP_MB} MB${_pin_note})"
  echo ""

  local _dvc_total_n=$(( ${#dvc_files[@]} + ${#dvc_managed_paths[@]} ))
  local _dvc_total_b=$(( dvc_bytes + dvc_managed_total ))
  printf "  → Git     %d file(s)    %s\n" "${#git_files[@]}" "$(_flux_format_size "$git_bytes")"
  printf "  → DVC     %d file(s)    %s\n" "$_dvc_total_n" "$(_flux_format_size "$_dvc_total_b")"

  # Split routed files into three histogram categories:
  #   text  — text files; threshold line separates git (below) from dvc (above)
  #   binary — binary files; always DVC regardless of size, no threshold line
  #   pinned — explicitly pinned files; no threshold line
  local _H_TEXT_GIT=() _H_TEXT_DVC=() _H_BIN=() _H_PIN_GIT=() _H_PIN_DVC=()

  local _hi=0
  for _hsz in "${git_file_sizes[@]+"${git_file_sizes[@]}"}"; do
    if [[ "${git_notes[$_hi]:-}" == "[pinned]" ]]; then _H_PIN_GIT+=("$_hsz")
    else                                                  _H_TEXT_GIT+=("$_hsz"); fi
    (( _hi++ )) || true
  done

  local _hj=0
  for _hsz in "${dvc_file_sizes[@]+"${dvc_file_sizes[@]}"}"; do
    if   [[ "${dvc_notes[$_hj]:-}" == "[pinned]" ]];    then _H_PIN_DVC+=("$_hsz")
    elif [[ "${dvc_file_is_binary[$_hj]:-0}" == "1" ]]; then _H_BIN+=("$_hsz")
    else                                                      _H_TEXT_DVC+=("$_hsz"); fi
    (( _hj++ )) || true
  done

  # Already-DVC-managed files (from pointer extraction) — pinned go to _H_PIN_DVC,
  # others to _H_BIN.
  local _dm=0
  for _dmp in "${dvc_managed_paths[@]+"${dvc_managed_paths[@]}"}"; do
    local _dmsz="${dvc_managed_sizes[$_dm]:-0}"
    if [[ "${dvc_managed_notes[$_dm]:-}" == "[pinned]" ]]; then
      (( _dmsz > 0 )) && _H_PIN_DVC+=("$_dmsz")
    else
      (( _dmsz > 0 )) && _H_BIN+=("$_dmsz")
    fi
    (( _dm++ )) || true
  done

  local _pin_git_n=${#_H_PIN_GIT[@]} _pin_dvc_n=${#_H_PIN_DVC[@]} _bin_n=${#_H_BIN[@]}
  local _pin_git_bytes=0 _pin_dvc_bytes=0 _bin_bytes=0 _sz
  for _sz in "${_H_PIN_GIT[@]+"${_H_PIN_GIT[@]}"}"; do _pin_git_bytes=$(( _pin_git_bytes + _sz )); done
  for _sz in "${_H_PIN_DVC[@]+"${_H_PIN_DVC[@]}"}"; do _pin_dvc_bytes=$(( _pin_dvc_bytes + _sz )); done
  for _sz in "${_H_BIN[@]+"${_H_BIN[@]}"}"; do          _bin_bytes=$(( _bin_bytes + _sz )); done

  # Shared bar scale: seed with max summary count; text histogram raises it if needed
  local _FLUX_BAR_MAX _FLUX_HIST_LABEL_WIDTH=10
  _FLUX_BAR_MAX=$(( _pin_git_n > _pin_dvc_n ? _pin_git_n : _pin_dvc_n ))
  (( _bin_n > _FLUX_BAR_MAX )) && _FLUX_BAR_MAX=$_bin_n

  local _sum_max_n=$(( _pin_git_n > _pin_dvc_n ? _pin_git_n : _pin_dvc_n ))
  (( _bin_n > _sum_max_n )) && _sum_max_n=$_bin_n
  local _sum_count_w=${#_sum_max_n}; (( _sum_count_w < 1 )) && _sum_count_w=1

  _H_GIT=("${_H_TEXT_GIT[@]+"${_H_TEXT_GIT[@]}"}"); _H_DVC=("${_H_TEXT_DVC[@]+"${_H_TEXT_DVC[@]}"}")
  _flux_render_histogram "Text files" "$SIZE_CAP_BYTES"
  echo ""
  _flux_render_summary_row "Pinned Git" "░" "$_pin_git_n" "$_pin_git_bytes" "$_sum_count_w"
  _flux_render_summary_row "Pinned DVC" "█" "$_pin_dvc_n" "$_pin_dvc_bytes" "$_sum_count_w"
  _flux_render_summary_row "Binary"     "█" "$_bin_n"     "$_bin_bytes"     "$_sum_count_w"

  local _leg_git=$(( ${#_H_TEXT_GIT[@]} + _pin_git_n ))
  local _leg_dvc=$(( ${#_H_TEXT_DVC[@]} + _pin_dvc_n + _bin_n ))
  echo ""
  (( _leg_git > 0 )) && printf "  ░ → Git\n"
  (( _leg_dvc > 0 )) && printf "  █ → DVC\n"

  if (( ${#FORCE_DVC_DIRS[@]} > 0 || ${#FORCE_GIT_DIRS[@]} > 0 )); then
    echo ""
    printf "  Pinned directories:\n"
    for _pd in "${FORCE_DVC_DIRS[@]+"${FORCE_DVC_DIRS[@]}"}"; do
      printf "    ✦  %-24s → DVC\n" "$_pd"
    done
    for _pd in "${FORCE_GIT_DIRS[@]+"${FORCE_GIT_DIRS[@]}"}"; do
      printf "    ·  %-24s → Git\n" "$_pd"
    done
  fi

  if (( ${#_pending[@]} > 0 )); then
    echo ""
    printf "  ✦ %d file(s) in pinned folders move from Git to DVC on the next commit.\n" "${#_pending[@]}"
  fi

  if (( ${#_stuck[@]} > 0 )); then
    echo ""
    printf "  ⚠ %d file(s) belong in DVC but are still stored in Git:\n" "${#_stuck[@]}"
    local _k
    for (( _k = 0; _k < ${#_stuck[@]} && _k < 5; _k++ )); do
      printf "      %s\n" "${_stuck[$_k]}"
    done
    (( ${#_stuck[@]} > 5 )) && printf "      …and %d more\n" $(( ${#_stuck[@]} - 5 ))
    printf "    To move them (two commits; the files stay on disk):\n"
    printf "      1. git rm -r --cached -q -- <paths> && git commit -m \"Untrack DVC files\"\n"
    printf "      2. git add -- <paths> && git commit -m \"Route files to DVC\"\n"
  fi

  local show_details=false
  if [[ -t 0 && -t 1 ]]; then
    echo ""
    local answer
    read -r -p "  Show file details? [y/N] " answer
    case "$answer" in y|Y|yes|YES|Yes) show_details=true ;; esac
  fi

  if [[ "$show_details" == "true" ]]; then
    if (( ${#git_files[@]} > 0 )); then
      echo ""
      printf "  Git files:\n"
      local _i=0
      for f in ${git_files[@]+"${git_files[@]}"}; do
        local sz; sz=$(wc -c < "$f" | tr -d ' ')
        local _fn="${git_notes[_i]:-}"
        local _fn_str; _fn_str="${_fn:+   ${_fn}}"
        printf "    ·  %-42s %s%s\n" "$f" "$(_flux_format_size "$sz")" "$_fn_str"
        (( _i++ )) || true
      done
    fi

    if (( _dvc_total_n > 0 )); then
      echo ""
      printf "  DVC files:\n"
      local _j=0
      for f in "${dvc_files[@]+"${dvc_files[@]}"}"; do
        local sz; sz=$(wc -c < "$f" | tr -d ' ')
        local note="${dvc_notes[_j]:-}"
        local _note_str; _note_str="${note:+   ${note}}"
        printf "    ✦  %-42s %s%s\n" "$f" "$(_flux_format_size "$sz")" "$_note_str"
        (( _j++ )) || true
      done
      local _dm=0
      for _dmp in "${dvc_managed_paths[@]+"${dvc_managed_paths[@]}"}"; do
        local _dmsz="${dvc_managed_sizes[$_dm]:-0}"
        local _dmsz_str
        if (( _dmsz > 0 )); then
          _dmsz_str=$(_flux_format_size "$_dmsz")
        else
          _dmsz_str="(size unknown)"
        fi
        local _dmn="${dvc_managed_notes[$_dm]:-}"
        local _dmn_str; _dmn_str="${_dmn:+   ${_dmn}}"
        printf "    ✦  %-42s %s%s\n" "$_dmp" "$_dmsz_str" "$_dmn_str"
        (( _dm++ )) || true
      done
    fi
  fi

  echo ""
}

# ---------------------------------------------------------------------------
# cap — show or set the per-project file size cap
# ---------------------------------------------------------------------------

_flux_cap() {
  git rev-parse --git-dir &>/dev/null \
    || fail "Not inside a Git repository."

  _flux_is_configured \
    || fail "Not configured. Run 'flux config' to set up."

  local global_cap="${FLUX_SIZE_CAP_MB:-5}"
  local project_cap
  project_cap=$(_flux_cap_read)

  local arg="${1:-}"

  [[ $# -gt 1 ]] && fail "Too many arguments. Usage: flux cap [N|--reset]"

  if [[ -z "$arg" ]]; then
    echo ""
    if [[ -n "$project_cap" ]]; then
      printf "  %-18s %s MB\n"       "Global default:" "$global_cap"
      printf "  %-18s %s MB  ← active\n" "Per-project:" "$project_cap"
    else
      printf "  %-18s %s MB  ← active\n" "Global default:" "$global_cap"
      printf "  %-18s %s\n"          "Per-project:" "(not set)"
    fi
    echo ""
    return 0
  fi

  if [[ "$arg" == "--reset" ]]; then
    rm -f .dvc/flux
    git rm --cached .dvc/flux 2>/dev/null || true
    git config --unset dvc-router.size-cap-mb 2>/dev/null || true  # clean legacy location
    ok "Per-project cap removed — global default (${global_cap} MB) is now active."
    return 0
  fi

  if ! [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
    fail "Invalid value '${arg}' — provide a positive integer (MB), e.g.: flux cap 20"
  fi

  if [[ -d ".dvc" ]]; then
    _flux_dvc_config_write flux.size-cap-mb "$arg"
    git add .dvc/flux 2>/dev/null || true
    ok "Per-project cap set to ${arg} MB (stored in .dvc/flux — commit to share across machines)."
  else
    git config dvc-router.size-cap-mb "$arg"
    ok "Per-project cap set to ${arg} MB (will move to .dvc/config when 'flux add' initialises this project)."
  fi
}

# ---------------------------------------------------------------------------
# pin — show or set directory routing pins
# ---------------------------------------------------------------------------

# Read all pin paths from .dvc/flux; fall back to legacy git config when none found.
# Usage: _flux_pins_read new_key legacy_key [dvc_flux_path [repo_dir]]
_flux_pins_read() {
  local new_key="$1" legacy_key="$2"
  local dvc_flux="${3:-}" repo_dir="${4:-}"
  if [[ -z "$dvc_flux" ]]; then
    local git_root
    git_root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    dvc_flux="$git_root/.dvc/flux"
  fi
  local out
  out=$(_flux_dvc_config_read_all "$new_key" "$dvc_flux" 2>/dev/null || true)
  if [[ -n "$out" ]]; then
    echo "$out"
  elif [[ -n "$repo_dir" ]]; then
    git -C "$repo_dir" config --get-all "$legacy_key" 2>/dev/null || true
  else
    git config --get-all "$legacy_key" 2>/dev/null || true
  fi
}

# Remove one specific path value from a pin key in .dvc/flux; also cleans legacy location.
_flux_pin_config_remove() {
  local key="$1" target="$2"
  local git_root dvc_flux
  git_root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  dvc_flux="$git_root/.dvc/flux"
  _flux_dvc_config_unset_value "$key" "$target" "$dvc_flux"
  git add "$dvc_flux" 2>/dev/null || true
  # Clean legacy git config location for the same path.
  local legacy_key
  case "$key" in
    flux.pin-dvc) legacy_key="dvc-router.force-dvc" ;;
    flux.pin-git) legacy_key="dvc-router.force-git" ;;
    *) return 0 ;;
  esac
  local -a legacy=()
  while IFS= read -r line; do [[ -n "$line" ]] && legacy+=("$line"); done \
    < <(git config --get-all "$legacy_key" 2>/dev/null || true)
  if (( ${#legacy[@]} > 0 )); then
    git config --unset-all "$legacy_key" 2>/dev/null || true
    for v in ${legacy[@]+"${legacy[@]}"}; do
      [[ "$v" == "$target" ]] && continue
      git config --add "$legacy_key" "$v"
    done
  fi
}

_flux_pin() {
  local subcmd="${1:-}"

  # ── no args: show usage + current pins ────────────────────────────────────
  if [[ -z "$subcmd" ]]; then
    echo ""
    echo "  flux pin — directory routing pins"
    echo ""
    echo "  Usage:"
    echo "    flux pin dvc          Pin current directory to DVC"
    echo "    flux pin git          Pin current directory to Git"
    echo "    flux pin reset        Remove pin for current directory"
    echo "    flux pin reset --all  Clear all directory pins"
    echo ""
    echo "  (Pins are shown in 'flux list' when inside a project)"
    if git rev-parse --git-dir &>/dev/null 2>&1; then
      local -a dvc_dirs=() git_dirs=()
      while IFS= read -r line; do [[ -n "$line" ]] && dvc_dirs+=("$line"); done \
        < <(_flux_pins_read flux.pin-dvc dvc-router.force-dvc)
      while IFS= read -r line; do [[ -n "$line" ]] && git_dirs+=("$line"); done \
        < <(_flux_pins_read flux.pin-git dvc-router.force-git)
      if (( ${#dvc_dirs[@]} > 0 || ${#git_dirs[@]} > 0 )); then
        echo ""
        printf "  Pinned:\n"
        for d in ${dvc_dirs[@]+"${dvc_dirs[@]}"}; do printf "    ✦  %-24s → DVC\n" "$d"; done
        for d in ${git_dirs[@]+"${git_dirs[@]}"}; do printf "    ·  %-24s → Git\n" "$d"; done
      fi
    fi
    echo ""
    return 0
  fi

  git rev-parse --git-dir &>/dev/null \
    || fail "Not inside a Git repository."

  # ── reset --all ────────────────────────────────────────────────────────────
  if [[ "$subcmd" == "reset" && "${2:-}" == "--all" ]]; then
    local _dvc_flux
    _dvc_flux="$(git rev-parse --show-toplevel)/.dvc/flux"
    _flux_dvc_config_unset flux.pin-dvc "$_dvc_flux"
    _flux_dvc_config_unset flux.pin-git "$_dvc_flux"
    git add "$_dvc_flux" 2>/dev/null || true
    git config --unset-all dvc-router.force-dvc 2>/dev/null || true
    git config --unset-all dvc-router.force-git 2>/dev/null || true
    ok "All directory pins cleared."
    return 0
  fi

  # ── reset (current dir) ───────────────────────────────────────────────────
  if [[ "$subcmd" == "reset" ]]; then
    local rel_path
    rel_path=$(git rev-parse --show-prefix 2>/dev/null)
    rel_path="${rel_path%/}"
    [[ -z "$rel_path" ]] && rel_path="."
    _flux_pin_config_remove flux.pin-dvc "$rel_path"
    _flux_pin_config_remove flux.pin-git "$rel_path"
    ok "Pin removed for: ${rel_path}"
    return 0
  fi

  # ── dvc / git ─────────────────────────────────────────────────────────────
  if [[ "$subcmd" != "dvc" && "$subcmd" != "git" ]]; then
    fail "Usage: flux pin [list|dvc|git|reset [--all]]"
  fi

  local rel_path
  rel_path=$(git rev-parse --show-prefix 2>/dev/null)
  rel_path="${rel_path%/}"
  [[ -z "$rel_path" ]] && rel_path="."

  local git_root dvc_flux
  git_root=$(git rev-parse --show-toplevel)
  dvc_flux="$git_root/.dvc/flux"

  if [[ "$subcmd" == "dvc" ]]; then
    _flux_pin_config_remove flux.pin-git "$rel_path"
    local -a existing=()
    while IFS= read -r line; do [[ -n "$line" ]] && existing+=("$line"); done \
      < <(_flux_dvc_config_read_all flux.pin-dvc "$dvc_flux" 2>/dev/null || true)
    local already=false
    for e in "${existing[@]+"${existing[@]}"}"; do [[ "$e" == "$rel_path" ]] && already=true && break; done
    if [[ "$already" == "false" ]]; then
      _flux_dvc_config_add flux.pin-dvc "$rel_path" "$dvc_flux"
      git add "$dvc_flux" 2>/dev/null || true
    fi
    ok "Pinned to DVC: ${rel_path}"
  else
    _flux_pin_config_remove flux.pin-dvc "$rel_path"
    local -a existing=()
    while IFS= read -r line; do [[ -n "$line" ]] && existing+=("$line"); done \
      < <(_flux_dvc_config_read_all flux.pin-git "$dvc_flux" 2>/dev/null || true)
    local already=false
    for e in "${existing[@]+"${existing[@]}"}"; do [[ "$e" == "$rel_path" ]] && already=true && break; done
    if [[ "$already" == "false" ]]; then
      _flux_dvc_config_add flux.pin-git "$rel_path" "$dvc_flux"
      git add "$dvc_flux" 2>/dev/null || true
    fi
    ok "Pinned to Git: ${rel_path}"
  fi
  ok "Takes effect on the next commit."
}

# ---------------------------------------------------------------------------
# _flux_doctor_inline — single-line status for embedding in other tools
# ---------------------------------------------------------------------------

_flux_doctor_inline() {
  FLUX_DVC_REMOTES=()
  if _flux_is_configured 2>/dev/null; then
    local _buckets="" _e
    for _e in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do _buckets+="${_e%%:*} "; done
    echo "✔ flux configured (DVC: ${_buckets% })"
  else
    echo "✘ flux not configured — run: flux config"
  fi
}

# ---------------------------------------------------------------------------
# doctor — environment diagnostics
# ---------------------------------------------------------------------------

_flux_doctor() {
  _flux_require_host
  clear 2>/dev/null || true

  local pass=true

  echo ""
  echo "  flux doctor"
  echo ""

  # Global config
  FLUX_DVC_REMOTES=()
  FLUX_GIT_ACCOUNTS=()
  if [[ -f "$FLUX_CONFIG" ]]; then
    ok "Config file: $FLUX_CONFIG"
    # shellcheck source=/dev/null
    source "$FLUX_CONFIG" 2>/dev/null || true
    if [[ "${#FLUX_DVC_REMOTES[@]}" -gt 0 ]]; then
      local _di=1 _de _db _da _ak _sk
      for _de in ${FLUX_DVC_REMOTES[@]+"${FLUX_DVC_REMOTES[@]}"}; do
        _db="${_de%%:*}"; _da="${_de#*:}"
        _ak=$(_kc_get_dvc "$_db" "access-key-id")
        _sk=$(_kc_get_dvc "$_db" "secret-key")
        if [[ -n "$_ak" && -n "$_sk" ]]; then
          ok "DVC remote ${_di}: ${_db}  (account: ${_da})  key: ****"
        else
          warn "DVC remote ${_di}: ${_db} — credentials missing — run: flux config"
          pass=false
        fi
        (( _di++ ))
      done
    else
      warn "No DVC remotes configured — run: flux config"
      pass=false
    fi
    if [[ "${#FLUX_GIT_ACCOUNTS[@]}" -gt 0 ]]; then
      local _gi=1 _ge
      for _ge in ${FLUX_GIT_ACCOUNTS[@]+"${FLUX_GIT_ACCOUNTS[@]}"}; do
        ok "Git account ${_gi}: ${_ge}"
        (( _gi++ ))
      done
    fi
  else
    warn "Config file not found: $FLUX_CONFIG"
    warn "  Run: flux config"
    pass=false
  fi

  # DVC
  local dvc_path
  if dvc_path=$(_flux_find_dvc 2>/dev/null); then
    local dvc_ver
    dvc_ver=$("$dvc_path" version 2>/dev/null | head -1 || true)
    ok "DVC: ${dvc_ver:-found} ($dvc_path)"
  else
    warn "DVC: $(_flux_dvc_missing)"
    pass=false
  fi

  # Per-repo checks (only if inside a git repo)
  if git rev-parse --git-dir &>/dev/null; then
    local hook
    hook="$(_flux_git_dir)/hooks/pre-commit"
    if [[ -x "$hook" ]]; then
      ok "Pre-commit hook: installed"
    elif [[ -f "$hook" ]]; then
      warn "Pre-commit hook: not executable — run: chmod +x $hook"
      pass=false
    else
      warn "Pre-commit hook: missing — run: flux add"
      pass=false
    fi

    if grep -q 'r2remote' .dvc/config 2>/dev/null; then
      ok "DVC remote: r2remote configured"
    else
      warn "DVC remote 'r2remote' not configured — run: flux add"
      pass=false
    fi
  else
    warn "Not inside a Git repository — per-repo checks skipped"
  fi

  echo ""
  echo "  [cbox]"
  if command -v cbox >/dev/null 2>&1; then
    cbox _doctor | sed 's/^/  /'
  else
    echo "  ℹ cbox not installed"
    echo "    Install: brew tap bpeterme/claudebox && brew install bpeterme/claudebox/claudebox"
  fi

  echo ""
  echo "  [cdot]"
  if command -v cdot >/dev/null 2>&1; then
    cdot _doctor | sed 's/^/  /'
  else
    echo "  ℹ cdot not installed"
    echo "    Install: brew tap bpeterme/claudedot && brew install bpeterme/claudedot/claudedot"
  fi

  echo ""
  if [[ "$pass" == "true" ]]; then
    ok "All checks passed."
  else
    warn "Some checks failed — see above."
  fi
  echo ""
}

# ---------------------------------------------------------------------------
# list — find all flux-managed projects under the current directory
# ---------------------------------------------------------------------------

_flux_list() {
  local base_dir; base_dir="$(pwd)"
  local found=0

  local -a _paths _dvc_remotes _git_remotes _caps _repo_dirs
  _flux_spin_start "searching for flux projects..."

  while IFS= read -r git_dir; do
    local repo_dir; repo_dir="$(cd "$(dirname "$git_dir")" 2>/dev/null && pwd)" || continue

    [[ -d "$repo_dir/.dvc" ]] || continue
    local dvc_folder; dvc_folder="$(git -C "$repo_dir" config --get flux.r2-folder 2>/dev/null || true)"
    [[ -n "$dvc_folder" ]] || continue
    grep -q 'r2remote' "$repo_dir/.dvc/config" 2>/dev/null || continue

    local bucket cap rel_path git_remote dvc_remote
    bucket="$(git -C "$repo_dir" config --get flux.dvc-remote-bucket 2>/dev/null || true)"
    if [[ -z "$bucket" ]]; then
      bucket="$(grep -E '^\s*url\s*=' "$repo_dir/.dvc/config" 2>/dev/null \
        | head -1 | sed 's|.*s3://||' | cut -d'/' -f1 | tr -d ' ')"
    fi
    [[ -n "$bucket" ]] && dvc_remote="${bucket}/${dvc_folder}" || dvc_remote="-"

    cap="$(_flux_dvc_config_read flux.size-cap-mb "$repo_dir/.dvc/flux" 2>/dev/null || \
           _flux_dvc_config_read flux.size-cap-mb "$repo_dir/.dvc/config" 2>/dev/null || \
           git -C "$repo_dir" config --get dvc-router.size-cap-mb 2>/dev/null || echo "5")"
    git_remote="$(git -C "$repo_dir" remote get-url origin 2>/dev/null || echo "-")"

    if [[ "$repo_dir" == "$base_dir" ]]; then
      rel_path=". (current)"
    else
      rel_path="./${repo_dir#${base_dir}/}"
    fi

    _paths+=("$rel_path")
    _dvc_remotes+=("$dvc_remote")
    _git_remotes+=("$git_remote")
    _caps+=("$cap")
    _repo_dirs+=("$repo_dir")
    (( found++ )) || true
  done < <(find . -type d -name ".git" -prune -print 2>/dev/null | sort)
  _flux_spin_stop

  local w1=4 w2=10 w3=10  # minimum = header label lengths
  for i in "${!_paths[@]}"; do
    (( ${#_paths[$i]}        > w1 )) && w1=${#_paths[$i]}
    (( ${#_dvc_remotes[$i]}  > w2 )) && w2=${#_dvc_remotes[$i]}
    (( ${#_git_remotes[$i]}  > w3 )) && w3=${#_git_remotes[$i]}
  done

  local sep1 sep2 sep3
  sep1="$(printf '%*s' "$w1" '' | tr ' ' '-')"
  sep2="$(printf '%*s' "$w2" '' | tr ' ' '-')"
  sep3="$(printf '%*s' "$w3" '' | tr ' ' '-')"

  printf "%-${w1}s  %-${w2}s  %-${w3}s  %s\n" "PATH" "DVC REMOTE" "GIT REMOTE" "CAP"
  printf "%-${w1}s  %-${w2}s  %-${w3}s  %s\n" "$sep1" "$sep2" "$sep3" "---"

  for i in "${!_paths[@]}"; do
    printf "%-${w1}s  %-${w2}s  %-${w3}s  %s MB\n" \
      "${_paths[$i]}" "${_dvc_remotes[$i]}" "${_git_remotes[$i]}" "${_caps[$i]}"
  done

  if (( found == 0 )); then
    echo ""
    echo "  No flux-managed projects found under $(pwd)"
    return 0
  fi

  # Show pinned directories when the user is inside a single project.
  # For multiple projects: only show pins if CWD is exactly the root of one
  # of them (the ". (current)" case), which covers the nested-sub-project
  # scenario without cluttering pure workspace views.
  local pins_repo_dir=""
  if (( found == 1 )); then
    pins_repo_dir="${_repo_dirs[0]}"
  else
    local i
    for i in "${!_repo_dirs[@]}"; do
      if [[ "${_repo_dirs[$i]}" == "$base_dir" ]]; then
        pins_repo_dir="${_repo_dirs[$i]}"
        break
      fi
    done
  fi

  if [[ -n "$pins_repo_dir" ]]; then
    local -a dvc_pins=() git_pins=()
    while IFS= read -r line; do [[ -n "$line" ]] && dvc_pins+=("$line"); done \
      < <(_flux_pins_read flux.pin-dvc dvc-router.force-dvc \
          "$pins_repo_dir/.dvc/flux" "$pins_repo_dir")
    while IFS= read -r line; do [[ -n "$line" ]] && git_pins+=("$line"); done \
      < <(_flux_pins_read flux.pin-git dvc-router.force-git \
          "$pins_repo_dir/.dvc/flux" "$pins_repo_dir")
    if (( ${#dvc_pins[@]} > 0 || ${#git_pins[@]} > 0 )); then
      echo ""
      printf "  Pinned:\n"
      for d in "${dvc_pins[@]+"${dvc_pins[@]}"}"; do printf "    ✦  %-24s → DVC\n" "$d"; done
      for d in "${git_pins[@]+"${git_pins[@]}"}"; do printf "    ·  %-24s → Git\n" "$d"; done
    fi
  fi
}

# ---------------------------------------------------------------------------
# clone — clone a flux-managed git repo and wire up DVC + credentials
# ---------------------------------------------------------------------------

_flux_clone() {
  _flux_require_host

  # Source flux.env early so FLUX_AWS_CONFIG_FILE is available for credential setup.
  [[ -f "$FLUX_CONFIG" ]] && source "$FLUX_CONFIG" 2>/dev/null || true

  local git_url="${1:-}"
  local target_dir="${2:-}"
  [[ -n "$git_url" ]] || fail "Usage: flux clone <git-url> [directory]"

  if [[ -z "$target_dir" ]]; then
    target_dir=$(basename "$git_url")
    target_dir="${target_dir%.git}"
    target_dir="${target_dir%/}"
  fi

  clear 2>/dev/null || true
  echo ""
  echo "  flux ${VERSION} — clone"
  echo ""

  local DVC; _flux_require_dvc

  # Step 1: git clone
  git clone "$git_url" "$target_dir" \
    || fail "git clone failed."
  ok "Cloned into: ${target_dir}/"

  # Step 2: verify this is a flux-managed repo
  [[ -f "$target_dir/.dvc/config" ]] \
    || fail "This does not look like a flux-managed repository (.dvc/config not found)."

  # Step 3: parse bucket, R2 folder, and account ID from committed .dvc/config
  local dvc_cfg="$target_dir/.dvc/config"
  local raw_url endpoint
  raw_url=$(grep -E '^\s*url\s*='         "$dvc_cfg" 2>/dev/null | head -1 | sed 's/.*=\s*//' | tr -d ' ')
  endpoint=$(grep -E '^\s*endpointurl\s*=' "$dvc_cfg" 2>/dev/null | head -1 | sed 's/.*=\s*//' | tr -d ' ' || true)
  # Current repos keep the endpoint in .dvc/flux; older ones in .dvc/config.
  [[ -n "$endpoint" ]] || endpoint=$(_flux_dvc_config_read remote.endpoint "$target_dir/.dvc/flux" 2>/dev/null || true)

  [[ -n "$raw_url" ]]  || fail "Cannot find DVC remote URL in .dvc/config."
  [[ -n "$endpoint" ]] || fail "Cannot find the storage endpoint in .dvc/flux or .dvc/config — was this repository set up with flux?"

  local s3_path="${raw_url#s3://}"
  local bucket="${s3_path%%/*}"
  local r2_folder="${s3_path#*/}"
  local hostname="${endpoint#https://}"
  local account_id="${hostname%%.*}"

  [[ -n "$bucket" && -n "$r2_folder" && -n "$account_id" ]] \
    || fail "Could not parse remote config from .dvc/config."

  ok "DVC remote: s3://${bucket}/${r2_folder}"

  # Step 4: resolve credentials from the store, or prompt and save them
  local access_key secret_key
  access_key=$(_kc_get_dvc "$bucket" "access-key-id")
  secret_key=$(_kc_get_dvc "$bucket" "secret-key")

  if [[ -z "$access_key" || -z "$secret_key" ]]; then
    echo ""
    warn "No credentials found in $(_flux_store_name) for bucket '${bucket}'."
    echo "  These are your Cloudflare R2 API credentials for this bucket."
    echo ""
    read -rp  "  Access Key ID: " access_key || true
    read -rsp "  Secret Key:    " secret_key || true
    echo ""
    [[ -n "$access_key" && -n "$secret_key" ]] \
      || fail "Credentials are required to access the DVC remote."
    _kc_set_dvc "$bucket" "access-key-id" "$access_key"
    _kc_set_dvc "$bucket" "secret-key"    "$secret_key"
    ok "Credentials saved to $(_flux_store_name)."
  else
    ok "Credentials found in $(_flux_store_name) for bucket '${bucket}'."
  fi

  # Step 5: wire up AWS credential process and point .dvc/config.local at the profile
  (cd "$target_dir" && _flux_apply_dvc_profile "$DVC" "$endpoint")

  # Step 6: write git config and registry
  local verbose
  if [[ -f "$FLUX_CONFIG" ]]; then
    # shellcheck source=/dev/null
    source "$FLUX_CONFIG" 2>/dev/null || true
  fi
  verbose="${FLUX_VERBOSE:-false}"

  # Cap lives in committed .dvc/config (flux.size-cap-mb); clean legacy location if present.
  git -C "$target_dir" config --unset dvc-router.size-cap-mb 2>/dev/null || true
  git -C "$target_dir" config dvc-router.verbose      "$verbose"
  git -C "$target_dir" config flux.r2-folder          "$r2_folder"
  git -C "$target_dir" config flux.dvc-remote-bucket  "$bucket"

  {
    echo "dvc_remote:r2remote"
    echo "git_config:dvc-router.verbose"
    echo "git_config:flux.r2-folder"
    echo "git_config:flux.dvc-remote-bucket"
    echo "hook:pre-commit"
    local _entry
    for _entry in ${_FLUX_EXTRA_HOOKS[@]+"${_FLUX_EXTRA_HOOKS[@]}"}; do echo "hook:${_entry%%:*}"; done
  } > "$target_dir/.git/flux-registry"

  ok "Repository configured."

  # Step 7: install pre-commit hook
  local _hooks_dir _script_dir _hook_source
  _hooks_dir="$target_dir/.git/hooks"
  _script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _hook_source="${_script_dir}/../share/flux/pre-commit"
  [[ -f "$_hook_source" ]] || _hook_source="${_script_dir}/pre-commit"
  [[ -f "$_hook_source" ]] || fail "pre-commit hook not found (expected at ${_hook_source})."

  cp "$_hook_source" "${_hooks_dir}/pre-commit"
  chmod +x "${_hooks_dir}/pre-commit"
  _flux_install_hooks "$_hooks_dir"
  ok "Pre-commit and pre-push hooks installed."

  # Step 8: dvc pull
  echo ""
  echo "  Pulling large files from R2..."
  if (cd "$target_dir" && "$DVC" pull); then
    ok "DVC pull complete."
  else
    warn "dvc pull encountered issues — run 'dvc pull' manually once the remote is accessible."
  fi

  echo ""
  ok "flux clone complete."
  echo ""
  echo "  Next: cd ${target_dir}"
  echo ""
}

# ---------------------------------------------------------------------------
# dispatcher
# ---------------------------------------------------------------------------

flux() {
  local cmd="${1:-}"
  shift || true

  case "$cmd" in
    _api-version|_credential-helper|_complete|version|help|--help|-h) ;;
    *) _flux_protect_git ;;
  esac

  # flux -m "description" — undocumented alias for flux "description"
  if [[ "$cmd" == "-m" ]]; then
    _flux_sync "${1:-}"
    return
  fi

  case "$cmd" in
    add)               _flux_add ;;
    clone)             _flux_clone "$@" ;;
    list)              _flux_list ;;
    remove)            _flux_remove "$@" ;;
    sync|"")           _flux_sync ;;
    _api-version)      echo "1" ;;
    _credential-helper) _flux_credential_helper "$@" ;;
    _pull)
      _flux_require_dvc_repo
      local DVC; _flux_require_dvc
      if git rev-parse --abbrev-ref --symbolic-full-name @{u} >/dev/null 2>&1; then
        FLUX_DVC_PULLING=1 git pull 2>&1 || echo "⚠  Git pull failed — continuing with local state"
      fi
      "$DVC" pull
      ;;
    _push)             _flux_require_dvc_repo; _flux_push_internal ;;
    _doctor)           _flux_doctor_inline ;;
    _complete)         _flux_complete "$@" ;;
    pull)              _flux_pull "$@" ;;
    dry-run)           _flux_dry_run ;;
    cap)               _flux_cap "$@" ;;
    pin)               _flux_pin "$@" ;;
    config)            _flux_config ;;
    doctor)            _flux_doctor ;;
    version)           echo "flux ${VERSION}" ;;
    help|--help|-h)    _flux_help ;;
    cbox)
      if command -v cbox >/dev/null 2>&1; then
        cbox help
      else
        echo "claudebox is not installed."
        echo "Install: brew tap bpeterme/claudebox && brew install bpeterme/claudebox/claudebox"
        return 1
      fi
      ;;
    cdot)
      if command -v cdot >/dev/null 2>&1; then
        cdot help
      else
        echo "claudedot is not installed."
        echo "Install: brew tap bpeterme/claudedot && brew install bpeterme/claudedot/claudedot"
        return 1
      fi
      ;;
    -*)
      # A mistyped option (flux --version) must not start a sync.
      fail "Unknown option: ${cmd}. Run: flux help"
      ;;
    *)
      # Treat any unrecognised argument as a sync description: flux "my note"
      _flux_sync "$cmd"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# shell completion
# ---------------------------------------------------------------------------

# `flux _complete WORD...`: the candidates for the word after `flux WORD...`,
# one per line. Every completion script (completions/_flux for Homebrew, and
# the zsh and bash ones below for a sourced flux) asks this, so none can drift
# from the commands.
_flux_complete() {
  local IFS=' '  # "$*" below joins with spaces, also when called with a newline IFS
  case "$*" in
    "")           printf '%s\n' add clone list remove sync pull dry-run cap pin config doctor version help ;;
    remove)       printf '%s\n' git dvc ;;
    "remove dvc") echo --force ;;
    pin)          printf '%s\n' list dvc git reset ;;
    "pin reset")  echo --all ;;
    cap)          echo --reset ;;
  esac
  return 0
}

if [[ -n "${ZSH_VERSION:-}" ]]; then
  # zsh code: $words and $CURRENT are set by the completion system; the
  # unquoted $(…) splits at newlines (IFS) and drops empty lines; compadd -a
  # reads the array by name.
  # shellcheck disable=SC2034,SC2154,SC2207
  _flux_zsh_complete() {
    local IFS=$'\n'
    local -a candidates
    candidates=($(flux _complete "${words[@]:1:$((CURRENT - 2))}" 2>/dev/null))
    compadd -a candidates
  }
  (( ${+functions[compdef]} )) && compdef _flux_zsh_complete flux
elif [[ -n "${BASH_VERSION:-}" ]]; then
  # COMPREPLY=( $(compgen …) ) is bash's completion idiom (macOS's bash 3.2 has
  # no mapfile); IFS splits the candidates at newlines only.
  # shellcheck disable=SC2207
  _flux_bash_complete() {
    local IFS=$'\n'
    COMPREPLY=( $(compgen -W "$(flux _complete "${COMP_WORDS[@]:1:COMP_CWORD-1}" 2>/dev/null)" \
      -- "${COMP_WORDS[COMP_CWORD]}") )
  }
  complete -F _flux_bash_complete flux
fi

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  flux "$@"
fi
