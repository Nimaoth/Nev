## Standalone, standard-library-only VS Code theme converter.
## Import or include this file to use the API without running the CLI.
## Build: nim c --app:console convert_vscode_theme.nim
## Run: convert_vscode_theme example.json (writes example.nev.json).
## API failures return a nonempty ThemeConversion.error and a nil theme.
import std/[compilesettings, json, math, os, strutils, tables]

{.push gcsafe.}

type ThemeConversion* = object
  ## On failure, error is nonempty and theme is nil.
  theme*: JsonNode
  path*: string
  error*: string

proc isNevTheme*(source: JsonNode): bool {.raises: [].} =
  source != nil and source.kind == JObject and source{"format"}.getStr == "nev"

const
  TRANSPARENT = "#00000000"
  WIDGETS = """
default window window-title-bar button button-hover checkbox checkbox-hover checkbox-mark
slider slider-track slider-track-hover slider-fill slider-handle scrollbar scrollbar-handle
scrollbar-handle-hover window-content window-resize-handle tab-bar-header tab-bar-item
tab-bar-item-active tab-bar-content text-field text-field-focused text-field-hint text-cursor
menu menu-item menu-item-hover menu-item-selected window-title-bar-collapse-hover menu-bar panel panel-active
panel2 panel2-active stage card header header-active row row-alt tooltip accent cursor
selection search-match matching-text context diff-inserted-line diff-removed-line
diff-changed-line diff-inserted-text diff-removed-text diff-changed-text
"""
  TEXTS = """
default small large extra-large button menu-item-hover menu-item-selected menu-item label window
window-title-bar window-content button-hover checkbox checkbox-hover checkbox-mark
slider tab-bar-header tab-bar-item tab-bar-item-active tab-bar-content text-field
text-field-focused text-field-hint heading muted header cursor error warning info hint
context signature-active-param signature-active signature-inactive-param signature-inactive
"""
  # Nev scopes | TextMate scopes, in fallback order | optional semantic token.
  TOKEN_MAPPINGS = """
attribute | entity.other.attribute-name
boolean constant constant.builtin | constant.language constant.numeric
character | string constant.character
character.special escape string.escape text.escape | constant.character.escape
charset | constant.other.character-class.regexp string.regexp
comment trace | comment | comment
comment.documentation | comment.block.documentation comment | comment
conditional repeat include keyword.conditional keyword.debug keyword.exception keyword.function keyword.repeat keyword.return | keyword.control keyword | keyword
constant.character | constant.character constant.numeric
constant.macro function.macro | entity.name.function.macro meta.preprocessor | macro
constructor | entity.name.type entity.name.class | class
delimiter punctuation.bracket punctuation.special | punctuation meta.brace
embedded none | variable | variable
exception | keyword.control keyword | keyword
float number number.float | constant.numeric | number
function function.builtin function.call function.special | entity.name.function support.function | function
function.method function.method.builtin method method.call | entity.name.function.method entity.name.function | method
import keyword.import keyword.directive | keyword.control.import keyword.control.directive keyword | keyword
keyword | keyword | keyword
keyword.operator operator | keyword.operator | operator
label | entity.name.label comment | label
module namespace | entity.name.namespace entity.name.type | namespace
parameter variable.parameter | variable.parameter | parameter
property property.definition variable.member string.special.key | variable.other.property support.type.property-name | property
punctuation.delimiter | punctuation.separator punctuation
storageclass | storage.modifier storage keyword | modifier
string | string | string
string.regex string.regexp string.special.regex | string.regexp | regexp
string.special | string
string.special.symbol | constant.other.symbol constant.language
tag tag.builtin | entity.name.tag
tag.error error | invalid.illegal invalid
type type.builtin type.definition | entity.name.type support.type | type
type.qualifier | storage.modifier storage.type | modifier
variable | variable.other variable | variable
variable.builtin | variable.language variable | variable
tab indentGuide | punctuation
text.literal | markup.inline.raw string
text.strong | markup.bold
text.emphasis | markup.italic
text.strikethrough | markup.strikethrough invalid.deprecated
text.uri text.reference | markup.underline.link string.other.link
text.large text.larger text.small text.smaller | variable | variable
"""

proc colorChannels(value: string): array[4, int] =
  if value.len notin {4, 5, 7, 9} or value[0] != '#':
    raise newException(ValueError, "Invalid theme color: " & value)
  for c in value[1 .. ^1]:
    if c notin HexDigits:
      raise newException(ValueError, "Invalid theme color: " & value)
  result[3] = 255
  if value.len in {4, 5}:
    for i in 0 ..< value.len - 1:
      result[i] = parseHexInt($value[i + 1]) * 17
  else:
    for i in 0 ..< (value.len - 1) div 2:
      result[i] = parseHexInt(value[1 + i * 2 .. 2 + i * 2])

proc hexColor(channels: array[4, int]): string =
  result = "#"
  for channel in channels:
    result.add channel.toHex(2)

proc opaqueOver(foreground, background: string): string =
  var fg = colorChannels(foreground)
  let bg = colorChannels(background)
  for i in 0 .. 2:
    fg[i] = (fg[i] * fg[3] + bg[i] * (255 - fg[3]) + 127) div 255
  fg[3] = 255
  hexColor(fg)

proc shifted(value: string, light: bool, amount = 0.08): string =
  var channels = colorChannels(value)
  for i in 0 .. 2:
    let target = if light: 0 else: 255
    channels[i] = round(channels[i].float * (1 - amount) + target.float * amount).int
  channels[3] = 255
  hexColor(channels)

proc translucentOver(value, background: string): string =
  ## Converts an opaque highlight to a translucent color that composites to the
  ## same color over `background`, so stacked text highlights stay visible.
  let color = colorChannels(value)
  if color[3] < 255:
    return hexColor(color)
  let bg = colorChannels(background)
  for alpha in countup(128, 255, 8):
    var channels = color
    var valid = true
    for i in 0 .. 2:
      channels[i] = int(round(bg[i].float + (color[i] - bg[i]).float * 255 / alpha.float))
      valid = valid and channels[i] in 0 .. 255
    channels[3] = alpha
    if valid:
      return hexColor(channels)
  var channels = color
  for i in 0 .. 2:
    channels[i] = clamp(int(round(bg[i].float + (color[i] - bg[i]).float * 255 / 224)), 0, 255)
  channels[3] = 224
  hexColor(channels)

const
  MinWindowContrast = 10.0
  MinHeaderContrast = 16.0

proc luminance(channels: array[4, int]): float =
  0.2126 * channels[0].float + 0.7152 * channels[1].float + 0.0722 * channels[2].float

proc windowBackground(value, view, secondary: string,
    minimumContrast = MinWindowContrast, direction = 0): string =
  ## Keeps a distinct surface color, otherwise moves it away from the view.
  let start = colorChannels(opaqueOver(value, view))
  let viewLuminance = luminance(colorChannels(view))
  let directions =
    if direction > 0: [false, true]
    elif direction < 0: [true, false]
    elif luminance(start) > viewLuminance: [false, true]
    else: [true, false]
  for darker in directions:
    let target = if darker: 0 else: 255
    for step in 0 .. 100:
      var channels = start
      for i in 0 .. 2:
        channels[i] = round(start[i].float + (target - start[i]).float * step.float / 100).int
      result = hexColor(channels)
      if abs(luminance(channels) - viewLuminance) >= minimumContrast and
          result != view and result != secondary:
        return
  raise newException(ValueError, "Unable to distinguish window and view backgrounds")

proc sourceColor(colors: JsonNode, keys: string, fallback: string): string =
  for key in keys.splitWhitespace:
    if colors.hasKey(key) and colors[key].kind != JNull:
      return hexColor(colorChannels(colors[key].getStr))
  hexColor(colorChannels(fallback))

proc headerBackground(colors: JsonNode, view, secondary: string, light: bool): string =
  let source = opaqueOver(sourceColor(colors, "sideBarSectionHeader.background", secondary), secondary)
  let viewLuminance = luminance(colorChannels(view))
  if abs(luminance(colorChannels(source)) - viewLuminance) >= MinHeaderContrast and source != secondary:
    return source
  for key in ["tab.activeBackground", "list.focusBackground", "editorWidget.background", "list.hoverBackground"]:
    if colors.hasKey(key) and colors[key].kind != JNull:
      let candidate = opaqueOver(sourceColor(colors, key, view), view)
      let difference = luminance(colorChannels(candidate)) - viewLuminance
      if candidate != secondary and (if light: difference <= -MinHeaderContrast
          else: difference >= MinHeaderContrast):
        return candidate
  windowBackground(source, view, secondary, MinHeaderContrast, if light: -1 else: 1)

proc popupSelectionBackground(value, background: string, light: bool): string =
  let start = colorChannels(opaqueOver(value, background))
  let backgroundLuminance = luminance(colorChannels(background))
  for darker in [light, not light]:
    let target = if darker: 0 else: 255
    for step in 0 .. 100:
      var channels = start
      for i in 0 .. 2:
        channels[i] = round(start[i].float + (target - start[i]).float * step.float / 100).int
      if abs(luminance(channels) - backgroundLuminance) >= 24:
        return hexColor(channels)
  raise newException(ValueError, "Unable to distinguish popup selection background")

proc contrast(foreground, background: array[4, int]): float =
  proc relativeLuminance(color: array[4, int]): float =
    for i, weight in [0.2126, 0.7152, 0.0722]:
      let channel = color[i].float / 255
      result += weight * (if channel <= 0.04045: channel / 12.92
        else: pow((channel + 0.055) / 1.055, 2.4))
  let a = relativeLuminance(foreground)
  let b = relativeLuminance(background)
  (max(a, b) + 0.05) / (min(a, b) + 0.05)

proc readableAccent(value: string, backgrounds: openArray[string]): string =
  let start = colorChannels(opaqueOver(value, backgrounds[0]))
  var best = start
  var bestContrast = 0.0
  for step in 0 .. 100:
    for target in [0, 255]:
      var candidate = start
      for i in 0 .. 2:
        candidate[i] = round(start[i].float + (target - start[i]).float * step.float / 100).int
      var minimum = Inf
      for background in backgrounds:
        minimum = min(minimum, contrast(candidate, colorChannels(background)))
      if minimum >= 4.5:
        return hexColor(candidate)
      if minimum > bestContrast:
        bestContrast = minimum
        best = candidate
  hexColor(best)

proc convertPalette(source: JsonNode, light: bool): JsonNode =
  let sourceColors = source{"colors"}
  let colors = if sourceColors == nil: newJObject() else: sourceColors
  let base = if light: "#FFFFFF" else: "#1E1E1E"
  let bg = opaqueOver(sourceColor(colors, "editor.background", base), base)
  let fg = sourceColor(colors, "editor.foreground foreground", if light: "#202020" else: "#D4D4D4")
  let view = bg
  let secondary = opaqueOver(sourceColor(colors, "sideBar.background panel.background", view), view)
  let window = windowBackground(sourceColor(colors,
    "activityBar.background titleBar.activeBackground sideBar.background", bg), view, secondary)
  let border = sourceColor(colors, "widget.border editorGroup.border contrastBorder", shifted(window, light, 0.16))
  let muted = sourceColor(colors, "descriptionForeground disabledForeground", fg)
  let input = sourceColor(colors, "input.background", view)
  let hover = sourceColor(colors, "list.hoverBackground toolbar.hoverBackground", shifted(view, light))
  let selected = sourceColor(colors, "list.activeSelectionBackground editor.selectionBackground", shifted(view, light, 0.16))
  let menu = opaqueOver(sourceColor(colors, "menu.background editorSuggestWidget.background", secondary), view)
  let menuHover = opaqueOver(sourceColor(colors, "list.hoverBackground", shifted(view, light, 0.05)), view)
  let menuSelected = popupSelectionBackground(sourceColor(colors,
    "menu.selectionBackground editorSuggestWidget.selectedBackground list.focusBackground", selected), menu, light)
  let header = headerBackground(colors, view, secondary, light)
  let accent = readableAccent(sourceColor(colors, "textLink.foreground list.highlightForeground focusBorder",
    if light: "#0066BB" else: "#569CD6"), [view, header, menu, menuSelected, menuHover,
    opaqueOver(sourceColor(colors, "list.inactiveSelectionBackground", secondary), view)])
  result = newJObject()
  let output = result
  proc set(keys, value: string) =
    for key in keys.splitWhitespace:
      output[key] = %value
  proc widget(names, background: string, outline = TRANSPARENT) =
    for name in names.splitWhitespace:
      set(name & ".background", background)
      set(name & ".border", outline)
  proc text(names, value: string) =
    for name in names.splitWhitespace:
      set(name & "-text.foreground", value)
  for name in WIDGETS.splitWhitespace:
    widget(name, TRANSPARENT)
  for name in TEXTS.splitWhitespace:
    text(name, fg)
  set("default-mono.foreground", sourceColor(colors, "terminal.foreground", fg))
  widget("window", window, border)
  # The main area around views is drawn with the title-bar style.
  widget("window-title-bar", window, sourceColor(colors, "titleBar.border", border))
  widget("window-content stage", window, border)
  widget("panel panel-active", view,
    sourceColor(colors, "editorGroup.border panel.border", border))
  for (sourceKey, targetKey) in [
      ("editorGutter.background", "line-number.background"),
      ("editorLineNumber.foreground", "line-number-text.foreground"),
      ("editorLineNumber.activeForeground", "line-number-active-text.foreground")]:
    if colors.hasKey(sourceKey) and colors[sourceKey].kind != JNull:
      set(targetKey, sourceColor(colors, sourceKey, fg))
  set("whitespace.foreground", shifted(view, light, 0.07))
  widget("panel2 panel2-active", secondary,
    sourceColor(colors, "sideBar.border panel.border", border))
  widget("card", sourceColor(colors, "editorWidget.background", secondary), border)
  widget("button", TRANSPARENT, TRANSPARENT)
  widget("button-hover", shifted(view, light, 0.22), TRANSPARENT)
  let checkbox = sourceColor(colors, "settings.checkboxBackground", input)
  let checkboxBackground = if opaqueOver(checkbox, view) == view: shifted(view, false, 0.08) else: checkbox
  widget("checkbox", checkboxBackground, border)
  widget("checkbox-hover", checkboxBackground, accent)
  widget("checkbox-mark slider-fill slider-handle accent", accent)
  widget("slider-track", input, border)
  widget("slider-track-hover", hover, border)
  widget("scrollbar", sourceColor(colors, "editor.background", view))
  widget("scrollbar-handle", sourceColor(colors, "scrollbarSlider.background", border))
  widget("scrollbar-handle-hover", sourceColor(colors, "scrollbarSlider.hoverBackground scrollbarSlider.activeBackground", hover))
  widget("window-resize-handle", sourceColor(colors, "sash.hoverBorder", border))
  widget("tab-bar-header", sourceColor(colors, "editorGroupHeader.tabsBackground", window), border)
  widget("tab-bar-item", sourceColor(colors, "tab.inactiveBackground", secondary), sourceColor(colors, "tab.border", border))
  widget("tab-bar-item-active", sourceColor(colors, "tab.activeBackground", view),
    sourceColor(colors, "tab.activeBorderTop tab.activeBorder", accent))
  widget("tab-bar-content", view, border)
  widget("text-field", input, sourceColor(colors, "input.border", border))
  widget("text-field-focused", input, accent)
  widget("text-cursor", sourceColor(colors, "editorCursor.foreground", fg))
  widget("menu", menu,
    sourceColor(colors, "menu.border editorSuggestWidget.border", border))
  widget("menu-item-hover", menuHover)
  widget("menu-item-selected", menuSelected)
  widget("window-title-bar-collapse-hover", hover)
  widget("menu-bar", window, border)
  widget("header", header, border)
  if colors.hasKey("statusBar.background") and colors["statusBar.background"].kind != JNull:
    set("status-line.background", opaqueOver(sourceColor(colors, "statusBar.background", secondary), secondary))
  widget("header-active", sourceColor(colors, "tab.activeBackground", view), border)
  widget("row", view)
  widget("row-alt", sourceColor(colors, "list.inactiveSelectionBackground", secondary))
  widget("tooltip context", sourceColor(colors, "editorHoverWidget.background", secondary),
    sourceColor(colors, "editorHoverWidget.border", border))
  proc highlight(name, background: string, outline = TRANSPARENT) =
    widget(name, translucentOver(background, view), outline)
  widget("cursor", sourceColor(colors, "editorCursor.background", view),
    sourceColor(colors, "editor.lineHighlightBorder", TRANSPARENT))
  highlight("selection", sourceColor(colors, "editor.selectionBackground selection.background", selected))
  highlight("search-match", sourceColor(colors, "editor.findMatchBackground", selected),
    sourceColor(colors, "editor.findMatchBorder", TRANSPARENT))
  highlight("matching-text", sourceColor(colors, "editor.wordHighlightBackground editor.selectionHighlightBackground", selected),
    sourceColor(colors, "editor.wordHighlightBorder", TRANSPARENT))
  for kind in ["inserted", "removed", "changed"]:
    let status = case kind
      of "inserted": "added"
      of "removed": "deleted"
      else: "modified"
    let tint = sourceColor(colors, "editorGutter." & status & "Background", accent)
    for area in ["line", "text"]:
      let key = "diffEditor." & kind & area.capitalizeAscii & "Background"
      highlight("diff-" & kind & "-" & area, sourceColor(colors, key, tint[0 .. 6] & "33"))
  text("small muted signature-inactive signature-inactive-param", muted)
  text("cursor", sourceColor(colors, "editorCursor.foreground", fg))
  text("button button-hover", fg)
  text("menu-item", sourceColor(colors, "menu.foreground editorSuggestWidget.foreground", fg))
  text("menu-item-hover", fg)
  text("menu-item-selected", sourceColor(colors,
    "menu.selectionForeground editorSuggestWidget.selectedForeground list.focusForeground list.activeSelectionForeground", fg))
  text("window-title-bar", sourceColor(colors, "titleBar.activeForeground", fg))
  text("tab-bar-item", sourceColor(colors, "tab.inactiveForeground", muted))
  text("tab-bar-item-active", sourceColor(colors, "tab.activeForeground", fg))
  text("text-field text-field-focused", sourceColor(colors, "input.foreground", fg))
  text("text-field-hint", sourceColor(colors, "input.placeholderForeground", muted))
  text("heading header", sourceColor(colors, "settings.headerForeground panelTitle.activeForeground", accent))
  text("context", sourceColor(colors, "editorHoverWidget.foreground", fg))
  for kind in ["error", "warning", "info", "hint"]:
    let fallback = case kind
      of "error": "#E25737"
      of "warning": "#D6A01D"
      of "hint": "#69A794"
      else: accent
    text(kind, sourceColor(colors, "editor" & kind.capitalizeAscii & ".foreground", fallback))
  for i in 0 .. 9:
    text("rainbow" & $i, if i < 6:
      sourceColor(colors, "editorBracketHighlight.foreground" & $(i + 1), accent)
    else: TRANSPARENT)
  for name in ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]:
    text("terminal-ansi-" & name, sourceColor(colors, "terminal.ansi" & name.capitalizeAscii, fg))
    text("terminal-ansi-bright-" & name, sourceColor(colors, "terminal.ansiBright" & name.capitalizeAscii, fg))

proc validateSource(source: JsonNode) =
  if source == nil or source.kind != JObject:
    raise newException(ValueError, "Theme must be a JSON object")
  for key in ["name", "type", "include"]:
    if source.hasKey(key) and source[key].kind != JString:
      raise newException(ValueError, key & " must be a string")
  if source.hasKey("semanticHighlighting") and source["semanticHighlighting"].kind != JBool:
    raise newException(ValueError, "semanticHighlighting must be a boolean")
  for key in ["colors", "semanticTokenColors"]:
    if source.hasKey(key) and source[key].kind != JObject:
      raise newException(ValueError, key & " must be an object")
  if source.hasKey("colors"):
    for key, value in source["colors"]:
      if value.kind == JNull:
        continue
      if value.kind != JString:
        raise newException(ValueError, "Color " & key & " must be a hex string")
      discard colorChannels(value.getStr)
  if source.hasKey("tokenColors"):
    if source["tokenColors"].kind != JArray:
      raise newException(ValueError, "tokenColors must be an array (external token files are not supported)")
    for rule in source["tokenColors"]:
      if rule.kind != JObject or rule{"settings"} == nil or rule["settings"].kind != JObject:
        raise newException(ValueError, "Each token rule must have a settings object")
      if rule.hasKey("scope"):
        if rule["scope"].kind == JArray:
          for scope in rule["scope"]:
            if scope.kind != JString:
              raise newException(ValueError, "Token scopes must be strings")
        elif rule["scope"].kind != JString:
          raise newException(ValueError, "Token scope must be a string or array")
      for key in ["foreground", "background"]:
        if rule["settings"].hasKey(key):
          discard colorChannels(rule["settings"][key].getStr)
      if rule["settings"].hasKey("fontStyle") and rule["settings"]["fontStyle"].kind != JString:
        raise newException(ValueError, "fontStyle must be a string")
  if source.hasKey("semanticTokenColors"):
    for key, value in source["semanticTokenColors"]:
      if value.kind == JString:
        discard colorChannels(value.getStr)
      elif value.kind == JObject:
        if value.hasKey("foreground"):
          discard colorChannels(value["foreground"].getStr)
        for flag in ["bold", "italic", "underline", "strikethrough"]:
          if value.hasKey(flag) and value[flag].kind != JBool:
            raise newException(ValueError, "Semantic " & flag & " must be a boolean")
      elif value.kind != JBool:
        raise newException(ValueError, "Invalid semantic token rule: " & key)

proc tokenSettings(source: JsonNode, scopes: string, fallback: string): JsonNode =
  result = %*{"foreground": fallback}
  if not source.hasKey("tokenColors"):
    return
  for target in scopes.splitWhitespace:
    var best = -2
    var scores = initTable[string, int]()
    var settings = %*{"foreground": fallback}
    for rule in source["tokenColors"]:
      var selectors: seq[string]
      if not rule.hasKey("scope"):
        selectors.add ""
      elif rule["scope"].kind == JString:
        selectors.add rule["scope"].getStr
      else:
        for scope in rule["scope"]:
          selectors.add scope.getStr
      for group in selectors:
        for item in group.split(','):
          let selector = item.strip
          if selector == "" or target == selector or target.startsWith(selector & "."):
            let score = selector.len
            best = max(best, score)
            for key, value in rule["settings"]:
              if score >= scores.getOrDefault(key, -1):
                settings[key] = value.copy
                scores[key] = score
    if best > 0:
      return settings
    if best == 0:
      result = settings

proc applySemantic(settings: JsonNode, semantic: JsonNode) =
  if semantic.kind == JString:
    settings["foreground"] = semantic.copy
  elif semantic.kind == JObject:
    if semantic.hasKey("foreground"):
      settings["foreground"] = semantic["foreground"].copy
    var styles = settings{"fontStyle"}.getStr.replace(",", " ").splitWhitespace
    for name in ["bold", "italic", "underline"]:
      if semantic.hasKey(name):
        let index = styles.find(name)
        if semantic[name].getBool and index < 0:
          styles.add name
        elif not semantic[name].getBool and index >= 0:
          styles.delete(index)
    settings["fontStyle"] = %styles.join(" ")

proc convertTokens(source, palette: JsonNode): JsonNode =
  result = newJArray()
  if source.hasKey("tokenColors"):
    # Keep TextMate rules for consumers which use those scopes directly.
    result = source["tokenColors"].copy
  let fg = palette["default-text.foreground"].getStr
  for line in TOKEN_MAPPINGS.strip.splitLines:
    let parts = line.split('|')
    let targets = parts[0].splitWhitespace
    let settings = tokenSettings(source, parts[1].strip, fg)
    if parts.len > 2 and source{"semanticHighlighting"} != %false:
      let key = parts[2].strip
      if source{"semanticTokenColors", key} != nil:
        applySemantic(settings, source["semanticTokenColors"][key])
    for target in targets:
      result.add %*{"scope": target, "settings": settings.copy}
  for i, scale in [2.0, 1.7, 1.5, 1.3, 1.2, 1.1]:
    let settings = tokenSettings(source, "markup.heading entity.name.section", fg)
    settings["fontScale"] = %scale
    result.add %*{"scope": "header" & $(i + 1), "settings": settings}
  for name in ["error", "warning", "info", "information", "hint", "debug"]:
    let key = if name == "information": "info" elif name == "debug": "hint" else: name
    result.add %*{"scope": name, "settings": {"foreground": palette[key & "-text.foreground"]}}
  for (name, scale) in [("text.large", 1.2), ("text.larger", 1.5), ("text.small", 0.9), ("text.smaller", 0.8)]:
    result.add %*{"scope": name, "settings": {"fontScale": scale}}
  for rule in result:
    for key in ["foreground", "background"]:
      if rule["settings"].hasKey(key):
        let value = rule["settings"][key].getStr
        if value.len in {4, 5}:
          rule["settings"][key] = %hexColor(colorChannels(value))

proc convertVsCodeTheme*(source: JsonNode): ThemeConversion {.raises: [].} =
  ## Convert an already-resolved VS Code theme; marked Nev themes pass through.
  try:
    if source.isNevTheme:
      return ThemeConversion(theme: source.copy)
    validateSource(source)
    if source.hasKey("include"):
      raise newException(ValueError, "Use loadVsCodeTheme to resolve theme includes")
    let background = source{"colors", "editor.background"}
    let channels = colorChannels(if background == nil or background.kind == JNull:
      "#1E1E1E" else: background.getStr)
    let inferredType = if channels[0] * 299 + channels[1] * 587 + channels[2] * 114 >= 128000:
      "light" else: "dark"
    let typ = source{"type"}.getStr(inferredType)
    let palette = convertPalette(source, typ in ["light", "hcLight"])
    result.theme = %*{
      "format": "nev",
      "name": source{"name"}.getStr("Converted VS Code theme"),
      "type": (if typ in ["light", "hcLight"]: "light" else: "dark"),
      "colors": palette,
      "tokenColors": convertTokens(source, palette)
    }
  except CatchableError as e:
    result = ThemeConversion(error: e.msg)

proc parseThemeJson(text: string): JsonNode =
  # JSONC: remove comments outside strings, then trailing commas outside strings.
  var cleaned = ""
  var i = 0
  var inString = false
  while i < text.len:
    let c = text[i]
    if inString:
      cleaned.add c
      if c == '\\' and i + 1 < text.len:
        inc i
        cleaned.add text[i]
      elif c == '"':
        inString = false
    elif c == '"':
      inString = true
      cleaned.add c
    elif c == '/' and i + 1 < text.len and text[i + 1] == '/':
      cleaned.add ' '
      i += 2
      while i < text.len and text[i] notin {'\r', '\n'}:
        inc i
      continue
    elif c == '/' and i + 1 < text.len and text[i + 1] == '*':
      cleaned.add ' '
      i += 2
      while i + 1 < text.len and text[i .. i + 1] != "*/":
        if text[i] in {'\r', '\n'}:
          cleaned.add text[i]
        inc i
      if i + 1 >= text.len:
        raise newException(ValueError, "Unterminated JSON comment")
      i += 2
      continue
    else:
      cleaned.add c
    inc i
  var strict = ""
  i = 0
  inString = false
  while i < cleaned.len:
    let c = cleaned[i]
    if inString:
      strict.add c
      if c == '\\' and i + 1 < cleaned.len:
        inc i
        strict.add cleaned[i]
      elif c == '"':
        inString = false
    elif c == '"':
      inString = true
      strict.add c
    elif c == ',':
      var next = i + 1
      while next < cleaned.len and cleaned[next] in Whitespace:
        inc next
      if next >= cleaned.len or cleaned[next] notin {'}', ']'}:
        strict.add c
    else:
      strict.add c
    inc i
  parseJson(if strict.startsWith("\xEF\xBB\xBF"): strict[3 .. ^1] else: strict)

proc parseThemeSource*(text: string): ThemeConversion {.raises: [].} =
  ## Parse JSON/JSONC without converting, for callers with their own file access.
  try:
    let source = parseThemeJson(text)
    if not source.isNevTheme:
      validateSource(source)
    result.theme = source
  except CatchableError as e:
    result.error = e.msg

proc mergeThemeSources*(parent, child: JsonNode): ThemeConversion {.raises: [].} =
  ## Merge original VS Code sources after resolving their includes.
  try:
    if parent.isNevTheme or child.isNevTheme:
      raise newException(ValueError, "VS Code includes must reference original VS Code themes")
    validateSource(parent)
    validateSource(child)
    let merged = parent.copy
    for key, value in child:
      case key
      of "include":
        discard
      of "colors", "semanticTokenColors":
        if not merged.hasKey(key):
          merged[key] = newJObject()
        for name, setting in value:
          merged[key][name] = setting.copy
      of "tokenColors":
        if not merged.hasKey(key):
          merged[key] = newJArray()
        for rule in value:
          merged[key].add rule.copy
      else:
        merged[key] = value.copy
    if merged.hasKey("include"):
      merged.delete("include")
    result.theme = merged
  except CatchableError as e:
    result.error = e.msg

proc readVsCodeTheme(path: string, stack: seq[string]): JsonNode =
  let fullPath = absolutePath(path).normalizedPath
  for parent in stack:
    if cmpPaths(parent, fullPath) == 0:
      raise newException(ValueError, "Cyclic theme include: " & fullPath)
  if stack.len >= 64:
    raise newException(ValueError, "Theme include depth exceeds 64: " & fullPath)
  let parsed = parseThemeSource(readFile(fullPath))
  if parsed.error.len > 0:
    raise newException(ValueError, fullPath & ": " & parsed.error)
  let source = parsed.theme
  if source.isNevTheme or not source.hasKey("include"):
    return source
  let parent = readVsCodeTheme(fullPath.parentDir / source["include"].getStr, stack & fullPath)
  let merged = mergeThemeSources(parent, source)
  if merged.error.len > 0:
    raise newException(ValueError, fullPath & ": " & merged.error)
  merged.theme

proc loadVsCodeTheme*(path: string): ThemeConversion {.raises: [].} =
  ## Load JSON/JSONC, resolve relative includes, and convert without writing.
  try:
    result = convertVsCodeTheme(readVsCodeTheme(path, @[]))
    if result.error.len == 0:
      result.path = path
  except CatchableError as e:
    result = ThemeConversion(error: path & ": " & e.msg)

proc convertThemeFile*(path: string, outputPath = ""): ThemeConversion {.raises: [].} =
  ## Write beside the input as *.nev.json unless an output path is supplied.
  result = loadVsCodeTheme(path)
  if result.error.len > 0:
    return
  try:
    let destination = if outputPath.len > 0: outputPath else: path.changeFileExt("nev.json")
    if cmpPaths(absolutePath(path).normalizedPath, absolutePath(destination).normalizedPath) == 0:
      raise newException(ValueError, "Output must not overwrite the source theme")
    writeFile(destination, result.theme.pretty(indent = 4) & "\n")
    result.path = destination
  except CatchableError as e:
    result = ThemeConversion(error: path & ": " & e.msg)

{.pop.}

when isMainModule and querySetting(SingleValueSetting.projectFull) == currentSourcePath():
  try:
    let args = commandLineParams()
    if args.len == 0 or args == @["--help"] or args == @["-h"]:
      echo "Usage: convert_vscode_theme THEME.json [THEME.json ...]"
      echo "Writes each converted theme beside its input as THEME.nev.json."
      quit(if args.len == 0: QuitFailure else: QuitSuccess)
    var failed = false
    for path in args:
      let converted = convertThemeFile(path)
      if converted.error.len > 0:
        stderr.writeLine(converted.error)
        failed = true
      else:
        echo converted.path
    quit(if failed: QuitFailure else: QuitSuccess)
  except CatchableError as e:
    stderr.writeLine(e.msg)
    quit(QuitFailure)
