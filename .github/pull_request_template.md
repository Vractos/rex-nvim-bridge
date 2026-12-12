## What and why

<!-- What does this change, and why? Link the issue, e.g. "Fixes #12". -->

## How it was tested

<!-- Commands you ran and what you checked by hand (in Rex, with which Claude Code version). -->

## Checklist

- [ ] `scripts/test.sh` passes
- [ ] `stylua --check lua rex plugin tests` and `selene lua rex plugin tests` pass
- [ ] New behaviour has tests (unit specs in `tests/`; `scripts/test-rex.sh` for Rex-side changes, if you can run it)
- [ ] Docs updated: `README.md`, `doc/rex-bridge.txt` and `CHANGELOG.md` (under "Unreleased")
- [ ] No personal paths, tokens or private notes in the diff
