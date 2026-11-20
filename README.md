# Ubuntu terminal dotfiles

A small Vim-only Ubuntu environment for terminal editing, linting, and .NET
debugging.

The maintained surface is intentionally narrow:

- Bash history, prompt, completion, aliases, and user-local tool paths
- Vim editing options, persistent undo/views, netrw, and terminal behavior
- ALE linting for C/C++, C#, Python, and shell files
- Fugitive for per-file Git history, blame, and side-by-side diffs
- Vimspector debugging through NetCoreDbg
- Optional Double Commander integration with Vim and keyboard-only path copying

## Install the dotfiles

```sh
cd ~/dotfiles
./install-vim.sh
```

The script creates `~/.bashrc` and `~/.vimrc` links, Vim's undo/view
directories, and installs ALE, the Vim9 LSP client, csharp-ls metadata
decompile support, and Vimspector in Vim's native package layout.
Existing configuration files are moved to a timestamped directory under
`~/.dotfiles-backup`. Start a new shell after installation.

For Ubuntu clipboard support and the configured linters:

```sh
sudo apt install vim-gtk3 clang clang-tidy cppcheck pylint shellcheck
```

Running `install-vim.sh` again leaves existing package checkouts in place.

## Double Commander

Start Double Commander once if this is a new installation. Then close it and
run:

```sh
./install-doublecmd.sh
```

The portable preferences live in `conf.doublecmd/settings.json`. The installer
merges that one safe file into Double Commander's native `doublecmd.xml`,
`shortcuts.scf`, and `extassoc.xml`, backing them up first. It configures
F3 to show any file as plain text, terminal Vim, safe file-operation defaults,
search behavior, desktop-style Ctrl+C/V/X file-panel hotkeys, and opens `.sh` files in a terminal that stays
open after the script finishes. It also configures these path-copy shortcuts:

- `Ctrl+Shift+C`: copy the selected file or directory with its full path
- `Ctrl+Shift+P`: copy the current directory of the active panel

Histories, tabs, caches, window positions, credentials, and absolute personal
paths are neither stored nor copied.

## Vim essentials

- `Esc` in a Vim terminal: return to Vim Normal mode
- `Ctrl+C` in Visual mode: copy the selection
- `Ctrl+V` in Normal mode: start Visual block (column) selection
- `Ctrl+Shift+V` in Insert mode: paste from the system clipboard (handled by the terminal)
- `Ctrl+C` in terminal mode: interrupt the terminal process
- `,,f`: open the netrw file browser
- `,an` / `,ap`: next / previous ALE diagnostic
- `,gh`: Git history of the current file — commit, date, and author per entry.
  `Enter` opens that revision, `:cnext` / `:cprev` walk it, and inside a
  revision `~` steps one commit further back and `C` opens the whole commit
- `,gL`: every commit that changed the current line, or the selected lines, with
  its diff. This follows the lines through moves and renames, so it answers
  "who wrote this" where blame only answers "who touched it last"
- `,gb`: blame, ignoring whitespace-only changes. `Enter` opens the commit under
  the cursor. `,gB` also follows lines moved or copied from elsewhere
- `,gd` / `,gD`: diff the file against the index / against `HEAD`, side by side
- `,gs`: Git status window, `,gl`: history of the whole repository

Blame names the last commit that changed a line, not the author of the file: a
line nobody has edited since the file was created still belongs to whoever
created it. `,gL` is the one to reach for when that answer looks wrong.
- `,ad`: show the current ALE diagnostic
- `F2` on an NUnit `[Test]` method: stop at and debug only that test
- `F7`, `F8`, `F12`: step into, step over, and step out
- `F5`, `F9`, `F10`, `F11`, `F12`: continue, breakpoint, and stepping controls
- `F3`, `F4`, `F6`: stop, restart, and pause debugging
- `,dc`, `,dv`, `,dw`, `,ds`, `,do`: focus code, variables, watches, stack, or output
- `,dz`: expand the current debugger pane and restore the layout

See [Vim terminal debugging](docs/VIM_TERMINAL_DEBUGGING.txt) for the concise
NetCoreDbg/Vimspector workflow and shortcut reference.

## ccr — grab Claude Code answers

`conf.bash/bin/ccr` pulls assistant responses out of the current Claude Code
session transcript, so text can be selected with the keyboard instead of the
mouse.

```sh
cd ~/dotfiles
./install-bash.sh
```

```sh
ccr          # last response opens in $EDITOR (vim: v to select, "+y to copy)
ccr 3        # third-latest response
ccr -c       # last response straight to the clipboard (alias: ccc)
ccr -l       # list the last 20 responses with their index (alias: ccl)
```

Run it from the directory the Claude Code session was started in — transcripts
live in `~/.claude/projects/<slugged-cwd>/`. Inside Claude Code itself, prefix
with `!`, as in `!ccr -c`; the editor mode needs its own terminal tab. Needs
python3, plus `wl-copy`, `xclip` or `xsel` for `-c`.

## Open file references in Vim

`./install-bash.sh` installs `open-files-by-links` on your PATH. Run it from the
working directory for the files you want to open, or ask your coding assistant
to run it with the references already in the conversation.

```sh
open-files-by-links src/app.py:42 src/config.py:18
rg -n --with-filename 'load_config' | open-files-by-links
open-files-by-links --root ../other-repo --list app.py:42
```

The command opens a detached tmux session and prints how to attach. Use
`--here` for your current terminal or `--list` to preview matches. Absolute paths
work from any directory. Relative references check the current directory first,
then the Git root, a launcher's single `target.*` directory symlink when outside
Git, or the current directory for filename searches. `--root` overrides that
search root. Run `open-files-by-links --help` for session save and restore options.

## Layout

- `init.vim` — complete Vim configuration
- `conf.bash/.bashrc` — complete interactive Bash configuration
- `install-vim.sh` — safe Bash/Vim linker and Vim package installer
- `install-bash.sh` — links `~/.bashrc` and Bash helpers into `~/.local/bin`
- `conf.bash/bin/ccr` — Claude Code response extractor
- `install-doublecmd.sh` — optional focused Double Commander configurator
- `install-totalcmd-shortcuts.sh` — focused Total Commander shortcut merger
- `conf.doublecmd/settings.json` — portable Double Commander preferences
- `docs/VIM_TERMINAL_DEBUGGING.txt` — debugging guide
