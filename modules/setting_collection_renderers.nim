#use setting_renderers config_store
import std/[tables, strutils, sequtils]
import misc/jsonex
import nuigi
import config_store, setting_renderers

const currentSourcePath2 = currentSourcePath()
include module_base

## Settings renderers for lists of strings and for maps / objects (key -> value rows).
##
## They only edit what the scope selected in the editor sets (`ctx.ownText`) and always write that whole value
## back, so a new entry in a layer extends the value of the lower layers instead of copying it. Entries which
## only come from other layers are listed too, a change to one of them adds an override to the selected scope.
## Entries can only be removed from the layer which sets them.

{.push gcsafe.}
{.push raises: [].}

when implModule:
  import results
  import misc/[custom_async, custom_logger]
  import custom_widgets, service, platform
  from nuigi/widgets import checkbox, dropdown
  import nuigi/widgets/textfield

  logCategory "setting-collection-renderers"

  const
    RemoveIcon = smallIconSvg("M5 5 L19 19 M19 5 L5 19")
    AddIcon = smallIconSvg("M12 5 V19 M5 12 H19")
    MaxInheritedRows = 12 ## Larger collections only list the entries of the selected scope.
    KeyFieldWidth = 150.0'f32
    ValueFieldWidth = 230.0'f32
    ListFieldWidth = 230.0'f32
    ProviderFieldWidth = 220.0'f32
    LabelWidth = 130.0'f32

  var registered: seq[SettingRendererHandle]

  proc parseOr(text: string, default: JsonNodeEx): JsonNodeEx =
    if text.len == 0:
      return default
    try:
      let parsed = text.parseJsonex()
      if parsed == nil or parsed.kind == JsonexNodeKind.JNull:
        return default
      return parsed
    except CatchableError:
      return default

  proc valueText(value: JsonNodeEx): string =
    if value.kind == JsonexNodeKind.JString: value.str else: $value

  proc parseValue(text: string, previous: JsonNodeEx): JsonNodeEx =
    ## Text of an entry which is a string, or the text of any other JSON value.
    if previous != nil and previous.kind == JsonexNodeKind.JString:
      return newJexString(text)
    let trimmed = text.strip()
    if trimmed in ["true", "false", "null"] or (trimmed.len > 0 and (trimmed[0] in {'[', '{', '"', '-'} or trimmed[0].isDigit)):
      try:
        return trimmed.parseJsonex()
      except CatchableError:
        discard
    return newJexString(text)

  proc field(b: var UiBuilder, ctx: SettingRenderContext, id: string, current: string, width: float32,
      submitted: var bool): string =
    ## Text field whose text is kept in the edit state, reset to `current` when that changes.
    let key = ctx.key & "#" & id
    if key notin ctx.state.buffers or ctx.state.synced.getOrDefault(key) != current:
      ctx.state.buffers[key] = current
      ctx.state.synced[key] = current
    var buffer = ctx.state.buffers[key]
    let terminal = b.backendType == UiBackendType.Terminal
    submitted = b.settingTextField(ctx.state, buffer, id, minWidth = if terminal: 0.0'f32 else: width,
      maxWidth = if terminal: width / 8 else: width)
    ctx.state.buffers[key] = buffer
    return buffer

  proc clearField(ctx: SettingRenderContext, id: string) =
    let key = ctx.key & "#" & id
    ctx.state.buffers[key] = ""
    ctx.state.synced[key] = ""

  proc mutedText(b: var UiBuilder, text: string) =
    b.node:
      discard b.fit().textStyleIndex(int(UiStyleIndexMutedText))
      discard b.text(text)

  proc commitOwn(ctx: SettingRenderContext, own: JsonNodeEx, empty: bool) =
    if empty:
      ctx.reset()
    else:
      ctx.commit(own)

  proc mapRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    let effective = ctx.text.parseOr(newJexObject())
    if effective.kind != JsonexNodeKind.JObject:
      ctx.fail("Expected an object")
      return
    var own = ctx.ownText.parseOr(newJexObject())
    if own.kind != JsonexNodeKind.JObject:
      own = newJexObject()
    let showInherited = effective.fields.len <= MaxInheritedRows
    var inherited = 0

    b.layoutVertical:
      discard b.fit().backendGap(2)
      var index = 0
      for name, current in effective.fields.pairs:
        inc index
        let isOwn = name in own.fields
        if not isOwn and not showInherited:
          inc inherited
          continue
        discard b.pushId($index)
        b.layoutHorizontal:
          discard b.fit().backendGap(4)
          var keySubmitted = false
          var valueSubmitted = false
          var newName = name
          if isOwn:
            newName = b.field(ctx, $index & "k", name, KeyFieldWidth, keySubmitted)
          else:
            b.node:
              discard b.width(KeyFieldWidth).fitY().maskChildren().textStyleIndex(int(UiStyleIndexDefaultText))
              discard b.text(name)
          let newText = b.field(ctx, $index & "v", current.valueText, ValueFieldWidth, valueSubmitted)
          if (keySubmitted or valueSubmitted) and newName.len > 0:
            var updated = newJexObject()
            for k, v in own.fields.pairs:
              if isOwn and k == name:
                updated.fields[newName] = parseValue(newText, current)
              else:
                updated.fields[k] = v
            if not isOwn:
              updated.fields[name] = parseValue(newText, current)
            ctx.commit(updated)
          if isOwn:
            if b.smallIconButton("Remove entry", RemoveIcon, "x"):
              own.fields.del(name)
              ctx.commitOwn(own, own.fields.len == 0)
        discard b.popId()

      if inherited > 0:
        b.mutedText($inherited & " more entries from other layers")

      b.layoutHorizontal:
        discard b.fit().backendGap(4)
        var keySubmitted = false
        var valueSubmitted = false
        let newName = b.field(ctx, "add-k", "", KeyFieldWidth, keySubmitted)
        let newText = b.field(ctx, "add-v", "", ValueFieldWidth, valueSubmitted)
        if (b.smallIconButton("Add entry", AddIcon, "+") or keySubmitted or valueSubmitted) and newName.len > 0:
          own.fields[newName] = parseValue(newText, nil)
          ctx.commit(own)
          ctx.clearField("add-k")
          ctx.clearField("add-v")

  proc listRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    let effective = ctx.text.parseOr(newJexArray())
    if effective.kind != JsonexNodeKind.JArray:
      ctx.fail("Expected a list")
      return
    var own = ctx.ownText.parseOr(newJexArray())
    if own.kind != JsonexNodeKind.JArray:
      own = newJexArray()
    let showInherited = effective.elems.len <= MaxInheritedRows
    let inherited = max(0, effective.elems.len - own.elems.len)

    b.layoutVertical:
      discard b.fit().backendGap(2)
      if showInherited:
        for item in effective.elems:
          var isOwn = false
          for o in own.elems:
            if $o == $item:
              isOwn = true
          if not isOwn:
            b.mutedText(item.valueText)
      elif inherited > 0:
        b.mutedText($inherited & " more items from other layers")

      for i in 0 ..< own.elems.len:
        discard b.pushId($i)
        b.layoutHorizontal:
          discard b.fit().backendGap(4)
          var submitted = false
          let text = b.field(ctx, $i, own.elems[i].valueText, ListFieldWidth, submitted)
          if submitted:
            own.elems[i] = parseValue(text, own.elems[i])
            ctx.commit(own)
          if b.smallIconButton("Remove item", RemoveIcon, "x"):
            own.elems.delete(i)
            ctx.commitOwn(own, own.elems.len == 0)
        discard b.popId()

      b.layoutHorizontal:
        discard b.fit().backendGap(4)
        var submitted = false
        let text = b.field(ctx, "add", "", ListFieldWidth, submitted)
        if (b.smallIconButton("Add item", AddIcon, "+") or submitted) and text.len > 0:
          own.elems.add parseValue(text, newJexString(""))
          ctx.commit(own)
          ctx.clearField("add")

  template labeled(b: var UiBuilder, caption: string, body: untyped) =
    b.layoutHorizontal:
      discard b.fit().backendGap(6)
      b.node:
        discard b.width(LabelWidth).fitY().textStyleIndex(int(UiStyleIndexMutedText))
        discard b.text(caption)
      body

  proc stringOf(obj: JsonNodeEx, name: string): string =
    let node = obj.fields.getOrDefault(name)
    if node != nil and node.kind == JsonexNodeKind.JString: node.str else: ""

  proc providerRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    ## An agent chat ACP provider: `name`, `command`, `args` and `autoStart`.
    let effective = ctx.text.parseOr(newJexObject())
    if effective.kind != JsonexNodeKind.JObject:
      ctx.fail("Expected an object")
      return
    var own = ctx.ownText.parseOr(newJexObject())
    if own.kind != JsonexNodeKind.JObject:
      own = newJexObject()

    b.layoutVertical:
      discard b.fit().backendGap(2)
      for (id, label) in [("name", "Name"), ("command", "Command")]:
        b.labeled(label):
          var submitted = false
          let text = b.field(ctx, id, effective.stringOf(id), ProviderFieldWidth, submitted)
          if submitted:
            if text.strip().len == 0:
              ctx.fail(label & " must not be empty")
            else:
              own.fields[id] = newJexString(text)
              ctx.commit(own)
      b.labeled("Arguments"):
        var submitted = false
        let current = effective.fields.getOrDefault("args")
        let text = b.field(ctx, "args", if current == nil: "[]" else: $current, ProviderFieldWidth, submitted)
        if submitted:
          let parsed = text.parseOr(nil)
          var valid = parsed != nil and parsed.kind == JsonexNodeKind.JArray
          if valid:
            for item in parsed.elems:
              valid = valid and item.kind == JsonexNodeKind.JString
          if valid:
            own.fields["args"] = parsed
            ctx.commit(own)
          else:
            ctx.fail("Arguments must be a list of strings, e.g. [\"--acp\"]")
      b.labeled("Start automatically"):
        let current = effective.fields.getOrDefault("autoStart")
        var checked = current != nil and current.kind == JsonexNodeKind.JBool and current.getBool
        if b.checkbox("", checked):
          own.fields["autoStart"] = newJexBool(checked)
          ctx.commit(own)

  proc addProviderRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    ## Row of `agent-chat.acp.providers`: adds a provider, which needs an id, a name and a command.
    let effective = ctx.text.parseOr(newJexObject())
    var own = ctx.ownText.parseOr(newJexObject())
    if own.kind != JsonexNodeKind.JObject:
      own = newJexObject()
    b.layoutVertical:
      discard b.fit().backendGap(2)
      var texts: array[3, string]
      var submitted = false
      for i, (id, label) in [("new-id", "Id"), ("new-name", "Name"), ("new-command", "Command")]:
        b.labeled(label):
          var s = false
          texts[i] = b.field(ctx, id, "", ProviderFieldWidth, s)
          submitted = submitted or s
      b.labeled(""):
        if (b.smallIconButton("Add provider", AddIcon, "+") or submitted):
          if texts[0].strip().len == 0 or texts[1].strip().len == 0 or texts[2].strip().len == 0:
            ctx.fail("A provider needs an id, a name and a command")
          elif texts[0] in effective.fields:
            ctx.fail("Provider '" & texts[0] & "' already exists")
          else:
            var provider = newJexObject()
            provider.fields["name"] = newJexString(texts[1])
            provider.fields["command"] = newJexString(texts[2])
            provider.fields["args"] = newJexArray()
            provider.fields["autoStart"] = newJexBool(false)
            own.fields[texts[0]] = provider
            ctx.commit(own)
            for id in ["new-id", "new-name", "new-command"]:
              ctx.clearField(id)

  type
    FormFieldKind = enum Text, Number, StringList, Choice, Bool, Command
    FormField = object
      name, label: string
      kind: FormFieldKind
      choices: seq[string]

  const
    AdapterFields = [
      FormField(name: "connection", label: "Connection", kind: Choice, choices: @["stdio", "tcp", "websocket"]),
      FormField(name: "path", label: "Path", kind: Text),
      FormField(name: "args", label: "Arguments", kind: StringList),
      FormField(name: "host", label: "Host", kind: Text),
      FormField(name: "port", label: "Port", kind: Number),
    ]
    LaunchFields = [
      FormField(name: "type", label: "Adapter type", kind: Text),
      FormField(name: "request", label: "Request", kind: Choice, choices: @["launch", "attach"]),
    ]
    LspFields = [
      FormField(name: "command", label: "Command", kind: StringList),
      FormField(name: "languages", label: "Languages", kind: StringList),
      FormField(name: "enabled", label: "Enabled", kind: Bool),
      FormField(name: "kill-on-exit", label: "Kill on exit", kind: Bool),
      FormField(name: "initialization-options-name", label: "Init options key", kind: Text),
      FormField(name: "workspace-configuration-name", label: "Workspace config key", kind: Text),
    ]
    BuildFields = [
      FormField(name: "description", label: "Description", kind: Text),
      FormField(name: "kind", label: "Kind", kind: Text),
      FormField(name: "category", label: "Category", kind: Text),
      FormField(name: "command", label: "Command", kind: Command),
      FormField(name: "setup", label: "Setup", kind: Command),
      FormField(name: "shell", label: "Shell", kind: Text),
      FormField(name: "group", label: "Group", kind: Text),
      FormField(name: "slot", label: "Slot", kind: Text),
      FormField(name: "mode", label: "Terminal mode", kind: Text),
      FormField(name: "focus", label: "Focus terminal", kind: Bool),
    ]

  proc formRenderer(b: var UiBuilder, ctx: SettingRenderContext, fields: openArray[FormField]) =
    ## Object with known fields, every other field is edited as one JSON object so nothing is lost.
    let effective = ctx.text.parseOr(newJexObject())
    if effective.kind != JsonexNodeKind.JObject:
      ctx.fail("Expected an object")
      return
    var own = ctx.ownText.parseOr(newJexObject())
    if own.kind != JsonexNodeKind.JObject:
      own = newJexObject()

    b.layoutVertical:
      discard b.fit().backendGap(2)
      for f in fields:
        let current = effective.fields.getOrDefault(f.name)
        b.labeled(f.label):
          if f.kind == Choice:
            var selected = if current != nil: f.choices.find(current.valueText) else: -1
            if b.dropdown(f.choices, selected, "Select") and selected in 0 ..< f.choices.len:
              own.fields[f.name] = newJexString(f.choices[selected])
              ctx.commit(own)
          elif f.kind == Bool:
            var checked = current != nil and current.kind == JsonexNodeKind.JBool and current.getBool
            if b.checkbox("", checked):
              own.fields[f.name] = newJexBool(checked)
              ctx.commit(own)
          else:
            var submitted = false
            let text = b.field(ctx, f.name, if current == nil: "" else: current.valueText, ProviderFieldWidth,
              submitted)
            if submitted:
              if text.strip().len == 0:
                own.fields.del(f.name)
                ctx.commitOwn(own, own.fields.len == 0)
              else:
                case f.kind
                of Text:
                  own.fields[f.name] = newJexString(text)
                  ctx.commit(own)
                of Number:
                  var n = 0
                  try:
                    n = parseInt(text.strip())
                    own.fields[f.name] = newJexInt(n)
                    ctx.commit(own)
                  except ValueError:
                    ctx.fail(f.label & " must be a number")
                of StringList, Command:
                  if f.kind == Command and not text.strip().startsWith("["):
                    own.fields[f.name] = newJexString(text)
                    ctx.commit(own)
                  else:
                    let parsed = text.parseOr(nil)
                    var valid = parsed != nil and parsed.kind == JsonexNodeKind.JArray
                    if valid:
                      for item in parsed.elems:
                        valid = valid and item.kind == JsonexNodeKind.JString
                    if valid:
                      own.fields[f.name] = parsed
                      ctx.commit(own)
                    else:
                      ctx.fail(f.label & " must be a list of strings, e.g. [\"--port\"]")
                of Choice, Bool:
                  discard

      var other = newJexObject()
      for name, value in effective.fields.pairs:
        var known = false
        for f in fields:
          known = known or f.name == name
        if not known:
          other.fields[name] = value
      b.labeled("Other fields"):
        var submitted = false
        let text = b.field(ctx, "other", if other.fields.len == 0: "{}" else: $other, ProviderFieldWidth, submitted)
        if submitted:
          let parsed = text.parseOr(nil)
          if parsed == nil or parsed.kind != JsonexNodeKind.JObject:
            ctx.fail("Other fields must be a JSON object")
          else:
            for name in other.fields.keys.toSeq:
              if name in own.fields and name notin parsed.fields:
                own.fields.del(name)
            for name, value in parsed.fields.pairs:
              own.fields[name] = value
            ctx.commit(own)

  proc adapterRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    formRenderer(b, ctx, AdapterFields)

  proc launchRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    formRenderer(b, ctx, LaunchFields)

  proc addEntryRenderer(b: var UiBuilder, ctx: SettingRenderContext, noun, second: string,
      base: JsonNodeEx, splitSecond = false) =
    ## Adds an entry named by the first field, `second` (if not empty) is stored in the field of that name.
    ## With `splitSecond` it is stored as a list of strings, split at whitespace.
    let effective = ctx.text.parseOr(newJexObject())
    var own = ctx.ownText.parseOr(newJexObject())
    if own.kind != JsonexNodeKind.JObject:
      own = newJexObject()
    b.layoutVertical:
      discard b.fit().backendGap(2)
      var name, extra: string
      var submitted = false
      b.labeled("Name"):
        name = b.field(ctx, "new-name", "", ProviderFieldWidth, submitted)
      if second.len > 0:
        b.labeled(second.capitalizeAscii):
          var s = false
          extra = b.field(ctx, "new-extra", "", ProviderFieldWidth, s)
          submitted = submitted or s
      b.labeled(""):
        if b.smallIconButton("Add " & noun, AddIcon, "+") or submitted:
          if name.strip().len == 0 or (second.len > 0 and extra.strip().len == 0):
            ctx.fail("A " & noun & " needs a name" & (if second.len > 0: " and a " & second else: ""))
          elif name in effective.fields:
            ctx.fail(noun.capitalizeAscii & " '" & name & "' already exists")
          else:
            let entry = base.copy()
            if second.len > 0:
              if splitSecond:
                var parts = newJexArray()
                for part in extra.splitWhitespace():
                  parts.elems.add newJexString(part)
                entry.fields[second] = parts
              else:
                entry.fields[second] = newJexString(extra)
            own.fields[name] = entry
            ctx.commit(own)
            ctx.clearField("new-name")
            ctx.clearField("new-extra")

  proc addAdapterRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    var base = newJexObject()
    base.fields["connection"] = newJexString("stdio")
    addEntryRenderer(b, ctx, "adapter", "path", base)

  proc addLaunchRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    var base = newJexObject()
    base.fields["request"] = newJexString("launch")
    addEntryRenderer(b, ctx, "configuration", "type", base)

  proc buildRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    formRenderer(b, ctx, BuildFields)

  proc lspRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    ## A language server. `settings` (or the key named by `initialization-options-name`) and any other field are
    ## edited in the "Other fields" JSON box.
    formRenderer(b, ctx, LspFields)

  proc addLspRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    var base = newJexObject()
    base.fields["languages"] = newJexArray()
    addEntryRenderer(b, ctx, "language server", "command", base, splitSecond = true)

  proc addBuildRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    addEntryRenderer(b, ctx, "build", "command", newJexObject())

  proc categoriesRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    ## `build-categories`: a list of `{"category": "Nim.Release", "icon": "run"}`. Only the entries of the
    ## selected scope are edited, entries of other layers are listed read-only.
    let effective = ctx.text.parseOr(newJexArray())
    if effective.kind != JsonexNodeKind.JArray:
      ctx.fail("Expected a list")
      return
    var own = ctx.ownText.parseOr(newJexArray())
    if own.kind != JsonexNodeKind.JArray:
      own = newJexArray()

    b.layoutVertical:
      discard b.fit().backendGap(2)
      for item in effective.elems:
        var isOwn = false
        for o in own.elems:
          isOwn = isOwn or $o == $item
        if not isOwn and item.kind == JsonexNodeKind.JObject:
          b.mutedText(item.stringOf("category") & "  " & item.stringOf("icon"))

      for i in 0 ..< own.elems.len:
        if own.elems[i].kind != JsonexNodeKind.JObject:
          continue
        discard b.pushId($i)
        b.layoutHorizontal:
          discard b.fit().backendGap(4)
          var categorySubmitted = false
          var iconSubmitted = false
          let category = b.field(ctx, $i & "c", own.elems[i].stringOf("category"), KeyFieldWidth, categorySubmitted)
          let icon = b.field(ctx, $i & "i", own.elems[i].stringOf("icon"), ValueFieldWidth, iconSubmitted)
          if (categorySubmitted or iconSubmitted) and category.strip().len > 0:
            own.elems[i].fields["category"] = newJexString(category)
            own.elems[i].fields["icon"] = newJexString(icon)
            ctx.commit(own)
          if b.smallIconButton("Remove category", RemoveIcon, "x"):
            own.elems.delete(i)
            ctx.commitOwn(own, own.elems.len == 0)
        discard b.popId()

      b.layoutHorizontal:
        discard b.fit().backendGap(4)
        var categorySubmitted = false
        var iconSubmitted = false
        let category = b.field(ctx, "add-c", "", KeyFieldWidth, categorySubmitted)
        let icon = b.field(ctx, "add-i", "", ValueFieldWidth, iconSubmitted)
        if (b.smallIconButton("Add category", AddIcon, "+") or categorySubmitted or iconSubmitted) and
            category.strip().len > 0:
          var entry = newJexObject()
          entry.fields["category"] = newJexString(category)
          entry.fields["icon"] = newJexString(icon)
          own.elems.add entry
          ctx.commit(own)
          ctx.clearField("add-c")
          ctx.clearField("add-i")

  var fallbackRenderer: SettingRenderer

  proc stringKindRenderer(b: var UiBuilder, ctx: SettingRenderContext) {.gcsafe, raises: [].} =
    ## Lists of strings get the list editor, single strings the text field.
    if ctx.desc.list:
      listRenderer(b, ctx)
    else:
      {.cast(gcsafe).}:
        fallbackRenderer(b, ctx)

  proc init_module_setting_collection_renderers*() {.cdecl, exportc, dynlib.} =
    let renderers = getServiceChecked(SettingRenderers)
    {.cast(gcsafe).}:
      fallbackRenderer = renderers.getSettingRenderer(FallbackSettingRenderer)
      registered.add renderers.registerSettingKindRenderer(SettingKind.String, stringKindRenderer)
      registered.add renderers.registerSettingKindRenderer(SettingKind.Json, stringKindRenderer)
      registered.add renderers.registerSettingRenderer("extra-settings", listRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("alias", mapRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("language-mappings", mapRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("editor.shells.*", mapRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("editor.open-session.*", mapRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("agent-chat.acp.providers.*", providerRenderer)
      registered.add renderers.registerSettingGroupRenderer("agent-chat.acp.providers", addProviderRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("debugger.type.*", adapterRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("debugger.configuration.*", launchRenderer)
      registered.add renderers.registerSettingGroupRenderer("debugger.type", addAdapterRenderer)
      registered.add renderers.registerSettingGroupRenderer("debugger.configuration", addLaunchRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("builds.*", buildRenderer)
      registered.add renderers.registerSettingSubtreeRenderer("lsp.*", lspRenderer)
      registered.add renderers.registerSettingGroupRenderer("lsp", addLspRenderer)
      registered.add renderers.registerSettingGroupRenderer("builds", addBuildRenderer)
      registered.add renderers.registerSettingRenderer("build-categories", categoriesRenderer)

  proc shutdown_module_setting_collection_renderers*() {.cdecl, exportc, dynlib.} =
    let renderers = getServiceChecked(SettingRenderers)
    {.cast(gcsafe).}:
      for handle in registered:
        renderers.unregisterSettingRenderer(handle)
      registered.setLen(0)
