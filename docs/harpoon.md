# Harpoon

**Work in progress**

Harpoon is a builtin plugin which aims to provide fast navigation.
It is based on the Neovim plugin [Harpoon](https://github.com/ThePrimeagen/harpoon/tree/harpoon2).

Currently there are no keybindings for harpoon by default.

The plugin provides three commands:
- `harpoon.select <index>`: Open the file stored at `index`.
- `harpoon.set <index>`: Store the current file at `index`, replacing any file already stored there.
- `harpoon.list`: Log the stored files.

Stored files are saved with the session.

Here is an example config you can put into your `keybindings.json`
```json
// ~/.nev/keybindings.json
{
    "editor": {
        "<C-g><C-g><C-h>": ["harpoon.set", 0], // Store the current file at index 0
        "<C-g><C-g><C-j>": ["harpoon.set", 1],
        "<C-g><C-g><C-k>": ["harpoon.set", 2],
        "<C-g><C-g><C-l>": ["harpoon.set", 3],
        "<C-g><C-h>": ["harpoon.select", 0], // Open the file at index 0
        "<C-g><C-j>": ["harpoon.select", 1],
        "<C-g><C-k>": ["harpoon.select", 2],
        "<C-g><C-l>": ["harpoon.select", 3]
    }
}
```