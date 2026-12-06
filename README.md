# noren.nvim

[![CI](https://github.com/yukimemi/noren.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/yukimemi/noren.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://github.com/yukimemi/noren.nvim/blob/main/LICENSE)
[![Neovim 0.11+](https://img.shields.io/badge/Neovim-0.11+-57A143?logo=neovim&logoColor=white)](https://neovim.io)

A small terminal for Neovim that replaces your shell's vi mode with Neovim's own modes. Pure Lua.

- `<Esc>` at the prompt leaves Terminal mode. While a command runs, `<Esc>` goes to the program (vim, fzf, lazygit, …).
- Move anywhere on the command line in Normal mode, press `i` / `a` / `I` / `A`, and the shell's cursor follows.
- The terminal's windows `:lcd` to the shell's current directory.

The shell tells Neovim where the prompt is with [OSC 133](https://gitlab.freedesktop.org/Per_Bothner/specifications/blob/master/proposals/semantic-prompts.md)
and where it is with OSC 7. noren ships that integration for PowerShell and loads it for you.

## Requirements

- Neovim >= 0.11
- PowerShell (`pwsh` 7 or Windows PowerShell 5.1) with PSReadLine for the integration. Other shells run, but without
  the features above unless they emit the sequences themselves (see [Other shells](#other-shells)).

## Install

With [rvpm](https://github.com/yukimemi/rvpm):

```sh
rvpm add yukimemi/noren.nvim --on-cmd '/^Noren.*$/'
```

Or in `config.toml`:

```toml
[[plugins]]
url = "https://github.com/yukimemi/noren.nvim"
on_cmd = ["/^Noren.*$/"]
```

Or with [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "yukimemi/noren.nvim", cmd = { "Noren", "NorenToggle" } }
```

No `setup()` call is required.

## Commands

| Command | Action |
| --- | --- |
| `:Noren` | Focus the terminal, showing it if hidden, or start one. `:Noren!` always starts a new one |
| `:NorenToggle` | Hide the terminal (the shell keeps running), or show it again |

## Keys

Buffer-local, in the terminal buffer:

| Key | Mode | Action |
| --- | --- | --- |
| `<Esc>` | Terminal | At the prompt: go to Normal mode. While a command runs: send `Esc` to it |
| `i` / `a` | Normal | Move the shell cursor before / after the character under the cursor, then Terminal mode |
| `I` / `A` | Normal | Move the shell cursor to the start / end of the command line, then Terminal mode |

`<C-\><C-n>` still leaves Terminal mode anywhere. If the Neovim cursor is outside the command line (in the
scrollback), `i` / `a` just enter Terminal mode; a position before the command line moves the shell cursor to its start.

## Your shell keeps its vi mode elsewhere

noren starts `pwsh` with `-NoExit -Command ". '<noren>/shell/noren.ps1'"`, so the integration runs after your profile and
switches PSReadLine to Emacs mode for this terminal only. Your profile is untouched: pwsh in any other terminal keeps
vi mode. Key handlers your profile binds for vi mode are not active in noren's terminal.

noren also sets `NOREN=1` in the shell's environment, so a profile can tell where it runs:

```powershell
if (-not $env:NOREN) {
  Set-PSReadLineOption -EditMode Vi
}
```

## Other shells

Any shell works when it emits, around its command line:

- `OSC 133 ; B` where input starts (end of the prompt), and `OSC 133 ; C` when a command is accepted
- `OSC 7 ; file://<host><path>` with the current directory

and has its own line editing in Emacs mode while `$NOREN` is set. Set `shell` to its executable.

## Configuration

```lua
require("noren").setup({
  shell = nil,              -- executable or argv; nil = { "pwsh", "-NoLogo" } when pwsh is on PATH, else 'shell'
  shell_integration = true, -- load noren's integration into pwsh / powershell
  layout = "float",         -- "float", or an Ex command that opens a window, e.g. "botright 15split"
  float = { width = 0.8, height = 0.8, border = "rounded" },
  start_insert = true,      -- enter Terminal mode when the terminal is opened or focused
  close_on_exit = true,     -- wipe the terminal when the shell exits with status 0
  cwd_sync = true,          -- :lcd the terminal's windows to the shell's directory
  keymaps = true,           -- the keys above
})
```

## Limitations

- Cursor movement counts characters on screen rows. A command line spanning several lines (PSReadLine's `>>`
  continuation) is not followed; `i` / `a` on it just enter Terminal mode.
- PSReadLine's inline prediction is drawn as text after the cursor. Moving onto it and pressing `i` / `a` accepts
  the prediction, as `→` would.

## Lua API

```lua
local noren = require("noren")
noren.open()       -- same as :Noren; noren.open(true) for :Noren!
noren.toggle()
noren.list()       -- running terminals
```

## License

MIT
