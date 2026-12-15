
# Markdown

Nev includes built-in support for editing markdown files with visual formatting, text toggles, and inline image rendering.
The builtin settings enable these features for the `markdown` language. See the configuration section at the end on how to change this.

## Visual Formatting

Markdown files get several automatic rendering features that make the raw source easier to read without changing the file content.

### Table Alignment

Pipe tables are automatically aligned by adding invisible padding overlays so that columns line up visually. The actual file content is not modified.

![A markdown file with a pipe table before and after alignment, showing how columns are padded so they line up evenly](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-table-alignment.png)

### Delimiter Hiding

Formatting markers like `*`, `_`, `` ` ``, and `~` are hidden when your cursor is not on that line. The markers reappear as soon as you move your cursor to that line.

![Two views of the same markdown file: left shows delimiters visible with cursor on an emphasis line, right shows delimiters hidden with cursor on a different line](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-delimiter-hiding.png)

### Header Marker Hiding

The `#` markers on heading lines are hidden when your cursor is not on that line. Instead, a subtle line is rendered below the heading to visually distinguish it.

![Two views: left shows `#` markers visible with cursor on a header line, right shows markers hidden and a subtle underline rendered below the heading](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-header-hiding.png)

### Hiding on cursor lines

By default the hiding doesn't happen on lines which contain a cursor as *if* the editor mode is in `markdown.disable-on-cursor-lines-modes`.

If `markdown.disable-on-cursor-lines-modes` is `["vim.insert"]` then delimiter hiding is disabled when in `vim.insert` mode.

## Toggle Commands

Four commands are available for toggling inline formatting on the current selection or word. If the selection already has the style, it is removed. If not, it is wrapped. If a different style is present, it is converted.

| Command | Style | Wraps with |
| ------- | ----- | ---------- |
| `markdown.toggle-bold` | Bold | `**` |
| `markdown.toggle-italic` | Italic | `*` |
| `markdown.toggle-code` | Code | `` ` `` |
| `markdown.toggle-strikethrough` | Strikethrough | `~` |

When toggling with an empty selection (just a cursor), the surrounding word is used. After toggling, tab stops are set up so you can cycle between the opening and closing delimiters.

![A gif showing text being selected and `markdown.toggle-bold` applied to wrap with `**`, then `markdown.toggle-italic` to convert to `*`, then applied again to remove the style entirely](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-toggle-commands.gif)

These commands are not bound to any key by default. Bind them in your `keybindings.json` under the appropriate input mode. See [Keybindings](keybindings.md) for full details on the keybinding system.

```json
// ~/.nev/keybindings.json
{
    "vim.normal": {
        "<C-b>": "markdown.toggle-bold",
        "<C-i>": "markdown.toggle-italic",
        "<C-c>": "markdown.toggle-code",
        "<C-s>": "markdown.toggle-strikethrough"
    }
}
```

## Inline Images

The markdown component renders images inline in graphical editors for image links in the format `![alt](path)`.
Relative paths are resolved against the markdown document's directory. Images are decoded on background threads.
Edits retain surviving images while the background scan and atomic overlay replacement complete, without reloading their textures.

Supported formats: PNG, JPEG, GIF, BMP, QOI, PPM.

![A markdown file containing image links where the images are rendered directly inline in the editor below the link text](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-inline-images.png)

### Animated GIFs

Animated GIFs play inline and in the image editor, and pause when not visible:

![A gif showing an animated GIF being rendered and playing inside a markdown editor](https://raw.githubusercontent.com/Nimaoth/NevScreenshots/main/markdown-animated-gif.gif)

### Image Commands

| Command | Description |
| ------- | ----------- |
| `markdown.change-image-scale` | Multiply the current image scale by a factor (e.g. `0.5` to halve, `2` to double) |
| `markdown.set-image-scale` | Set the image scale to an absolute value |
| `markdown.clear-image-cache` | Clear cached image textures, forcing them to be reloaded |

The image scale persists across sessions.

### Path Remaps

If your image paths don't resolve correctly (e.g. because they reference paths from another tool), you can remap them using `markdown.path-remaps` in your settings:

```json
{
    "markdown.path-remaps": [
        ["/original/path/prefix", "/mapped/path/prefix"]
    ]
}
```

Each remap is a pair of `[source, destination]`. If an image path starts with the source prefix, that prefix is replaced with the destination prefix.

## Configuration

### Enabling for Other Languages

The markdown visual features (table alignment, delimiter hiding, header hiding, toggle commands) are active for the languages listed in `markdown.languages`, which is `["markdown"]` in the builtin settings. To change the list, set `markdown.languages` in your settings:

```json
{
    "markdown.languages": ["markdown"]
}
```

Use `["*"]` to enable for all languages.

### Language Settings

The markdown language configuration (in the default `settings.json`) sets:

- `tab-width`: 2
- `indent`: spaces
- `block-comment`: `<!-- -->`
- `context-lines`: disabled (the sticky header feature is not useful for markdown)
- `color-highlight`: disabled by default, configured to detect hex colors like `#FF0000`
