discard """
  action: "run"
  cmd: "nim $target --app:console --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

import std/[options, tempfiles, unittest]
import misc/custom_async
import theme, vfs
import ../../tools/convert_vscode_theme as themeConverter
include ../../tools/convert_vscode_theme

proc effectiveStyle(theme: JsonNode, target: string): JsonNode =
  result = newJObject()
  for rule in theme["tokenColors"]:
    var scopes: seq[string]
    if not rule.hasKey("scope"):
      continue
    if rule["scope"].kind == JString:
      scopes.add rule["scope"].getStr
    else:
      for scope in rule["scope"]:
        scopes.add scope.getStr
    if target in scopes:
      for key, value in rule["settings"]:
        result[key] = value

suite "VS Code theme conversion":
  test "import and include APIs produce every Nev palette key and token scope":
    let source = %*{"name": "Example", "type": "dark"}
    let converted = themeConverter.convertVsCodeTheme(source)
    require converted.error == ""
    let included = convertVsCodeTheme(source)
    check included.theme == converted.theme
    check converted.theme["format"].getStr == "nev"
    let reference = parseThemeJson(readFile(currentSourcePath().parentDir.parentDir.parentDir /
      "themes" / "nev.json"))
    let optionalLineNumberKeys = ["line-number.background", "line-number-text.foreground",
      "line-number-active-text.foreground"]
    check converted.theme["colors"].len == reference["colors"].len - optionalLineNumberKeys.len
    for key, value in reference["colors"]:
      if key notin optionalLineNumberKeys:
        check converted.theme["colors"].hasKey(key)
    for rule in reference["tokenColors"]:
      check converted.theme.effectiveStyle(rule["scope"].getStr).len > 0

  test "matching backgrounds adjust only the window, keeping views unchanged":
    for bg in ["#000", "#FFF", "#808080", "#19181E"]:
      for typ in ["light", "dark"]:
        let converted = convertVsCodeTheme(%*{
          "type": typ,
          "colors": {
            "editor.background": bg,
            "titleBar.activeBackground": bg,
            "sideBar.background": "#FFFFFF00"
          }
        })
        require converted.error == ""
        let palette = converted.theme["colors"]
        let window = colorChannels(palette["window.background"].getStr)
        let expected = colorChannels(bg)
        for name in ["panel", "panel-active", "panel2", "panel2-active"]:
          let view = colorChannels(palette[name & ".background"].getStr)
          check view == expected
          check abs(luminance(view) - luminance(window)) >= MinWindowContrast
          check view[3] == 255

  test "dimmed theme preserves the original editor and sidebar surfaces":
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#19181e",
      "sideBar.background": "#1e1d24",
      "titleBar.activeBackground": "#1e1d24",
      "activityBar.background": "#151419"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    check palette["window.background"].getStr == "#0F0E12FF"
    check palette["window-title-bar.background"].getStr == "#0F0E12FF"
    for name in ["panel", "panel-active"]:
      check palette[name & ".background"].getStr == "#19181EFF"
    for name in ["panel2", "panel2-active"]:
      check palette[name & ".background"].getStr == "#1E1D24FF"

  test "view panels use editor group and sidebar border colors":
    let converted = convertVsCodeTheme(%*{"colors": {
      "widget.border": "#111111", "editorGroup.border": "#22334480",
      "panel.border": "#445566", "sideBar.border": "#778899",
      "panelTitle.activeBorder": "#ABCDEF"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    for name in ["panel", "panel-active"]:
      check palette[name & ".border"].getStr == "#22334480"
    for name in ["panel2", "panel2-active"]:
      check palette[name & ".border"].getStr == "#778899FF"
    let fallback = convertVsCodeTheme(%*{"colors": {"panel.border": "#445566"}})
    require fallback.error == ""
    for name in ["panel", "panel-active", "panel2", "panel2-active"]:
      check fallback.theme["colors"][name & ".border"].getStr == "#445566FF"

  test "gruvbox uses readable accent and opaque header and status backgrounds":
    let path = currentSourcePath().parentDir.parentDir.parentDir / "themes" / "gruvbox-dark-hard.json"
    let converted = loadVsCodeTheme(path)
    require converted.error == ""
    let palette = converted.theme["colors"]
    let header = colorChannels(palette["header.background"].getStr)
    check palette["header.background"].getStr == "#3C3836FF"
    check header[3] == 255
    check abs(luminance(header) - luminance(colorChannels(palette["panel.background"].getStr))) >= MinHeaderContrast
    check palette["status-line.background"].getStr == "#1D2021FF"
    let accent = colorChannels(palette["accent.background"].getStr)
    for key in ["panel.background", "header.background", "menu.background",
        "menu-item-selected.background", "menu-item-hover.background"]:
      check contrast(accent, colorChannels(palette[key].getStr)) >= 4.5
    check converted.theme.effectiveStyle("text.literal")["foreground"].getStr == "#8ec07c"

  test "accent contrast respects readable colors and adjusts dark, light and transparent colors":
    for (background, candidate) in [("#202020", "#333333"), ("#eeeeee", "#dddddd"),
        ("#202020", "#FFFFFF20")]:
      let converted = convertVsCodeTheme(%*{"colors": {
        "editor.background": background, "textLink.foreground": candidate,
        "menu.background": background, "menu.selectionBackground": background
      }})
      require converted.error == ""
      let palette = converted.theme["colors"]
      let accent = colorChannels(palette["accent.background"].getStr)
      check accent[3] == 255
      for key in ["panel.background", "menu-item-selected.background"]:
        check contrast(accent, colorChannels(palette[key].getStr)) >= 4.5
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#202020", "textLink.foreground": "#ABCDEF",
      "focusBorder": "#303030"
    }})
    require converted.error == ""
    check converted.theme["colors"]["accent.background"].getStr == "#ABCDEFFF"

  test "status background is optional and composites transparency":
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#202020", "sideBarSectionHeader.background": "#00000000",
      "statusBar.background": "#FFFFFF80"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    check abs(luminance(colorChannels(palette["header.background"].getStr)) -
      luminance(colorChannels(palette["panel.background"].getStr))) >= MinHeaderContrast
    check palette["status-line.background"].getStr == "#909090FF"
    check not convertVsCodeTheme(%*{}).theme["colors"].hasKey("status-line.background")

  test "headers are distinct on light and dark views and preserve distinct source colors":
    for (background, header) in [("#101010", "#0000"), ("#eeeeee", "#eeeeee80"),
        ("#000000", "#000000"), ("#ffffff", "#ffffff")]:
      let converted = convertVsCodeTheme(%*{"colors": {
        "editor.background": background, "sideBarSectionHeader.background": header
      }})
      require converted.error == ""
      let palette = converted.theme["colors"]
      let surface = colorChannels(palette["header.background"].getStr)
      check surface[3] == 255
      check abs(luminance(surface) - luminance(colorChannels(palette["panel.background"].getStr))) >= MinHeaderContrast
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#202020", "sideBarSectionHeader.background": "#606060"
    }})
    require converted.error == ""
    check converted.theme["colors"]["header.background"].getStr == "#606060FF"

  test "indistinct headers use source surfaces or brighten dark themes":
    let source = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#202020", "sideBarSectionHeader.background": "#0000",
      "tab.activeBackground": "#38383880", "list.focusBackground": "#505050"
    }})
    require source.error == ""
    check source.theme["colors"]["header.background"].getStr == "#505050FF"
    for (typ, background) in [("dark", "#202020"), ("light", "#e0e0e0")]:
      let fallback = convertVsCodeTheme(%*{"type": typ, "colors": {
        "editor.background": background, "sideBarSectionHeader.background": "#0000"
      }})
      require fallback.error == ""
      let difference = luminance(colorChannels(fallback.theme["colors"]["header.background"].getStr)) -
        luminance(colorChannels(background))
      check (if typ == "dark": difference >= MinHeaderContrast else: difference <= -MinHeaderContrast)

  test "opaque text highlights become translucent with the same composited color":
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#19181e",
      "editor.selectionBackground": "#363347",
      "editor.findMatchBackground": "#FFFFFF",
      "editor.lineHighlightBackground": "#000000"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    for name in ["selection", "search-match", "matching-text",
        "diff-inserted-line", "diff-removed-text"]:
      check colorChannels(palette[name & ".background"].getStr)[3] < 255
    let selection = colorChannels(palette["selection.background"].getStr)
    check selection[3] == 128
    let bg = colorChannels("#19181e")
    let expected = colorChannels("#363347")
    for i in 0 .. 2:
      let composited = (selection[i] * selection[3] + bg[i] * (255 - selection[3])) div 255
      check abs(composited - expected[i]) <= 1

  test "cursor colors use VS Code cursor colors with editor fallbacks":
    let explicit = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#101820",
      "editor.foreground": "#E0E0E0",
      "editorCursor.foreground": "#ABCDEF",
      "editorCursor.background": "#123456",
      "editor.lineHighlightBackground": "#ABCDEF"
    }})
    require explicit.error == ""
    let palette = explicit.theme["colors"]
    check palette["cursor-text.foreground"].getStr == "#ABCDEFFF"
    check palette["text-cursor.background"].getStr == "#ABCDEFFF"
    check palette["cursor.background"].getStr == "#123456FF"
    let fallback = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#102030",
      "editor.foreground": "#CCDDEE"
    }})
    require fallback.error == ""
    check fallback.theme["colors"]["cursor-text.foreground"].getStr == "#CCDDEEFF"
    check fallback.theme["colors"]["cursor.background"].getStr == "#102030FF"

  test "line number and gutter colors preserve VS Code values when present":
    let converted = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#19181e",
      "editorLineNumber.foreground": "#726c7a80",
      "editorLineNumber.activeForeground": "#b0a99f",
      "editorGutter.background": "#1e1d24"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    check palette["line-number-text.foreground"].getStr == "#726C7A80"
    check palette["line-number-active-text.foreground"].getStr == "#B0A99FFF"
    check palette["line-number.background"].getStr == "#1E1D24FF"

    let fallback = convertVsCodeTheme(%*{"colors": {
      "editor.background": "#19181e",
      "editorLineNumber.foreground": nil
    }})
    require fallback.error == ""
    for key in ["line-number-text.foreground", "line-number-active-text.foreground",
        "line-number.background"]:
      check not fallback.theme["colors"].hasKey(key)

  test "popup selections remain distinct on dark and light surfaces":
    for bg in ["#1e1d24", "#12202b", "#EEEEEE"]:
      for selection in [bg, "#2e2c36", "#11223310"]:
        let converted = convertVsCodeTheme(%*{"colors": {
          "editor.background": bg,
          "menu.background": bg,
          "menu.selectionBackground": selection
        }})
        require converted.error == ""
        let palette = converted.theme["colors"]
        let menu = colorChannels(palette["menu.background"].getStr)
        let selected = colorChannels(palette["menu-item-selected.background"].getStr)
        let hover = colorChannels(palette["menu-item-hover.background"].getStr)
        check abs(luminance(selected) - luminance(menu)) >= 24
        check abs(luminance(hover) - luminance(menu)) < abs(luminance(selected) - luminance(menu))
        check selected[3] == 255
        check palette["menu-item.background"].getStr == TRANSPARENT

  test "distinct completion selection colors and foregrounds are preserved":
    let converted = convertVsCodeTheme(%*{"colors": {
      "editorSuggestWidget.background": "#202020",
      "editorSuggestWidget.selectedBackground": "#405060",
      "editorSuggestWidget.selectedForeground": "#FEFEFE"
    }})
    require converted.error == ""
    let palette = converted.theme["colors"]
    check palette["menu-item-selected.background"].getStr == "#405060FF"
    check palette["menu-item-selected-text.foreground"].getStr == "#FEFEFEFF"

  test "UI mapping preserves alpha, terminal colors and rainbow termination":
    let converted = convertVsCodeTheme(%*{
      "colors": {
        "editor.background": "#123",
        "editor.selectionBackground": "#abcd",
        "terminal.ansiBrightCyan": "#12345678",
        "editorBracketHighlight.foreground1": "#456"
      },
      "tokenColors": [{"scope": "string", "settings": {"foreground": "#abcd"}}]
    })
    require converted.error == ""
    let palette = converted.theme["colors"]
    check palette["selection.background"].getStr == "#AABBCCDD"
    check palette["terminal-ansi-bright-cyan-text.foreground"].getStr == "#12345678"
    check palette["rainbow0-text.foreground"].getStr == "#445566FF"
    check palette["rainbow6-text.foreground"].getStr == TRANSPARENT
    check palette["default.background"].getStr == TRANSPARENT
    check converted.theme.effectiveStyle("string")["foreground"].getStr == "#AABBCCDD"
    check convertVsCodeTheme(%*{"colors": {"editor.background": "#FFFFFF"}}).theme["type"].getStr == "light"

  test "TextMate aliases inherit by specificity, not rule ordering":
    let source = %*{"tokenColors": [
      {"settings": {"foreground": "#111111"}},
      {"scope": "entity.name.function", "settings": {"fontStyle": "bold"}},
      {"scope": "entity", "settings": {"foreground": "#223344"}},
      {"scope": "entity.name.function, support.function", "settings": {"foreground": "#445566"}},
      {"scope": ["markup.bold"], "settings": {"fontStyle": "bold"}},
      {"scope": "comment.block.documentation", "settings": {"foreground": "#112233"}},
      {"scope": "comment", "settings": {"foreground": "#334455"}}
    ]}
    let converted = convertVsCodeTheme(source)
    require converted.error == ""
    check converted.theme.effectiveStyle("function")["foreground"].getStr == "#445566"
    check converted.theme.effectiveStyle("function")["fontStyle"].getStr == "bold"
    check converted.theme.effectiveStyle("text.strong")["fontStyle"].getStr == "bold"
    check converted.theme.effectiveStyle("comment.documentation")["foreground"].getStr == "#112233"
    check converted.theme.effectiveStyle("header1")["fontScale"].getFloat == 2.0
    check source["tokenColors"][1]["settings"].len == 1

  test "semantic colors and font flags override mapped TextMate settings":
    let source = %*{
      "tokenColors": [
        {"scope": "entity.name.function", "settings": {"foreground": "#112233", "fontStyle": "bold,italic"}}
      ],
      "semanticTokenColors": {
        "function": {"foreground": "#445566", "bold": false, "underline": true},
        "method": "#778899"
      }
    }
    let converted = convertVsCodeTheme(source)
    require converted.error == ""
    let style = converted.theme.effectiveStyle("function")
    check style["foreground"].getStr == "#445566"
    check style["fontStyle"].getStr == "italic underline"
    check converted.theme.effectiveStyle("method")["foreground"].getStr == "#778899"
    source["semanticHighlighting"] = %false
    check convertVsCodeTheme(source).theme.effectiveStyle("function")["foreground"].getStr == "#112233"

  test "Nev loads converted colors, short RGBA tokens, fonts and heading scales":
    let converted = convertVsCodeTheme(%*{
      "tokenColors": [
        {"scope": "entity.name.function", "settings": {"foreground": "#ABCD", "fontStyle": "bold italic"}}
      ]
    })
    require converted.error == ""
    let loaded = converted.theme.jsonToTheme()
    let tint = loaded.tokenColor("function")
    check abs(tint.r - 170.0 / 255.0) < 0.001
    check abs(tint.a - 221.0 / 255.0) < 0.001
    check loaded.tokenFontStyle("function") == {Bold, Italic}
    check loaded.tokenFontScale("header1") == 2.0
    check loaded.color("window.background") != loaded.color("panel.background")

  test "runtime converts unmarked VS Code themes, including colliding color keys":
    let source = %*{
      "name": "Original",
      "colors": {"editor.background": "#19181E", "panel.background": "#556677"},
      "tokenColors": [
        {"scope": "entity.name.function", "settings": {"foreground": "#ABCDEF"}}
      ]
    }
    let loaded = loadFromString($source, "original.nev.json")
    require loaded.isSome
    let expected = convertVsCodeTheme(source)
    require expected.error == ""
    let parsed = expected.theme.jsonToTheme()
    check loaded.get.colors == parsed.colors
    check loaded.get.tokenColors == parsed.tokenColors
    check loaded.get.path == "original.nev.json"
    check loaded.get.name == "Original"
    let unnamed = loadFromString("""{"colors":{"editor.background":"#19181E"}}""", "unnamed.json")
    require unnamed.isSome
    check unnamed.get.name == "unnamed.json"

  test "marked native themes bypass conversion without losing custom styles":
    let native = %*{
      "format": "nev",
      "name": "Native",
      "colorSpaceName": "sRGB",
      "colors": {
        "panel.background": "#123456",
        "editor.background": "#ABCDEF",
        "custom.foreground": {"r": 0.1, "g": 0.2, "b": 0.3}
      },
      "tokenColors": [{"scope": "header1", "settings": {"fontScale": 3.0}}]
    }
    let converted = convertVsCodeTheme(native)
    require converted.error == ""
    check converted.theme == native
    let loaded = loadFromString($native)
    require loaded.isSome
    let expected = native.jsonToTheme()
    check loaded.get.colors == expected.colors
    check loaded.get.tokenColors == expected.tokenColors
    check loaded.get.colorSpace == "sRGB"
    let once = convertVsCodeTheme(%*{"colors": {"editor.background": "#19181E"}})
    check convertVsCodeTheme(once.theme).theme == once.theme

  test "runtime resolves JSONC includes through mounted VFS paths without writing":
    let root = newVFS()
    root.mount("app://", newVFSInMemory())
    let parent = """{
      // inherited colors and syntax
      "colors": {"editor.background": "#19181E", "editor.foreground": "#ABCDEF",},
      "tokenColors": [{"scope": "entity.name.function", "settings": {"foreground": "#123456"}}]
    }"""
    let child = """{
      "include": "../base.json",
      "name": "Mounted",
      "colors": {"editor.background": "#202020"},
      "semanticTokenColors": {"function": "#445566"},
    }"""
    waitFor root.write("app://themes/base.json", parent)
    waitFor root.write("app://themes/nested/child.json", child)
    let loaded = waitFor root.loadFromFile("app://themes/nested/child.json")
    require loaded.isSome
    check loaded.get.name == "Mounted"
    check loaded.get.path == "app://themes/nested/child.json"
    let expected = convertVsCodeTheme(%*{
      "name": "Mounted",
      "colors": {"editor.background": "#202020", "editor.foreground": "#ABCDEF"},
      "tokenColors": [{"scope": "entity.name.function", "settings": {"foreground": "#123456"}}],
      "semanticTokenColors": {"function": "#445566"}
    })
    check loaded.get.colors == expected.theme.jsonToTheme().colors
    check loaded.get.tokenColors == expected.theme.jsonToTheme().tokenColors
    check waitFor(root.read("app://themes/nested/child.json")) == child
    check waitFor(root.read("app://themes/base.json")) == parent
    check loadFromString(child).isNone

  test "runtime rejects failed includes and accepts marked themes via VFS":
    let root = newVFS()
    root.mount("app://", newVFSInMemory())
    check waitFor(root.loadFromFile("app://missing.json")).isNone
    for text in [
      """{"include":"missing.json"}""",
      """{"include":"nested/../source.json"}""",
      """{"colors":{"editor.background":"invalid"}}"""
    ]:
      waitFor root.write("app://source.json", text)
      check waitFor(root.loadFromFile("app://source.json")).isNone
    let native = %*{"format": "nev", "colors": {"panel.background": "#123456"}}
    waitFor root.write("app://source.json", $native)
    let loaded = waitFor root.loadFromFile("app://source.json")
    require loaded.isSome
    check loaded.get.colors == native.jsonToTheme().colors

  test "invalid input returns explicit errors":
    for source in [
      %*[],
      %*{"colors": []},
      %*{"colors": {"editor.background": "red"}},
      %*{"colors": {"editor.background": 42}},
      %*{"tokenColors": "external.tmTheme"},
      %*{"tokenColors": [{"scope": 42, "settings": {}}]},
      %*{"semanticTokenColors": {"function": {"bold": "yes"}}},
      %*{"include": "./parent.json"}
    ]:
      let converted = convertVsCodeTheme(source)
      check converted.error.len > 0
      check converted.theme == nil

  test "JSONC includes merge palettes and token rules and save to a new name":
    let dir = createTempDir("nev-theme-", "")
    let parent = dir / "parent.json"
    let child = dir / "child.json"
    let destination = dir / "child.nev.json"
    try:
      writeFile(parent, """{
        // inherited palette
        "colors": {"editor.foreground": "#ABCDEF", "editor.background": "#121212",},
        "tokenColors": [{"scope": "comment", "settings": {"foreground": "#111111"}}],
        "semanticTokenColors": {"function": "#123456"}
      }""")
      let original = "\xEF\xBB\xBF" & """{
        "include": "parent.json", /* relative path */
        "name": "https://example.test/a/*b*/\"quoted\"",
        "colors": {"editor.background": "#232323"},
        "tokenColors": [{"scope": "comment", "settings": {"foreground": "#222222"}},],
      }"""
      writeFile(child, original)
      let converted = convertThemeFile(child)
      require converted.error == ""
      check converted.path == destination
      check readFile(child) == original
      let saved = parseFile(destination)
      check saved["name"].getStr == "https://example.test/a/*b*/\"quoted\""
      check saved["colors"]["default-text.foreground"].getStr == "#ABCDEFFF"
      check saved.effectiveStyle("comment")["foreground"].getStr == "#222222"
      check saved.effectiveStyle("function")["foreground"].getStr == "#123456"
      check convertThemeFile(child, child).error.len > 0
      check convertThemeFile(child, dir / "missing" / "out.json").error.len > 0
    finally:
      for path in [destination, child, parent]:
        if fileExists(path):
          removeFile(path)
      removeDir(dir)

  test "malformed JSON, missing files and include cycles do not create output":
    let dir = createTempDir("nev-theme-errors-", "")
    let source = dir / "source.json"
    try:
      check loadVsCodeTheme(source).error.len > 0
      for contents in ["{", "{/* unterminated", """{"include":"source.json"}""",
          """{"include":"missing.json"}"""]:
        writeFile(source, contents)
        let converted = convertThemeFile(source)
        check converted.error.len > 0
        check converted.theme == nil
        check not fileExists(dir / "source.nev.json")
    finally:
      if fileExists(source):
        removeFile(source)
      removeDir(dir)
