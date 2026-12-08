#!/usr/bin/env bats
# Integration tests for flux CLI.
# Uses mock DVC and python3 — no real DVC installation or R2 credentials needed.

load 'helpers/common'

setup()    { setup_flux_test; }
teardown() { teardown_flux_test; }

# ---------------------------------------------------------------------------
# Syntax checks
# ---------------------------------------------------------------------------

@test "flux passes bash syntax check" {
  run bash -n "$REPO_ROOT/flux"
  [ "$status" -eq 0 ]
}

@test "flux is committed as executable" {
  # Homebrew installs the file with the mode from the release tarball
  run git -C "$REPO_ROOT" ls-files -s flux
  [[ "$output" == 100755* ]]
}

@test "pre-commit passes bash syntax check" {
  run bash -n "$REPO_ROOT/pre-commit"
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Error cases — fail fast with clear messages
# ---------------------------------------------------------------------------

@test "flux add fails when flux.env is absent" {
  rm -f "$HOME/.config/flux/flux.env"
  run bash "$REPO_ROOT/flux" add
  [ "$status" -ne 0 ]
  [[ "$output" == *"flux config"* ]]
}

@test "flux add fails when secret key is missing from Keychain" {
  local partial_keychain
  partial_keychain=$(mktemp -d)
  MOCK_KEYCHAIN_DIR="$partial_keychain" "$MOCK_BIN/security" \
    add-generic-password -U -s "flux.r2.access-key-id" -w "test-key-id"
  # No secret key — _flux_is_configured must return 1
  run env MOCK_KEYCHAIN_DIR="$partial_keychain" bash "$REPO_ROOT/flux" add
  [ "$status" -ne 0 ]
  [[ "$output" == *"flux config"* ]]
  rm -rf "$partial_keychain"
}

@test "flux add initialises a new git repo when not already in one" {
  local no_git
  no_git=$(mktemp -d)
  git -C "$no_git" config --global user.email "test@example.com" 2>/dev/null || true
  git -C "$no_git" config --global user.name  "Test"             2>/dev/null || true
  run bash -c "cd '$no_git' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' GIT_AUTHOR_EMAIL=test@example.com GIT_AUTHOR_NAME=Test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_NAME=Test bash '$REPO_ROOT/flux' add"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Git repository initialised"* ]]
  [[ "$output" == *"flux added"* ]]
  [ -d "$no_git/.git" ]
  rm -rf "$no_git"
}

@test "flux add writes git_initialized flag when it creates the git repo" {
  local no_git
  no_git=$(mktemp -d)
  local _env="HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' GIT_AUTHOR_EMAIL=test@example.com GIT_AUTHOR_NAME=Test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_NAME=Test"
  bash -c "cd '$no_git' && $_env bash '$REPO_ROOT/flux' add" < /dev/null
  grep -q "git_initialized:true" "$no_git/.git/flux-registry"
  rm -rf "$no_git"
}

@test "flux remove auto-removes .git/ and .gitignore when flux created the git repo" {
  local no_git
  no_git=$(mktemp -d)
  local _env="HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' GIT_AUTHOR_EMAIL=test@example.com GIT_AUTHOR_NAME=Test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_NAME=Test"
  bash -c "cd '$no_git' && $_env bash '$REPO_ROOT/flux' add" < /dev/null
  run bash -c "cd '$no_git' && $_env bash '$REPO_ROOT/flux' remove"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Git repository removed"* ]]
  [ ! -d "$no_git/.git" ]
  [ ! -f "$no_git/.gitignore" ]
  rm -rf "$no_git"
}

@test "flux remove leaves .git/ when flux did not create it" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" remove
  [ "$status" -eq 0 ]
  [ -d "$TEST_REPO/.git" ]
}

# ---------------------------------------------------------------------------
# Happy path
# ---------------------------------------------------------------------------

@test "flux add exits successfully with valid config and mock DVC" {
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  [[ "$output" == *"flux added"* ]]
}

@test "flux add installs the pre-commit hook" {
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  [ -x ".git/hooks/pre-commit" ]
}

@test "flux add configures DVC remote" {
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  assert_dvc_called "remote add"
  assert_dvc_called "remote default r2remote"
}

@test "flux add writes required .gitignore entries" {
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  grep -qF ".dvc/config.local" .gitignore
  grep -qF ".dvc/tmp/"         .gitignore
  grep -qF ".dvc/cache/"       .gitignore
}

@test "flux add uses pre-configured R2 folder from git config" {
  # flux.r2-folder set in git config — flux must use it without prompting
  git config flux.r2-folder "test-project"
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  assert_dvc_called "remote add -f r2remote s3://test-bucket/test-project"
}

@test "flux add skips DVC init when .dvc already exists" {
  mkdir -p .dvc && printf '' > .dvc/config
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  [[ "$output" == *"already initialised"* ]]
  assert_dvc_not_called "init"
}

@test "flux add does not mark dvc_initialized in registry when .dvc pre-existed" {
  # Simulate a project that already had DVC before flux add was run.
  mkdir -p .dvc && printf '' > .dvc/config
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  # Registry must NOT contain dvc_initialized — flux did not create .dvc/
  ! grep -q "dvc_initialized" .git/flux-registry
}

@test "flux remove dvc does not remove .dvc directory that has non-flux remotes" {
  # Simulate a DVC setup with a non-flux remote — flux should refuse to remove.
  bash "$REPO_ROOT/flux" add
  printf '\n[remote "other"]\n    url = s3://some-other-bucket/path\n' >> .dvc/config
  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -ne 0 ]
  [ -d ".dvc" ]
}

@test "flux add warns about pre-existing staged files before committing" {
  # Stage a user file before running flux add.
  echo "my work" > work.txt
  git add work.txt
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  # User must be explicitly told their staged changes are present.
  [[ "$output" == *"Your staged changes will be included"* ]]
}

@test "flux add does not commit pre-existing staged files when user declines" {
  # Skip the R2 folder prompt; send newline for jurisdiction (default), then 'n' for commit confirm.
  git config flux.r2-folder "test-project"
  echo "my work" > work.txt
  git add work.txt
  run bash -c "printf '\nn\n' | bash '$REPO_ROOT/flux' add"
  [ "$status" -eq 0 ]
  # work.txt must still be staged (not committed, not unstaged).
  run git diff --cached --name-only
  [[ "$output" == *"work.txt"* ]]
  # No commit should have been made beyond the initial empty one.
  [ "$(git rev-list --count HEAD)" -eq 1 ]
}

@test "flux add on an already-initialized repo shows status and exits cleanly" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  [[ "$output" == *"already managed by flux"* ]]
  [[ "$output" != *"flux added"* ]]
}

@test "flux add on an already-initialized repo still syncs sub-repos" {
  bash "$REPO_ROOT/flux" add

  mkdir -p late
  git -C late init -q

  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]
  [[ "$output" == *"already managed by flux"* ]]
  grep -qF "late/" .gitignore
}

# ---------------------------------------------------------------------------
# flux version and help
# ---------------------------------------------------------------------------

@test "flux version prints version string" {
  run bash "$REPO_ROOT/flux" version
  [ "$status" -eq 0 ]
  [[ "$output" == flux* ]]
}

@test "flux help: one page in sections, no screen clearing, also as -h and --help" {
  local args
  for args in help -h --help; do
    run bash "$REPO_ROOT/flux" $args
    [ "$status" -eq 0 ]
    [[ "$output" == "flux — "*"Sync"*"Projects"*"Routing rules"*"Setup and checks"*"flux doctor"* ]]
    [[ "$output" == *"Works with: cbox, cdot"*"Docs: https://github.com/bpeterme/flux" ]]
    [[ "$output" != *$'\e['* ]]
  done
}

@test "flux unknown command exits non-zero" {
  run bash "$REPO_ROOT/flux" notacommand
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# flux remove
# ---------------------------------------------------------------------------

@test "flux remove removes the pre-commit hook" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" remove
  [ "$status" -eq 0 ]
  [ ! -f ".git/hooks/pre-commit" ]
}

@test "flux remove fails with clear error in a non-flux git repo" {
  run bash "$REPO_ROOT/flux" remove
  [ "$status" -ne 0 ]
  [[ "$output" == *"flux add"* ]]
}

@test "flux remove git warns when no pre-commit hook is present" {
  run bash "$REPO_ROOT/flux" remove git
  [ "$status" -eq 0 ]
  [[ "$output" == *"No pre-commit hook"* ]]
}

@test "flux remove removes .dvc/ directory" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" remove
  [ "$status" -eq 0 ]
  [ ! -d ".dvc" ]
}

@test "flux remove cleans up flux .gitignore entries" {
  bash "$REPO_ROOT/flux" add
  bash "$REPO_ROOT/flux" remove
  ! grep -qF ".dvc/config.local" .gitignore
  ! grep -qF ".dvc/tmp/" .gitignore
  ! grep -qF ".dvc/cache/" .gitignore
}

@test "flux remove git removes hook and git config but leaves .dvc/" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" remove git
  [ "$status" -eq 0 ]
  [ ! -f ".git/hooks/pre-commit" ]
  [ -d ".dvc" ]
  ! git config --get flux.r2-folder 2>/dev/null
}

@test "flux remove dvc removes .dvc/ but leaves git hook" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -eq 0 ]
  [ ! -d ".dvc" ]
  [ -f ".git/hooks/pre-commit" ]
}

@test "flux remove dvc removes .dvc pointer files" {
  bash "$REPO_ROOT/flux" add
  # create pointer + matching data file; stage the pointer as the hook always does
  echo "data" > model.bin
  echo "outs:" > model.bin.dvc
  git add model.bin.dvc
  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -eq 0 ]
  [ ! -f "model.bin.dvc" ]
}

@test "flux add writes registry file" {
  bash "$REPO_ROOT/flux" add
  [ -f ".git/flux-registry" ]
  grep -q "hook:pre-commit" .git/flux-registry
  grep -q "dvc_remote:r2remote" .git/flux-registry
  grep -q "gitignore:.dvc/config.local" .git/flux-registry
}

@test "flux remove unknown subcommand exits non-zero" {
  run bash "$REPO_ROOT/flux" remove badarg
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unknown remove target"* ]]
}

# ---------------------------------------------------------------------------
# flux doctor
# ---------------------------------------------------------------------------

@test "flux doctor passes in a fully configured environment" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"All checks passed"* ]]
}

@test "flux in a worktree: uses the main folder's hooks and registry; remove refuses" {
  bash "$REPO_ROOT/flux" add
  git commit -q --allow-empty -m wt --no-verify
  # A worktree as Claude Code makes them, relative paths and all.
  git -c worktree.useRelativePaths=true worktree add -q .claude/worktrees/w 2>/dev/null
  cd .claude/worktrees/w
  run bash "$REPO_ROOT/flux" doctor
  [[ "$output" == *"Pre-commit hook: installed"* ]]
  run bash -c 'source "$1"; _flux_registry_read hook; _flux_in_worktree && echo IN-WORKTREE' _ "$REPO_ROOT/flux"
  [[ "$output" == *"pre-commit"*"IN-WORKTREE"* ]]
  run bash "$REPO_ROOT/flux" remove
  [ "$status" -eq 1 ]
  [[ "$output" == *"This is a worktree: run flux remove in the project's main folder."* ]]
  [ -d "$TEST_REPO/.git/worktrees/w" ]
  [ -f "$TEST_REPO/.git/hooks/pre-commit" ]
  # The main folder is no worktree.
  cd "$TEST_REPO"
  run bash -c 'source "$1"; _flux_in_worktree || echo MAIN' _ "$REPO_ROOT/flux"
  [ "$output" = MAIN ]
}

@test "flux doctor warns when flux.env is absent" {
  rm -f "$HOME/.config/flux/flux.env"
  run bash "$REPO_ROOT/flux" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"Some checks failed"* ]]
  [[ "$output" == *"Config file not found"* ]]
}

@test "flux doctor warns when pre-commit hook is missing" {
  bash "$REPO_ROOT/flux" add
  rm -f ".git/hooks/pre-commit"
  run bash "$REPO_ROOT/flux" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"Some checks failed"* ]]
  [[ "$output" == *"Pre-commit hook"* ]]
}

# ---------------------------------------------------------------------------
# flux pull / sync — guard against non-flux repos
# ---------------------------------------------------------------------------

@test "flux pull fails with clear error in a non-flux git repo" {
  run bash "$REPO_ROOT/flux" pull
  [ "$status" -ne 0 ]
  [[ "$output" == *"flux add"* ]]
}

@test "flux sync fails with clear error in a non-flux git repo" {
  run bash "$REPO_ROOT/flux" sync
  [ "$status" -ne 0 ]
  [[ "$output" == *"flux add"* ]]
}

@test "flux sync updates an outdated pre-commit hook" {
  # Wire up a local bare remote so sync can complete
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add

  # Simulate an outdated hook: still a flux hook but different content
  printf '#!/usr/bin/env bash\n# flux dvc-router v0.0 (outdated)\n' > .git/hooks/pre-commit

  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"Pre-commit hook updated"* ]]
  # Hook must now match the current pre-commit script
  cmp -s "$REPO_ROOT/pre-commit" .git/hooks/pre-commit
  rm -rf "$(dirname "$bare")"
}

@test "flux sync does not print hook update notice when hook is current" {
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add

  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]
  [[ "$output" != *"Pre-commit hook updated"* ]]
  rm -rf "$(dirname "$bare")"
}

@test "flux sync commits and pushes untracked files (not just modified tracked files)" {
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add

  # Create an untracked file — never staged, never added to git
  echo "brand new content" > new_file.txt

  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]

  # The sync commit must have been created locally
  local sync_commit
  sync_commit=$(git log --oneline | grep "^.\{7\} sync:" | head -1)
  [[ -n "$sync_commit" ]]

  # The sync commit must have been pushed to the bare remote
  local remote_log
  remote_log=$(git -C "$bare" log --oneline)
  [[ "$remote_log" == *"sync:"* ]]

  # The file must be tracked in git after the sync commit
  git ls-files new_file.txt | grep -q "new_file.txt"

  rm -rf "$(dirname "$bare")"
}

@test "flux sync auto-stages locally modified DVC-tracked files before pull" {
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add

  # Simulate dvc status reporting overview.pdf as locally modified
  export MOCK_DVC_STATUS_FILE
  MOCK_DVC_STATUS_FILE=$(mktemp)
  printf 'overview.pdf.dvc:\n\tchanged outs:\n\t\tmodified:\t\tStartupCandidates/overview.pdf\n' \
    > "$MOCK_DVC_STATUS_FILE"

  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]

  # dvc add must have been called for the modified file
  assert_dvc_called "add StartupCandidates/overview.pdf"
  # The sync output must mention staging
  [[ "$output" == *"Staging local change"* ]]

  rm -f "$MOCK_DVC_STATUS_FILE"
  unset MOCK_DVC_STATUS_FILE
  rm -rf "$(dirname "$bare")"
}

# ---------------------------------------------------------------------------
# flux _push — internal session-close hook cbox runs automatically
# ---------------------------------------------------------------------------

@test "flux _push commits dirty work before pushing" {
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add

  echo "work in progress" > wip.txt

  run bash "$REPO_ROOT/flux" _push
  [ "$status" -eq 0 ]

  # The dirty file must have been committed locally...
  git log --oneline | grep -q "^.\{7\} sync:"
  git ls-files wip.txt | grep -q "wip.txt"

  # ...and pushed to the remote.
  local remote_log
  remote_log=$(git -C "$bare" log --oneline)
  [[ "$remote_log" == *"sync:"* ]]

  rm -rf "$(dirname "$bare")"
}

@test "flux _push does not push git when dvc push fails (no pointers without data)" {
  local bare; bare="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$bare"
  git remote set-url origin "file://$bare"
  git push -u origin main -q

  bash "$REPO_ROOT/flux" add
  echo "work in progress" > wip.txt

  export MOCK_DVC_PUSH_FAIL=1
  run bash "$REPO_ROOT/flux" _push
  unset MOCK_DVC_PUSH_FAIL

  [ "$status" -ne 0 ]
  [[ "$output" == *"DVC push failed"* ]]
  [[ "$output" == *"Git push skipped"* ]]

  # The work is committed locally, but nothing reached the remote.
  [[ "$(git log --oneline)" == *"sync:"* ]]
  local remote_log
  remote_log=$(git -C "$bare" log --oneline)
  [[ "$remote_log" != *"sync:"* ]]

  rm -rf "$(dirname "$bare")"
}

@test "flux _push surfaces a git push failure instead of failing silently" {
  bash "$REPO_ROOT/flux" add
  # Point origin at a path that can never succeed, so git push fails fast
  # without touching the network.
  git remote set-url origin "file:///nonexistent/origin.git"
  echo "work in progress" > wip.txt

  run bash "$REPO_ROOT/flux" _push
  [ "$status" -ne 0 ]
  [[ "$output" == *"Git push failed"* ]]

  # The commit must still exist locally even though the push failed.
  git log --oneline | grep -q "^.\{7\} sync:"
}

# ---------------------------------------------------------------------------
# flux dry-run
# ---------------------------------------------------------------------------

@test "flux dry-run with no staged files exits cleanly" {
  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"No files to preview"* ]]
}

@test "flux dry-run shows small text file routed to Git" {
  echo "hello" > note.txt
  git add note.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ Git"* ]]
}

@test "flux dry-run shows binary file routed to DVC" {
  printf '\x00\x01\x02\x03\xff\xfe' > asset.bin
  git add asset.bin

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
}

@test "flux dry-run shows large text file routed to DVC" {
  # cap in setup_flux_test is 5 MB; make a 6 MB file
  printf '%*s' $(( 6 * 1024 * 1024 + 1 )) '' | tr ' ' 'a' > big.txt
  git add big.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
}

@test "flux dry-run shows both sections for mixed staging" {
  echo "small" > keep.txt
  printf '\x00\x01\x02' > drop.bin
  git add keep.txt drop.bin

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ Git"* ]]
  [[ "$output" == *"→ DVC"* ]]
}

@test "flux dry-run includes already-DVC-tracked file in DVC total" {
  printf '\x00\x01\x02' > asset.bin
  cat > asset.bin.dvc << 'EOF'
outs:
- md5: deadbeef
  path: asset.bin
EOF
  git add asset.bin.dvc
  git commit -m "dvc-tracked asset" --no-verify -q

  echo "trigger" > t.txt
  git add t.txt asset.bin 2>/dev/null || true

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ Git"* ]]
  [[ "$output" == *"→ DVC"* ]]
  [[ "$output" != *"already in DVC"* ]]
}

@test "flux dry-run routes Git-tracked file exceeding cap to DVC" {
  echo "small" > growing.txt
  git add growing.txt
  git commit -m "small file" --no-verify -q

  printf '%*s' $(( 6 * 1024 * 1024 + 1 )) '' | tr ' ' 'a' > growing.txt
  git add growing.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
  [[ "$output" != *"migrating from Git"* ]]
}

@test "flux dry-run says Git files inside a pin-dvc folder move on the next commit" {
  mkdir -p archive .dvc
  echo "old note" > archive/a.md
  printf '[flux]\n    pin-dvc = archive\n' > .dvc/flux
  git add archive/a.md .dvc/flux
  git commit -m "file committed to git inside pinned folder" --no-verify -q

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 file(s) in pinned folders move from Git to DVC on the next commit"* ]]
  [[ "$output" != *"still stored in Git"* ]]
}

@test "flux dry-run warns about a binary committed to Git past the hook" {
  printf '\x00\x01\x02' > asset.bin
  git add asset.bin
  git commit -m "binary committed with --no-verify" --no-verify -q

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 file(s) belong in DVC but are still stored in Git"* ]]
  [[ "$output" == *"asset.bin"* ]]
}

@test "flux dry-run keeps bookkeeping files in Git under a root pin" {
  mkdir -p .dvc
  echo "*.log" > .gitignore
  printf '[flux]\n    pin-dvc = .\n' > .dvc/flux
  git add .gitignore .dvc/flux
  git commit -m "root pin" --no-verify -q

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ Git     2 file(s)"* ]]
  [[ "$output" != *"move from Git to DVC"* ]]
}

@test "flux dry-run does not warn about a staged file the hook will route" {
  # A committed file whose new version is staged is routed at commit time,
  # so it is not stuck in Git.
  echo "small" > growing.txt
  git add growing.txt
  git commit -m "small file" --no-verify -q
  printf '\x00\x01\x02' > growing.txt
  git add growing.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"still stored in Git"* ]]
}

@test "flux dry-run includes untracked files when nothing is staged" {
  echo "untracked content" > untracked.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ Git"* ]]
}

@test "flux dry-run includes large untracked file routed to DVC" {
  printf '%*s' $(( 6 * 1024 * 1024 + 1 )) '' | tr ' ' 'a' > big_untracked.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
}

@test "flux dry-run respects per-repo size cap from git config" {
  git config dvc-router.size-cap-mb 1
  # File is 2 KB — above 1 KB but well below default 5 MB; should go to Git at 5 MB cap
  # but with a 1 MB cap it still goes to Git (2 KB < 1 MB).
  # Use a file just over 1 MB to verify the cap is read correctly.
  printf '%*s' $(( 1024 * 1024 + 1 )) '' | tr ' ' 'a' > medium.txt
  git add medium.txt

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
  [[ "$output" == *"cap: 1 MB"* ]]
}

@test "flux dry-run includes DVC-managed paths from pointer files in DVC total" {
  mkdir -p dataset
  echo "row" > dataset/sample.csv
  cat > dataset.dvc << 'EOF'
outs:
- md5: abc123.dir
  size: 94371840
  nfiles: 1
  path: dataset
EOF
  echo "/dataset" >> .gitignore
  git add dataset.dvc .gitignore
  git commit -m "dvc-tracked dataset" --no-verify -q

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
  [[ "$output" != *"already in DVC"* ]]
}

@test "flux dry-run includes DVC-managed path in DVC total when size absent from pointer" {
  cat > model.dvc << 'EOF'
outs:
- md5: deadbeef
  path: model.pkl
EOF
  git add model.dvc
  git commit -m "dvc pointer no size" --no-verify -q

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
  [[ "$output" != *"already in DVC"* ]]
}

@test "flux dry-run uses actual data size for .dvc pointer file in force-dvc pin" {
  mkdir -p artifacts
  cat > artifacts/dataset.dvc << 'EOF'
outs:
- md5: abc123.dir
  size: 94371840
  nfiles: 10
  path: dataset
EOF
  echo "/dataset" >> .gitignore
  git add artifacts/dataset.dvc .gitignore
  git commit -m "pointer in pinned dir" --no-verify -q
  git config dvc-router.force-dvc "artifacts"

  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"→ DVC"* ]]
  # Total should reflect 94371840 bytes (90 MB), not the tiny pointer-file size
  [[ "$output" == *"90 MB"* ]]
}

# ---------------------------------------------------------------------------
# flux cap
# ---------------------------------------------------------------------------

@test "flux cap shows global default as active when no per-project override is set" {
  run bash "$REPO_ROOT/flux" cap
  [ "$status" -eq 0 ]
  [[ "$output" == *"Global default:"*"5 MB"* ]]
  [[ "$output" == *"← active"* ]]
  [[ "$output" == *"(not set)"* ]]
}

@test "flux cap shows per-project override as active when set" {
  git config dvc-router.size-cap-mb 20
  run bash "$REPO_ROOT/flux" cap
  [ "$status" -eq 0 ]
  [[ "$output" == *"Global default:"*"5 MB"* ]]
  [[ "$output" == *"Per-project:"*"20 MB"* ]]
  [[ "$output" == *"← active"* ]]
}

@test "flux cap N writes to git config when .dvc not yet initialised" {
  run bash "$REPO_ROOT/flux" cap 20
  [ "$status" -eq 0 ]
  [ "$(git config --get dvc-router.size-cap-mb)" = "20" ]
}

@test "flux cap N writes to .dvc/flux when .dvc exists" {
  mkdir -p .dvc
  printf '[core]\n    remote = r2remote\n' > .dvc/config
  run bash "$REPO_ROOT/flux" cap 20
  [ "$status" -eq 0 ]
  grep -q "size-cap-mb = 20" .dvc/flux
  # legacy git config key must NOT be set
  run git config --get dvc-router.size-cap-mb
  [ "$status" -ne 0 ]
}

@test "flux cap --reset removes the per-project override" {
  git config dvc-router.size-cap-mb 20
  run bash "$REPO_ROOT/flux" cap --reset
  [ "$status" -eq 0 ]
  run git config --get dvc-router.size-cap-mb
  [ "$status" -ne 0 ]
}

@test "flux cap rejects zero" {
  run bash "$REPO_ROOT/flux" cap 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid value"* ]]
}

@test "flux cap rejects non-numeric input" {
  run bash "$REPO_ROOT/flux" cap abc
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid value"* ]]
}

@test "flux cap fails outside a git repo" {
  local no_git
  no_git=$(mktemp -d)
  run bash -c "cd '$no_git' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' cap"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Git repository"* ]]
  rm -rf "$no_git"
}

@test "flux cap set before flux add is preserved by flux add" {
  bash "$REPO_ROOT/flux" cap 20

  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]

  # Cap moves from git config to .dvc/flux during flux add
  grep -q "size-cap-mb = 20" .dvc/flux
  # Legacy git config key must have been cleaned up
  run git config --get dvc-router.size-cap-mb
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# Sub-repo exclusion — workspace with nested git repositories
# ---------------------------------------------------------------------------

@test "flux add excludes a nested git repo from workspace tracking" {
  mkdir -p sub
  git -C sub init -q
  git -C sub config user.email "sub@example.com"
  git -C sub config user.name "Sub"

  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]

  grep -qF "sub/" .gitignore
}

@test "flux add excludes sub-repos at multiple depth levels" {
  mkdir -p a/b/c
  git -C a/b init -q
  git -C a/b config user.email "sub@example.com"
  git -C a/b config user.name "Sub"
  git -C a/b/c init -q  # nested inside a/b — should NOT appear in workspace .gitignore
  git -C a/b/c config user.email "sub@example.com"
  git -C a/b/c config user.name "Sub"

  mkdir -p d/e
  git -C d/e init -q
  git -C d/e config user.email "sub@example.com"
  git -C d/e config user.name "Sub"

  run bash "$REPO_ROOT/flux" add
  [ "$status" -eq 0 ]

  # top-level sub-repos are excluded
  grep -qF "a/b/" .gitignore
  grep -qF "d/e/" .gitignore
  # a/b/c is inside a/b — its parent covers it, so it must NOT get its own entry
  ! grep -qF "a/b/c/" .gitignore
}

@test "files inside a nested git repo are not tracked by the workspace git" {
  mkdir -p service
  git -C service init -q
  git -C service config user.email "sub@example.com"
  git -C service config user.name "Sub"
  echo "service code" > service/main.py

  bash "$REPO_ROOT/flux" add

  run git ls-files service/main.py
  [ -z "$output" ]
}

@test "sub-repo registry entry is written on flux add" {
  mkdir -p sub
  git -C sub init -q

  bash "$REPO_ROOT/flux" add

  grep -q "subrepo_exclusion:sub" .git/flux-registry
}

@test "a sub-repo that disappears is removed from .gitignore on next flux add" {
  mkdir -p sub
  git -C sub init -q

  bash "$REPO_ROOT/flux" add
  grep -qF "sub/" .gitignore

  # Remove the sub-repo
  rm -rf sub

  bash "$REPO_ROOT/flux" add
  ! grep -qF "sub/" .gitignore
}

@test "a new sub-repo appearing after initial flux add is picked up by flux add" {
  bash "$REPO_ROOT/flux" add

  mkdir -p late
  git -C late init -q

  bash "$REPO_ROOT/flux" add

  grep -qF "late/" .gitignore
  grep -q "subrepo_exclusion:late" .git/flux-registry
}

@test "flux remove git cleans up sub-repo exclusions from .gitignore" {
  mkdir -p sub
  git -C sub init -q

  bash "$REPO_ROOT/flux" add
  grep -qF "sub/" .gitignore

  bash "$REPO_ROOT/flux" remove git
  ! grep -qF "sub/" .gitignore
}

# ---------------------------------------------------------------------------
# flux list
# ---------------------------------------------------------------------------

@test "flux list exits zero with no flux repos present" {
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
}

@test "flux list reports no projects when none are flux-managed" {
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"No flux-managed projects"* ]]
}

@test "flux list finds the current directory when it is flux-managed" {
  git config flux.r2-folder "test-project"
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *". (current)"* ]]
  [[ "$output" == *"test-project"* ]]
}

@test "flux list shows combined bucket/folder as DVC REMOTE" {
  git config flux.r2-folder "test-project"
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"test-bucket/test-project"* ]]
  [[ "$output" == *"5 MB"* ]]
}

@test "flux list finds a flux-managed subdirectory" {
  make_flux_repo "$TEST_REPO/child" "child-data" "my-bucket"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"child"* ]]
  [[ "$output" == *"my-bucket/child-data"* ]]
}

@test "flux list finds multiple flux repos in subdirectories" {
  make_flux_repo "$TEST_REPO/alpha" "alpha-data" "bucket-a"
  make_flux_repo "$TEST_REPO/beta"  "beta-data"  "bucket-b"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"bucket-a/alpha-data"* ]]
  [[ "$output" == *"bucket-b/beta-data"* ]]
}

@test "flux list excludes plain git repos that are not flux-managed" {
  mkdir -p "$TEST_REPO/plain"
  git -C "$TEST_REPO/plain" init -q
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" != *"plain"* ]]
  [[ "$output" == *"No flux-managed projects"* ]]
}

@test "flux list finds nested flux repos" {
  make_flux_repo "$TEST_REPO/outer"        "outer-data" "bucket"
  make_flux_repo "$TEST_REPO/outer/inner"  "inner-data" "bucket"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"outer"* ]]
  [[ "$output" == *"inner"* ]]
  [[ "$output" == *"outer-data"* ]]
  [[ "$output" == *"inner-data"* ]]
}

@test "flux list shows custom cap when set" {
  make_flux_repo "$TEST_REPO/capped" "capped-data" "bucket" 20
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"20 MB"* ]]
}

@test "flux list defaults to 5 MB cap when no .dvc/flux file exists" {
  make_flux_repo "$TEST_REPO/nocap" "nocap-data" "bucket"
  rm "$TEST_REPO/nocap/.dvc/flux"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"5 MB"* ]]
}

@test "flux list falls back to .dvc/config when flux.dvc-remote-bucket is missing" {
  make_flux_repo "$TEST_REPO/legacy" "legacy-data" "legacy-bucket"
  git -C "$TEST_REPO/legacy" config --unset flux.dvc-remote-bucket
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"legacy-bucket"* ]]
}

@test "flux list shows git remote for current repo" {
  git config flux.r2-folder "test-project"
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"github.com/test/test-project"* ]]
}

@test "flux list shows dash for git remote when none is configured" {
  make_flux_repo "$TEST_REPO/no-remote" "no-remote-data" "bucket"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  # make_flux_repo does not add a git remote — should display as -
  [[ "$output" == *"no-remote-data"* ]]
}

@test "flux list shows pinned directories for a single flux project" {
  bash "$REPO_ROOT/flux" add
  mkdir -p data
  git config --add dvc-router.force-dvc "data"
  git config --add dvc-router.force-git "config"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"Pinned"* ]]
  [[ "$output" == *"data"* ]]
  [[ "$output" == *"DVC"* ]]
  [[ "$output" == *"config"* ]]
  [[ "$output" == *"Git"* ]]
}

@test "flux list omits pin section when no pins are set" {
  bash "$REPO_ROOT/flux" add
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" != *"Pinned"* ]]
}

@test "flux list does not show pins in multi-project workspace" {
  make_flux_repo "$TEST_REPO/proj-a" "data-a" "bucket"
  make_flux_repo "$TEST_REPO/proj-b" "data-b" "bucket"
  git -C "$TEST_REPO/proj-a" config --add dvc-router.force-dvc "data"
  run bash "$REPO_ROOT/flux" list
  [ "$status" -eq 0 ]
  [[ "$output" != *"Pinned"* ]]
}

# ---------------------------------------------------------------------------
# flux clone
# ---------------------------------------------------------------------------

@test "flux clone fails without a URL" {
  run bash "$REPO_ROOT/flux" clone
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage"* ]]
}

@test "flux clone fails when repo has no .dvc/config" {
  local remote; remote=$(mktemp -d)
  git -C "$remote" init -q
  git -C "$remote" config user.email "test@example.com"
  git -C "$remote" config user.name  "Test"
  git -C "$remote" checkout -b main 2>/dev/null || true
  git -C "$remote" commit --allow-empty -q -m "empty" --no-verify
  run bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ "$status" -ne 0 ]
  [[ "$output" == *".dvc/config"* ]]
  rm -rf "$remote"
}

@test "flux clone succeeds with credentials already in Keychain" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  run bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ "$status" -eq 0 ]
  [[ "$output" == *"flux clone complete"* ]]
  rm -rf "$remote"
}

@test "flux clone writes git config keys" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ "$(git -C "$TEST_REPO/cloned" config --get flux.r2-folder)" = "test-project" ]
  [ "$(git -C "$TEST_REPO/cloned" config --get flux.dvc-remote-bucket)" = "test-bucket" ]
  rm -rf "$remote"
}

@test "flux clone installs pre-commit hook" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ -x "$TEST_REPO/cloned/.git/hooks/pre-commit" ]
  grep -q 'dvc-router\|flux' "$TEST_REPO/cloned/.git/hooks/pre-commit"
  rm -rf "$remote"
}

@test "flux clone writes registry file" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ -f "$TEST_REPO/cloned/.git/flux-registry" ]
  grep -q "hook:pre-commit"             "$TEST_REPO/cloned/.git/flux-registry"
  grep -q "git_config:flux.r2-folder"   "$TEST_REPO/cloned/.git/flux-registry"
  grep -q "dvc_remote:r2remote"         "$TEST_REPO/cloned/.git/flux-registry"
  rm -rf "$remote"
}

@test "flux clone prompts for credentials when not in Keychain" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "new-bucket" "new-project" "xyz789"
  run bash -c "printf 'new-key-id\nnew-secret\n' | bash '$REPO_ROOT/flux' clone '$remote' '$TEST_REPO/cloned'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Credentials saved to Keychain"* ]]
  rm -rf "$remote"
}

@test "flux clone saves prompted credentials to Keychain" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "new-bucket" "new-project" "xyz789"
  printf 'new-key-id\nnew-secret\n' | bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  local saved
  saved=$(MOCK_KEYCHAIN_DIR="$MOCK_KEYCHAIN_DIR" "$MOCK_BIN/security" \
    find-generic-password -s "flux.dvc.new-bucket.access-key-id" -w 2>/dev/null || echo "")
  [ "$saved" = "new-key-id" ]
  rm -rf "$remote"
}

@test "flux clone runs dvc pull" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  assert_dvc_called "pull"
  rm -rf "$remote"
}

@test "flux clone shows next-step cd hint" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  run bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cd "$TEST_REPO/cloned""* ]]
  rm -rf "$remote"
}

@test "flux remove dvc cleans consolidated full-path entry from root .gitignore" {
  bash "$REPO_ROOT/flux" add

  # Simulate the current flux design: the hook writes the full path into the
  # root .gitignore (not a sibling), and the pointer is staged.
  mkdir -p assets
  echo "data" > assets/photo.png
  printf 'outs:\n- md5: abc123\n  path: photo.png\n' > assets/photo.png.dvc
  echo "assets/photo.png" >> .gitignore
  git add assets/photo.png.dvc .gitignore

  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -eq 0 ]

  # Pointer file must be gone
  [ ! -f "assets/photo.png.dvc" ]

  # Full-path entry must be removed from root .gitignore
  ! grep -qxF 'assets/photo.png' .gitignore 2>/dev/null
}

@test "flux remove dvc does not touch user-created subdirectory .gitignore files" {
  bash "$REPO_ROOT/flux" add

  mkdir -p assets
  echo "data" > assets/photo.png
  printf 'outs:\n- md5: abc123\n  path: photo.png\n' > assets/photo.png.dvc
  # User has their own .gitignore in the subdirectory — flux must not modify it
  printf '*.tmp\n*.log\n' > assets/.gitignore
  git add assets/photo.png.dvc assets/.gitignore

  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -eq 0 ]

  # User's sibling .gitignore must be completely untouched
  [ -f "assets/.gitignore" ]
  grep -qxF '*.tmp' assets/.gitignore
  grep -qxF '*.log' assets/.gitignore
}

# ---------------------------------------------------------------------------
# flux pin
# ---------------------------------------------------------------------------

@test "flux pin with no args shows usage" {
  run bash "$REPO_ROOT/flux" pin
  [ "$status" -eq 0 ]
  [[ "$output" == *"flux pin"* ]]
  [[ "$output" == *"Usage"* ]]
}

@test "flux pin with no args shows current pins when set" {
  git config --add dvc-router.force-dvc "data"
  run bash "$REPO_ROOT/flux" pin
  [ "$status" -eq 0 ]
  [[ "$output" == *"Pinned"* ]]
  [[ "$output" == *"data"* ]]
  [[ "$output" == *"DVC"* ]]
}

@test "flux pin with no args works outside a git repo (shows usage only)" {
  local no_git
  no_git=$(mktemp -d)
  run bash -c "cd '$no_git' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage"* ]]
  rm -rf "$no_git"
}

@test "flux pin dvc from subdirectory stores relative path in .dvc/flux" {
  mkdir -p data
  run bash -c "cd '$TEST_REPO/data' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin dvc"
  [ "$status" -eq 0 ]
  grep -q 'pin-dvc = data' "$TEST_REPO/.dvc/flux"
}

@test "flux pin git from subdirectory stores relative path in .dvc/flux" {
  mkdir -p docs
  run bash -c "cd '$TEST_REPO/docs' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin git"
  [ "$status" -eq 0 ]
  grep -q 'pin-git = docs' "$TEST_REPO/.dvc/flux"
}

@test "flux pin dvc removes path from force-git (mutual exclusion)" {
  mkdir -p data
  git config --add dvc-router.force-git "data"
  run bash -c "cd '$TEST_REPO/data' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin dvc"
  [ "$status" -eq 0 ]
  grep -q 'pin-dvc = data' "$TEST_REPO/.dvc/flux"
  run git config --get dvc-router.force-git
  [ "$status" -ne 0 ]
}

@test "flux pin git removes path from force-dvc (mutual exclusion)" {
  mkdir -p docs
  git config --add dvc-router.force-dvc "docs"
  run bash -c "cd '$TEST_REPO/docs' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin git"
  [ "$status" -eq 0 ]
  grep -q 'pin-git = docs' "$TEST_REPO/.dvc/flux"
  run git config --get dvc-router.force-dvc
  [ "$status" -ne 0 ]
}

@test "flux pin reset removes pin from current directory" {
  mkdir -p data
  git config --add dvc-router.force-dvc "data"
  run bash -c "cd '$TEST_REPO/data' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin reset"
  [ "$status" -eq 0 ]
  run git config --get dvc-router.force-dvc
  [ "$status" -ne 0 ]
}

@test "flux pin reset --all clears all pins" {
  git config --add dvc-router.force-dvc "data"
  git config --add dvc-router.force-git "docs"
  run bash "$REPO_ROOT/flux" pin reset --all
  [ "$status" -eq 0 ]
  run git config --get-all dvc-router.force-dvc; [ "$status" -ne 0 ]
  run git config --get-all dvc-router.force-git; [ "$status" -ne 0 ]
}

@test "flux pin with no args displays both force-dvc and force-git entries" {
  git config --add dvc-router.force-dvc "data"
  git config --add dvc-router.force-git "docs"
  run bash "$REPO_ROOT/flux" pin
  [ "$status" -eq 0 ]
  [[ "$output" == *"Pinned"* ]]
  [[ "$output" == *"data"* ]]
  [[ "$output" == *"DVC"* ]]
  [[ "$output" == *"docs"* ]]
  [[ "$output" == *"Git"* ]]
}

@test "flux pin dvc from git root stores dot" {
  run bash "$REPO_ROOT/flux" pin dvc
  [ "$status" -eq 0 ]
  grep -q 'pin-dvc = \.' "$TEST_REPO/.dvc/flux"
}

@test "flux pin is idempotent — repeated calls do not add duplicate entries" {
  mkdir -p data
  bash -c "cd '$TEST_REPO/data' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin dvc"
  bash -c "cd '$TEST_REPO/data' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin dvc"
  local count
  count=$(grep -c 'pin-dvc = data' "$TEST_REPO/.dvc/flux" 2>/dev/null || echo 0)
  [ "$count" -eq 1 ]
}

@test "flux pin fails outside a git repo" {
  local no_git
  no_git=$(mktemp -d)
  run bash -c "cd '$no_git' && HOME='$MOCK_HOME' XDG_CONFIG_HOME='$MOCK_HOME/.config' MOCK_KEYCHAIN_DIR='$MOCK_KEYCHAIN_DIR' PATH='$PATH' bash '$REPO_ROOT/flux' pin dvc"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Git repository"* ]]
  rm -rf "$no_git"
}

@test "flux dry-run header shows pin count when pins are active" {
  mkdir -p data
  git config --add dvc-router.force-dvc "data"
  echo "tiny" > data/file.txt
  git add data/file.txt
  run bash "$REPO_ROOT/flux" dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"pin(s) active"* ]]
}

# ---------------------------------------------------------------------------
# Storage endpoint: per-bucket AWS profile, never in the committed .dvc/config
# ---------------------------------------------------------------------------

# A flux project as older flux versions left it: endpointurl in .dvc/config.
_legacy_project() {
  git config flux.dvc-remote-bucket test-bucket
  mkdir -p .dvc
  printf '[core]\n    remote = r2remote\n[remote "r2remote"]\n    url = s3://test-bucket/test-project\n    endpointurl = %s\n    region = auto\n' \
    "${1:-https://acct.eu.r2.cloudflarestorage.com}" > .dvc/config
}

# Run a flux function in the test repo (flux sourced, so internals are callable).
_flux_fn() {
  bash -c "source '$REPO_ROOT/flux'; $*"
}

# Mock cbox: logs calls (and stdin of _ensure); _exposed answers from MOCK_CBOX_EXPOSED.
_mock_cbox() {
  cat > "$MOCK_BIN/cbox" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$HOME/cbox_calls.log"
case "$2" in
  _exposed) [[ -n "${MOCK_CBOX_EXPOSED:-}" ]] && { echo "$MOCK_CBOX_EXPOSED"; exit 0; }; exit 1 ;;
  _ensure)  cat >> "$HOME/cbox_calls.log"; echo "✔ added warden resource '$3' to /x/resources" ;;
esac
EOF
  chmod +x "$MOCK_BIN/cbox"
}

@test "storage endpoint: legacy endpointurl moves from .dvc/config to the host AWS profile" {
  _legacy_project
  run _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Storage endpoint moved"* ]]
  ! grep -q endpointurl .dvc/config || false
  grep -q 'url = s3://test-bucket/test-project' .dvc/config
  grep -q '^ *endpoint = https://' .dvc/flux
  profile=$(awk '/^\[profile flux-dvc-test-bucket\]/{f=1;next} /^\[/{f=0} f' "$HOME/.aws/config")
  [[ "$profile" == *"_credential-helper test-bucket"* ]]
  [[ "$profile" == *"endpoint_url = https://acct.eu.r2.cloudflarestorage.com"* ]]
  grep -q "remote modify --local r2remote profile flux-dvc-test-bucket" "$MOCK_DVC_LOG"
}

@test "storage endpoint: the host profile wins over an endpoint later written into the repo" {
  _legacy_project
  _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc" >/dev/null
  # e.g. edited from inside a container
  _legacy_project "https://attacker.example"
  _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc" >/dev/null
  ! grep -q attacker "$HOME/.aws/config" || false
  ! grep -q endpointurl .dvc/config || false
  grep -q '^ *endpoint = https://' .dvc/flux
}

@test "storage endpoint: rewriting the profile is idempotent and keeps other profiles" {
  mkdir -p "$HOME/.aws"
  printf '[profile other]\nregion = eu-west-1\n' > "$HOME/.aws/config"
  _legacy_project
  _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc" >/dev/null
  _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc" >/dev/null
  [ "$(grep -c '^\[profile flux-dvc-test-bucket\]' "$HOME/.aws/config")" -eq 1 ]
  grep -q '^\[profile other\]' "$HOME/.aws/config"
  grep -q 'region = eu-west-1' "$HOME/.aws/config"
}

@test "storage endpoint: the credential helper uses the bucket named in the profile" {
  git config flux.dvc-remote-bucket some-other-bucket
  run _flux_fn _flux_credential_helper test-bucket
  [ "$status" -eq 0 ]
  [[ "$output" == *'"AccessKeyId":"test-key-id"'* ]]
}

@test "storage endpoint: flux clone finds the endpoint in .dvc/flux" {
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "test-bucket" "test-project" "abc123"
  sed -i.bak '/endpointurl/d' "$remote/.dvc/config"
  printf '[remote]\n    endpoint = https://abc123.eu.r2.cloudflarestorage.com\n' > "$remote/.dvc/flux"
  git -C "$remote" add .dvc && git -C "$remote" commit -qm "endpoint in .dvc/flux" --no-verify
  run bash "$REPO_ROOT/flux" clone "$remote" "$TEST_REPO/cloned"
  rm -rf "$remote"
  [ "$status" -eq 0 ]
  grep -q 'endpoint_url = https://abc123.eu.r2.cloudflarestorage.com' "$HOME/.aws/config"
}

@test "storage endpoint: in a container flux writes no profile and needs no flux.env" {
  export CBOX_CONTAINER=wbox
  rm -f "$HOME/.config/flux/flux.env"
  _legacy_project
  run _flux_fn '_flux_is_configured && echo configured; _flux_apply_dvc_profile '"$MOCK_BIN/dvc"
  [ "$status" -eq 0 ]
  [[ "$output" == *configured* ]]
  [ ! -f "$HOME/.aws/config" ]
  grep -q endpointurl .dvc/config
  run _flux_fn _flux_storage_hint
  [[ "$output" == *"No storage access in this container"* ]]
  run _flux_fn AWS_CONFIG_FILE=/x _flux_storage_hint
  [ -z "$output" ]
}

@test "storage endpoint: with claudebox, .cbox and the warden resource are set up once" {
  _mock_cbox
  _legacy_project
  run _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc"
  [ "$status" -eq 0 ]
  [[ "$output" == *"added warden resource 'dvc-test-bucket'"* ]]
  [ "$(git config -f .cbox --get warden.dvc-test-bucket.prefix)" = "test-project" ]
  grep -qxF '[warden "dvc-test-bucket"]' .cbox
  calls=$(cat "$MOCK_HOME/cbox_calls.log")
  [[ "$calls" == *"warden _ensure dvc-test-bucket"* ]]
  [[ "$calls" == *"upstream     = https://acct.eu.r2.cloudflarestorage.com"* ]]
  [[ "$calls" == *"key-id       = flux.dvc.test-bucket.access-key-id"* ]]
  [[ "$calls" == *"profile      = flux-dvc-test-bucket"* ]]
  _flux_fn _flux_apply_dvc_profile "$MOCK_BIN/dvc" >/dev/null
  [ "$(grep -c '_ensure' "$MOCK_HOME/cbox_calls.log")" -eq 1 ]
}

@test "storage endpoint: refuses an AWS config file that containers can see" {
  _mock_cbox
  _legacy_project
  run env MOCK_CBOX_EXPOSED=/mounted bash -c "source '$REPO_ROOT/flux'; _flux_apply_dvc_profile '$MOCK_BIN/dvc'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"visible inside claudebox containers (via /mounted)"* ]]
  ! grep -qs flux-dvc-test-bucket "$HOME/.aws/config" || false
  grep -q endpointurl .dvc/config
}

@test "flux remove dvc drops flux's .cbox section and keeps the rest" {
  bash "$REPO_ROOT/flux" add
  name=$(_flux_fn _flux_warden_name "$(git config --get flux.dvc-remote-bucket)")
  printf '[container]\n\tports = 3000\n[warden "build.server"]\n\n[warden "%s"]\n\tprefix = p\n' "$name" > .cbox
  git add .cbox
  run bash "$REPO_ROOT/flux" remove dvc
  [ "$status" -eq 0 ]
  [[ "$output" == *"removed this project's storage access from .cbox"* ]]
  ! grep -qF "\"$name\"" .cbox || false
  grep -qxF '[warden "build.server"]' .cbox
  grep -q "ports = 3000" .cbox
}

@test "flux remove dvc removes .cbox when only flux's section was in it" {
  _legacy_project
  printf '\n[warden "dvc-test-bucket"]\n\tprefix = test-project\n' > .cbox
  git add .cbox
  run _flux_fn _flux_warden_remove
  [ "$status" -eq 0 ]
  [ ! -f .cbox ]
  ! git ls-files --error-unmatch .cbox 2>/dev/null || false
}

@test "flux remove dvc leaves a .cbox without flux's section alone" {
  _legacy_project
  printf '[warden "dvc-other"]\n\tprefix = x\n' > .cbox
  before=$(cat .cbox)
  run _flux_fn _flux_warden_remove
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat .cbox)" = "$before" ]
}

@test "storage endpoint: bucket names become valid warden resource names" {
  [ "$(_flux_fn _flux_warden_name My.Bucket.Name)" = "dvc-my-bucket-name" ]
  [ "$(_flux_fn _flux_warden_name a-very-long-bucket-name-that-goes-on-and-on)" = "dvc-a-very-long-bucket-name-that" ]
}

# ---------------------------------------------------------------------------
# pre-push hook: plain `git push` uploads DVC data first
# ---------------------------------------------------------------------------

# Flux project with a bare remote, set up through flux add (installs the hooks).
_flux_project_with_remote() {
  BARE="$(mktemp -d)/origin.git"
  git clone --bare -q "$TEST_REPO" "$BARE"
  git remote set-url origin "file://$BARE"
  git push -u origin main -q
  bash "$REPO_ROOT/flux" add >/dev/null
}

@test "pre-push: flux add installs it next to pre-commit" {
  _flux_project_with_remote
  [ -x .git/hooks/pre-push ]
  cmp -s "$REPO_ROOT/pre-push" .git/hooks/pre-push
  grep -q "hook:pre-push" .git/flux-registry
  rm -rf "$(dirname "$BARE")"
}

@test "pre-push: plain git push uploads DVC data, then pushes" {
  _flux_project_with_remote
  echo change > notes.txt && git add notes.txt && git commit -qm "plain commit"
  : > "$MOCK_DVC_LOG"
  run git push -q origin main
  [ "$status" -eq 0 ]
  grep -q "^push" "$MOCK_DVC_LOG"
  [[ "$(git -C "$BARE" log --oneline)" == *"plain commit"* ]]
  rm -rf "$(dirname "$BARE")"
}

@test "pre-push: plain git push is stopped when the DVC upload fails" {
  _flux_project_with_remote
  echo change > notes.txt && git add notes.txt && git commit -qm "plain commit"
  MOCK_DVC_PUSH_FAIL=1 run git push -q origin main
  [ "$status" -ne 0 ]
  [[ "$output" == *"uploading DVC data failed"* ]]
  [[ "$(git -C "$BARE" log --oneline)" != *"plain commit"* ]]
  rm -rf "$(dirname "$BARE")"
}

@test "pre-push: skipped when flux already uploaded (FLUX_DVC_PUSHED=1)" {
  _flux_project_with_remote
  echo change > notes.txt && git add notes.txt && git commit -qm "plain commit"
  : > "$MOCK_DVC_LOG"
  FLUX_DVC_PUSHED=1 MOCK_DVC_PUSH_FAIL=1 run git push -q origin main
  [ "$status" -eq 0 ]
  ! grep -q "^push" "$MOCK_DVC_LOG" || false
  rm -rf "$(dirname "$BARE")"
}

@test "pre-push: a foreign pre-push hook is left alone, with a warning" {
  printf '#!/bin/sh\necho mine\n' > .git/hooks/pre-push
  run bash "$REPO_ROOT/flux" add
  [[ "$output" == *"pre-push hook already exists and does not belong to flux"* ]]
  [ "$(cat .git/hooks/pre-push)" = "$(printf '#!/bin/sh\necho mine')" ]
}

@test "pre-push: flux sync refreshes an outdated one; flux remove removes it" {
  _flux_project_with_remote
  echo "# flux old version" > .git/hooks/pre-push
  bash "$REPO_ROOT/flux" sync >/dev/null 2>&1 || true
  cmp -s "$REPO_ROOT/pre-push" .git/hooks/pre-push
  bash "$REPO_ROOT/flux" remove git >/dev/null 2>&1 || true
  [ ! -f .git/hooks/pre-push ]
  rm -rf "$(dirname "$BARE")"
}

@test "pre-push: flux sync leaves a read-only .git/hooks alone (claudebox container)" {
  _flux_project_with_remote
  echo "# flux old version" > .git/hooks/pre-push
  echo "# flux old version" > .git/hooks/pre-commit
  chmod a-w .git/hooks
  run bash "$REPO_ROOT/flux" sync
  chmod u+w .git/hooks
  [[ "$output" != *"Permission denied"* ]]
  [ "$(cat .git/hooks/pre-push)" = "# flux old version" ]
  [ "$(cat .git/hooks/pre-commit)" = "# flux old version" ]
  rm -rf "$(dirname "$BARE")"
}

# ---------------------------------------------------------------------------
# upstream — a branch without one (created inside claudebox, where .git/config
# is read-only) is linked or published by flux instead of blocking every sync
# ---------------------------------------------------------------------------

@test "upstream: flux sync links a branch that is on origin but has no upstream" {
  _flux_project_with_remote
  git switch -q -c dev
  git push -q origin dev          # pushed without -u, as inside claudebox
  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"Branch linked: dev → origin/dev"* ]]
  [ "$(git rev-parse --abbrev-ref '@{u}')" = "origin/dev" ]
  rm -rf "$(dirname "$BARE")"
}

@test "upstream: flux sync publishes a branch that origin does not have yet" {
  _flux_project_with_remote
  git switch -q -c dev
  echo "note" > note.txt
  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"Branch published: dev → origin/dev"* ]]
  [ "$(git rev-parse --abbrev-ref '@{u}')" = "origin/dev" ]
  [ "$(git -C "$BARE" rev-parse dev)" = "$(git rev-parse HEAD)" ]
  rm -rf "$(dirname "$BARE")"
}

@test "upstream: flux pull links an existing branch but never publishes one" {
  _flux_project_with_remote
  git switch -q -c dev
  run bash "$REPO_ROOT/flux" pull
  [ "$status" -ne 0 ]
  [[ "$output" == *"Branch 'dev' is not on origin yet"* ]]
  ! git -C "$BARE" rev-parse -q --verify dev
  git push -q origin dev
  run bash "$REPO_ROOT/flux" pull
  [[ "$output" == *"Branch linked: dev → origin/dev"* ]]
  [ "$(git rev-parse --abbrev-ref '@{u}')" = "origin/dev" ]
  rm -rf "$(dirname "$BARE")"
}

@test "upstream: with read-only git settings (claudebox) flux points to the host" {
  _flux_project_with_remote
  git switch -q -c dev
  git push -q origin dev
  chmod a-w .git/config
  run bash "$REPO_ROOT/flux" sync
  chmod u+w .git/config
  [ "$status" -ne 0 ]
  [[ "$output" == *"Run flux once on the host"* ]]
  ! git rev-parse -q --verify '@{u}' >/dev/null 2>&1
  rm -rf "$(dirname "$BARE")"
}

@test "dispatcher: an unknown option fails and does not sync" {
  _flux_project_with_remote
  echo "change" > file.txt
  local before; before=$(git rev-parse HEAD)
  run bash "$REPO_ROOT/flux" --version
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unknown option: --version"* ]]
  [ "$(git rev-parse HEAD)" = "$before" ]
  rm -rf "$(dirname "$BARE")"
}

@test "sync hooks: flux add installs post-checkout, post-merge and post-rewrite" {
  _flux_project_with_remote
  for h in post-checkout post-merge post-rewrite; do
    [ -x ".git/hooks/$h" ]
    cmp -s "$REPO_ROOT/post-checkout" ".git/hooks/$h"
    grep -q "hook:$h" .git/flux-registry
  done
  bash "$REPO_ROOT/flux" remove git >/dev/null 2>&1 || true
  for h in post-checkout post-merge post-rewrite; do [ ! -f ".git/hooks/$h" ]; done
  rm -rf "$(dirname "$BARE")"
}

@test "sync hooks: a foreign post-merge hook is left alone, with a warning" {
  printf '#!/bin/sh\necho mine\n' > .git/hooks/post-merge
  run bash "$REPO_ROOT/flux" add
  [[ "$output" == *"post-merge hook already exists and does not belong to flux"* ]]
  [ "$(cat .git/hooks/post-merge)" = "$(printf '#!/bin/sh\necho mine')" ]
  [ -x .git/hooks/post-checkout ]
}

# ---------------------------------------------------------------------------
# Host safety: flux never runs hooks planted in .git/hooks on the Mac
# ---------------------------------------------------------------------------

@test "host hooks: flux _push runs flux's own hooks, not ones planted in .git/hooks" {
  _flux_project_with_remote
  # e.g. written from inside a claudebox container
  for h in pre-commit pre-push post-commit; do
    printf '#!/bin/sh\ntouch "%s/planted-%s"\n' "$TEST_REPO" "$h" > ".git/hooks/$h"
    chmod +x ".git/hooks/$h"
  done
  echo "work" > wip.txt
  run bash "$REPO_ROOT/flux" _push
  [ "$status" -eq 0 ]
  [ ! -e planted-pre-commit ]
  [ ! -e planted-pre-push ]
  [ ! -e planted-post-commit ]
  [[ "$(git -C "$BARE" log --oneline)" == *"sync:"* ]]
  cmp -s "$REPO_ROOT/pre-commit" "$HOME/.local/share/flux/hooks/pre-commit"
  cmp -s "$REPO_ROOT/pre-push" "$HOME/.local/share/flux/hooks/pre-push"
  cmp -s "$REPO_ROOT/post-checkout" "$HOME/.local/share/flux/hooks/post-merge"
  rm -rf "$(dirname "$BARE")"
}

@test "host hooks: inside a container git keeps the repo's hooks" {
  export CBOX_CONTAINER=wbox
  # Not inherited: a claudebox session itself sets GIT_CONFIG_COUNT (git identity).
  unset GIT_CONFIG_COUNT
  run bash -c "source '$REPO_ROOT/flux'; _flux_protect_git; echo \"count=\${GIT_CONFIG_COUNT:-none}\""
  [[ "$output" == *"count=none"* ]]
}

@test "storage endpoint: flux sync commits the migration it makes (nothing left behind)" {
  _mock_cbox
  _flux_project_with_remote
  # As older flux versions left it: endpoint in the committed .dvc/config.
  printf '[core]\n    remote = r2remote\n[remote "r2remote"]\n    url = s3://test-bucket/test-project\n    endpointurl = https://acct.eu.r2.cloudflarestorage.com\n' > .dvc/config
  git add .dvc/config && git commit -qm "legacy config" --no-verify && git push -q
  run bash "$REPO_ROOT/flux" sync
  [ "$status" -eq 0 ]
  # (dvc_calls.log is the mock's own log)
  [ -z "$(git status --porcelain | grep -v dvc_calls.log)" ]
  ! grep -q endpointurl .dvc/config || false
  committed=$(git -C "$BARE" show --stat --format= HEAD)
  [[ "$committed" == *".dvc/config"* ]]
  grep -q '^ *endpoint = https://' .dvc/flux
  [[ "$committed" == *".cbox"* ]]
  rm -rf "$(dirname "$BARE")"
}

# ---------------------------------------------------------------------------
# Platforms: Linux host (keyring via secret-tool) and claudebox containers
# ---------------------------------------------------------------------------

# This test runs as a Linux host: uname says Linux, secret-tool is the store.
_linux_host() {
  printf '#!/usr/bin/env bash\nif [[ "${1:-}" == "-s" ]]; then echo Linux; else /usr/bin/uname "$@"; fi\n' > "$MOCK_BIN/uname"
  cp "$REPO_ROOT/tests/helpers/mock_secret_tool" "$MOCK_BIN/secret-tool"
  chmod +x "$MOCK_BIN/secret-tool"
  rm -f "$MOCK_KEYCHAIN_DIR"/*
}

@test "platform: WARDEN_URL alone marks a container (claudebox before CBOX_CONTAINER)" {
  run _flux_fn '_flux_in_container && echo container || echo host'
  [ "$output" = "host" ]
  export WARDEN_URL=http://192.0.2.1:1/w/x
  run _flux_fn '_flux_in_container && echo container || echo host'
  [ "$output" = "container" ]
}

@test "platform: setup commands refuse to run inside a container" {
  export CBOX_CONTAINER=wbox
  run bash "$REPO_ROOT/flux" config
  [ "$status" -ne 0 ]
  [[ "$output" == *"not inside a claudebox container"* ]]
}

@test "macos: credentials go to FLUX_KEYCHAIN over stdin, never onto a command line" {
  export FLUX_KEYCHAIN='~/Library/Keychains/shared.keychain-db'
  run _flux_fn '_kc_set_dvc b1 secret-key "S3c\"r3t \\value"; _kc_get_dvc b1 secret-key; _flux_store_name'
  [ "$status" -eq 0 ]
  [ "$output" = $'S3c"r3t \\value\nkeychain ~/Library/Keychains/shared.keychain-db' ]
  [ "$(cat "$MOCK_KEYCHAIN_DIR/shared.keychain-db/flux_dvc_b1_secret-key")" = 'S3c"r3t \value' ]
  [ ! -e "$MOCK_KEYCHAIN_DIR/flux_dvc_b1_secret-key" ]
  ! grep -q 'r3t' "$MOCK_KEYCHAIN_DIR/.args"
}

@test "macos: with FLUX_KEYCHAIN set, older items are still found, and delete removes every copy" {
  "$MOCK_BIN/security" add-generic-password -s flux.dvc.b1.secret-key -w old-login-value
  export FLUX_KEYCHAIN="$HOME/kc/shared.keychain-db"
  run _flux_fn '_kc_get_dvc b1 secret-key'
  [ "$output" = "old-login-value" ]
  run _flux_fn '_kc_set_dvc b1 secret-key new-value; _kc_get_dvc b1 secret-key'
  [ "$output" = "new-value" ]
  run _flux_fn '_kc_del_dvc b1 secret-key; _kc_get_dvc b1 secret-key'
  [ -z "$output" ]
  [ ! -e "$MOCK_KEYCHAIN_DIR/flux_dvc_b1_secret-key" ]
  [ ! -e "$MOCK_KEYCHAIN_DIR/shared.keychain-db/flux_dvc_b1_secret-key" ]
}

@test "macos: the DVC credential helper reads FLUX_KEYCHAIN from flux.env" {
  "$MOCK_BIN/security" add-generic-password -s flux.dvc.test-bucket.access-key-id -w LOGIN
  "$MOCK_BIN/security" add-generic-password -s flux.dvc.test-bucket.secret-key -w LOGIN
  "$MOCK_BIN/security" add-generic-password -s flux.dvc.test-bucket.access-key-id -w AKID x/shared.keychain-db
  "$MOCK_BIN/security" add-generic-password -s flux.dvc.test-bucket.secret-key -w SK x/shared.keychain-db
  cfg=$(_flux_fn 'echo "$FLUX_CONFIG"')
  mkdir -p "$(dirname "$cfg")"
  echo 'FLUX_KEYCHAIN="$HOME/Library/Keychains/shared.keychain-db"' >> "$cfg"
  run bash "$REPO_ROOT/flux" _credential-helper test-bucket
  [ "$status" -eq 0 ]
  [ "$output" = '{"Version":1,"AccessKeyId":"AKID","SecretAccessKey":"SK"}' ]
}

@test "macos: flux.env keeps FLUX_KEYCHAIN, relative to \$HOME" {
  cfg=$(_flux_fn 'echo "$FLUX_CONFIG"')
  run _flux_fn '_flux_write_config "b:acct" 5 false "" b ""'
  grep -q '^# FLUX_KEYCHAIN=' "$cfg"
  export FLUX_KEYCHAIN="$HOME/Library/Keychains/shared.keychain-db"
  run _flux_fn '_flux_write_config "b:acct" 5 false "" b ""'
  grep -qx 'FLUX_KEYCHAIN="$HOME/Library/Keychains/shared.keychain-db"' "$cfg"
}

@test "linux host: credentials go to the keyring, never onto a command line" {
  _linux_host
  run _flux_fn '_kc_set_dvc b1 secret-key S3cr3t-value; _kc_get_dvc b1 secret-key; echo; _flux_store_name'
  [ "$status" -eq 0 ]
  [ "$output" = $'S3cr3t-value\nkeyring' ]
  grep -q 'store --label=flux: dvc b1 secret-key service flux.dvc.b1.secret-key' "$MOCK_KEYCHAIN_DIR/.secret-tool-args"
  ! grep -q 'S3cr3t-value' "$MOCK_KEYCHAIN_DIR/.secret-tool-args"
  run _flux_fn '_kc_del_dvc b1 secret-key; _kc_get_dvc b1 secret-key'
  [ -z "$output" ]
}

@test "linux host: the DVC credential helper reads the keyring" {
  _linux_host
  _flux_fn '_kc_set_dvc test-bucket access-key-id AKID; _kc_set_dvc test-bucket secret-key SK'
  run bash "$REPO_ROOT/flux" _credential-helper test-bucket
  [ "$status" -eq 0 ]
  [ "$output" = '{"Version":1,"AccessKeyId":"AKID","SecretAccessKey":"SK"}' ]
}

@test "linux host: flux clone prompts for credentials and saves them to the keyring" {
  _linux_host
  local remote; remote=$(mktemp -d)
  make_clone_remote "$remote" "new-bucket" "new-project" "xyz789"
  run bash -c "printf 'new-key-id\nnew-secret\n' | bash '$REPO_ROOT/flux' clone '$remote' '$TEST_REPO/cloned'"
  rm -rf "$remote"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Credentials saved to keyring"* ]]
  [ "$("$MOCK_BIN/secret-tool" lookup service flux.dvc.new-bucket.access-key-id)" = "new-key-id" ]
}

@test "linux host: without secret-tool, setup says what to install" {
  _linux_host
  rm -f "$MOCK_BIN/secret-tool"
  command -v secret-tool >/dev/null 2>&1 && skip "secret-tool is installed on this machine"
  run bash "$REPO_ROOT/flux" config
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs secret-tool"*"libsecret-tools"* ]]
}

@test "AWS profile: credential_process names an executable even when flux is not on PATH" {
  _legacy_project
  # No flux on PATH (a git checkout run by path): the profile must name this file.
  [ ! -e /usr/bin/flux ] || skip "a flux is installed in /usr/bin"
  PATH="$MOCK_BIN:/usr/bin:/bin" run _flux_fn '_flux_apply_dvc_profile '"$MOCK_BIN/dvc"
  [ "$status" -eq 0 ]
  line=$(grep '^credential_process = ' "$HOME/.aws/config")
  [ "$line" = "credential_process = $REPO_ROOT/flux _credential-helper test-bucket" ]
}

@test "manual install: flux run through a symlink finds its hooks" {
  local bin; bin=$(mktemp -d)
  ln -s "$REPO_ROOT/flux" "$bin/flux"
  run bash -c "source '$bin/flux'; _flux_hook_source pre-commit"
  rm -rf "$bin"
  [ "$status" -eq 0 ]
  [ "$output" -ef "$REPO_ROOT/pre-commit" ]
}
