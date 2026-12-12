# Security policy

## Reporting a vulnerability

Please report security problems **privately**, not in a public issue:

1. Go to the repository's **Security** tab and choose **Report a vulnerability**
   (GitHub private vulnerability reporting), or open
   <https://github.com/Vractos/rex-nvim-bridge/security/advisories/new>.
2. Describe the problem, how to reproduce it, and what an attacker could do with it.
   Include the plugin version (`require("rex-bridge").VERSION`), your Neovim version,
   your Rex version and API revision, and your Claude Code version.

You should get an answer within a week. Once a fix is released, the advisory is
published with credit to you, unless you prefer not to be named.

## Supported versions

This is a small project maintained in spare time. Only the latest release gets
security fixes.

## Scope

rex-nvim-bridge acts on your behalf in your terminal, so these areas matter most:

- **Typing into terminal panes.** The Neovim plugin types into the Claude Code pane
  you choose, through the `rex` CLI: one bracketed paste per send, plus `GA` when
  Claude's prompt is in vim NORMAL mode. It must never press Enter or Esc, never type
  into a pane that is not running Claude Code, and never type while Claude waits for a
  permission answer. A way to make it submit text, or type into another pane or
  program, is a security bug.
- **Running the `rex` CLI.** The plugin runs `rex` (found on `PATH`) with argument
  lists, never through a shell. The Rex module runs inside the Rex server and starts
  `lazygit`, `claude` and a shell in panels, and `git` to find a project root.
  Command injection through file names, paths, pane labels or Rex replies is in scope.
- **Files.** The plugin and the Rex module write state files (the target Claude of
  each Neovim pane, send locks, the Rex module's log and saved Lazygit mode) to
  `~/.local/state/rex-nvim-bridge` (or `$REX_BRIDGE_STATE`), with owner-only
  permissions (directories `0700`, files `0600`). The Neovim log is
  `stdpath("log")/rex-bridge.log`. Files that other users can read, or a way to make
  the plugin write outside these places, are in scope.
- **Reading Claude Code's settings.** To detect vim mode, the plugin reads
  `~/.claude/settings.json` and `~/.claude.json`, read-only. It must never write them.

Out of scope: problems in Rex, Claude Code, Lazygit or Neovim themselves (please report
those to their maintainers), and anything that needs an attacker who can already run
code as your user.
