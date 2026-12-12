---
name: nev-commit-message
description: Generate a commit message for the agent's current changes and set it in Nev's Git UI without committing. Use when asked to populate or update Nev's commit message.
---

# Set a commit message in Nev

1. Review the current task and `git diff --cached` and `git diff`. Generate a
   message describing the work requested, not unrelated changes already in the
   worktree. Follow any repository commit-message conventions.
2. Resolve the repository root with `git rev-parse --show-toplevel`. The
   repository must already be open in Nev.
3. Use the script's inherited `NEV_COMMAND_PORT`, `NEV_COMMAND_INSTANCE`, and
   `NEV_COMMAND_TOKEN` when available. Otherwise, it discovers instances via
   the optional local registry and matches the live instance whose open Git
   repository root exactly matches this worktree. Explicit `-Port` or
   `-Instance` selects a target. If several verified instances match, stop and
   ask the user which instance to target; never select the first arbitrarily.
   Do not scan ports, start another editor, or enable the command server or
   registry without permission.
4. Pass the message directly to the script alongside this skill:

   ```powershell
   & .\.github\skills\nev-commit-message\Set-NevCommitMessage.ps1 `
     -Repository (git rev-parse --show-toplevel) `
     -Message 'Describe the current changes'
   ```

   For multiline messages, either pass a PowerShell here-string to `-Message`,
   or write UTF-8 to a temporary file outside the repository and use
   `-MessageFile <absolute-path-to-message-file>` instead. Supply exactly one
   of `-Message` and `-MessageFile`. To select explicitly, add
   `-Instance <instance-id>` or `-Port <port>`.

5. Only report that Nev was updated if the script succeeds. On failure, report
   the error; do not fall back to committing, changing Git configuration, or
   simulating keyboard input. Delete any temporary message file afterwards.

This replaces the repository's current draft message. It does not stage files,
commit, show the Git UI, or steal focus. If Nev reports an actively edited
message, ask the user to finish editing before retrying.

The listener is opt-in and loopback-only. Its token is inherited by child
processes and, when registry publication is enabled, stored in a per-user
protected registry entry. The listener permits registered Nev commands; use it
only in a trusted local environment. Legacy `--attach` IPC remains separate.
