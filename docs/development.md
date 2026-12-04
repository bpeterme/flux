# Development

flux has a bats-core test suite covering hook routing, migration, orphan cleanup,
and `.dvcignore` sync. Tests use a mock DVC binary — no real DVC or R2 credentials
needed.

```bash
brew install bats-core   # macOS
# sudo apt-get install bats   # Linux

./tests/run.sh tests/unit.bats         # hook logic — fast, no dependencies
./tests/run.sh tests/integration.bats  # CLI flow
./tests/run.sh                         # all tests
```

Tests run automatically on every push to `dev` and `main`, and on pull requests
targeting `main`, via GitHub Actions. The release workflow runs tests as a gate
before tagging.
