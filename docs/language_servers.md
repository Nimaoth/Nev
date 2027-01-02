# Language servers

Run the `language-server-view.toggle` command (or use the Language Servers entry in the toolbar) to open the language server view. Expand a server to change its logging options.

## Status bar entry

Click the icon to list the language servers of the current file. The icon is green when all of them are running, yellow while one is starting or not started, red when one has failed, and gray when the file has none.

See [settings](settings.md).

## Logging options

Per server under `lsp.<name>`: `log-stderr`, `log-messages`, `trace` (`off`, `messages` or `verbose`) and `debug-log`. Everything is written to `logs/lsp-client-<name>.log`.
