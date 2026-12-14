<p align="center"><img src="assets/logo.svg" alt="noren.nvim — Step through, shell to Neovim." width="400"></p>

# noren.nvim

[![CI](https://github.com/yukimemi/noren.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/yukimemi/noren.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://github.com/yukimemi/noren.nvim/blob/main/LICENSE)
[![Neovim 0.11+](https://img.shields.io/badge/Neovim-0.11+-57A143?logo=neovim&logoColor=white)](https://neovim.io)

A small terminal for Neovim that replaces your shell's vi mode with Neovim's own modes. Pure Lua.

![In Neovim, :Noren opens Bash, Esc enters Normal mode, Fh moves to hello, and dw changes echo hello world to echo world in the overlay. Enter runs the edit and prints world.](assets/demo.gif)

- `<Esc>` at the prompt leaves Terminal mode. While a command runs, `<Esc>` goes to the program (vim, fzf, lazygit, …).
- Move anywhere on the command line in Normal mode, press `i` / `a` / `I` / `A`, and the shell's cursor follows.
- Edit the command line with any Normal-mode command (`dw`, `ciw`, `x`, `p`, `.`, `u`, …): an overlay holding the
  shell's own text opens right on top of it.
- The terminal's windows `:lcd` to the shell's current directory.

The shell tells Neovim where the prompt is with [OSC 133](https://gitlab.freedesktop.org/Per_Bothner/specifications/blob/master/proposals/semantic-prompts.md)
and where it is with OSC 7. noren ships that integration for PowerShell, bash, zsh and fish and loads it for you.

## Requirements

- Neovim >= 0.11
- One of these shells for the features above:
  - PowerShell (`pwsh` 7 or Windows PowerShell 5.1) with PSReadLine
  - bash 4.4 or newer (macOS's `/bin/bash` 3.2 is too old; Homebrew's is fine)
  - zsh 5.3 or newer
  - fish 4.3 or newer (uses fish's native prompt-end marker)

  Other shells run, but without them unless they emit the sequences themselves (see [Other shells](#other-shells)).
  bash, zsh and fish are supported on Linux and macOS.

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
{ "yukimemi/noren.nvim", cmd = { "Noren", "NorenToggle", "NorenSwitch", "NorenSessions", "NorenDetach", "NorenReattach" } }
```

No `setup()` call is required.

## Commands

| Command | Action |
| --- | --- |
| `:Noren` | Focus the terminal, showing it if hidden, or start one. `:Noren!` always starts a new one |
| `:NorenToggle` | Hide or show the terminal. With `persist = true` and no terminal attached to this editor, try to reconnect before starting a new shell |
| `:NorenSwitch` | Pick a session, including hidden or detached terminals |
| `:NorenSessions` | Open or focus the session sidebar; close it when already focused |
| `:NorenDetach` | Detach the current persistent session |
| `:NorenReattach` | Pick a detached persistent session |

## Session sidebar

`:Noren!` creates a separate shell with its own working directory, input line and scrollback.
`:NorenSessions` lists the sessions in a left-hand split, with their shell, directory and status.
Selecting a session hides the other terminals in the current tab without stopping their shells.

| Key | Action |
| --- | --- |
| `<CR>` | Show the selected session |
| `n` | Start a new session |
| `r` | Refresh |
| `d` | Detach the selected persistent session |
| `q` | Close the sidebar |

## Persistent sessions

```lua
require("noren").setup({ persist = true })
```

New shells run in a separate headless Neovim, not in the editor's terminal job.
They keep running while your editor is closed, with their working directory, environment, unfinished commands and running
programs intact. No tmux or external multiplexer is required; on Windows the host starts in a hidden console.

After restarting Neovim, `:NorenToggle` reconnects to the last-used session if it is detached.
Otherwise, it reconnects to the only detached session, offers a picker if there are several, or starts a new
shell if there are none. If it cannot reattach to an automatically chosen session, it tries the remaining
choices or starts a new shell. Canceling the picker does not start a shell. Use `:NorenSessions` or
`:NorenReattach` to choose a specific session, or `:Noren!` to explicitly start a new shell.

Only one editor can attach to a persistent shell at a time. The host holds a bounded log of recent terminal output
for replay, so very old scrollback is not retained. Shells end when you run `exit` in them or their process exits.
Persistence does not survive a machine shutdown.

`persist = false` (the default) keeps the ordinary Neovim terminal jobs, which stop when Neovim exits.

## Keys

Buffer-local, in the terminal buffer:

| Key | Mode | Action |
| --- | --- | --- |
| `<Esc>` | Terminal | At the prompt: go to Normal mode. While a command runs: send `Esc` to it |
| `i` / `a` | Normal | Move the shell cursor before / after the character under the cursor, then Terminal mode |
| `I` / `A` | Normal | Move the shell cursor to the start / end of the command line, then Terminal mode |
| `c` `d` `x` `X` `s` `S` `C` `D` `r` `p` `P` `~` `<Del>` | Normal | Open the overlay and run the command there (counts and registers work) |

`<C-\><C-n>` still leaves Terminal mode anywhere. If the Neovim cursor is outside the command line (in the
scrollback), these keys do what they normally do; a position inside the prompt counts as the start of the command line.

## The overlay

The editing keys ask the shell for its command line and open a float laid exactly over it, with the same text and
the cursor where yours was. It is a plain Neovim buffer: operators, text objects, `.`, `u`, registers and your
mappings all work. The text goes back to the shell (`PSConsoleReadLine::Replace`) when you:

| Do | Then |
| --- | --- |
| enter Insert mode (`i`, `a`, `o`, the end of `cw`, …) | Terminal mode continues in the shell at that position, with the shell's own completion |
| `<Esc>` | Normal mode in the terminal |
| `<CR>` | the command runs (only once the shell has taken the edited text) |
| leave the window | nothing else |

`<C-c>` in the overlay discards the edit and leaves the shell's line as it was. If the shell does not take the text
within `query_timeout`, the overlay stays open with a warning, so the edit is not lost.

The text comes from the shell's line editor, not from the screen, so a gray inline prediction or autosuggestion never
ends up in it.

## Your shell keeps its vi mode elsewhere

noren loads its integration after your own startup files and switches the line editor to Emacs mode for this terminal
only. Your files are untouched: the same shell in any other terminal keeps vi mode.

| Shell | How noren starts it |
| --- | --- |
| pwsh | `-NoExit -Command ". '<noren>/shell/noren.ps1'"`, after your profile |
| bash | `--rcfile <noren>/shell/noren.bash -i`, which sources `/etc/bash.bashrc` and `~/.bashrc` first |
| zsh | `ZDOTDIR=<noren>/shell/zsh`, whose `.zshenv` restores your `ZDOTDIR`; zsh then reads your own files, and noren finishes setting up at the first prompt |
| fish | `--features=mark-prompt --init-command "source '<noren>/shell/noren.fish'"`, after your `config.fish` |

Key bindings your startup files make for vi mode are not active in noren's terminal. noren also sets `NOREN=1` in the
shell's environment, so they can tell where they run:

```powershell
if (-not $env:NOREN) {
  Set-PSReadLineOption -EditMode Vi
}
```

```sh
[ -n "$NOREN" ] || set -o vi   # bash; zsh: [[ -n $NOREN ]] || bindkey -v
```

```fish
if not set -q NOREN
    fish_vi_key_bindings
end
```

## Other shells

Any shell gets `<Esc>` and the directory following when it emits, around its command line:

- `OSC 133 ; B` where input starts (end of the prompt), and `OSC 133 ; C` when a command is accepted
- `OSC 7 ; file://<host><path>` with the current directory

and has its own line editing in Emacs mode while `$NOREN` is set. Set `shell` to its executable. Moving the shell
cursor and the overlay also need handlers that read and replace the command line; `shell/noren.ps1` describes the
protocol, and the integrations in `shell/` are examples of it. Without them `i` / `a` / `I` / `A`
just enter Terminal mode.

## Configuration

```lua
require("noren").setup({
  shell = nil,              -- executable or argv; nil = { "pwsh", "-NoLogo" } when pwsh is on PATH, else 'shell'
  shell_integration = true, -- load noren's integration into pwsh / powershell / bash / zsh / fish
  layout = "float",         -- "float", or an Ex command that opens a window, e.g. "botright 15split"
  float = { width = 0.9, height = 0.9, border = "rounded" },
  start_insert = true,      -- enter Terminal mode when the terminal is opened or focused
  close_on_exit = true,     -- wipe the terminal when the shell exits with status 0
  cwd_sync = true,          -- :lcd the terminal's windows to the shell's directory
  keymaps = true,           -- the keys above
  query_timeout = 1000,     -- ms to wait for a shell query answer or apply consumption
  persist = false,          -- keep new shells running after Neovim exits
  sidebar_width = 36,       -- session sidebar width
})
```

## Limitations

- Positions are counted on the command line's screen rows. On a command line spanning several logical lines
  (PSReadLine's `>>` continuation, for example), `i` / `a` and the editing keys work on the first line only;
  elsewhere they do what they normally do.
- noren binds `Ctrl+Shift+F11` and `Ctrl+Shift+F12` in the shell's line editor to exchange the command line.

## Lua API

```lua
local noren = require("noren")
noren.open()       -- same as :Noren; noren.open(true) for :Noren!
noren.toggle()
noren.list()       -- local terminal buffers
noren.entries()    -- local and persistent sessions
noren.switch()     -- same as :NorenSwitch
noren.sessions()   -- toggle or focus the sidebar
noren.detach()
noren.reattach()
```

## Regenerate the demo

From the repository root on Linux (or WSL on Windows), with Docker running:

```sh
bash vhs/regen.sh
```

The script builds a Linux x86-64 VHS image with Neovim and Bash. The recording uses
the checked-out plugin and an isolated editor and shell configuration. It replaces
`assets/demo.gif` only after confirming the edit, the shell output, and that the GIF
decodes to multiple distinct frames at 760 × 340. It also checks the README embed.

Without Docker, install VHS v0.11.0, its ttyd and Chromium dependencies, FFmpeg
(including `ffprobe`), Neovim 0.11 or newer, Bash 4.4 or newer, and DejaVu Sans Mono.
Then run `bash vhs/regen.sh --local`. This uses the same tape and isolated configuration.
To verify the checked-in GIF and its README embed without recording, run
`bash vhs/verify.sh` with FFmpeg installed.

On GitHub, open **Actions → Regenerate demo GIF → Run workflow**. Download the
`demo-gif` artifact from the run summary. A manual run on the default branch also
opens or updates a GIF-only PR on `chore/demo-gif` if `KATA_APPLY_TOKEN` is configured.
Without that token, the run succeeds with the artifact only.

## License

MIT
