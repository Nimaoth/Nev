# Copilot usage

Click the Copilot icon in the status bar to see your monthly AI credit usage. Requires the GitHub CLI (`gh`) to be set up as described below.

## Setup gh authentication

1. Install the GitHub CLI and make sure `gh` is on your `PATH`:
   - Windows: `winget install --id GitHub.cli`
   - macOS: `brew install gh`
   - Linux: see [cli.github.com](https://cli.github.com)

   Restart Nev after installing so it picks up the new `PATH`.

2. Log in:

   ```
   gh auth login
   ```

   Choose GitHub.com, HTTPS, and log in with a web browser.

3. Add the `user` scope, which the usage data needs:

   ```
   gh auth refresh -h github.com -s user
   ```

   Approve the device code in the browser.

## Showing the entry

The entry is not shown by default. Add `"copilot-usage"` to `ui.status-line` in your settings, for example:

```json
"ui.status-line": ["mode", "layout", "vcs.status", "session", "copilot-usage"]
```

See [settings](settings.md).

## Setting your username (optional)

By default Nev looks up your GitHub username with `gh` on each refresh. To skip that lookup, set it once:

```json
"copilot-usage.username": "your-github-username"
```
