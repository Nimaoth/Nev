# Changelog

## [0.7.0](https://github.com/Nimaoth/Nev/compare/v0.6.0...v0.7.0) (2026-12-28)

- searchable file explorer, builds and agent sessions
- autosave (disabled by default, `"text.auto-save": true` to enable)
- support rendering documentation as markdown in completion window
- dedicated search and replace window
- better handling of multiple input events per frame

## [0.6.0](https://github.com/Nimaoth/Nev/compare/v0.5.1...v0.6.0) (2026-12-17)
- Complete UI rework
  - Better mouse support
  - File tree
  - Toolbar
  - Usable scrollbars
  - And much more
- Floating command line
- Added memory profiler (not in release builds)
- Popups can now be popped and put into the main layout
- Memory usage and performance optimizations
- Follow XDG specification for loading config files. (On linux configs are loaded from `$XDG_CONFIG_HOME/Nev` or `$HOME/.config/Nev`, on windows from `$APPDATA/Nev`)
- Basic build management and execution in builtin terminal
- Agent chat interface over ACP
- Improved git UI
- Preview image files
- Basic markdown renderer

## [0.5.1](https://github.com/Nimaoth/Nev/compare/v0.5.0...v0.5.1) (2026-04-25)

- Fix key repeating not working in linux GUI version
- Fix formatter not working
- Added option to pass files to formatters through stdin and read output from stdout

## [0.5.0](https://github.com/Nimaoth/Nev/compare/v0.4.0...v0.5.0) (2026-04-22)

- Introduced a new WASM-based plugin system with dynamic API dispatching, thread support, and plugin state restoring on reload
- Moved Vim motions to the new plugin system and removed the old one
- Added a builtin ctags-based language server with hover, signature help, and completion
- Implemented debugger watches, multiple variable views, inline value display, and recursive variable search
- Added variable filtering, separate debugger views, and inlay hints for debugger values. Breakpoints now move when editing text
- Added support for nested treesitter languages (e.g. code blocks inside markdown)
- Added markdown features like inline image preview with GIF support, and table alignment
- Added context lines with improved rendering and detection
- Implemented auto-insertion of matching braces, quotes, and closing characters with improved auto indenting
- Auto-coloring for brackets
- Unsaved file temp save/restore
- Somewhat configurable status line
- New themes (dark blue, gruvbox dark)
- Added git status display
- More Perforce integration with diffing, changelists, and file adding
- Added support for different line heights and font sizes
- Major refactor to make the editor extensible through modules. Converted debugger, terminal, and LSP to modules. Added experimental dynamically linked module support with build tooling
- Lots of bug fixes (and new bugs)
- Rerender on resize
- On windows: change title bar color to match theme
- [Undo tree](docs/undo_tree.md)
- Scroll bars (not interactable)
- Support for loading UTF-16 encoded files (**No support for saving as anything other than UTF-8!**)
- Highlight changes within lines in diff view.
- Highlight parenthesis in different colors
- Nimble no longer supported for installing dependencies (use `atlas` instead. `nimble build*` commands should still work)
- Add more minimal toast message style
- Added commands for downloading prebuilt treesitter wasm parsers from [Nimaoth/tree-sitter-wasm-binaries](https://github.com/Nimaoth/tree-sitter-wasm-binaries)

## [0.4.0](https://github.com/Nimaoth/Nev/compare/v0.3.0...v0.4.0) (2025-05-01)

- You can now define an alias for commands, with the ability to run multiple commands in one alias and forward arguments or
  supply default arguments.
- You can now define multi key keybindings with keys which produce characters (like `w`) in modes that consume input (like insert mode) while still being able to insert the original key by waiting or pressing another key which is not in the bound sequence.
  - Example: when you bind `jj` in insert mode to exit to normal mode, three things can happen:
    - You press `j` once then after a configured delay the `j` will be inserted as text
    - You press `j` twice in a row, faster than the configured delay, then it will exit to normal mode
    - You press `j` once followed by another key (e.g `k`) faster than the configured delay. `j` will be inserted and
      the next key press will be handled as usual.
- Added the ability to show signs on each line in a sign column, to show breakpoints, errors, code actions, etc.
- Added support LSP for code actions and rename
- Added support for multiple language servers attached to one document
- Added builtin language server to provide auto completion and goto definition for paths
- Changed how language servers are configured.
- Added [builtin terminal emulator](docs/docs.md#Terminal) based on [libvterm](https://www.leonerd.org.uk/code/libvterm/)
- Added command `all` which runs all arguments as commands. Arguments need to be arrays.
- Remove carriage return from text when pasting from clipboard.
- Added command line argument `--monitor` to specify which monitor to open the window on (Windows only).
- Added support for line numbers for `goto-definition` for the path language server (supported formats: `path:line`, `path:line:column`, `path(line, column)`).
- Added support for rendering bold and italic text (currently only for terminals)
- More customizable [layout options](config/docs.md#Layout)
- More configurable input modes, most default keybindings are now defined in [here](config/keybindings.json)

### Bug fixes

- Fixed clicking on text being off by one line in the terminal sometimes

## [0.3.0](https://github.com/Nimaoth/Nev/compare/v0.2.1...v0.3.0) (2025-05-01)

- Removed NimScript plugins, for now only WASM plugins are supported (Lua plugins might be added later)
- File content is now stored as a rope CRDT instead of a string array. This allows a bunch of improvements:
  - Better performance for big files and long lines
  - Treesitter parsing is now done on a background thread
  - File loading is now completely asynchronous, so no freezes when opening large files.
- Customizable language detection using regex
- Support WASM treesitter parsers
- Integrate Wasmtime as new WASM engine, for now only for treesitter parsers
- Added command for installing treesitter parsers (`install-treesitter-parser`, requires `tree-sitter-cli` and `git`)
- Added smooth scrolling
- Added command for browsing docs (`explore-help`)
- Added settings browser (`browse-settings`)
- Added key binding preview while waiting for further input in longer keybindings
- Added regex based goto-definition/goto-references/goto-symbol etc if no language server is available (requires Ripgrep). Regexes can be configured per language
- Improved document completions to run mostly on a background thread (except filtering) and cache the entire document
- Added inlay hints to preview colors detected using regex, e.g. "#feabee" can be detected, and an inlay hint in the corresponding color will be shown before the text. Has to be configured per language.
- Git view improvements:
  - Added keybindings to navigate changes without switching focus to the preview
  - Added ability to stage/unstage/revert individual changes, from git view or while diff is open
- Added expression evaluation for basic arithmetic like 1+2, and keybindings that add/subtract from a number at the cursor location
- Added option to disable line wrapping
- Added horizontal scrolling
- Added highlighting of all instances of text matching the current selection
- Added toast messages for errors
- Added commands to create/delete files/directories in file explorer.
- Reworked settings
- Recent sessions, finders to open recent sessions or find sessions
- Open session in new pane in tmux or zellij
- Shell command line: Run shell commands and show the output in a text editor. Not a full terminal, but good enough for some things.
- Many small fixes and improvements

### Vim
- Fixed ctrl+w and ctrl+u in insert mode
- Escape now needs to be pressed twice to cancel the command line or popups, pressing it once goes to normal mode instead

## [0.2.1](https://github.com/Nimaoth/Nev/compare/v0.2.0...v0.2.1)

- More LSP support
- Basic DAP support
