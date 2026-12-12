# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-12

Initial public release. Requires Neovim 0.10 or newer, macOS and Rex (tested with Rex
API revision 31).

### Added

- **Send to Claude as a draft.** `<leader>aa` sends the visual selection, or in Normal
  mode a reference to the current file, into Claude Code's prompt in another Rex pane.
  Enter is never pressed: you read the draft and submit it yourself.
  - Whole lines of a saved file go as a reference (`@src/app.lua#41-45`); an unsaved
    buffer is written first. A short piece of one line goes inline; anything else goes
    as a fenced code block with a `path:lines` header.
  - `<leader>aA` sends, then jumps to that Claude. `<leader>at` always sends the exact
    text (Normal mode: the current line).
  - `ref_style` option: `at_range` (`@p#41-45`), `at_file_plus_lines`
    (`@p (lines 41-45)`) or `plain` (`p:41-45`).
- **Safe sends.** Before each paste, fresh Rex reads check that Claude runs in the
  pane, is not waiting for permission, shows its prompt box and has bracketed paste
  on. With Claude's vim mode in NORMAL, the plugin types `GA` first. When a send is
  not safe, nothing is typed and the text is held: `:RexBridge retry` sends it again,
  `:RexBridge yank` copies it, `:RexBridge check` is a dry run. A cross-process lock
  stops two Neovims typing into the same Claude at once (`lock_stale_ms` option).
- **Sticky target and agent picker.** `<leader>as` lists the Claudes in the Rex
  session in a float (`1`-`9`/`Enter` choose, `g` goes to the pane). The chosen target
  is kept per Neovim pane in the state dir.
- **Jump to Claude.** `<leader>aj` focuses the target Claude (Rex action
  `bridge_focus`), also in a hidden panel or another tab. With no target it uses the
  only Claude in the tab or session, else opens the picker.
- **Statusline badge.** `require("rex-bridge").statusline()` returns a lualine
  component: `claude: api idle|working|needs you|done|error`, `claude: N agents`,
  `claude: none`. It reads caches fed by one `rex events` stream per Neovim, with a
  2-second poll when the stream is down, and makes no Rex call on redraw.
- **`User RexBridgeAgentState` autocmd**, fired with `{ block, old, new }` when a
  Claude's state changes.
- **Rex panels.** Lazygit (with the `lazygit/bridge.yml` overlay: `q` hides the
  panel), a shell drawer and a Claude panel, through the Rex action
  `bridge_panel name=lazygit|claude|shell op=toggle|show|hide|ensure|flip`.
  `require("rex-bridge").panel(name)` opens them from Neovim; outside Rex, Lazygit
  falls back to `Snacks.lazygit`. Optional Cmd keys in Rex (`Cmd+L`, `Shift+Cmd+L`,
  `Cmd+U`, `Cmd+I`) with the Rex module's `keys = true` option.
- **Rex module** (`rex/`), loaded by appending `rex/snippet.lua` to
  `~/.config/rex/init.lua`. It defines `bridge_status`, `bridge_panel` and
  `bridge_focus`. A load error never breaks the rest of the Rex config.
- **`:RexBridge` command** with `status`, `pick`, `jump`, `check`, `retry` and `yank`.
  `:RexBridge status` works before `setup()` and outside Rex, and says why the keys
  are missing.
- **`:checkhealth rex-bridge`**: setup, state dir and log, Rex detection, the Rex
  server's API revision and the Rex module.
- **`<Plug>` mappings** `<Plug>(RexBridgeSend)`, `<Plug>(RexBridgeSendJump)`,
  `<Plug>(RexBridgeSendText)`, `<Plug>(RexBridgePick)` and `<Plug>(RexBridgeJump)`,
  set inside Rex even with `keymaps = false`.
- **Configurable key prefix:** `keymaps = { prefix = "<leader>c" }`. Keys that are
  already mapped are left alone. With which-key, the prefix is named "agent".
- **Logging** to `stdpath("log")/rex-bridge.log` (`log_level` option), rotated to
  `rex-bridge.log.1` over 1 MiB. State files are owner-only; stale target files are
  removed after 14 days.
- Lua API: `require("rex-bridge").setup()`, `.status()`, `.panel()`, `.statusline()`
  and `.VERSION`.
- Vimdoc: `:help rex-bridge`.

[0.1.0]: https://github.com/Vractos/rex-nvim-bridge/releases/tag/v0.1.0
