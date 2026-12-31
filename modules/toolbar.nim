#use command_service layout
import service
from nuigi import UiBuilder
import core_settings

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe.}
{.push raises: [].}

type
  ToolbarEntry* = object
    icon*: string     ## Unicode text rendered as the icon.
    svg*: string      ## Optional SVG source for graphical backends; icon is the text fallback.
    name*: string     ## Display name shown in the tooltip.
    command*: string  ## Command executed when the entry is clicked.
    viewKind*: string ## If set, the entry is highlighted while a visible view has this kind.
    groupStart*: bool ## The entry starts a new group, which is separated by a bigger gap.

  ToolbarService* = ref object of DynamicService
    entries*: seq[ToolbarEntry]

func serviceName*(_: typedesc[ToolbarService]): string = "ToolbarService"

# DLL API
{.push rtl, gcsafe, raises: [].}
proc toolbarAddEntry(self: ToolbarService, icon: string, name: string, command: string, svg: string,
  viewKind: string, newGroup: bool)
proc toolbarRenderNui(self: ToolbarService, nui: var UiBuilder, location: ToolbarLocation)
{.pop.}

{.push inline.}
proc addEntry*(self: ToolbarService, icon: string, name: string, command: string, svg = "",
    viewKind = "", newGroup = false) =
  ## Adds an entry to the bottom of the toolbar. `command` is executed when the icon is clicked,
  ## `name` is shown together with the command in the tooltip.
  ## `svg` is optional SVG source, rendered on supported graphical platforms.
  ## `viewKind` highlights the entry while a visible view of that kind exists (for toggle buttons).
  ## `newGroup` separates the entry from the previous one with a bigger gap.
  toolbarAddEntry(self, icon, name, command, svg, viewKind, newGroup)

proc renderNui*(self: ToolbarService, nui: var UiBuilder, location = ToolbarLocation.Left) =
  ## Renders the toolbar. Left/right toolbars fill the parent height, top is a horizontal bar
  ## filling the parent width, bottom is a compact bar centered inside the (status bar) parent.
  toolbarRenderNui(self, nui, location)
{.pop.}

when implModule:
  import std/[math, options]
  import misc/[custom_logger, util]
  import platform, view
  import command_service, layout/layout
  from nuigi import UiBackendType, UiStyleIndex, UiTextStyleIndex, node, layoutVertical, layoutHorizontal, fillX,
    anchors,
    width, height, size, fillY, fit, fillBackground, styleIndex, textStyleIndex, text,
    fontSize, alignCenter, pushId, popId, themeTextStyle, getTextArrangement,
    wasHovered, wasClicked, withParent, offsets, pivot, finishAnchors, noHover,
    absoluteNodePosPrev, currentNode, UiNodeId, svg, position

  logCategory "toolbar"

  proc toolbarAddEntry(self: ToolbarService, icon: string, name: string, command: string, svg: string,
      viewKind: string, newGroup: bool) =
    self.entries.add ToolbarEntry(icon: icon, svg: svg, name: name, command: command,
      viewKind: viewKind, groupStart: newGroup)

  proc toolbarRenderNui(self: ToolbarService, nui: var UiBuilder, location: ToolbarLocation) =
    {.cast(gcsafe).}:
      try:
        let isTerminal = nui.backendType == UiBackendType.Terminal
        let compact = location == ToolbarLocation.Bottom
        let textStyle = nui.themeTextStyle(UiStyleIndexDefaultText)
        let iconFontSize = if isTerminal or compact: textStyle.fontSize else: textStyle.fontSize * 1.5
        let iconRefSize = nui.getTextArrangement("M", textStyle.fontId, iconFontSize).size
        let svgIconSize = max(1.0'f32, round(iconRefSize.y * 0.9'f32))
        let (itemWidth, itemHeight) = if isTerminal:
          (3.0'f32, 1.0'f32)
        else:
          let s = (max(1.0'f32, iconRefSize.y) * (if compact: 1.0'f32 else: 1.8'f32)).int.float32
          (s, s)

        template scaledIconFontSize(nui: var UiBuilder, icon: string): float32 =
          ## Glyphs from fallback fonts have very different sizes, so scale each icon so its
          ## measured box roughly matches the line height at the icon font size.
          block:
            let size = nui.getTextArrangement(icon, textStyle.fontId, textStyle.fontSize).size
            let extent = max(size.x, size.y)
            if isTerminal or extent <= 0:
              iconFontSize
            else:
              textStyle.fontSize * clamp(iconRefSize.y / extent, 0.5'f32, 3.0'f32)

        var clickedIndex = -1
        var hoveredIndex = -1
        var hoveredId: UiNodeId
        var visibleKinds: seq[string]
        if getService(LayoutService).getSome(layout):
          for v in layout.allViews:
            if v != nil and layout.isViewVisible(v):
              visibleKinds.add v.kind
        let groupGap = if isTerminal: 0.0'f32 else: 6.0'f32
        template toolbarEntries() =
          for i, entry in self.entries:
            if entry.groupStart and i > 0 and groupGap > 0:
              nui.pushId(i.uint64 + 100000)
              nui.node("toolbar-group-gap"):
                discard nui.size(if location in {ToolbarLocation.Top, ToolbarLocation.Bottom}: groupGap else: itemWidth,
                  if location in {ToolbarLocation.Top, ToolbarLocation.Bottom}: itemHeight else: groupGap)
              nui.popId()
            let active = entry.viewKind.len > 0 and entry.viewKind in visibleKinds
            nui.pushId(i.uint64)
            nui.node("toolbar-entry"):
              discard nui.size(itemWidth, itemHeight)
              let hovered = nui.wasHovered(includeChildren = true)
              if hovered:
                hoveredIndex = i
                hoveredId = nui.currentNode.id
                discard nui.fillBackground().styleIndex(UiStyleIndexMenuItemHover)
              elif active:
                discard nui.fillBackground().styleIndex(UiStyleIndexMenuItemSelected)
              discard nui.backendPadding(0)
              if nui.wasClicked(includeChildren = true):
                clickedIndex = i
              nui.node:
                let iconTextStyle =
                  if hovered: UiStyleIndexMenuItemHoverText
                  elif active: UiStyleIndexMenuItemSelectedText
                  else: UiStyleIndexMenuItemText
                discard nui.textStyleIndex(int(iconTextStyle))
                if entry.svg.len == 0 or not nui.svg(entry.svg, svgIconSize, svgIconSize,
                    nui.themeTextStyle(iconTextStyle).textColor, pixelSnap = true):
                  discard nui.fit().alignCenter().fontSize(nui.scaledIconFontSize(entry.icon)).text(entry.icon)
                else:
                  # Keep atlas texels aligned with screen pixels instead of resampling at half pixels.
                  discard nui.position(floor((itemWidth - svgIconSize) * 0.5'f32),
                    floor((itemHeight - svgIconSize) * 0.5'f32))
            nui.popId()

        case location
        of ToolbarLocation.Left, ToolbarLocation.Right:
          nui.layoutVertical("nui-toolbar"):
            discard nui.width(itemWidth).fillY().fillBackground().styleIndex(UiStyleIndexHeader)
              .backendPadding(0).backendGap(0)
            toolbarEntries()
        of ToolbarLocation.Top:
          nui.layoutHorizontal("nui-toolbar"):
            discard nui.height(itemHeight).fillX().fillBackground().styleIndex(UiStyleIndexHeader)
              .backendPadding(0).backendGap(0)
            toolbarEntries()
        of ToolbarLocation.Bottom:
          nui.layoutHorizontal("nui-toolbar"):
            discard nui.fit().backendPadding(0).backendGap(0)
              .anchors(0.5, 0.5, 0.5, 0.5).offsets(0, 0, 0, 0).pivot(0.5, 0.5).finishAnchors()
            toolbarEntries()
        of ToolbarLocation.Hidden:
          discard

        if hoveredIndex >= 0:
          # Hover state comes from the previous frame, so use the entry's previous position too.
          let entryPos = nui.absoluteNodePosPrev(hoveredId)
          let gap = if isTerminal: 1.0'f32 else: 4.0'f32
          nui.withParent(nui.overlays):
            nui.layoutVertical("toolbar-tooltip"):
              let entry = self.entries[hoveredIndex].addr
              if entry.name.len > 0:
                nui.node:
                  discard nui.fit().textStyleIndex(int(UiStyleIndexDefaultText)).text(entry.name)
              nui.node:
                discard nui.fit().textStyleIndex(int(UiStyleIndexSmallText)).text(entry.command)
              discard nui.fit().fillBackground().styleIndex(UiStyleIndexTooltip)
                .backendBorderWidth(1, 0).backendPaddingX(6, 1).backendPaddingY(4, 0)
              case location
              of ToolbarLocation.Left, ToolbarLocation.Hidden:
                discard nui.offsets(entryPos.x + itemWidth + gap, entryPos.y + itemHeight * 0.5, 0, 0)
                  .pivot(0, 0.5)
              of ToolbarLocation.Right:
                discard nui.offsets(entryPos.x - gap, entryPos.y + itemHeight * 0.5, 0, 0)
                  .pivot(1, 0.5)
              of ToolbarLocation.Top:
                discard nui.offsets(entryPos.x + itemWidth * 0.5, entryPos.y + itemHeight + gap, 0, 0)
                  .pivot(0.5, 0)
              of ToolbarLocation.Bottom:
                discard nui.offsets(entryPos.x + itemWidth * 0.5, entryPos.y - gap, 0, 0)
                  .pivot(0.5, 1)
              discard nui.finishAnchors().noHover()

        if clickedIndex >= 0:
          let command = self.entries[clickedIndex].command
          let commands = getServiceChecked(CommandService)
          if commands.executeCommand(command, record = false).isNone:
            log lvlWarn, &"Failed to execute toolbar command '{command}'"
      except Exception as e:
        log lvlError, &"Failed to render toolbar: {e.msg}"

  proc init_module_toolbar*() {.cdecl, exportc, dynlib.} =
    proc iconSvg(path: string): string =
      "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
        "<path fill=\"none\" stroke=\"white\" stroke-width=\"1.7\" " &
        "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"" & path & "\"/></svg>"
    let self = ToolbarService()
    self.addEntry("❯", "Command Line", "commands.command-line",
      iconSvg("M5 5 L12 12 L5 19 M13 19 H20"))
    self.addEntry("🗁", "Browse Files", "explore-files", newGroup = true,
      iconSvg("M3 8 V4 H10 L12 7 H21 V10 M3 10 H22 L18 20 H2 Z"))
    self.addEntry("⌕", "Find File", "choose-file",
      iconSvg("M16 10 A6 6 0 1 1 4 10 A6 6 0 1 1 16 10 M15 15 L21 21"))
    self.addEntry("🗐", "Open Files", "open-files",
      iconSvg("M8 3 H20 V17 H8 Z M4 7 V21 H16 M11 7 H17 M11 11 H17"))
    self.addEntry("⚙", "Settings", "settings-editor.toggle", viewKind = "settings", svg =
      iconSvg("M3 6 H8 M12 6 H21 M3 12 H14 M18 12 H21 M3 18 H5 M9 18 H21 M8 3 V9 H12 V3 Z M14 9 V15 H18 V9 Z M5 15 V21 H9 V15 Z"))
    self.addEntry("🖿", "File Explorer", "file-explorer.toggle", viewKind = "file-explorer", newGroup = true, svg =
      iconSvg("M3 4 H10 L12 7 H21 V20 H3 Z M7 11 V17 M11 11 H17 M11 15 H17"))
    self.addEntry("⎇", "Git", "gitui.toggle", viewKind = "gitui", svg =
      iconSvg("M6 6 V18 M6 13 Q18 13 18 6 M8 4 A2 2 0 1 1 4 4 A2 2 0 1 1 8 4 M8 20 A2 2 0 1 1 4 20 A2 2 0 1 1 8 20 M20 4 A2 2 0 1 1 16 4 A2 2 0 1 1 20 4"))
    self.addEntry("⚒", "Builds", "builds.toggle", viewKind = "builds", svg =
      iconSvg("M4 20 L14 10 M12 4 L16 2 L22 8 L18 12 Z M3 3 L21 21 M3 3 L4 8 L8 4 Z"))
    self.addEntry("⎌", "Undo Tree", "undotree.toggle", viewKind = "undotree", svg =
      iconSvg("M5 3 V14 Q5 18 9 18 H18 M5 7 H11 Q15 7 15 11 V13 M15 15 L18 18 L15 21"))
    self.addEntry("⌕", "Search", "search-view.toggle", viewKind = "search-view", svg =
      iconSvg("M3 4 H12 M3 8 H9 M3 12 H7 M13 13 A4 4 0 1 0 13 21 A4 4 0 1 0 13 13 M16 16 L21 21"))
    self.addEntry("⇄", "Language Servers", "language-server-view.toggle", viewKind = "language-server-view", svg =
      iconSvg("M3 5 H10 V11 H3 Z M14 13 H21 V19 H14 Z M10 8 H17 V13 M14 16 H7 V11"))
    self.addEntry("💬", "Agent Chat", "agent-chat.open \"#small-right\"", newGroup = true, svg =
      iconSvg("M3 3 H21 V17 H10 L5 21 V17 H3 Z M7 7 H17 M7 11 H14"))
    self.addEntry("🖳", "Platform Settings", "open-platform-settings", newGroup = true, svg =
      iconSvg("M2 3 H22 V17 H2 Z M8 21 H16 M12 17 V21"))
    getServices().addService(self)
