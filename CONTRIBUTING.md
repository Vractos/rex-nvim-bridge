# Contributing

Thanks for helping. Bug reports, fixes and small focused pull requests are welcome.
For a larger change, please open an issue first, so we can agree on the approach.

## Repository layout

The project has three parts:

| Part | Files | Runs in |
|---|---|---|
| Neovim plugin | `lua/rex-bridge/`, `plugin/rex-bridge.lua` | each Neovim |
| Rex module | `rex/rex_bridge.lua`, `rex/rex_bridge/`, loaded by `rex/snippet.lua` | the Rex server (users append the snippet to `~/.config/rex/init.lua`) |
| Lazygit overlay | `lazygit/bridge.yml` | Lazygit inside the Rex panel only |

Other folders:

- `tests/`: plenary busted specs (`*_spec.lua`), helpers and fixtures. The
  `events_rev31_*.jsonl` and `*_rev31.json` fixtures are recorded Rex API replies.
- `scripts/test.sh`: the unit tests. `scripts/test-rex.sh` and `scripts/lib/`: the live
  Rex suite (below).
- `doc/rex-bridge.txt`: the vimdoc (`:help rex-bridge`). `docs/`: the cheat sheet and
  images.

The plugin talks to Rex only through the `rex` CLI (`lua/rex-bridge/rex.lua` is the one
place that runs it). The Rex module runs inside the Rex server and uses the `rex` Lua
API. The two sides share the state dir `~/.local/state/rex-nvim-bridge`.

## Unit tests

```sh
scripts/test.sh
```

This runs every spec in `tests/` in a headless Neovim with plenary.nvim. It needs
Neovim 0.10 or newer and `git`. plenary.nvim is found in this order:

1. `$PLENARY_DIR`, when set
2. `~/.local/share/nvim/lazy/plenary.nvim` (lazy.nvim's copy)
3. `.deps/plenary.nvim`, cloned there on the first run (`.deps/` is ignored by git;
   delete it to get a fresh clone)

The script is safe to run anywhere, also inside Rex:

- it unsets every `REX_*` variable, so no spec can reach your Rex server;
- all state (`REX_BRIDGE_STATE`, `XDG_STATE_HOME`, `XDG_CACHE_HOME`) goes to a temp
  dir that is removed at the end.

The read-only integration spec (`session.view`, `server.version`) runs only with
`REX_BRIDGE_INTEGRATION=1 scripts/test.sh`, inside a Rex pane.

CI runs the unit tests on Linux and macOS with Neovim 0.10.4 and the latest stable
release.

## Live Rex suite

```sh
scripts/test-rex.sh
```

This suite drives a real Rex server. It needs macOS, Rex installed (`rex` on `PATH`, or
`REX_BIN`), `jq` and `/usr/bin/perl`. It is not part of CI.

It starts its **own throwaway Rex server** (own socket, config and state dir), never
your real one: every `REX_*` variable is unset, every client command names the scratch
socket, and the server is checked before each `rex config reload`. Claude and the panel
programs are stub Perl scripts; the real `claude` is never run. The scratch dir goes
under `.scratch/` (ignored by git); set `REX_BRIDGE_SCRATCH_ROOT` to a short path to
put it elsewhere (the socket path must stay under 100 bytes).

Run it when you change the Rex module, the send path or anything that depends on Rex's
replies, and say in the pull request whether it passed.

## Style

- **Formatting:** [StyLua](https://github.com/JohnnyMorganz/StyLua) with
  `.stylua.toml`. **Linting:** [selene](https://github.com/Kampfkarren/selene) with
  `selene.toml` (`vim.yml` and `rex.yml` define the Neovim and Rex globals). Both run in
  CI:

  ```sh
  stylua --check lua rex plugin tests
  selene lua rex plugin tests
  ```

  To silence one selene warning on purpose, use an inline
  `-- selene: allow(<lint>)` comment with a reason, not a config change.
- **Types:** annotate functions with [LuaLS](https://luals.github.io/) annotations
  (`---@param`, `---@return`, `---@class`). `.luarc.json` sets up lua-language-server.
- **Errors are values.** Functions that can fail return `nil, err` (or `false, err`);
  they do not raise. Never swallow an error: log it (`rex-bridge.log`) or show it.
  Inside the Rex module, never wrap code that waits on Rex in `pcall` (see the comment
  at the top of `rex/rex_bridge.lua`).
- **No Rex call on the hot path.** `setup()`, the statusline and redraws make no Rex
  call; they read caches.
- **Comments are self-contained.** A comment explains the code on its own, without
  pointing to private notes, chat logs or issue threads. When you find a non-obvious
  gotcha, write it down next to the code, starting with `Gotcha:`.
- **User-facing text:** short, plain sentences. Update `README.md`,
  `doc/rex-bridge.txt` and `CHANGELOG.md` when behaviour, options, keys or commands
  change.

## Reporting versions

Bugs often depend on the Rex and Claude Code versions. Please include:

- the plugin version: `:lua print(require("rex-bridge").VERSION)`
- Neovim: `nvim --version` (first line)
- Rex: `rex version`, and the API revision from the `Rex server …, API revision N` line
  of `:checkhealth rex-bridge` (the plugin is tested against revision 31)
- the Rex module: `rex do -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_status`
- Claude Code: `claude --version`, and whether its vim mode is on
- the output of `:RexBridge status` and `:checkhealth rex-bridge`

Logs: `stdpath("log")/rex-bridge.log` (Neovim side) and
`~/.local/state/rex-nvim-bridge/rex.log` (Rex side). Set `log_level = "debug"` in
`setup()` for more detail. Redact paths and code before you post them.

## Pull requests

- Keep each pull request to one topic.
- Add or update specs for the behaviour you change.
- Make sure `scripts/test.sh`, `stylua --check` and `selene` pass.
- Add a line to `CHANGELOG.md` under "Unreleased".

By contributing, you agree that your contributions are licensed under the MIT License.
