discard """
  action: "run"
  cmd: "nim $target -d:nuiDebug --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib $options $file"
"""

include ../../modules/chat_history
import std/[base64, math, os, strutils, tempfiles, unittest]
import misc/input_api
import misc/custom_async
import vfs_service

proc measureChatText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
    {.gcsafe, raises: [].} =
  let charWidth = max(1.0'f32, fontSize * 0.5'f32)
  let columns = if maxWidth > 0: max(1, int(maxWidth / charWidth)) else: int.high
  var lines = 0
  var column = 0
  var widest = 0
  for ch in text:
    if ch == '\n':
      lines += max(1, int(ceil(column.float / columns.float)))
      widest = max(widest, column)
      column = 0
    else:
      inc column
  lines += max(1, int(ceil(column.float / columns.float)))
  widest = max(widest, column)
  result.size = nuiMath.vec2(min(widest, columns).float32 * charWidth,
    lines.float32 * max(1.0'f32, fontSize))

# Breaks when a line would exactly reach maxWidth, like float rounding can in a real shaper.
proc measureWordWrapText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
    {.gcsafe, raises: [].} =
  let charWidth = fontSize * 0.55'f32
  var lines = 1
  var lineWidth = 0.0'f32
  var widest = 0.0'f32
  var word = ""
  proc flush(word: var string) =
    if word.len == 0: return
    let w = word.len.float32 * charWidth
    if maxWidth > 0 and lineWidth > 0 and lineWidth + charWidth + w >= maxWidth:
      inc lines
      lineWidth = 0
    if lineWidth > 0:
      lineWidth += charWidth
    lineWidth += w
    widest = max(widest, lineWidth)
    word = ""
  for ch in text:
    if ch == ' ':
      flush(word)
    else:
      word.add ch
  flush(word)
  result.size = nuiMath.vec2(widest, lines.float32 * max(1.0'f32, fontSize))
proc historyFrame(b: var UiBuilder, history: ChatHistoryView, width = 400.0'f32,
    input = UiInputSnapshot(), height = 300.0'f32) =
  discard b.beginUiFrame(width, height, input)
  let historyIndex = b.nodes.len
  b.node("history-test"):
    discard b.size(width, height)
  b.node("test-overlays"):
    discard b.size(width, height).padding(0).noHover()
    b.overlays = b.currentNode.id
  b.withParent(historyIndex):
    history.buildChatContent(b)
  b.endUiFrame()

proc sessionFrame(b: var UiBuilder, history: ChatHistoryView,
    input = UiInputSnapshot(), width = 400.0'f32) =
    discard b.beginUiFrame(width, 300, input)
    b.node("session-test"):
      discard b.size(width, 300)
      b.layoutVertical:
        discard b.fillX().fitY().backendGap(8)
        history.buildSessionEntries(b)
    b.endUiFrame()

proc sessionListFrame(b: var UiBuilder, history: ChatHistoryView,
    input = UiInputSnapshot(), width = 400.0'f32) =
  discard b.beginUiFrame(width, 300, input)
  b.node("session-list-test"):
    discard b.size(width, 300)
    history.buildSessionList(b)
  b.endUiFrame()

proc textPresent(b: UiBuilder, value: string): bool =
  for index in 0 ..< b.frame.nodes.len:
    if b.nodeText(index).text == value.uiString:
      return true

proc composerSvg(context: pointer, source: string, width, height: int): UiSvgImage
    {.nimcall, gcsafe, raises: [].} =
  UiSvgImage(imageId: UiImageId(91), uv1: nuiMath.vec2(1, 1))

suite "Chat history":
  test "config selectors wrap horizontally and open bounded overlays without reflow":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText, backendType = backend)
      if backend == UiBackendType.Terminal:
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
        for style in b.themeStyles.mitems:
          style.paddingX = 0
          style.paddingY = 0
      let history = ChatHistoryView.new()
      history.onConfigSelected = proc(view: ChatHistoryView, id, value: string) = discard
      history.setUsage(ChatUsage(hasConfigOptions: true, configOptions: @[
        ChatConfigOption(id: "model", name: "Model", kind: "select", currentValue: "a",
          choices: @[ChatConfigChoice(value: "a", name: "Alpha")]),
        ChatConfigOption(id: "effort", name: "Effort", kind: "select", currentValue: "low",
          choices: @[ChatConfigChoice(value: "low", name: "Low")]),
        ChatConfigOption(id: "mode", name: "Mode", kind: "select", currentValue: "ask",
          choices: @[ChatConfigChoice(value: "ask", name: "Ask"),
            ChatConfigChoice(value: "code", name: "Code")])]))
      let wide = if backend == UiBackendType.Terminal: 80.0'f32 else: 600.0'f32
      let narrow = if backend == UiBackendType.Terminal: 25.0'f32 else: 200.0'f32
      let height = if backend == UiBackendType.Terminal: 25.0'f32 else: 400.0'f32
      proc findNode(b: UiBuilder, name: string): int =
        for index, node in b.frame.nodes:
          if node.debugName == name:
            return index
        -1
      proc selectorPositions(b: UiBuilder): seq[nuiMath.Vec2] =
        for index, node in b.frame.nodes:
          if b.nodeText(index).text in ["Model: Alpha ▾".uiString,
              "Effort: Low ▾".uiString, "Mode: Ask ▾".uiString]:
            result.add b.absoluteNodePos(index)
      b.historyFrame(history, width = wide, height = height)
      let widePositions = b.selectorPositions()
      require widePositions.len == 3
      check widePositions[0].y == widePositions[1].y
      check widePositions[1].y == widePositions[2].y
      check widePositions[0].x < widePositions[1].x
      check widePositions[1].x < widePositions[2].x
      b.historyFrame(history, width = narrow, height = height)
      let narrowPositions = b.selectorPositions()
      require narrowPositions.len == 3
      check narrowPositions[1].y > narrowPositions[0].y
      let composer = b.findNode("chat-composer")
      let composerPos = b.absoluteNodePos(composer)
      let composerSize = b.frame.nodes[composer].size
      history.configMenuOpen = "config:mode"
      b.historyFrame(history, width = narrow, height = height)
      let popup = b.findNode("chat-config-overlay")
      require popup >= 0
      check b.frame.nodes[popup].transformIndex == 0
      check b.frame.nodes[popup].parent == b.currentNodeIndex(b.overlays)
      let popupPos = b.absoluteNodePos(popup)
      let popupSize = b.frame.nodes[popup].size
      check popupPos.x >= 0 and popupPos.y >= 0
      check popupPos.x + popupSize.x <= narrow
      check popupPos.y + popupSize.y <= height
      check popupPos.y + popupSize.y <= b.selectorPositions()[2].y
      check b.absoluteNodePos(b.findNode("chat-composer")) == composerPos
      check b.frame.nodes[b.findNode("chat-composer")].size == composerSize
      b.historyFrame(history, width = narrow, height = height,
        input = UiInputSnapshot(keysPressed: {KeyEscape}))
      check history.configMenuOpen == ""
      b.historyFrame(history, width = narrow, height = height)
      check b.findNode("chat-config-overlay") == -1
      history.configMenuOpen = "config:mode"
      b.historyFrame(history, width = narrow, height = height)
      b.historyFrame(history, width = narrow, height = height,
        input = UiInputSnapshot(mouse: nuiMath.vec2(0, 0), mousePressed: {MouseLeft}))
      check history.configMenuOpen == ""

  test "long config menus scroll inside the overlay":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onConfigSelected = proc(view: ChatHistoryView, id, value: string) = discard
    var choices: seq[ChatConfigChoice]
    for index in 0 ..< 50:
      choices.add ChatConfigChoice(value: $index, name: "Model " & $index)
    history.setUsage(ChatUsage(hasConfigOptions: true, configOptions: @[
      ChatConfigOption(id: "model", name: "Model", kind: "select", currentValue: "0",
        choices: choices)]))
    history.configMenuOpen = "config:model"
    b.historyFrame(history)
    var popup = -1
    var content = -1
    for index, node in b.frame.nodes:
      if node.debugName == "chat-config-overlay":
        popup = index
      if node.debugName == "scroll-content":
        content = index
    require popup >= 0 and content >= 0
    let mouse = b.absoluteNodePos(popup) + b.frame.nodes[popup].size * 0.5'f32
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse))
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse, wheel: nuiMath.vec2(0, -100)))
    check history.configMenuOpen == "config:model"
    check b.frame.nodes[content].pos.y < 0

  test "each config button opens its own choices and submits the clicked value":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText, backendType = backend)
      let history = ChatHistoryView.new()
      var selected: tuple[id, value: string]
      history.onConfigSelected = proc(view: ChatHistoryView, id, value: string) =
        {.cast(gcsafe).}: selected = (id, value)
      history.setUsage(ChatUsage(hasConfigOptions: true, configOptions: @[
        ChatConfigOption(id: "model", name: "Model", kind: "select", currentValue: "a",
          choices: @[ChatConfigChoice(value: "a", name: "Alpha"),
            ChatConfigChoice(value: "b", name: "Beta"), ChatConfigChoice(value: "c", name: "Gamma")]),
        ChatConfigOption(id: "effort", name: "Effort", kind: "select", currentValue: "low",
          choices: @[ChatConfigChoice(value: "low", name: "Low"),
            ChatConfigChoice(value: "medium", name: "Medium"), ChatConfigChoice(value: "high", name: "High")]),
        ChatConfigOption(id: "mode", name: "Mode", kind: "select", currentValue: "ask",
          choices: @[ChatConfigChoice(value: "ask", name: "Ask"),
            ChatConfigChoice(value: "plan", name: "Plan"), ChatConfigChoice(value: "code", name: "Code")])]))
      template clickText(label: string) =
        b.historyFrame(history, height = 800)
        var target = -1
        for index in 0 ..< b.frame.nodes.len:
          if b.nodeText(index).text == label.uiString:
            target = index
        require target >= 0
        let mouse = b.absoluteNodePos(target) + b.frame.nodes[target].size * 0.5'f32
        b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
          mousePressed: {MouseLeft}, mouseDown: {MouseLeft}), height = 800)
        b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
          mouseReleased: {MouseLeft}), height = 800)
        b.flushNextFrameActions()
        b.historyFrame(history, height = 800)
      for (label, id, value, choice) in [
          ("Model: Alpha ▾", "model", "b", "  Beta"),
          ("Effort: Low ▾", "effort", "medium", "  Medium"),
          ("Mode: Ask ▾", "mode", "plan", "  Plan")]:
        clickText(label)
        check history.configMenuOpen == "config:" & id
        clickText(choice)
        check selected == (id, value)
        check history.configMenuOpen == ""

  test "config selectors show grouped choices and route the selected value":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var selected: tuple[id, value: string]
    history.onConfigSelected = proc(view: ChatHistoryView, id, value: string) =
      {.cast(gcsafe).}: selected = (id, value)
    history.setUsage(ChatUsage(hasConfigOptions: true, configOptions: @[
      ChatConfigOption(id: "effort", name: "Effort", kind: "select", currentValue: "low",
        choices: @[ChatConfigChoice(value: "low", name: "Low"),
          ChatConfigChoice(value: "high", name: "High", group: "Advanced")])]))
    history.configMenuOpen = "config:effort"
    b.historyFrame(history, height = 800)
    check b.textPresent("Effort: Low ▾")
    var target = -1
    for index in 0 ..< b.frame.nodes.len:
      if b.nodeText(index).text == "  Advanced / High".uiString:
        target = index
    require target >= 0
    let mouse = b.absoluteNodePos(target) + b.frame.nodes[target].size * 0.5'f32
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}), height = 800)
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}), height = 800)
    b.flushNextFrameActions()
    check selected == ("effort", "high")
    check history.configMenuOpen == ""

  test "slash command completion navigates and inserts without submitting":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var submitted = ""
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
      {.cast(gcsafe).}: submitted = prompt.plainText
    history.setCommands(@[ChatCommand(name: "plan", description: "Plan work",
      inputHint: "task"), ChatCommand(name: "ping", description: "Ping")])
    history.draft = "/p"
    b.historyFrame(history)
    require b.requestFocus(history.promptNodeId)
    b.historyFrame(history)
    check b.textPresent("Plan work")
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyDown}))
    check history.commandSelection == 1
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyTab}))
    check history.draft == "/ping "
    check submitted == ""
    check history.promptStorage.cursorPos == history.draft.len
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyEnter}))
    b.historyFrame(history)
    check submitted == "/ping"
    history.draft = "/p"
    b.historyFrame(history)
    require b.requestFocus(history.promptNodeId)
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyEscape}))
    check history.matchingCommands().len == 0
    history.draft = "/pl"
    b.historyFrame(history)
    check history.matchingCommands().len == 1
    history.setCommands(@[])
    check history.matchingCommands().len == 0

  test "command completion overlays the history above the composer":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      if backend == UiBackendType.Terminal:
        b.defaultText.fontSize = 1
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
        for style in b.themeStyles.mitems:
          style.paddingX = 0
          style.paddingY = 0
      let history = ChatHistoryView.new()
      history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
      history.setCommands(@[ChatCommand(name: "plan", description: "Plan", inputHint: "task")])
      history.draft = "/"
      b.historyFrame(history)
      var overlay = -1
      var composer = -1
      var panel = -1
      var name = -1
      var description = -1
      for index, node in b.frame.nodes:
        if node.debugName == "chat-command-overlay": overlay = index
        if node.debugName == "chat-composer": composer = index
        if node.debugName == "chat-command-list": panel = index
        if b.nodeText(index).text == "/plan  task".uiString: name = index
        if b.nodeText(index).text == "Plan".uiString: description = index
      require overlay >= 0 and composer >= 0 and panel >= 0 and name >= 0 and description >= 0
      let bottom = b.absoluteNodePos(overlay).y + b.frame.nodes[overlay].size.y
      check bottom <= b.absoluteNodePos(composer).y
      let panelTop = b.absoluteNodePos(panel).y
      let panelBottom = panelTop + b.frame.nodes[panel].size.y
      check panelBottom <= b.absoluteNodePos(composer).y
      check b.absoluteNodePos(name).y >= panelTop
      check b.absoluteNodePos(name).y + b.frame.nodes[name].size.y <= panelBottom
      check b.absoluteNodePos(description).x >=
        b.absoluteNodePos(name).x + b.frame.nodes[name].size.x
      check abs((b.absoluteNodePos(description).y + b.frame.nodes[description].size.y / 2) -
        (b.absoluteNodePos(name).y + b.frame.nodes[name].size.y / 2)) <= 1
      check panelBottom - (b.absoluteNodePos(name).y + b.frame.nodes[name].size.y) <=
        b.absoluteNodePos(name).y - panelTop + 1
      history.setMessages(@[ChatMessage(id: "permission", role: System,
        blocks: @[ChatBlock(id: "choice", kind: Interaction, overlay: true, title: "Permission")])])
      b.historyFrame(history)
      check b.textPresent("Permission")
      for node in b.frame.nodes:
        check node.debugName != "chat-command-overlay"

  test "clicking a completion inserts it without submitting":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
      raiseAssert("Completion must not submit")
    history.setCommands(@[ChatCommand(name: "plan", description: "Plan", inputHint: "task")])
    history.draft = "/"
    b.historyFrame(history)
    var buttonIndex = -1
    for index in 0 ..< b.frame.nodes.len:
      if b.nodeText(index).text == "/plan  task".uiString:
        buttonIndex = index
    require buttonIndex >= 0
    let mouse = b.absoluteNodePos(buttonIndex) + b.frame.nodes[buttonIndex].size * 0.5'f32
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    b.flushNextFrameActions()
    check history.draft == "/plan "

  test "command rows stay visible when selection advances":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      if backend == UiBackendType.Terminal:
        b.defaultText.fontSize = 1
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
        for style in b.themeStyles.mitems:
          style.paddingX = 0
          style.paddingY = 0
      let history = ChatHistoryView.new()
      history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
      history.setCommands(@[ChatCommand(name: "one", description: "First"),
        ChatCommand(name: "two", description: "Second"),
        ChatCommand(name: "three", description: "Third"),
        ChatCommand(name: "four", description: "Fourth")])
      history.draft = "/"
      b.historyFrame(history)
      require b.requestFocus(history.promptNodeId)
      b.historyFrame(history)
      for i in 0 .. 2:
        b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyDown}))
      var panel = -1
      var selected = -1
      for index, node in b.frame.nodes:
        if node.debugName == "chat-command-list": panel = index
        if b.nodeText(index).text == "/four".uiString: selected = index
      require panel >= 0 and selected >= 0
      let top = b.absoluteNodePos(panel).y
      let bottom = top + b.frame.nodes[panel].size.y
      check b.absoluteNodePos(selected).y >= top
      check b.absoluteNodePos(selected).y + b.frame.nodes[selected].size.y <= bottom

  test "command rows keep padding and right-align details when selection changes":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    history.setCommands(@[ChatCommand(name: "first", description: "First detail"),
      ChatCommand(name: "second", description: "Second detail")])
    history.draft = "/"
    b.historyFrame(history)
    require b.requestFocus(history.promptNodeId)
    b.historyFrame(history)
    var nameX, detailRight, otherNameX, otherDetailRight: array[2, float32]
    for pass in 0 .. 1:
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == "/first".uiString:
          nameX[pass] = b.absoluteNodePos(index).x
        if b.nodeText(index).text == "First detail".uiString:
          detailRight[pass] = b.absoluteNodePos(index).x + node.size.x
        if b.nodeText(index).text == "/second".uiString:
          otherNameX[pass] = b.absoluteNodePos(index).x
        if b.nodeText(index).text == "Second detail".uiString:
          otherDetailRight[pass] = b.absoluteNodePos(index).x + node.size.x
      if pass == 0:
        b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyDown}))
    check nameX[0] == nameX[1]
    check nameX[0] == otherNameX[0]
    check nameX[1] == otherNameX[1]
    check detailRight[0] == detailRight[1]
    check detailRight[0] == otherDetailRight[0]
    check detailRight[1] == otherDetailRight[1]
    check detailRight[0] > 350

  test "command list virtualizes and follows keyboard selection":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    var commands: seq[ChatCommand]
    for index in 0 ..< 100:
      commands.add ChatCommand(name: "command" & $index, description: "Description")
    history.setCommands(commands)
    history.draft = "/"
    b.historyFrame(history)
    require b.requestFocus(history.promptNodeId)
    b.historyFrame(history)
    require history.commandList != nil
    check history.commandList.itemCount == 100
    var rows = 0
    for node in b.frame.nodes:
      if node.debugName == "chat-command-row":
        inc rows
    check rows < 30
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyUp}))
    b.historyFrame(history)
    check history.commandSelection == 99
    let visible = history.commandList.visibleItemRange()
    check visible.first <= 99 and visible.last >= 99
    check b.textPresent("/command99")
    history.draft = "/command9"
    b.historyFrame(history)
    check history.commandSelection == 0
    check history.commandList.visibleItemRange().first == 0
    check b.textPresent("/command9")

  test "command list scrolls without forcing the selection back into view":
    var b = newBuilder(measureChatText)
    b.backendType = UiBackendType.Terminal
    b.defaultText.fontSize = 1
    for style in b.themeTextStyles.mitems:
      style.fontSize = 1
    for style in b.themeStyles.mitems:
      style.paddingX = 0
      style.paddingY = 0
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    var commands: seq[ChatCommand]
    for index in 0 ..< 100:
      commands.add ChatCommand(name: "command" & $index, description: "Description")
    history.setCommands(commands)
    history.draft = "/"
    b.historyFrame(history, height = 40)
    b.historyFrame(history, height = 40)
    var viewport = -1
    for index, node in b.frame.nodes:
      if node.debugName == "dynamic-virtual-list-viewport":
        viewport = index
    require viewport >= 0
    let mouse = b.absoluteNodePos(viewport) + b.frame.nodes[viewport].size * 0.5'f32
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse), height = 40)
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      wheel: nuiMath.vec2(0, -3)), height = 40)
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse), height = 40)
    check history.commandList.visibleItemRange().first > 0
    check history.commandSelection == 0

  test "control arrows navigate attempted prompts and restore the unfinished draft":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
      view.setPresentationStatus(ChatFailed, "Send failed")
    history.draft = "first"
    history.submitPrompt(b)
    history.draft = "second\nline"
    history.submitPrompt(b)
    b.historyFrame(history)
    check history.presentationStatus == ChatFailed
    check history.promptHistory.prompts == @["first", "second\nline"]
    history.draft = "unfinished\nprompt"
    b.historyFrame(history)
    require b.requestFocus(history.promptNodeId)
    let up = UiInputSnapshot(modsDown: {ModControl}, keysPressed: {KeyUp})
    let down = UiInputSnapshot(modsDown: {ModControl}, keysPressed: {KeyDown})
    b.historyFrame(history, input = up)
    check history.draft == "second\nline"
    check history.promptStorage.cursorPos == history.draft.len
    b.historyFrame(history, input = up)
    check history.draft == "first"
    b.historyFrame(history, input = up)
    check history.draft == "first"
    b.historyFrame(history, input = down)
    check history.draft == "second\nline"
    b.historyFrame(history, input = down)
    check history.draft == "unfinished\nprompt"
    check history.promptHistory.prompts == @["first", "second\nline"]
    b.historyFrame(history, input = down)
    check history.draft == "unfinished\nprompt"
    b.clearFocus()
    b.historyFrame(history, input = up)
    check history.draft == "unfinished\nprompt"

  test "attachments are validated, submitted after the text and restored after a failure":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    let dir = createTempDir("chat-attach", "")
    defer: removeDir(dir)
    let png = dir / "pixel.png"
    let note = dir / "note.txt"
    writeFile(png, decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="))
    writeFile(note, "hello")
    check history.addAttachment(png).len > 0 # no policy yet
    history.setAttachmentPolicy(ChatAttachmentPolicy(allowFiles: true))
    check history.addAttachment(png) == "This agent does not accept images."
    check history.addAttachment(dir).len > 0
    check history.addAttachment(note) == ""
    check history.addAttachment(note).startsWith("Already attached")
    history.setAttachmentPolicy(ChatAttachmentPolicy(allowFiles: true, allowImages: true))
    check history.addAttachment(png) == ""
    check history.attachmentCount == 2
    history.removeAttachment(0)
    check history.attachmentCount == 1
    var submitted: ChatPrompt
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
      {.cast(gcsafe).}: submitted = prompt
    history.draft = "see this"
    history.submitPrompt(b)
    b.historyFrame(history)
    check history.attachmentCount == 0
    check history.draft == ""
    require submitted.blocks.len == 2
    check submitted.blocks[0].kind == PromptText
    check submitted.blocks[1].kind == PromptImage
    check submitted.hasImages
    history.draft = "newer"
    history.restorePrompt(submitted)
    check history.draft == "newer"
    check history.attachmentCount == 1
    history.restorePrompt(submitted)
    check history.attachmentCount == 1
    history.draft = ""
    history.submitPrompt(b)
    b.historyFrame(history)
    check submitted.blocks.len == 1 # image-only prompts are valid

  test "an OS drop over the chat attaches files and claims the drop":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    let dir = createTempDir("chat-drop", "")
    defer: removeDir(dir)
    let note = dir / "note.txt"
    writeFile(note, "hello")
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    history.setAttachmentPolicy(ChatAttachmentPolicy(allowFiles: true))
    let over = nuiMath.vec2(100, 100)
    b.historyFrame(history)
    b.historyFrame(history, input = UiInputSnapshot(mouse: over, externalDragActive: true))
    b.historyFrame(history, input = UiInputSnapshot(mouse: over, externalDragActive: true))
    b.historyFrame(history, input = UiInputSnapshot(mouse: over, externalDropped: true,
      droppedFiles: @[note]))
    check b.externalDropConsumed
    check history.attachmentCount == 1
    history.setAttachmentPolicy(ChatAttachmentPolicy())
    b.historyFrame(history, input = UiInputSnapshot(mouse: over, externalDragActive: true))
    b.historyFrame(history, input = UiInputSnapshot(mouse: over, externalDropped: true,
      droppedFiles: @[note]))
    check b.externalDropConsumed
    check history.attachmentCount == 1
    b.historyFrame(history)
    check not b.externalDropConsumed

  test "pasting clipboard paths attaches files instead of inserting text":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    let dir = createTempDir("chat-paste", "")
    defer: removeDir(dir)
    let note = dir / "note.txt"
    writeFile(note, "hello")
    var clipboard = note
    b.readClipboardFn = proc(): string {.nimcall, gcsafe, raises: [].} = ""
    history.setAttachmentPolicy(ChatAttachmentPolicy(allowFiles: true))
    check not history.pasteClipboardFiles(b) # empty clipboard falls back to text paste
    {.cast(gcsafe).}:
      b.readClipboardFn = proc(): string {.nimcall, gcsafe, raises: [].} =
        {.cast(gcsafe).}: clipboard
    check history.pasteClipboardFiles(b)
    check history.attachmentCount == 1
    clipboard = "plain text"
    check not history.pasteClipboardFiles(b)

  test "pasted image data becomes an image attachment":
    let history = ChatHistoryView.new()
    let png = decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
    check history.addImageData("", png) == "This agent does not accept images."
    history.setAttachmentPolicy(ChatAttachmentPolicy(allowImages: true))
    check history.addImageData("", "not an image").len > 0
    check history.addImageData("", png) == ""
    check history.attachments[0].kind == PromptImage
    check history.attachments[0].mimeType == "image/png"
    check history.attachments[0].name.endsWith(".png")

  test "prompt flattening keeps text and file references":
    let prompt = ChatPrompt(blocks: @[
      ChatPromptBlock(kind: PromptText, text: "a"),
      ChatPromptBlock(kind: PromptImage, name: "x.png"),
      ChatPromptBlock(kind: PromptFile, name: "f.txt", path: "/p/f.txt")])
    check prompt.plainText == "a\n@/p/f.txt"
    check prompt.hasImages and prompt.hasAttachments and not prompt.isEmpty
    check textPrompt("").isEmpty
    check textPrompt("x").plainText == "x"

  test "prompt history switches preserve drafts and copied views share entries":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    history.draft = "one"
    history.submitPrompt(b)
    let copied = history.copyChat()
    copied.draft = "two"
    copied.submitPrompt(b)
    check history.promptHistory.prompts == @["one", "two"]
    history.draft = "unfinished"
    history.navigatePromptHistory(true)
    check history.draft == "two"
    copied.draft = "three"
    copied.submitPrompt(b)
    history.navigatePromptHistory(false)
    check history.draft == "unfinished"
    history.navigatePromptHistory(true)
    check history.draft == "three"
    let other = ChatPromptHistory(prompts: @["other"])
    history.setPromptHistory(other)
    check history.draft == "unfinished"
    history.navigatePromptHistory(true)
    check history.draft == "other"
    history.navigatePromptHistory(false)
    check history.draft == "unfinished"

  test "focused prompt and form inputs block global keybindings":
    let previousServices = gServices
    gServices = Services()
    defer: gServices = previousServices
    let platformService = PlatformService()
    gServices.addService(platformService)
    let platform = Platform(nui: newBuilder(measureChatText))
    platformService.setPlatform(platform)
    gServices.waitForServices()
    template b: untyped = platform.nui
    let settings = ConfigStore.new("chat-input-test", "")
    let globalConfig = EventHandlerConfig(context: "global", settings: settings)
    globalConfig.addCommand("", "<SPACE>g", "leader-action")
    globalConfig.addCommand("", "<C-x>", "shortcut-action")
    globalConfig.addCommand("", "<ENTER>", "enter-action")
    globalConfig.addCommand("", "<^-ENTER>", "release-action")
    var globalHandler: EventHandler
    assignEventHandler(globalHandler, globalConfig):
      discard
    globalHandler.handleAction = proc(action, arg: string): EventResponse = Handled
    let history = ChatHistoryView.new()
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 0
    b.historyFrame(history)
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 0
    var otherFocused = false
    for item in b.frame.focusItems:
      if item.nodeId != history.promptNodeId:
        otherFocused = b.requestFocus(item.nodeId)
        if otherFocused:
          break
    require otherFocused
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 0
    var focused = false
    for node in b.frame.nodes:
      if node.debugName == "textbox":
        focused = b.requestFocus(node.id)
    require focused
    let chatHandlers = history.getEventHandlers(initTable[string, EventHandler]())
    require chatHandlers.len == 1
    check history.getEventHandlers(initTable[string, EventHandler]())[0] == chatHandlers[0]
    var delayed: seq[tuple[handle: EventHandler, input: int64, modifiers: Modifiers]]
    let handlers = @[globalHandler] & chatHandlers
    check handlers.handleEvent(INPUT_SPACE, {}, delayed) == Ignored
    check handlers.handleEvent('g'.ord, {}, delayed) == Ignored
    check handlers.handleEvent('x'.ord, {Control}, delayed) == Ignored
    check handlers.handleEvent(INPUT_ENTER, {}, delayed) == Ignored
    check handlers.handleEvent(INPUT_ENTER, {Modifier.Release}, delayed) == Ignored
    check delayed.len == 0
    b.historyFrame(history, input = UiInputSnapshot(textInput: "hello world"))
    check history.draft == "hello world"
    history.setMessages(@[ChatMessage(id: "form-message", role: System,
      blocks: @[ChatBlock(id: "form", kind: Interaction, overlay: true, isForm: true,
        formFields: @[ChatFormField(id: "name", label: "Name", kind: FormText,
          required: true)])])])
    b.historyFrame(history)
    require history.interactionInputNodes.len == 1
    require b.requestFocus(history.interactionInputNodes[0])
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 1
    b.historyFrame(history, input = UiInputSnapshot(textInput: "example name"))
    check history.formDrafts[("form-message", "form")].fields["name"].text == "example name"
    history.showSessionList()
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 0
    history.showConversation()
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 1
    b.clearFocus()
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 0
    let unfocusedHandlers = @[globalHandler] & history.getEventHandlers(initTable[string, EventHandler]())
    check unfocusedHandlers.handleEvent(INPUT_SPACE, {}, delayed) == Progress
    check unfocusedHandlers.handleEvent('g'.ord, {}, delayed) == Handled
    check unfocusedHandlers.handleEvent('x'.ord, {Control}, delayed) == Handled
    check unfocusedHandlers.handleEvent(INPUT_ENTER, {Modifier.Release}, delayed) == Handled
    history.setConnectionInteractions(@[ChatMessage(id: "connection", role: System,
      blocks: @[ChatBlock(id: "form", kind: Interaction, overlay: true, isForm: true,
        formFields: @[ChatFormField(id: "name", kind: FormText, required: true)])])])
    history.onConnectionInteractionResponded = proc(view: ChatHistoryView,
        messageId, blockId: string, response: ChatInteractionResponse) = discard
    history.showSessionList()
    b.sessionListFrame(history)
    require history.interactionInputNodes.len == 1
    require b.requestFocus(history.interactionInputNodes[0])
    check history.getEventHandlers(initTable[string, EventHandler]()).len == 1

  test "selection references normalize ranges and use one-based positions":
    check selectionReference("src/file.nim", point(1, 2)...point(3, 5)) ==
      ("src/file.nim:2:3-4:6", "file.nim:2-4")
    check selectionReference("src/file.nim", point(3, 5)...point(1, 2)) ==
      ("src/file.nim:2:3-4:6", "file.nim:2-4")
    check selectionReference("src/file.nim", point(1, 2)...point(1, 2)) ==
      ("src/file.nim", "file.nim")
    check selectionReference("", point(1, 2)...point(1, 3)) == ("", "")

  test "selection follows the most recently focused editor, including hidden views":
    let firstDoc = newDocument()
    firstDoc.filename = "first.nim"
    let firstEditor = DocumentEditor(currentDocument: firstDoc)
    let firstText = newTextEditorComponent(firstDoc)
    firstEditor.addComponent(firstText)
    firstText.selection = point(0, 0)...point(0, 4)
    let firstView = EditorView(editor: firstEditor)
    firstView.getActiveEditorImpl = proc(view: View): Option[DocumentEditor] =
      view.EditorView.editor.some
    let secondDoc = newDocument()
    secondDoc.filename = "second.nim"
    let secondEditor = DocumentEditor(currentDocument: secondDoc)
    let secondText = newTextEditorComponent(secondDoc)
    secondEditor.addComponent(secondText)
    secondText.selection = point(2, 1)...point(2, 3)
    let secondView = EditorView(editor: secondEditor)
    secondView.getActiveEditorImpl = proc(view: View): Option[DocumentEditor] =
      view.EditorView.editor.some
    let history = ChatHistoryView.new()
    let root = HorizontalLayout(children: @[View(firstView), View(secondView), View(history)],
      activeLeafViewImpl: layoutActiveLeafView)
    let layout = LayoutServiceImpl(layout: root,
      mAllViews: @[View(firstView), View(secondView), View(history)])
    history.updateSelectionReference(layout)
    check history.selectionReference == "first.nim:1:1-1:5"
    root.activeIndex = 2
    history.updateSelectionReference(layout)
    check history.selectionReference == "second.nim:3:2-3:4"
    secondText.selection = point(2, 1)...point(2, 1)
    history.resetDirty()
    history.updateSelectionReference(layout)
    check history.selectionReference == "second.nim"
    check history.dirty
    secondText.selection = point(2, 1)...point(2, 3)
    root.children = @[View(firstView), View(history)]
    root.activeIndex = 1
    history.updateSelectionReference(layout)
    check history.selectionReference == "second.nim:3:2-3:4"
    layout.mAllViews = @[View(firstView), View(history)]
    history.updateSelectionReference(layout)
    check history.selectionReference == "first.nim:1:1-1:5"

  test "selection button appends plaintext to the draft and submitted prompt":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var submitted = ""
      history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
        {.cast(gcsafe).}: submitted = prompt.plainText
      b.historyFrame(history)
      check not b.textPresent("Add selection")
      history.selectionReference = "file.nim:2:3-4:6"
      history.selectionLabel = "Add selection"
      history.draft = "Explain"
      b.historyFrame(history)
      var buttonIndex = -1
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == "Add selection".uiString:
          buttonIndex = index
          break
      require buttonIndex >= 0
      let mouse = b.absoluteNodePos(buttonIndex) + b.frame.nodes[buttonIndex].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      check history.draft == "Explain file.nim:2:3-4:6"
      history.submitPrompt(b)
      b.historyFrame(history)
      check submitted == "Explain file.nim:2:3-4:6"
      check history.draft == ""

  test "managed chat session identity survives view state round trip":
    let history = ChatHistoryView.new()
    history.managedByAgentChat = true
    history.sessionIdentity = ChatSessionIdentity(providerId: "provider",
      sessionId: "session", location: "workspace", context: "project",
      providerName: "Copilot", sessionName: "Project discussion")
    let saved = history.saveState()
    let restored = restoreChatHistory(saved)
    check restored.id == history.id
    check restored.managedByAgentChat
    check restored.sessionIdentity == history.sessionIdentity
    let plain = restoreChatHistory(ChatHistoryView.new().saveState())
    check not plain.managedByAgentChat
    let noSession = ChatHistoryView.new()
    noSession.managedByAgentChat = true
    let restoredList = restoreChatHistory(noSession.saveState())
    check restoredList.managedByAgentChat
    check restoredList.sessionIdentity.providerId == ""
    expect ValueError:
      discard restoreChatHistory(%*{"agentChat":{"providerId":"provider"}})

  test "session descriptions prefer provider titles and otherwise use the first prompt":
    let history = ChatHistoryView.new()
    history.managedByAgentChat = true
    history.sessionIdentity = ChatSessionIdentity(sessionId: "opaque-id", sessionName: "opaque-id")
    check history.sessionDescription() == "New session"
    history.setMessages(@[ChatMessage(id: "prompt", role: User,
      blocks: @[ChatBlock(id: "text", text: "Fix the chat header.\nKeep it compact.")])])
    check history.sessionDescription() == "Fix the chat header."
    history.sessionIdentity.sessionName = "Improve chat navigation"
    check history.sessionDescription() == "Improve chat navigation"
    history.sessionIdentity.sessionName = ""
    history.setMessages(@[ChatMessage(id: "prompt", role: User,
      blocks: @[ChatBlock(id: "text", text: repeat("word ", 25))])])
    check history.sessionDescription() == repeat("word ", 19) & "word..."

  test "connection and activity appear in the header instead of the composer":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.managedByAgentChat = true
      history.statusMessage = "Connected to Copilot"
      history.sessionIdentity = ChatSessionIdentity(providerName: "Copilot",
        sessionName: "Project discussion")
      for (activity, label) in [(ChatActivityUnknown, "Unknown"),
          (ChatActivityIdle, "Idle"), (ChatActivityActive, "Active")]:
        history.setActivity(activity)
        discard b.beginUiFrame(400, 300, UiInputSnapshot())
        b.layoutVertical:
          discard b.size(400, 300)
          history.buildChatHeader(b)
        b.endUiFrame()
        check b.textPresent(label)
        check b.textPresent("Copilot")
        check b.textPresent("Project discussion")
        check not b.textPresent("Connected to Copilot")
        var previousRight = 0.0'f32
        var found = 0
        for index, node in b.frame.nodes:
          if node.debugName in ["chat-sessions", "chat-header-provider",
              "chat-header-session", "chat-header-activity"]:
            let pos = b.absoluteNodePos(index)
            check pos.x >= previousRight
            previousRight = pos.x + node.size.x
            inc found
          if node.debugName == "chat-header-provider":
            let style = b.themeTextStyle(UiStyleIndexDefaultText)
            check b.nodeText(index).textColor.a < style.textColor.a
            if backend == UiBackendType.Graphical:
              check b.nodeText(index).fontSize < style.fontSize
          if node.debugName == "chat-header-session":
            check UiTextFlag.Bold in b.nodeText(index).textFlags
        check found == 4
        b.historyFrame(history)
        check not b.textPresent(label)
        check not b.textPresent("Connected to Copilot")
        check b.textPresent("Send a prompt...")

  test "long and multiline session titles stay on one clipped header line":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for title in ["A long title that exceeds the width of the narrow chat header",
          "A title with\nan explicit\r\nline break"]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        if backend == UiBackendType.Terminal:
          b.defaultText.fontSize = 1
          for style in b.themeTextStyles.mitems:
            style.fontSize = 1
        let history = ChatHistoryView.new()
        history.managedByAgentChat = true
        history.setActivity(ChatActivityActive)
        history.sessionIdentity = ChatSessionIdentity(providerName: "Copilot",
          sessionName: title)
        discard b.beginUiFrame(180, 100, UiInputSnapshot())
        b.layoutVertical:
          discard b.size(180, 100)
          history.buildChatHeader(b)
        b.endUiFrame()
        var session = -1
        var activity = -1
        for index, node in b.frame.nodes:
          if node.debugName == "chat-header-session": session = index
          if node.debugName == "chat-header-activity": activity = index
        require session >= 0 and activity >= 0
        let node = b.frame.nodes[session]
        check WrapText notin node.flags
        check MaskChildren in node.flags
        check node.size.y == b.nodeText(session).fontSize
        check '\n' notin $b.nodeText(session).text
        check '\r' notin $b.nodeText(session).text
        check b.absoluteNodePos(session).x + node.size.x <= b.absoluteNodePos(activity).x
        check b.absoluteNodePos(activity).x + b.frame.nodes[activity].size.x <= 180

  test "activity indicator leaves the prompt field and send button visible":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for width in [400.0'f32, 240.0'f32]:
        for activity in [ChatActivityUnknown, ChatActivityIdle, ChatActivityActive]:
          var b = newBuilder(measureChatText)
          b.backendType = backend
          let history = ChatHistoryView.new()
          history.managedByAgentChat = true
          history.setActivity(activity)
          history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
          b.historyFrame(history, width)
          var fieldFound = false
          var sendFound = false
          for index, node in b.frame.nodes:
            if node.debugName == "textbox":
              fieldFound = true
              let x = b.absoluteNodePos(index).x
              check x >= 0
              check node.size.x >= 40
              check x + node.size.x <= width
            if node.debugName == "chat-send":
              sendFound = true
              let x = b.absoluteNodePos(index).x
              check x >= 0
              check x + node.size.x <= width
          check fieldFound
          check sendFound

  test "composer uses SVG actions ordered send then cancel on a text field background":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for useSvg in [false, true]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        if useSvg:
          b.rasterizeSvgFn = composerSvg
        b.themeStyle(UiStyleIndexPanel).fillColor = rgba(0.2, 0.3, 0.4, 1)
        let history = ChatHistoryView.new()
        history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) = discard
        history.onCancelRequested = proc(view: ChatHistoryView) = discard
        history.setCancelAvailable(true)
        b.historyFrame(history, width = 240)
        var send = -1
        var cancel = -1
        var images = 0
        var composer = -1
        for index, node in b.frame.nodes:
          case node.debugName
          of "chat-send": send = index
          of "chat-cancel": cancel = index
          of "chat-composer": composer = index
          else: discard
          for command in b.nodeCustomCommands(index)[]:
            if command.kind == CmdRawVertices and command.imageId.uint64 == 91:
              inc images
        require send >= 0 and cancel >= 0 and composer >= 0
        for button in [send, cancel]:
          check DrawText notin b.frame.nodes[button].flags
          for node in b.frame.nodes:
            if node.parent == button:
              let style = b.nodeStyle(button)
              check b.frame.nodes[button].size.x == node.size.x + style.paddingX * 2
              check b.frame.nodes[button].size.y == node.size.y + style.paddingY * 2
        check b.absoluteNodePos(cancel).x >= b.absoluteNodePos(send).x + b.frame.nodes[send].size.x
        check b.absoluteNodePos(cancel).y == b.absoluteNodePos(send).y
        check b.absoluteNodePos(cancel).x + b.frame.nodes[cancel].size.x <= 240
        check not b.textPresent("Send")
        check not b.textPresent("Cancel")
        check images == (if useSvg and backend == UiBackendType.Graphical: 2 else: 0)
        let background = b.nodeStyle(composer).fillColor
        let field = b.themeStyle(UiStyleIndexTextField).fillColor
        check background == field

  test "mixed blocks render, resize, and degrade images on terminals":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.setMessages(@[ChatMessage(role: Assistant, blocks: @[
        ChatBlock(kind: Text, text: "A paragraph that wraps when the available width becomes small."),
        ChatBlock(kind: Code, language: "nim", text: "let x = 1\n  echo x"),
        ChatBlock(kind: Output, text: "Build complete"),
        ChatBlock(kind: Image, text: "Sample attachment", imageWidth: 100, imageHeight: 50)
      ])])
      b.historyFrame(history)
      check not b.textPresent("Assistant")
      check b.textPresent("A paragraph that wraps when the available width becomes small.")
      check b.textPresent("Code  /  nim")
      check b.textPresent("let x = 1\n  echo x")
      for index, node in b.frame.nodes:
        if node.debugName == "chat-composer":
          check b.absoluteNodePos(index).y + node.size.y <= 300
        if b.nodeText(index).text == "let x = 1\n  echo x".uiString:
          check b.nodeText(index).fontId == b.themeTextStyle(UiStyleIndexDefaultMono).fontId
      let wideHeight = history.list.itemHeight(0)
      b.historyFrame(history, 100)
      check history.list.itemHeight(0) >= wideHeight
      history.list.setViewportPosition(history.rows.high, 0)
      b.historyFrame(history)
      check b.textPresent(if backend == UiBackendType.Terminal:
        "[Image: Sample attachment]" else: "[Image unavailable: Sample attachment]")

  test "large histories build only nearby blocks and appending preserves the anchor":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var messages: seq[ChatMessage]
    for i in 0 ..< 10000:
      messages.add ChatMessage(role: User, blocks: @[
        ChatBlock(kind: Text, text: "Message " & $i)])
    history.setMessages(messages)
    b.historyFrame(history)
    check b.frame.nodes.len < 200
    check history.atLatest()
    check history.list.visibleItemRange().last == history.rows.high
    history.list.setViewportPosition(5000, -5)
    b.historyFrame(history)
    let before = history.list.getViewportPosition()
    history.appendMessage(ChatMessage(role: User, blocks: @[ChatBlock(text: "New message")]))
    check not history.revealLatest
    b.historyFrame(history)
    check history.list.getViewportPosition() == before
    check b.frame.nodes.len < 200
    var reopened = newBuilder(measureChatText)
    reopened.historyFrame(history)
    check history.list.getViewportPosition() == before
    check reopened.frame.nodes.len < 200
    history.revealLatest = true
    reopened.historyFrame(history)
    check history.atLatest()
    history.appendMessage(ChatMessage(role: User, blocks: @[ChatBlock(text: "At the end")]))
    check history.revealLatest
    reopened.historyFrame(history)
    check history.atLatest()
    check reopened.textPresent("At the end")

  test "initial history and streamed changes follow the bottom":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var messages: seq[ChatMessage]
      for i in 0 ..< 30:
        messages.add ChatMessage(id: "m" & $i, role: Assistant,
          blocks: @[ChatBlock(id: "text", text: "Message " & $i)])
      history.setMessages(messages)
      b.historyFrame(history)
      check history.atLatest()
      check b.textPresent("Message 29")
      check history.insertMessage(ChatMessage(id: "new", role: Assistant,
        blocks: @[ChatBlock(id: "text", text: "New message")]))
      b.historyFrame(history)
      check history.atLatest()
      check b.textPresent("New message")
      check history.updateMessage("new", ChatMessage(role: Assistant,
        blocks: @[ChatBlock(id: "text", text: "Updated message")]))
      b.historyFrame(history)
      check history.atLatest()
      check b.textPresent("Updated message")
      check history.updateBlock("new", "text",
        ChatBlock(kind: Text, text: repeat("Growing response\n", 40)))
      b.historyFrame(history)
      b.historyFrame(history)
      check history.atLatest()
      check abs(history.list.itemViewportTop(history.rows.high) +
        history.list.itemHeight(history.rows.high) - history.list.viewportHeight) <= 1
      check history.insertBlock("new", ChatBlock(id: "last", kind: Text, text: "Final"))
      b.historyFrame(history)
      check history.atLatest()
      check b.textPresent("Final")
      messages.add ChatMessage(id: "snapshot-new", role: Assistant,
        blocks: @[ChatBlock(id: "text", text: "Snapshot new")])
      history.syncMessages(messages)
      b.historyFrame(history)
      check history.atLatest()
      check b.textPresent("Snapshot new")

  test "bottom follows resizing and asynchronous changes to rendered height":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      let contentHeight = new(float32)
      contentHeight[] = 400
      var messages: seq[ChatMessage]
      for i in 0 ..< 30:
        messages.add ChatMessage(id: "m" & $i, role: Assistant,
          blocks: @[ChatBlock(id: "text", text: "Message " & $i)])
      messages.add ChatMessage(id: "changing", role: Assistant,
        blocks: @[ChatBlock(id: "custom", kind: Custom,
          render: proc(b: var UiBuilder, text: string) {.gcsafe, raises: [].} =
            {.cast(gcsafe).}:
              b.debugName("changing-content")
              discard b.fillX().height(contentHeight[]))])
      history.setMessages(messages)
      for i in 0 ..< 3:
        b.historyFrame(history)
      require history.atLatest()
      for size in [(120.0'f32, 150.0'f32), (600.0'f32, 500.0'f32),
          (300.0'f32, 200.0'f32)]:
        contentHeight[] += 300
        for i in 0 ..< 3:
          b.historyFrame(history, width = size[0], height = size[1])
          var viewport = -1
          var lastRow = -1
          for index, node in b.frame.nodes:
            if node.debugName == "anchored-virtual-list-viewport":
              viewport = index
            if node.debugName == "changing-content":
              lastRow = index
          require viewport >= 0 and lastRow >= 0
          while b.frame.nodes[lastRow].parent != viewport:
            lastRow = b.frame.nodes[lastRow].parent
          check abs(b.absoluteNodePos(lastRow).y + b.frame.nodes[lastRow].size.y -
            b.absoluteNodePos(viewport).y - history.list.viewportHeight) <= 1
        check history.atLatest()
        check abs(history.list.itemViewportTop(history.rows.high) +
          history.list.itemHeight(history.rows.high) - history.list.viewportHeight) <= 1
      history.list.setViewportPosition(10, -5)
      b.historyFrame(history)
      require not history.atLatest()
      let before = history.list.getViewportPosition()
      contentHeight[] += 300
      b.historyFrame(history, width = 500, height = 250)
      check not history.atLatest()
      check history.list.getViewportPosition().itemIndex == before.itemIndex
      check history.list.getViewportPosition().pixelOffset == before.pixelOffset

  test "scrolling away from the bottom cancels automatic following":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var messages: seq[ChatMessage]
      for i in 0 ..< 50:
        messages.add ChatMessage(id: "m" & $i, role: Assistant,
          blocks: @[ChatBlock(id: "text", text: "Message " & $i)])
      history.setMessages(messages)
      b.historyFrame(history)
      b.historyFrame(history)
      require history.atLatest()
      var mouse = nuiMath.vec2(0, 0)
      for index, node in b.frame.nodes:
        if node.debugName == "anchored-virtual-list-viewport":
          mouse = b.absoluteNodePos(index) + node.size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        wheel: nuiMath.vec2(0, 10)))
      for i in 0 ..< 5:
        b.historyFrame(history, input = UiInputSnapshot(mouse: mouse))
      check not history.atLatest()
      check not history.revealLatest

  test "latest arrow overlays the list only away from the end and jumps back":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      b.rasterizeSvgFn = composerSvg
      let history = ChatHistoryView.new()
      var messages: seq[ChatMessage]
      for i in 0 ..< 50:
        messages.add ChatMessage(id: "m" & $i, role: Assistant,
          blocks: @[ChatBlock(id: "text", text: "Message " & $i)])
      history.setMessages(messages)
      b.historyFrame(history)
      b.historyFrame(history)
      for node in b.frame.nodes:
        check node.debugName != "chat-latest"
      history.list.setViewportPosition(0, 0)
      history.list.scrollByY(0)
      b.historyFrame(history)
      check not history.atLatest()
      var button = -1
      var list = -1
      for index, node in b.frame.nodes:
        if node.debugName == "chat-latest":
          button = index
        if node.debugName == "chat-history-list":
          list = index
      require button >= 0 and list >= 0
      check DrawText notin b.frame.nodes[button].flags
      for node in b.frame.nodes:
        if node.parent == button:
          let style = b.nodeStyle(button)
          check b.frame.nodes[button].size.x == node.size.x + style.paddingX * 2
          check b.frame.nodes[button].size.y == node.size.y + style.paddingY * 2
      let pos = b.absoluteNodePos(button)
      let size = b.frame.nodes[button].size
      let listPos = b.absoluteNodePos(list)
      let listSize = b.frame.nodes[list].size
      let scrollbarWidth = if backend == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
      check pos.x >= listPos.x + listSize.x * 0.5'f32
      check pos.x + size.x <= listPos.x + listSize.x - scrollbarWidth
      check pos.y >= listPos.y + listSize.y * 0.5'f32
      check pos.y + size.y <= listPos.y + listSize.y
      let mouse = pos + size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      b.historyFrame(history)
      b.historyFrame(history)
      check history.atLatest()
      for node in b.frame.nodes:
        check node.debugName != "chat-latest"

  test "offscreen user prompts pin above history and jump to their original row":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText, backendType = backend)
      if backend == UiBackendType.Terminal:
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
      let height = if backend == UiBackendType.Terminal: 20.0'f32 else: 180.0'f32
      let history = ChatHistoryView.new()
      history.setMessages(@[
        ChatMessage(id: "first", role: User, blocks: @[
          ChatBlock(id: "first-text", text: "First prompt")]),
        ChatMessage(id: "answer1", role: Assistant, blocks: @[
          ChatBlock(id: "answer", text: repeat("First answer\n", 50))]),
        ChatMessage(id: "second", role: User, blocks: @[
          ChatBlock(id: "second-text", text: "Second prompt")]),
        ChatMessage(id: "answer2", role: Assistant, blocks: @[
          ChatBlock(id: "answer", text: repeat("Second answer\n", 50))])])
      proc pinned(b: UiBuilder): int =
        for index, node in b.frame.nodes:
          if node.debugName == "chat-pinned-prompt":
            return index
        -1
      b.historyFrame(history, height = height)
      var pin = b.pinned()
      require pin >= 0
      check b.nodeText(pin).text == "Second prompt".uiString
      var panel = -1
      var shadow = -1
      for index, node in b.frame.nodes:
        if node.debugName == "chat-pinned-prompt-bar":
          panel = index
        if node.debugName == "chat-pinned-prompt-shadow":
          shadow = index
      if backend == UiBackendType.Terminal:
        check shadow == -1
      else:
        require panel >= 0 and shadow >= 0
        check b.absoluteNodePos(shadow).y ==
          b.absoluteNodePos(panel).y + b.frame.nodes[panel].size.y
        check b.frame.nodes[shadow].size.x == b.frame.nodes[panel].size.x
        let commands = b.nodeCustomCommands(shadow)[]
        require commands.len == 5
        for i in 0 ..< commands.len:
          check commands[i].kind == CmdRectFill
          check commands[i].pos.y == i.float32
          check commands[i].size.y == 1
          check commands[i].color.a > 0
          if i > 0:
            check commands[i].color.a < commands[i - 1].color.a
      history.list.setViewportPosition(1, 0)
      history.list.scrollByY(0)
      b.historyFrame(history, height = height)
      pin = b.pinned()
      require pin >= 0
      check b.nodeText(pin).text == "First prompt".uiString
      let mouse = b.absoluteNodePos(pin) + b.frame.nodes[pin].size * 0.5'f32
      let beforeWheel = history.list.getViewportPosition()
      b.historyFrame(history, height = height, input = UiInputSnapshot(mouse: mouse))
      b.historyFrame(history, height = height, input = UiInputSnapshot(mouse: mouse,
        wheel: nuiMath.vec2(0, -2)))
      for i in 0 ..< 5:
        b.historyFrame(history, height = height, input = UiInputSnapshot(mouse: mouse))
      check history.list.getViewportPosition() != beforeWheel
      b.historyFrame(history, height = height, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, height = height, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      b.historyFrame(history, height = height)
      check history.list.visibleItemRange().first == 0
      check b.pinned() == -1
      history.list.setViewportPosition(2, 0)
      history.list.scrollByY(0)
      b.historyFrame(history, height = height)
      check b.pinned() == -1
      history.list.setViewportPosition(3, 0)
      history.list.scrollByY(0)
      b.historyFrame(history, height = height)
      pin = b.pinned()
      require pin >= 0
      check b.nodeText(pin).text == "Second prompt".uiString

  test "a partially visible multi-block prompt is not pinned and long previews are bounded":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    let longPrompt = repeat("A long prompt with unicode café. ", 100)
    history.setMessages(@[
      ChatMessage(id: "prompt", role: User, blocks: @[
        ChatBlock(id: "text", text: longPrompt),
        ChatBlock(id: "image", kind: Image, text: "diagram")]),
      ChatMessage(id: "answer", role: Assistant, blocks: @[
        ChatBlock(id: "text", text: repeat("Response\n", 60))])])
    b.historyFrame(history, width = 250, height = 180)
    var pin = -1
    for index, node in b.frame.nodes:
      if node.debugName == "chat-pinned-prompt":
        pin = index
    require pin >= 0
    let preview = $b.nodeText(pin).text
    check preview.endsWith("...")
    check preview.len < longPrompt.len
    let style = b.themeTextStyle(UiStyleIndexDefaultText)
    let textWidth = b.frame.nodes[pin].size.x - b.nodeStyle(pin).paddingX * 2
    check b.getTextArrangement(preview, style.fontId, style.fontSize, textWidth).size.y <=
      b.getTextArrangement("M", style.fontId, style.fontSize).size.y * 2
    history.list.setViewportPosition(1, 0)
    history.list.scrollByY(0)
    b.historyFrame(history, width = 250, height = 180)
    for node in b.frame.nodes:
      check node.debugName != "chat-pinned-prompt"

  test "updates preserve the reading anchor when scrolled away from the bottom":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var messages: seq[ChatMessage]
    for i in 0 ..< 30:
      messages.add ChatMessage(id: "m" & $i, role: Assistant,
        blocks: @[ChatBlock(id: "text", text: "Message " & $i)])
    history.setMessages(messages)
    b.historyFrame(history)
    history.list.setViewportPosition(10, -5)
    b.historyFrame(history)
    let before = history.list.getViewportPosition()
    let identity = history.rowIdentity(before.itemIndex)
    check not history.atLatest()
    check history.insertMessage(ChatMessage(id: "new", role: Assistant,
      blocks: @[ChatBlock(id: "text", text: "New message")]))
    check history.updateBlock("new", "text", ChatBlock(kind: Text, text: "More"))
    check history.insertMessage(ChatMessage(id: "earlier", role: Assistant,
      blocks: @[ChatBlock(id: "text", text: "Earlier")]), "m0")
    check history.removeMessage("m0")
    check history.rowIdentity(history.list.getViewportPosition().itemIndex) == identity
    messages.insert(ChatMessage(id: "earlier", role: Assistant,
      blocks: @[ChatBlock(id: "text", text: "Earlier")]), 0)
    history.syncMessages(messages)
    b.historyFrame(history)
    let after = history.list.getViewportPosition()
    check history.rowIdentity(after.itemIndex) == identity
    check after.pixelOffset == before.pixelOffset
    check not history.atLatest()

  test "a long final block initially opens at its bottom":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.setMessages(@[ChatMessage(id: "long", role: Assistant,
      blocks: @[ChatBlock(id: "text", kind: Text, text: repeat("Long line\n", 60))])])
    b.historyFrame(history)
    b.historyFrame(history)
    check history.list.itemHeight(history.rows.high) > history.list.viewportHeight
    check history.atLatest()
    check abs(history.list.itemViewportTop(history.rows.high) +
      history.list.itemHeight(history.rows.high) - history.list.viewportHeight) <= 1

  test "empty messages have no sender labels and replacing clears old geometry":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.setMessages(@[ChatMessage(role: Tool, author: "Waiting for tool")])
    b.historyFrame(history)
    check not b.textPresent("Waiting for tool")
    check history.rows.len == 0
    history.setMessages(@[])
    b.historyFrame(history)
    check history.list.visibleItemRange().last == -1
    history.appendMessage(ChatMessage(role: User, blocks: @[ChatBlock(text: "First")]))
    check history.revealLatest
    b.historyFrame(history)
    check b.textPresent("First")

  test "streaming updates target stable IDs and retain expansion and viewport state":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.setMessages(@[
      ChatMessage(id: "message-a", role: Assistant, blocks: @[
        ChatBlock(id: "code-a", kind: Code, text: "initial"),
        ChatBlock(id: "text-a", kind: Text, text: "anchor")]),
      ChatMessage(id: "message-b", role: User, blocks: @[
        ChatBlock(id: "text-b", kind: Text, text: "later")])])
    history.expanded[("message-a", "code-a")] = false
    b.historyFrame(history)
    history.list.setViewportPosition(2, -4)
    b.historyFrame(history)
    let viewport = history.list.getViewportPosition()
    let anchorIdentity = history.rowIdentity(viewport.itemIndex)

    check history.updateBlock("message-a", "code-a",
      ChatBlock(kind: Code, text: "updated content"))
    check history.expanded[("message-a", "code-a")] == false
    check history.updateMessage("message-b",
      ChatMessage(role: Assistant, blocks: @[
        ChatBlock(id: "text-b", kind: Text, text: "updated message")]))
    check history.messages[1].id == "message-b"
    check history.insertBlock("message-a", ChatBlock(id: "new-block", kind: Text,
      text: "inserted"), "text-a")
    check history.insertMessage(ChatMessage(id: "message-new", role: Tool),
      "message-b")
    check history.messages[1].id == "message-new"
    check history.removeBlock("message-a", "text-a")
    check history.removeMessage("message-new")
    let updatedViewport = history.list.getViewportPosition()
    check history.rowIdentity(updatedViewport.itemIndex) == anchorIdentity
    check history.removeMessage("message-b")
    check history.messages.len == 1
    history.expanded[("message-a", "code-a")] = true
    history.list.setViewportPosition(0, 0)
    b.historyFrame(history)
    check b.textPresent("updated content")

  test "only assistant text uses the shared markdown renderer":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for role in [Assistant, User, Tool, System]:
        for kind in [Text, Output, Code]:
          var b = newBuilder(measureChatText)
          b.backendType = backend
          let history = ChatHistoryView.new()
          let content = ChatBlock(id: "text", kind: kind, text: "**Markdown** content")
          discard b.beginUiFrame(400, 300, UiInputSnapshot())
          b.layoutVertical:
            discard b.size(400, 300)
            history.renderChatBlock(b, ChatMessage(id: "message", role: role), content)
          b.endUiFrame()
          var markdown = false
          for node in b.frame.nodes:
            if node.debugName == "chat-agent-markdown":
              markdown = true
              check node.size.y > 0
          check markdown == (role == Assistant and kind == Text)
          check b.textPresent(content.text)

  test "thinking output is visible and stays collapsed across updates":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.setMessages(@[ChatMessage(id: "reply", role: Assistant,
        blocks: @[ChatBlock(id: "thought", kind: Output, title: "Thinking",
          text: "Considering the problem")])])
      b.historyFrame(history)
      check b.textPresent("Thinking")
      check b.textPresent("Considering the problem")
      history.expanded[("reply", "thought")] = false
      check history.updateMessage("reply", ChatMessage(role: Assistant,
        blocks: @[ChatBlock(id: "thought", kind: Output, title: "Thinking",
          text: "Considering the solution")]))
      check not history.expanded[("reply", "thought")]
      b = newBuilder(measureChatText)
      b.backendType = backend
      b.historyFrame(history)
      check b.textPresent("Thinking")
      check not b.textPresent("Considering the solution")

  test "disclosure icons use deferred meshes graphically and triangles on terminals":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      var collapsedVertex: nuiMath.Vec2
      for open in [false, true]:
        var expanded = open
        discard b.beginUiFrame(400, 300, UiInputSnapshot())
        b.node:
          discard b.size(400, 300)
          b.chatDisclosure("Details\nwith a second line", expanded)
        b.endUiFrame()
        var icon = -1
        for index, node in b.frame.nodes:
          if node.debugName == "chat-disclosure-chevron":
            icon = index
            break
        require icon >= 0
        let expectedSize = if backend == UiBackendType.Terminal: 1.0'f32 else: 14.0'f32
        check b.frame.nodes[icon].size == nuiMath.vec2(expectedSize, expectedSize)
        let commands = b.nodeCustomCommands(icon)[]
        if backend == UiBackendType.Terminal:
          check b.nodeText(icon).text == (if open: "▾" else: "▸").uiString
          check commands.len == 0
        else:
          check DrawText notin b.frame.nodes[icon].flags
          require commands.len == 1
          check commands[0].kind == CmdRawVertices
          check commands[0].vertexCoordinatesLocal
          require commands[0].vertexCount > 0
          if open:
            check commands[0].vertexData[0].pos != collapsedVertex
          else:
            collapsedVertex = commands[0].vertexData[0].pos

  test "thinking output is indented past the fixed chevron with a darker background":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      if backend == UiBackendType.Terminal:
        b.defaultText.fontSize = 1
        for style in mitems(b.themeTextStyles):
          style.fontSize = 1
      b.themeStyle(UiStyleIndexPanel).fillColor = rgba(0.4, 0.5, 0.6, 1)
      let history = ChatHistoryView.new()
      let message = ChatMessage(id: "reply", role: Assistant)
      let content = ChatBlock(id: "thought", kind: Output, stepStatus: StepPending,
        title: "Thinking\nacross multiple lines", text: "monospaced details")
      discard b.beginUiFrame(400, 300, UiInputSnapshot())
      b.layoutVertical:
        discard b.size(400, 300)
        history.renderChatBlock(b, message, content, step = true)
      b.endUiFrame()
      var icon = -1
      var output = -1
      var details = -1
      for index, node in b.frame.nodes:
        if node.debugName == "chat-disclosure-chevron":
          icon = index
        if node.debugName == "chat-thinking-output":
          output = index
        if DrawText in node.flags and b.nodeText(index).text == content.text.uiString:
          details = index
      require icon >= 0 and output >= 0 and details >= 0
      check b.absoluteNodePos(output).x >= b.absoluteNodePos(icon).x
      check b.absoluteNodePos(details).x >= b.absoluteNodePos(output).x
      let background = b.nodeStyle(output).fillColor
      let panel = b.themeStyle(UiStyleIndexPanel).fillColor
      check background.r < panel.r and background.g < panel.g and background.b < panel.b
      check background.a == panel.a
      check b.nodeText(details).fontId == b.themeTextStyle(UiStyleIndexDefaultMono).fontId

  test "thinking titles and chevrons brighten on hover or expansion":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      b.themeTextStyle(UiStyleIndexMutedText).fontSize = 10
      b.themeTextStyle(UiStyleIndexMutedText).fontId = UiFontId(7)
      b.themeTextStyle(UiStyleIndexMutedText).textColor =
        b.themeTextStyle(UiStyleIndexDefaultText).textColor
      var expanded = false
      var mouse = nuiMath.vec2(390, 290)
      for state in 0 .. 5:
        checkpoint $backend & " state " & $state
        if state == 3:
          expanded = true
          mouse = nuiMath.vec2(390, 290)
        if state == 5:
          expanded = false
        discard b.beginUiFrame(400, 300, UiInputSnapshot(mouse: mouse))
        b.node:
          discard b.size(400, 300)
          b.chatDisclosure("Thinking", expanded, thinking = true)
        b.endUiFrame()
        let normal = b.themeTextStyle(UiStyleIndexDefaultText)[]
        var expected = normal.textColor
        if state notin 1 .. 4:
          expected.a *= 0.65'f32
        var titleFound = false
        var iconFound = false
        for index, node in b.frame.nodes:
          if DrawText in node.flags and b.nodeText(index).text == "Thinking".uiString:
            titleFound = true
            check b.nodeText(index).textColor == expected
            check b.nodeText(index).fontSize == normal.fontSize
            check b.nodeText(index).fontId == normal.fontId
            if state == 0:
              mouse = b.absoluteNodePos(index) + node.size * 0.5'f32
          if node.debugName == "chat-disclosure-chevron":
            iconFound = true
            if backend == UiBackendType.Terminal:
              check b.nodeText(index).textColor == expected
            else:
              let commands = b.nodeCustomCommands(index)[]
              require commands.len == 1
              check commands[0].color == expected
        check titleFound and iconFound

  test "step status dots use terminal colors and elapsed labels stay inside the row":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for (status, style) in [(StepPending, UiStyleIndexTerminalAnsiBlueText),
          (StepCompleted, UiStyleIndexTerminalAnsiGreenText),
          (StepFailed, UiStyleIndexTerminalAnsiRedText)]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        var expanded = false
        discard b.beginUiFrame(240, 100, UiInputSnapshot())
        b.node:
          discard b.size(240, 100)
          b.chatDisclosure("A long tool step title that wraps", expanded,
            thinking = true, status = status, elapsed = "1m 23s")
        b.endUiFrame()
        var dotFound = false
        var elapsedFound = false
        for index, node in b.frame.nodes:
          if node.debugName == "chat-step-status":
            dotFound = true
            let expected = b.themeTextStyle(style).textColor
            if backend == UiBackendType.Terminal:
              check b.nodeText(index).text == "●".uiString
              check b.nodeText(index).textColor == expected
            else:
              check b.nodeStyle(index).fillColor == expected
              check b.nodeStyle(index).cornerRadius == 3
          if DrawText in node.flags and b.nodeText(index).text == "1m 23s".uiString:
            elapsedFound = true
            check b.absoluteNodePos(index).x + node.size.x <= 240
        check dotFound and elapsedFound

  test "step and run timers preserve timestamps and stop on completion":
    let history = ChatHistoryView.new()
    history.setActivity(ChatActivityActive)
    history.setMessages(@[
      ChatMessage(id: "prompt", role: User, blocks: @[ChatBlock(id: "text", text: "Question")]),
      ChatMessage(id: "tools", role: Tool, blocks: @[
        ChatBlock(id: "a", kind: Output, title: "First", stepStatus: StepCompleted,
          startedAt: 100, finishedAt: 105),
        ChatBlock(id: "b", kind: Output, title: "Second", stepStatus: StepPending,
          startedAt: 106)])])
    check history.stepTimings[("tools", "a")].elapsedLabel(120) == "5s"
    check history.stepTimings[("tools", "b")].elapsedLabel(120) == "14s"
    check history.runTimings["prompt"].elapsedLabel(120) == "20s"
    check history.updateBlock("tools", "b", ChatBlock(kind: Output, title: "Second",
      stepStatus: StepFailed, startedAt: 106, finishedAt: 110))
    check history.stepTimings[("tools", "b")].elapsedLabel(130) == "4s"
    history.setActivity(ChatActivityIdle)
    let finished = history.runTimings["prompt"].finishedAt
    require finished > 0
    let duration = history.runTimings["prompt"].elapsedLabel(finished)
    check history.runTimings["prompt"].elapsedLabel(finished + 10) == duration
    let copied = history.copyChat()
    check copied.stepTimings[("tools", "b")].finishedAt == 110
    check copied.runTimings["prompt"].finishedAt == finished

    history.setActivity(ChatActivityActive)
    history.resetDirty()
    history.updateTimer(200.1)
    check history.dirty
    history.resetDirty()
    history.updateTimer(200.9)
    check not history.dirty
    history.updateTimer(201)
    check history.dirty
    history.setActivity(ChatActivityIdle)
    history.resetDirty()
    history.updateTimer(202)
    check not history.dirty
    check ChatStepTiming().elapsedLabel(100) == "--"

  test "historical run duration spans all step timestamps without counting gaps twice":
    let history = ChatHistoryView.new()
    history.setActivity(ChatActivityIdle)
    history.setMessages(@[ChatMessage(id: "tools", role: Tool, blocks: @[
      ChatBlock(id: "a", kind: Output, startedAt: 100, finishedAt: 110),
      ChatBlock(id: "b", kind: Output, startedAt: 105, finishedAt: 120)])])
    check history.runTimings["tools"].elapsedLabel(500) == "20s"
    check history.stepTimings[("tools", "a")].elapsedLabel(500) == "10s"
    check history.stepTimings[("tools", "b")].elapsedLabel(500) == "15s"

  test "user bubbles are right aligned and agent content has no background or labels":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for width in [400.0'f32, 160.0'f32]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        var customStyle = b.themeStyle(UiStyleIndexSelection)[]
        customStyle.fillColor = rgba(0.1, 0.2, 0.3, 1)
        discard b.setThemeStyle("chat-user-message", customStyle)
        let history = ChatHistoryView.new()
        history.setMessages(@[
          ChatMessage(role: User, author: "You", blocks: @[
            ChatBlock(text: "A user prompt that wraps in a narrow chat panel.")]),
          ChatMessage(role: User, blocks: @[ChatBlock(text: "Hi")]),
          ChatMessage(role: Assistant, author: "Copilot", blocks: @[
            ChatBlock(text: "An answer."), ChatBlock(kind: Output, title: "Details",
              text: "Result")])])
        b.historyFrame(history, width, height = 600)
        check not b.textPresent("You")
        check not b.textPresent("Copilot")
        check not b.textPresent("Prompt")
        var bubble = -1
        var answer = -1
        var shortWidth = 0.0'f32
        var longWidth = 0.0'f32
        for index, node in b.frame.nodes:
          if node.debugName == "chat-user-message":
            bubble = index
            check FillBackground in node.flags
            check b.nodeStyle(index).fillColor == customStyle.fillColor
            check node.size.x > 0
            check b.absoluteNodePos(index).x + node.size.x <= width
            if b.nodeText(index).text == "Hi".uiString:
              shortWidth = node.size.x
            else:
              longWidth = node.size.x
              check node.size.x > width * 0.5
          if node.debugName == "chat-agent-message":
            answer = index
            check FillBackground notin node.flags
        require bubble >= 0 and answer >= 0
        check b.absoluteNodePos(bubble).x > b.absoluteNodePos(answer).x
        check b.absoluteNodePos(bubble).x + b.frame.nodes[bubble].size.x >
          width * 0.8
        check b.textPresent("Details")
        check shortWidth > 0 and shortWidth < longWidth

  test "wrapped user text stays inside its bubble across frames":
    var b = newBuilder(measureWordWrapText)
    let history = ChatHistoryView.new()
    var messages: seq[ChatMessage]
    for i in 0 ..< 80:
      messages.add ChatMessage(id: "u" & $i, role: User, blocks: @[ChatBlock(id: "t",
        text: "fix cursor text color. this seems to currently generate a wrong color for " &
          "thick cursor text, so the character is the same color as the cursor. " & $i)])
      messages.add ChatMessage(id: "a" & $i, role: Assistant, blocks: @[
        ChatBlock(id: "r", text: "Answer " & $i)])
    history.setMessages(messages)
    for frame in 0 ..< 40:
      b.historyFrame(history, [300.0'f32, 500, 220, 220, 640, 260][frame mod 6], height = 400,
        input = UiInputSnapshot(mouse: nuiMath.vec2(50, 100),
          wheel: nuiMath.vec2(0, if frame < 25: 3 else: -3)))
      var bubbles = 0
      for child in 0 ..< b.frame.nodes.len:
        if not ($b.nodeText(child).text).startsWith("fix cursor"):
          continue
        let textTop = b.absoluteNodePos(child).y
        let renderedHeight = b.getTextArrangement(b.nodeText(child),
          b.frame.nodes[child].size.x).size.y
        let textBottom = textTop + max(b.frame.nodes[child].size.y, renderedHeight)
        for index, node in b.frame.nodes:
          if node.debugName == "chat-user-message":
            let top = b.absoluteNodePos(index).y
            if top <= textTop and textTop < top + node.size.y:
              inc bubbles
              check textBottom <= top + node.size.y + 0.5
              check b.absoluteNodePos(child).x + b.frame.nodes[child].size.x <=
                b.absoluteNodePos(index).x + node.size.x + 0.5
      check bubbles > 0

  test "steps open while running, close when done and keep an explicit choice":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.setActivity(ChatActivityActive)
      proc conversation(status: ChatStepStatus): seq[ChatMessage] =
        @[ChatMessage(id: "prompt", role: User, blocks: @[ChatBlock(id: "q", text: "Question")]),
          ChatMessage(id: "reply", role: Assistant, blocks: @[
            ChatBlock(id: "tool", kind: Output, title: "Edit", subtitle: "a.nim",
              stepKind: StepEdit, text: "Tool output", isThinking: true, stepStatus: status)])]
      history.setMessages(conversation(StepPending))
      b.historyFrame(history, height = 800)
      check b.textPresent("Edit  /  a.nim")
      check b.textPresent("Tool output")
      history.setMessages(conversation(StepCompleted))
      b.historyFrame(history, height = 800)
      check b.textPresent("Edit  /  a.nim")
      check not b.textPresent("Tool output")
      var target = -1
      for index in 0 ..< b.frame.nodes.len:
        if b.nodeText(index).text == "Edit  /  a.nim".uiString:
          target = index
      require target >= 0
      let mouse = b.absoluteNodePos(target) + b.frame.nodes[target].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}), height = 800)
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}), height = 800)
      b.historyFrame(history, height = 800)
      b.historyFrame(history, height = 800)
      check b.textPresent("Tool output")
      check history.updateMessage("reply", conversation(StepCompleted)[1])
      b.historyFrame(history, height = 800)
      check b.textPresent("Tool output")

  test "file links show counts and only resolve inside the session directory":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.sessionIdentity.location = "C:\\Work\\proj"
    let message = ChatMessage(id: "reply", role: Assistant)
    let content = ChatBlock(id: "patch", kind: Output, stepStatus: StepPending, title: "apply_patch",
      text: "raw patch", files: @[
        ChatFileRef(path: "C:\\Work\\proj\\src\\a.nim", added: 3, removed: 1, line: 4),
        ChatFileRef(path: "new.nim", change: FileAdded, added: 2, removed: 0)])
    discard b.beginUiFrame(400, 300, UiInputSnapshot())
    b.layoutVertical:
      discard b.size(400, 300)
      history.renderChatBlock(b, message, content, step = true)
    b.endUiFrame()
    check b.textPresent("src/a.nim")
    var nameNode, plusNode = -1
    for index in 0 ..< b.frame.nodes.len:
      if DrawText in b.frame.nodes[index].flags:
        if b.nodeText(index).text == "src/a.nim".uiString: nameNode = index
        if b.nodeText(index).text == "+3".uiString: plusNode = index
    require nameNode >= 0 and plusNode >= 0
    check b.absoluteNodePos(plusNode).y == b.absoluteNodePos(nameNode).y
    check b.absoluteNodePos(plusNode).x >=
      b.absoluteNodePos(nameNode).x + b.frame.nodes[nameNode].size.x
    check b.textPresent("+3")
    check b.textPresent("-1")
    check b.textPresent("new.nim")
    check b.textPresent("new")
    check b.textPresent("Details")
    check not b.textPresent("raw patch")
    check resolveFilePath("C:\\Work\\proj", "src\\..\\a.nim") == "C:/Work/proj/a.nim"
    check resolveFilePath("/work/proj", "/work/proj/x/y.nim") == "/work/proj/x/y.nim"
    check resolveFilePath("/work/proj", "../other/x.nim") == ""
    check resolveFilePath("/work/proj", "/work/project/x.nim") == ""
    check resolveFilePath("/work/proj", "https://example.com/x") == ""
    check resolveFilePath("/work/proj", "file:///work/proj/x") == ""
    check resolveFilePath("", "x.nim") == ""

  test "completed runs collapse into a summary with independently expandable steps":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.setActivity(ChatActivityActive)
      let messages = @[
        ChatMessage(id: "prompt", role: User, blocks: @[
          ChatBlock(id: "question", text: "Question")]),
        ChatMessage(id: "reply", role: Assistant, blocks: @[
          ChatBlock(id: "commentary", text: "I will inspect the project."),
          ChatBlock(id: "thought-a", kind: Output, title: "Thinking A",
            text: "First reasoning", isThinking: true),
          ChatBlock(id: "thought-b", kind: Output, title: "Thinking B",
            text: "Second reasoning", isThinking: true),
          ChatBlock(id: "tool", kind: Output, title: "Read file",
            text: "Tool output", isThinking: true),
          ChatBlock(id: "answer", text: "Final answer")])]
      history.setMessages(messages)
      b.historyFrame(history, height = 800)
      check b.textPresent("Working: 4 steps")
      check b.textPresent("Tool output")
      check not b.textPresent("First reasoning")
      history.setActivity(ChatActivityIdle)
      b.historyFrame(history, height = 800)
      check b.textPresent("Completed 4 steps")
      check b.textPresent("Final answer")
      check not b.textPresent("Thinking A")
      check not b.textPresent("I will inspect the project.")
      check history.rows.len == 3

      for label in ["Completed 4 steps", "Thinking A"]:
        var target = -1
        for index in 0 ..< b.frame.nodes.len:
          if b.nodeText(index).text == label.uiString:
            target = index
            break
        require target >= 0
        let mouse = b.absoluteNodePos(target) + b.frame.nodes[target].size * 0.5'f32
        b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
          mousePressed: {MouseLeft}, mouseDown: {MouseLeft}), height = 800)
        b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
          mouseReleased: {MouseLeft}), height = 800)
        b.historyFrame(history, height = 800)
        check b.textPresent("Thinking A")
        check not b.textPresent("Second reasoning")
        check not b.textPresent("Tool output")
        if label == "Completed 4 steps" and backend == UiBackendType.Graphical:
          for index, row in history.rows:
            if row.run >= 0:
              check history.list.itemHeight(index) <=
                max(14.0'f32, b.themeTextStyle(UiStyleIndexMutedText).fontSize) + 8
      check b.textPresent("First reasoning")
      history.syncMessages(messages)
      b.historyFrame(history, height = 800)
      check b.textPresent("First reasoning")
      check not b.textPresent("Second reasoning")
      let copied = history.copyChat()
      b = newBuilder(measureChatText)
      b.backendType = backend
      b.historyFrame(copied, height = 800)
      check b.textPresent("First reasoning")

  test "past runs collapse separately and streaming completion preserves an outside anchor":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var messages: seq[ChatMessage]
    for i in 0 ..< 20:
      messages.add ChatMessage(id: "p" & $i, role: User,
        blocks: @[ChatBlock(id: "text", text: "Question " & $i)])
      messages.add ChatMessage(id: "t" & $i, role: Tool,
        blocks: @[ChatBlock(id: "output", kind: Output, text: "Tool " & $i)])
      messages.add ChatMessage(id: "a" & $i, role: Assistant,
        blocks: @[ChatBlock(id: "answer", text: "Answer " & $i)])
    history.setActivity(ChatActivityActive)
    history.setMessages(messages)
    b.historyFrame(history)
    require history.thinkingRuns.len == 20
    check not history.expandedRuns["p0"]
    check history.expandedRuns["p19"]
    history.list.setViewportPosition(5, -3)
    b.historyFrame(history)
    let position = history.list.getViewportPosition()
    let identity = history.rowIdentity(position.itemIndex)
    history.setActivity(ChatActivityIdle)
    b.historyFrame(history)
    check history.rowIdentity(history.list.getViewportPosition().itemIndex) == identity
    check history.list.getViewportPosition().pixelOffset == position.pixelOffset
    check not history.revealLatest
    check not history.expandedRuns["p19"]

    history.setActivity(ChatActivityActive)
    let step = history.rows.high - 1
    require history.rows[step].run >= 0
    history.list.setViewportPosition(step, -5)
    history.revealLatest = false
    history.setActivity(ChatActivityIdle)
    let summary = history.list.getViewportPosition()
    check history.rows[summary.itemIndex].content == -2
    check history.thinkingRuns[history.rows[summary.itemIndex].run].id == "p19"
    check summary.pixelOffset == 0

  test "provider callbacks and per-source session errors render through the generic view":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var submitted = ""
    var cancelled = false
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        submitted = prompt.plainText
    history.onCancelRequested = proc(view: ChatHistoryView) {.gcsafe, raises: [].} =
      cancelled = true
    history.draft = "  hello agent  "
    history.submitPrompt(b)
    b.historyFrame(history)
    check submitted == "hello agent"
    check history.draft.len == 0
    check history.messages.len == 0
    history.setCancelAvailable(true)
    history.requestCancel()
    check cancelled

    history.setSessions(@[ChatSessionEntry(id: "session-a", title: "Work",
      source: "OpenCode", status: "running")], loading = true,
      errors = @[ChatSessionSourceError(source: "ACP", message: "offline")])
    history.showSessions = true
    b.sessionFrame(history)
    check b.textPresent("Loading sessions...")
    for frame in 0..3:
      b.sessionFrame(history)
    check b.textPresent("ACP")
    check b.textPresent("offline")
    check b.textPresent("Work")
    check b.textPresent("OpenCode")
    check not b.textPresent("running")

  test "compact grouped session rows align times and support pointer selection":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      block:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        let history = ChatHistoryView.new()
        var selected = ""
        history.onSessionSelected = proc(view: ChatHistoryView, id: string) =
          {.cast(gcsafe).}:
            selected = id
        let updatedAt = 1_700_000_000.0
        let title = "Work " & repeat("long title ", 10) & "\ncontinued"
        history.setSessions(@[ChatSessionEntry(id: "work", title: title,
          source: "ACP", location: "C:\\workspace", updatedAt: updatedAt),
          ChatSessionEntry(id: "untimed", title: "No timestamp", source: "Demo"),
          ChatSessionEntry(id: "more", title: "More work", source: "ACP")])
        for frame in 0..3:
          b.sessionFrame(history)
        check not b.textPresent("C:\\workspace")
        check b.textPresent(fromUnix(updatedAt.int64).local.format("yyyy-MM-dd HH:mm"))
        check b.textPresent("Demo")
        var providers, timestamps: int
        var rowTitles: seq[string]
        for index, node in b.frame.nodes:
          if b.nodeText(index).text == "ACP".uiString:
            inc providers
          if node.debugName == "chat-session-title":
            rowTitles.add $b.nodeText(index).text
          if node.debugName == "chat-session-time":
            inc timestamps
        check providers == 1
        check timestamps == 1
        check rowTitles == @[title.splitWhitespace.join(" "), "More work", "No timestamp"]
        var row = -1
        for index, node in b.frame.nodes:
          if node.debugName == "chat-session-entry":
            row = index
            break
        require row >= 0
        check b.frame.nodes[row].size.x <= 400
        for width in [180.0'f32, 400.0'f32]:
          b.sessionFrame(history, width = width)
          var titleNode, timeNode = -1
          for index, node in b.frame.nodes:
            if node.parent == row:
              if node.debugName == "chat-session-title": titleNode = index
              if node.debugName == "chat-session-time": timeNode = index
          require titleNode >= 0 and timeNode >= 0
          check b.nodeText(timeNode).textColor.a <
            b.themeTextStyle(UiStyleIndexMutedText).textColor.a
          check b.frame.nodes[titleNode].size.y == b.nodeText(titleNode).fontSize
          check b.frame.nodes[row].size.y <= b.nodeText(titleNode).fontSize + 4
          check b.absoluteNodePos(timeNode).x + b.frame.nodes[timeNode].size.x ==
            b.absoluteNodePos(row).x + b.frame.nodes[row].size.x
          check b.absoluteNodePos(titleNode).x + b.frame.nodes[titleNode].size.x <=
            b.absoluteNodePos(timeNode).x
        let mouse = b.absoluteNodePos(row) + b.frame.nodes[row].size * 0.5'f32
        b.sessionFrame(history, UiInputSnapshot(mouse: mouse,
          mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
        b.sessionFrame(history, UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}))
        b.sessionFrame(history)
        check selected == "work"

  test "session times stay inside the tree and refresh requests name their provider":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var refreshed = ""
      history.onProviderSessionsRequested = proc(view: ChatHistoryView, id: string) =
        {.cast(gcsafe).}:
          refreshed = id
      var sessions: seq[ChatSessionEntry]
      for i in 0..<20:
        sessions.add ChatSessionEntry(id: $i, title: "Session " & $i,
          source: "Provider", providerId: "p", updatedAt: 1_700_000_000)
      history.setSessions(sessions)
      history.setSessionProviders(@[ChatSessionProvider(id: "p", label: "Provider",
        connected: true)])
      for frame in 0..3:
        discard b.beginUiFrame(240, 160)
        b.node:
          discard b.size(240, 160)
          history.buildSessionList(b)
        b.endUiFrame()
      var times = 0
      for index, node in b.frame.nodes:
        if node.debugName == "chat-session-time":
          inc times
          check b.absoluteNodePos(index).x + node.size.x <= 240
      check times > 0
      var refresh = -1
      for index, node in b.frame.nodes:
        if node.debugName.startsWith("small-icon-button-refresh") or
            b.nodeText(index).text == "⟳".uiString:
          refresh = index
      require refresh >= 0
      let mouse = b.absoluteNodePos(refresh) + b.frame.nodes[refresh].size * 0.5'f32
      for input in [UiInputSnapshot(mouse: mouse, mousePressed: {MouseLeft}, mouseDown: {MouseLeft}),
          UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}), UiInputSnapshot()]:
        discard b.beginUiFrame(240, 160, input)
        b.node:
          discard b.size(240, 160)
          history.buildSessionList(b)
        b.endUiFrame()
      check refreshed == "p"

  test "checkpoint actions require a provider boundary ID":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onForkRequested = proc(view: ChatHistoryView, messageIndex: int,
        message: ChatMessage) {.gcsafe, raises: [].} = discard
    history.onRestoreCheckpointRequested = proc(view: ChatHistoryView,
        messageIndex: int, message: ChatMessage) {.gcsafe, raises: [].} = discard
    history.setMessages(@[ChatMessage(id: "prompt", role: User,
      blocks: @[ChatBlock(id: "prompt-text", kind: Text, text: "Question")])])

    b.historyFrame(history)
    check not b.textPresent("Fork")
    check not b.textPresent("Restore checkpoint")

    check history.updateMessage("prompt", ChatMessage(id: "prompt", role: User,
      checkpointId: "backend-boundary",
      blocks: @[ChatBlock(id: "prompt-text", kind: Text, text: "Question")]))
    b.historyFrame(history)
    check b.textPresent("Fork")
    check b.textPresent("Restore checkpoint")

  test "session creation presents provider, location and errors":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.onSessionCreateRequested = proc(view: ChatHistoryView,
        providerId, location: string) = discard
    history.setSessionProviders(@[
      ChatSessionProvider(id: "one", label: "Provider one", connected: true, canCreate: true),
      ChatSessionProvider(id: "two", label: "Provider two", connected: true, canCreate: true)],
      "C:\\workspace")
    for frame in 0..3:
      b.sessionFrame(history)
    check b.textPresent("Provider one")
    check b.textPresent("Provider two")
    var newButtons = 0
    for index in 0 ..< b.frame.nodes.len:
      if b.nodeText(index).text == "New session".uiString:
        inc newButtons
    check newButtons == 2
    history.newSessionProvider = "two"
    history.setSessionCreationStatus(false, "Cannot create")
    b.sessionFrame(history)
    check b.textPresent("Working directory (absolute path)")
    check b.textPresent("Cannot create")
    check b.textPresent("Create session")
    check history.newSessionLocation == "C:\\workspace"
    history.setSessionCreationStatus(true)
    b.sessionFrame(history)
    check b.textPresent("Creating session...")
    check not b.textPresent("Create session")
    history.cancelSessionCreation()
    b.sessionFrame(history)
    check b.textPresent("The session may still be created. Refresh the list before retrying.")

  test "providers are sorted by name and unconnected providers offer start":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var started = ""
      history.onSessionProviderStartRequested = proc(view: ChatHistoryView, id: string) =
        {.cast(gcsafe).}:
          started = id
      history.setSessionProviders(@[
        ChatSessionProvider(id: "second", label: "Second"),
        ChatSessionProvider(id: "first", label: "first")])
      for frame in 0..3:
        b.sessionFrame(history)
      var first, second = -1
      for i in 0 ..< b.frame.nodes.len:
        if b.nodeText(i).text == "first".uiString: first = i
        if b.nodeText(i).text == "Second".uiString: second = i
      require first >= 0 and second >= 0
      check b.absoluteNodePos(first).y < b.absoluteNodePos(second).y
      var index = -1
      for i in 0 ..< b.frame.nodes.len:
        if b.nodeText(i).text == "Start".uiString:
          index = i
          if b.absoluteNodePos(i).y > b.absoluteNodePos(second).y:
            break
      require index >= 0
      let mouse = b.absoluteNodePos(index) + b.frame.nodes[index].size * 0.5'f32
      b.sessionFrame(history, UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.sessionFrame(history, UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}))
      b.sessionFrame(history)
      check started == "second"

  test "session list requests providers only when first rendered":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var requests = 0
    history.onSessionsRequested = proc(view: ChatHistoryView, loadMore: bool) =
      {.cast(gcsafe).}:
        inc requests
    history.showSessionList()
    check requests == 0
    for frame in 0..2:
      discard b.beginUiFrame(400, 300, UiInputSnapshot())
      b.node("session-list-test"):
        discard b.size(400, 300)
        history.buildSessionList(b)
      b.endUiFrame()
    check requests == 1

  test "session creation controls dispatch the chosen provider and location":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      var selectedProvider, selectedLocation: string
      history.onSessionCreateRequested = proc(view: ChatHistoryView,
          providerId, location: string) =
        {.cast(gcsafe).}:
          selectedProvider = providerId
          selectedLocation = location
      history.setSessionProviders(@[ChatSessionProvider(id: "fixture", label: "Fixture",
        connected: true, canCreate: true)], "C:\\workspace")
      for frame in 0..3:
        b.sessionFrame(history)
      for label in ["New session", "Create session"]:
        if label == "Create session":
          var focused = false
          for node in b.frame.nodes:
            if node.debugName == "textfield":
              focused = b.requestFocus(node.id)
          require focused
          b.sessionFrame(history, UiInputSnapshot(keysPressed: {KeyEnd}))
          b.sessionFrame(history, UiInputSnapshot(textInput: "\\project"))
        var index = -1
        for i in 0 ..< b.frame.nodes.len:
          if b.nodeText(i).text == label.uiString:
            index = i
            break
        require index >= 0
        let mouse = b.absoluteNodePos(index) + b.frame.nodes[index].size * 0.5'f32
        b.sessionFrame(history, UiInputSnapshot(mouse: mouse,
          mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
        b.sessionFrame(history, UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}))
        b.sessionFrame(history)
      check selectedProvider == "fixture"
      check selectedLocation == "C:\\workspace\\project"

  test "interaction blocks preserve choices and distinguish free-form, reject, and cancel":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var received = ChatInteractionResponse()
    history.onInteractionResponded = proc(view: ChatHistoryView,
        messageId, blockId: string, response: ChatInteractionResponse)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        received = response
    history.setMessages(@[ChatMessage(id: "message-a", role: Assistant, blocks: @[
      ChatBlock(id: "interaction-a", kind: Interaction, title: "Permission",
        text: "Run the requested operation?", choices: @[
          ChatInteractionChoice(id: "allow-once", label: "Allow once")],
        allowFreeform: true, allowReject: true, allowCancel: true)])])
    b.historyFrame(history)
    check b.textPresent("Allow once")
    check b.textPresent("Submit answer")
    check b.textPresent("Reject")
    check b.textPresent("Cancel request")

    history.requestInteractionResponse("message-a", "interaction-a",
      ChatInteractionResponse(choiceId: "allow-once"))
    check received.choiceId == "allow-once"
    history.requestInteractionResponse("message-a", "interaction-a",
      ChatInteractionResponse(freeform: "because"))
    check received.freeform == "because"
    history.requestInteractionResponse("message-a", "interaction-a",
      ChatInteractionResponse(rejected: true))
    check received.rejected
    history.requestInteractionResponse("message-a", "interaction-a",
      ChatInteractionResponse(cancelled: true))
    check received.cancelled

  test "forms validate typed values and optional fields":
    let fields = @[
      ChatFormField(id: "text", kind: FormText, required: true,
        minLength: some(2), maxLength: some(3)),
      ChatFormField(id: "count", kind: FormInteger, required: true,
        minimum: some(1.0), maximum: some(4.0)),
      ChatFormField(id: "ratio", kind: FormNumber),
      ChatFormField(id: "enabled", kind: FormBoolean, required: true),
      ChatFormField(id: "choice", kind: FormSelect, required: true,
        choices: @[ChatInteractionChoice(id: "a"), ChatInteractionChoice(id: "b")]),
      ChatFormField(id: "topics", kind: FormMultiSelect, minItems: some(1),
        maxItems: some(2), choices: @[ChatInteractionChoice(id: "a"),
          ChatInteractionChoice(id: "b")])]
    check validateChatForm(fields, %*{"text": "éa", "count": 2, "enabled": false,
      "choice": "a", "topics": ["b"]}).len == 0
    check validateChatForm(fields, %*{"text": "é", "count": 5, "enabled": "false",
      "choice": "missing", "topics": ["a", "a"], "extra": 1}).len == 6
    check validateChatForm(fields, %*{"text": "ok", "count": 2.5,
      "enabled": false, "choice": "a", "topics": []}).len == 2
    check validateChatForm(fields, %*{}).len == 4
    let large = @[ChatFormField(id: "value", kind: FormInteger,
      maximum: some(9007199254740992.0))]
    check validateChatForm(large, %*{"value": 9007199254740993'i64}).len == 1

  test "form overlay validates and submits structured data":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var received: JsonNode
    history.onInteractionResponded = proc(view: ChatHistoryView,
        messageId, blockId: string, response: ChatInteractionResponse) =
      {.cast(gcsafe).}: received = response.formValues
    let form = ChatBlock(id: "form", kind: Interaction, overlay: true, isForm: true,
      title: "Agent question", text: "Choose an option.", allowReject: true, allowCancel: true,
      formFields: @[ChatFormField(id: "name", label: "Name", kind: FormText,
        required: true, minLength: some(1))])
    history.setMessages(@[ChatMessage(id: "message", role: System, blocks: @[form])])
    b.historyFrame(history)
    check b.textPresent("Decline")
    check b.textPresent("Cancel request")
    var submit = -1
    for index in 0 ..< b.frame.nodes.len:
      if b.nodeText(index).text == "Submit".uiString:
        submit = index
        break
    require submit >= 0
    let mouse = b.absoluteNodePos(submit) + b.frame.nodes[submit].size * 0.5'f32
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    b.flushNextFrameActions()
    b.historyFrame(history)
    check received == nil
    check b.textPresent("Text is too short.")
    let draft = history.formDraft("message", form)
    draft.fields["name"].text = "Example"
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    b.flushNextFrameActions()
    require received != nil
    check received == %*{"name": "Example"}

  test "connection forms render on the session list and survive session changes":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    var received = ""
    history.onConnectionInteractionResponded = proc(view: ChatHistoryView,
        messageId, blockId: string, response: ChatInteractionResponse) =
      {.cast(gcsafe).}: received = messageId
    let form = ChatBlock(id: "form", kind: Interaction, overlay: true, isForm: true,
      title: "Connection question", allowReject: true, allowCancel: true,
      formFields: @[ChatFormField(id: "name", label: "Name", kind: FormText, required: true)])
    history.setConnectionInteractions(@[ChatMessage(id: "connection", role: System, blocks: @[form])])
    history.showSessionList()
    b.sessionListFrame(history)
    check b.textPresent("Connection question")
    check b.textPresent("Submit")
    history.formDraft("connection", form).fields["name"].text = "Saved draft"
    history.showConversation()
    history.setMessages(@[ChatMessage(id: "session", role: User,
      blocks: @[ChatBlock(id: "text", kind: Text, text: "hello")])])
    b.historyFrame(history)
    check b.textPresent("Connection question")
    check history.formDraft("connection", form).fields["name"].text == "Saved draft"
    history.showSessionList()
    b.sessionListFrame(history)
    var submit = -1
    for index in 0 ..< b.frame.nodes.len:
      if b.nodeText(index).text == "Submit".uiString:
        submit = index
        break
    require submit >= 0
    let mouse = b.absoluteNodePos(submit) + b.frame.nodes[submit].size * 0.5'f32
    b.sessionListFrame(history, input = UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    b.sessionListFrame(history, input = UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    b.flushNextFrameActions()
    check received == "connection"
    history.setConnectionInteractions(@[])
    check not history.formDrafts.hasKey(("connection", "form"))

  test "form choice and permission overlays share navigation and retain drafts":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      if backend == UiBackendType.Terminal:
        b.defaultText.fontSize = 1
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
        for style in b.themeStyles.mitems:
          style.paddingX = 0
          style.paddingY = 0
      let history = ChatHistoryView.new()
      var received: JsonNode
      var receivedMessage = ""
      history.onInteractionResponded = proc(view: ChatHistoryView,
          messageId, blockId: string, response: ChatInteractionResponse) =
        {.cast(gcsafe).}:
          received = response.formValues
          receivedMessage = messageId
      let form = ChatBlock(id: "form", kind: Interaction, overlay: true, isForm: true,
        title: "Question", allowReject: true, allowCancel: true,
        formFields: @[ChatFormField(id: "strategy", label: "Strategy",
          kind: FormSelect, required: true,
          choices: @[ChatInteractionChoice(id: "small", label: "Small"),
            ChatInteractionChoice(id: "large", label: "Large")])])
      history.setMessages(@[
        ChatMessage(id: "form-message", role: System, blocks: @[form]),
        ChatMessage(id: "permission", role: System, blocks: @[
          ChatBlock(id: "permission-block", kind: Interaction, overlay: true,
            title: "Permission", allowReject: true)])])
      b.historyFrame(history)
      var choice = -1
      for index in 0 ..< b.frame.nodes.len:
        if b.nodeText(index).text == "[ ] Small".uiString:
          choice = index
          break
      require choice >= 0
      let mouse = b.absoluteNodePos(choice) + b.frame.nodes[choice].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      b.historyFrame(history)
      check b.textPresent("[x] Small")
      history.cycleOverlay(1)
      b.historyFrame(history)
      check b.textPresent("Permission")
      history.cycleOverlay(-1)
      b.historyFrame(history)
      check b.textPresent("[x] Small")
      var submit = -1
      for index in 0 ..< b.frame.nodes.len:
        if b.nodeText(index).text == "Submit".uiString:
          submit = index
          break
      require submit >= 0
      let submitMouse = b.absoluteNodePos(submit) + b.frame.nodes[submit].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: submitMouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: submitMouse,
        mouseReleased: {MouseLeft}))
      b.flushNextFrameActions()
      check receivedMessage == "form-message"
      check received == %*{"strategy": "small"}

  test "pending interaction overlays history just above the composer":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.onInteractionResponded = proc(view: ChatHistoryView,
          messageId, blockId: string, response: ChatInteractionResponse) = discard
      history.setMessages(@[
        ChatMessage(id: "history", role: Assistant,
          blocks: @[ChatBlock(id: "text", text: "History")]),
        ChatMessage(id: "pending", role: System,
          blocks: @[ChatBlock(id: "request", kind: Interaction, overlay: true,
            title: "Permission", text: "Run tool?", allowReject: true)])])
      for draft in ["", repeat("Long wrapped prompt ", 8), "Short"]:
        history.draft = draft
        for frame in 0..1:
          b.historyFrame(history)
          check history.rows.len == 1
          check b.textPresent("Permission")
          check b.textPresent("Reject")
          var overlayBottom = -1.0'f32
          var composerTop = -1.0'f32
          for index, node in b.frame.nodes:
            if node.debugName == "chat-interaction-overlay":
              overlayBottom = b.absoluteNodePos(index).y + node.size.y
              check node.size.y > 0
            if node.debugName == "chat-composer":
              composerTop = b.absoluteNodePos(index).y
          check overlayBottom >= 0
          check overlayBottom <= composerTop
          check composerTop - overlayBottom <= 8
      check history.removeMessage("pending")
      b.historyFrame(history)
      check not b.textPresent("Permission")

  test "interaction titles stay above details with or without navigation":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for count in [1, 2]:
        for form in [false, true]:
          checkpoint $backend & " count=" & $count & " form=" & $form
          var b = newBuilder(measureChatText)
          b.backendType = backend
          if backend == UiBackendType.Terminal:
            b.defaultText.fontSize = 1
            for style in b.themeTextStyles.mitems:
              style.fontSize = 1
            for style in b.themeStyles.mitems:
              style.paddingX = 0
              style.paddingY = 0
          let history = ChatHistoryView.new()
          history.onInteractionResponded = proc(view: ChatHistoryView,
              messageId, blockId: string, response: ChatInteractionResponse) = discard
          var requests = @[ChatMessage(id: "first", role: System,
            blocks: @[ChatBlock(id: "request", kind: Interaction, overlay: true,
              isForm: form, title: "Agent request with a long wrapping title", text: "Request details",
              allowReject: true, allowCancel: true)])]
          if count == 2:
            requests.add ChatMessage(id: "second", role: System, blocks: @[
              ChatBlock(id: "other", kind: Interaction, overlay: true, title: "Other")])
          history.setMessages(requests)
          b.historyFrame(history, width = 160)
          var title = -1
          var details = -1
          var header = -1
          var body = -1
          for index, node in b.frame.nodes:
            if b.nodeText(index).text == "Agent request with a long wrapping title".uiString:
              title = index
            if b.nodeText(index).text == "Request details".uiString:
              body = index
            if node.debugName == "chat-interaction-header":
              header = index
            if node.debugName == "chat-interaction-details":
              details = index
          require title >= 0 and header >= 0 and details >= 0 and body >= 0
          check b.frame.nodes[title].size.y > 0
          check b.frame.nodes[header].size.y > 0
          let titleBottom = b.absoluteNodePos(title).y + b.frame.nodes[title].size.y
          let headerBottom = b.absoluteNodePos(header).y + b.frame.nodes[header].size.y
          check titleBottom <= headerBottom
          check headerBottom <= b.absoluteNodePos(details).y
          check titleBottom <= b.absoluteNodePos(body).y

  test "permission header and decisions stay visible while only details scroll":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for width in [400.0'f32, 240.0'f32]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        if backend == UiBackendType.Terminal:
          b.defaultText.fontSize = 1
          for style in b.themeTextStyles.mitems:
            style.fontSize = 1
          b.defaultStyle.paddingX = 0
          b.defaultStyle.paddingY = 0
          for style in b.themeStyles.mitems:
            style.paddingX = 0
            style.paddingY = 0
        let history = ChatHistoryView.new()
        history.onInteractionResponded = proc(view: ChatHistoryView,
            messageId, blockId: string, response: ChatInteractionResponse) = discard
        history.setMessages(@[ChatMessage(id: "pending", role: System,
          blocks: @[ChatBlock(id: "request", kind: Interaction, overlay: true,
            title: "Permission: execute", text: repeat("Long command details\n", 40),
            choices: @[ChatInteractionChoice(id: "once", label: "Allow once"),
              ChatInteractionChoice(id: "always", label: "Always allow")],
            allowReject: true)])])
        let height = 120.0'f32
        b.historyFrame(history, width, height = height)
        var overlay = -1
        var details = -1
        var composer = -1
        var positions: seq[nuiMath.Vec2]
        for index, node in b.frame.nodes:
          case node.debugName
          of "chat-interaction-overlay": overlay = index
          of "chat-interaction-details": details = index
          of "chat-composer": composer = index
          else: discard
        require overlay >= 0 and details >= 0 and composer >= 0
        let top = b.absoluteNodePos(overlay).y
        let bottom = top + b.frame.nodes[overlay].size.y
        check top >= 0
        check bottom <= b.absoluteNodePos(composer).y
        check b.frame.nodes[details].size.y > 0
        var detailBefore = 0.0'f32
        for label in ["Permission: execute", "Allow once", "Always allow", "Reject"]:
            var found = false
            for index, node in b.frame.nodes:
              if DrawText in node.flags and b.nodeText(index).text == label.uiString:
                found = true
                let pos = b.absoluteNodePos(index)
                positions.add pos
                check pos.y >= top
                check pos.y + node.size.y <= bottom
                check pos.x >= 0
                check pos.x + node.size.x <= width
            check found
        for index, node in b.frame.nodes:
          if DrawText in node.flags and
              b.nodeText(index).text == history.messages[0].blocks[0].text.uiString:
            detailBefore = b.absoluteNodePos(index).y
        let mouse = b.absoluteNodePos(details) + b.frame.nodes[details].size * 0.5'f32
        b.historyFrame(history, width, input = UiInputSnapshot(mouse: mouse), height = height)
        b.historyFrame(history, width, input = UiInputSnapshot(mouse: mouse,
          wheel: nuiMath.vec2(0, -3)), height = height)
        var position = 0
        for label in ["Permission: execute", "Allow once", "Always allow", "Reject"]:
          for index, node in b.frame.nodes:
            if DrawText in node.flags and b.nodeText(index).text == label.uiString:
              check b.absoluteNodePos(index) == positions[position]
              inc position
        check position == 4
        var scrolled = false
        for index, node in b.frame.nodes:
          if DrawText in node.flags and
              b.nodeText(index).text == history.messages[0].blocks[0].text.uiString:
            scrolled = b.absoluteNodePos(index).y < detailBefore
        check scrolled

  test "overlay decision buttons dispatch the selected request":
    for label in ["Allow once", "Always allow", "Reject"]:
      var b = newBuilder(measureChatText)
      let history = ChatHistoryView.new()
      var received = ChatInteractionResponse()
      var receivedIds: tuple[message, content: string]
      history.onInteractionResponded = proc(view: ChatHistoryView,
          messageId, blockId: string, response: ChatInteractionResponse) =
        {.cast(gcsafe).}:
          received = response
          receivedIds = (messageId, blockId)
      history.setMessages(@[ChatMessage(id: "pending", role: System,
        blocks: @[ChatBlock(id: "request", kind: Interaction, overlay: true,
          title: "Permission", text: repeat("Run tool?\n", 40), allowReject: true,
          choices: @[ChatInteractionChoice(id: "once", label: "Allow once"),
            ChatInteractionChoice(id: "always", label: "Always allow")])])])
      b.historyFrame(history)
      b.historyFrame(history)
      b.flushNextFrameActions()
      check receivedIds == ("", "")
      b.historyFrame(history)
      var buttonIndex = -1
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == label.uiString:
          buttonIndex = index
          break
      require buttonIndex >= 0
      let buttonPos = b.absoluteNodePos(buttonIndex)
      let buttonSize = b.frame.nodes[buttonIndex].size
      let mouse = buttonPos + buttonSize * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      b.flushNextFrameActions()
      check receivedIds == ("pending", "request")
      if label == "Reject":
        check received.rejected
      elif label == "Always allow":
        check received.choiceId == "always"
      else:
        check received.choiceId == "once"

  test "pending overlays cycle and keep their selection as requests change":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      checkpoint $backend
      var b = newBuilder(measureChatText)
      b.backendType = backend
      if backend == UiBackendType.Terminal:
        b.defaultText.fontSize = 1
        for style in b.themeTextStyles.mitems:
          style.fontSize = 1
        b.defaultStyle.paddingX = 0
        b.defaultStyle.paddingY = 0
        for style in b.themeStyles.mitems:
          style.paddingX = 0
          style.paddingY = 0
      let history = ChatHistoryView.new()
      var receivedIds: tuple[message, content: string]
      history.onInteractionResponded = proc(view: ChatHistoryView,
          messageId, blockId: string, response: ChatInteractionResponse) =
        {.cast(gcsafe).}:
          receivedIds = (messageId, blockId)
      let permission = ChatMessage(id: "permission", role: System,
        blocks: @[ChatBlock(id: "permission-block", kind: Interaction,
          overlay: true, title: "Permission", allowReject: true)])
      let form = ChatMessage(id: "form", role: System,
        blocks: @[ChatBlock(id: "form-block", kind: Interaction,
          overlay: true, title: "Question", allowCancel: true)])
      history.setMessages(@[permission, form])
      b.historyFrame(history)
      check b.textPresent("Permission")
      check b.textPresent("1/2")
      check not b.textPresent("Question")

      var next = -1
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == ">".uiString:
          next = index
          break
      require next >= 0
      var previous = -1
      var header = -1
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == "<".uiString:
          previous = index
        if node.debugName == "chat-interaction-header":
          header = index
      require previous >= 0 and header >= 0
      let headerPos = b.absoluteNodePos(header)
      let nextPos = b.absoluteNodePos(next)
      check b.absoluteNodePos(previous).x < nextPos.x
      check nextPos.x + b.frame.nodes[next].size.x <=
        headerPos.x + b.frame.nodes[header].size.x
      check nextPos.y >= headerPos.y
      check nextPos.y + b.frame.nodes[next].size.y <=
        headerPos.y + b.frame.nodes[header].size.y
      let mouse = b.absoluteNodePos(next) + b.frame.nodes[next].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: mouse,
        mouseReleased: {MouseLeft}))
      b.flushNextFrameActions()
      b.historyFrame(history)
      check b.textPresent("Question")
      check b.textPresent("2/2")
      check not b.textPresent("Permission")

      var cancel = -1
      for index, node in b.frame.nodes:
        if b.nodeText(index).text == "Cancel request".uiString:
          cancel = index
          break
      require cancel >= 0
      let cancelMouse = b.absoluteNodePos(cancel) + b.frame.nodes[cancel].size * 0.5'f32
      b.historyFrame(history, input = UiInputSnapshot(mouse: cancelMouse,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.historyFrame(history, input = UiInputSnapshot(mouse: cancelMouse,
        mouseReleased: {MouseLeft}))
      b.flushNextFrameActions()
      check receivedIds == ("form", "form-block")
      check history.insertMessage(ChatMessage(id: "new", role: System,
        blocks: @[ChatBlock(id: "new-block", kind: Interaction,
          overlay: true, title: "Another request")]), beforeId = "permission")
      b.historyFrame(history)
      check b.textPresent("Question")
      check b.textPresent("3/3")
      history.cycleOverlay(1)
      b.historyFrame(history)
      check b.textPresent("Another request")
      history.cycleOverlay(-1)
      check history.removeMessage("permission")
      b.historyFrame(history)
      check b.textPresent("Question")
      check b.textPresent("2/2")
      check history.removeMessage("new")
      b.historyFrame(history)
      check not b.textPresent("1/1")
      check history.removeMessage("form")
      b.historyFrame(history)
      check not b.textPresent("Question")

  test "borrowed images preserve aspect ratio and custom blocks use their renderer":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.setMessages(@[ChatMessage(role: Assistant, blocks: @[
      ChatBlock(kind: Image, image: UiImageId(123), imageWidth: 400, imageHeight: 100,
        text: "Borrowed attachment", premultipliedAlpha: true),
      ChatBlock(kind: Custom, text: "Custom payload",
        render: proc(b: var UiBuilder, text: string) {.gcsafe, raises: [].} =
          discard b.fillX().fitY().text(text))
    ])])
    b.historyFrame(history, 200)
    var found = false
    for index in 0 ..< b.frame.nodes.len:
      for command in b.nodeCustomCommands(index)[]:
        if command.kind == CmdImage and command.imageId.uint64 == 123:
          found = true
          check command.size.x <= 200
          check command.size.y == command.size.x / 4
          check command.premultipliedAlpha
    check found
    check b.textPresent("Custom payload")

  test "owned images upload lazily, render, and release their texture with the last reference":
    let previousServices = gServices
    gServices = Services()
    let platformService = PlatformService()
    gServices.addService(platformService)
    var destroyed: seq[uint64]
    let platform = Platform(backend: Backend.Gui)
    platform.loadImageImpl = proc(self: Platform, data: string): LoadedImage =
      LoadedImage(image: UiImageId(77), width: 1, height: 1)
    platform.destroyImageImpl = proc(self: Platform, image: UiImageId) =
      {.cast(gcsafe).}:
        destroyed.add image.uint64
    platformService.setPlatform(platform)
    gServices.waitForServices()
    defer: gServices = previousServices
    let before = retainedImageBytes()
    var image = newChatImage("image/png",
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
    require image.state == ImagePending
    block:
      var b = newBuilder(measureChatText)
      let history = ChatHistoryView.new()
      history.setMessages(@[ChatMessage(role: Assistant, blocks: @[
        ChatBlock(kind: Image, text: "Inline", owned: image)])])
      b.historyFrame(history, 200)
      check image.state == ImageLoaded
      var found = false
      for index in 0 ..< b.frame.nodes.len:
        for command in b.nodeCustomCommands(index)[]:
          found = found or (command.kind == CmdImage and command.imageId.uint64 == 77)
      check found
      check retainedImageBytes() == before + 4
    image = nil
    GC_fullCollect()
    check destroyed == @[77'u64]
    check retainedImageBytes() == before

  test "composer submits only through its provider callback and remains within the viewport":
    var b = newBuilder(measureChatText)
    let history = ChatHistoryView.new()
    history.managedByAgentChat = true
    history.setActivity(ChatActivityIdle)
    var submittedPrompt = ""
    history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt)
        {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        submittedPrompt = prompt.plainText
    b.historyFrame(history)
    var focused = false
    for node in b.frame.nodes:
      if node.debugName == "textbox":
        focused = b.requestFocus(node.id)
    require focused
    b.historyFrame(history, input = UiInputSnapshot(textInput: "Test local input"))
    check history.draft == "Test local input"
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyEnter}, modsDown: {ModShift}))
    b.historyFrame(history, input = UiInputSnapshot(textInput: "second line"))
    check history.draft == "Test local input\nsecond line"
    check history.messages.len == 0
    check submittedPrompt == ""
    b.historyFrame(history, input = UiInputSnapshot(keysPressed: {KeyEnter}, textInput: "\n"))
    check history.draft.len == 0
    check submittedPrompt == ""
    b.historyFrame(history)
    check submittedPrompt == "Test local input\nsecond line"
    b.historyFrame(history)
    check not b.textPresent("Message added locally. No AI agent is connected.")

  test "submitting a prompt cannot change rows during deferred list rendering":
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for action in ["enter", "send", "cancel"]:
        var b = newBuilder(measureChatText)
        b.backendType = backend
        b.rasterizeSvgFn = composerSvg
        let history = ChatHistoryView.new()
        history.setActivity(ChatActivityActive)
        history.setMessages(@[
          ChatMessage(id: "question", role: User,
            blocks: @[ChatBlock(id: "text", text: "Question")]),
          ChatMessage(id: "work", role: Tool, blocks: @[
            ChatBlock(id: "one", text: "First step"),
            ChatBlock(id: "two", text: "Second step"),
            ChatBlock(id: "three", text: "Third step")]),
          ChatMessage(id: "answer", role: Assistant,
            blocks: @[ChatBlock(id: "text", text: "Answer")])])
        history.onPromptSubmitted = proc(view: ChatHistoryView, prompt: ChatPrompt) =
          view.appendMessage(ChatMessage(id: "next", role: User,
            blocks: @[ChatBlock(id: "text", text: prompt.plainText)]))
        history.onCancelRequested = proc(view: ChatHistoryView) =
          view.appendMessage(ChatMessage(id: "next", role: User,
            blocks: @[ChatBlock(id: "text", text: "Cancelled")]))
        history.setCancelAvailable(action == "cancel")
        history.draft = "Next question"
        b.historyFrame(history, height = 800)
        require history.rows.len == 6
        if action == "enter":
          require b.requestFocus(history.promptNodeId)
          b.historyFrame(history, height = 800,
            input = UiInputSnapshot(keysPressed: {KeyEnter}))
        else:
          var button = -1
          for index in 0 ..< b.frame.nodes.len:
            if b.frame.nodes[index].debugName == "chat-" & action:
              button = index
              break
          require button >= 0
          let mouse = b.absoluteNodePos(button) + b.frame.nodes[button].size * 0.5'f32
          b.historyFrame(history, height = 800, input = UiInputSnapshot(mouse: mouse,
            mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
          b.historyFrame(history, height = 800, input = UiInputSnapshot(mouse: mouse,
            mouseReleased: {MouseLeft}))
        check history.draft == (if action == "cancel": "Next question" else: "")
        check history.messages.len == 3
        b.historyFrame(history, height = 800)
        check history.messages.len == 4
        check history.rows.len == 4
        check b.textPresent(if action == "cancel": "Cancelled" else: "Next question")

suite "Chat Markdown scrolling":
  test "parsed streaming revisions remain aligned to the bottom":
    let previousServices = gServices
    gServices = Services()
    let platformService = PlatformService()
    gServices.addService(platformService)
    platformService.setPlatform(Platform())
    let files = newVFSInMemory()
    const injections = staticRead("../../languages/markdown/queries/injections.scm")
    waitFor files.write("app://languages/markdown/queries/injections.scm", injections)
    gServices.addService(VFSService(vfs: files))
    gServices.waitForServices()
    init_module_markdown_renderer()
    defer:
      clearMarkdownCache()
      gServices = previousServices
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureChatText)
      b.backendType = backend
      let history = ChatHistoryView.new()
      history.setMessages(@[ChatMessage(id: "reply", role: Assistant,
        blocks: @[ChatBlock(id: "text", text: "# First")])])
      for revision in 0 ..< 3:
        let label = "Revision " & $revision
        let text = repeat("# Heading\n\n", 30 + revision * 10) & "# " & label
        check history.updateBlock("reply", "text", ChatBlock(kind: Text, text: text))
        var parsed = false
        for i in 0 ..< 2000:
          b.historyFrame(history, width = 200 + revision.float32 * 50,
            height = 150 + revision.float32 * 30)
          check history.atLatest()
          var viewport = -1
          for index, node in b.frame.nodes:
            if node.debugName == "anchored-virtual-list-viewport":
              viewport = index
          require viewport >= 0
          var rowBottom = 0.0'f32
          for node in b.frame.nodes:
            if node.parent == viewport:
              rowBottom = max(rowBottom, node.pos.y + node.size.y)
          check abs(rowBottom - history.list.viewportHeight) <= 1
          var rendered = ""
          for index in 0 ..< b.frame.nodes.len:
            rendered.add $b.nodeText(index).text
          parsed = label in rendered and "# " & label notin rendered
          if parsed and history.atLatest():
            break
          waitFor sleepAsync(1)
        require parsed
        check history.atLatest()
        check abs(history.list.itemViewportTop(history.rows.high) +
          history.list.itemHeight(history.rows.high) - history.list.viewportHeight) <= 1
