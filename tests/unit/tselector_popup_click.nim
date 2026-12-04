discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib $options $file"
"""

include ../../modules/selector_popup/widget_builder_selector_popup
import std/unittest
import nuigi/core/vecmath as nuiMath

proc measureSelectorPopupText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
    {.raises: [].} =
  result.size = nuiMath.vec2(0, 0)

proc selectorPopupRowClickFrame(builder: var UiBuilder,
    input: UiInputSnapshot): bool =
  discard builder.beginUiFrame(100, 100, input)
  builder.node("row"):
    discard builder.size(100, 100)
    if builder.wasClicked(includeChildren = true):
      result = builder.wasDoubleClicked(includeChildren = true)
  builder.endUiFrame()

suite "Selector popup row clicks":
  test "accepts a row on double-click across press and release frames":
    var builder = newBuilder(measureSelectorPopupText)
    let mouse = nuiMath.vec2(10, 10)

    discard builder.selectorPopupRowClickFrame(UiInputSnapshot(mouse: mouse))
    discard builder.selectorPopupRowClickFrame(
      UiInputSnapshot(mouse: mouse, mousePressed: {MouseLeft},
        mouseDown: {MouseLeft}, mouseClickCount: 1))
    check not builder.selectorPopupRowClickFrame(
      UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}))

    discard builder.selectorPopupRowClickFrame(
      UiInputSnapshot(mouse: mouse, mousePressed: {MouseLeft},
        mouseDown: {MouseLeft}, mouseClickCount: 2))
    check builder.selectorPopupRowClickFrame(
      UiInputSnapshot(mouse: mouse, mouseReleased: {MouseLeft}))
