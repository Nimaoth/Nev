discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types $options $file"
"""

when defined(nimony):
  import std/syncio
  echo "Skipping file explorer SVG tests: Pixie requires Nim."
else:
  import file_explorer {.all.}
  import std/[importutils, tables, unittest]
  from vfs import FileKind
  from workspace import Workspace
  import nuigi
  import nuigi/core/[array_view, vecmath]
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import pixie/fileformats/svg as pixieSvg

  privateAccess(VirtualFileSystemCursor)
  privateAccess(VirtualFileSystemCursorCache)
  privateAccess(VirtualFileSystemCursorLocation)
  privateAccess(VirtualFileSystemEntry)
  privateAccess(FileExplorerView)

  proc measureExplorerText(text: openArray[char], fontId: UiFontId,
      fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
      {.gcsafe, raises: [].} =
    result.size = vecmath.vec2(text.len.float32 * 8, 16)

  proc measureOddExplorerText(text: openArray[char], fontId: UiFontId,
      fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
      {.gcsafe, raises: [].} =
    result.size = vecmath.vec2(text.len.float32 * 8, 17)

  proc measureFractionalExplorerText(text: openArray[char], fontId: UiFontId,
      fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
      {.gcsafe, raises: [].} =
    result.size = vecmath.vec2(text.len.float32 * 8, 17.25'f32)
    result.ascent = 13.5'f32
    result.descent = -3.75'f32

  type IconRequests = object
    sources: seq[string]
    sizes: seq[(int, int)]

  proc explorerSvg(context: pointer, source: string, width, height: int): UiSvgImage
      {.nimcall, gcsafe, raises: [].} =
    let requests = cast[ptr IconRequests](context)
    requests.sources.add source
    requests.sizes.add (width, height)
    UiSvgImage(imageId: UiImageId(93), uv1: vecmath.vec2(1, 1))

  proc renderExplorerRow(builder: var UiBuilder, name: string, kind: FileKind) =
    let cursor = VirtualFileSystemCursor(cache: VirtualFileSystemCursorCache(
      listings: initTable[string, seq[VirtualFileSystemEntry]]()))
    cursor.cache.listings["sample"] = @[]
    cursor.applyLocation(VirtualFileSystemCursorLocation(
      fullPath: "sample", fieldName: name, kind: kind))
    builder.node:
      discard builder.size(300, 24)
      renderFileExplorerRow(builder, cursor, 0)

  suite "File explorer":
    test "all workspace folders are top-level siblings with distinct mount paths":
      let view = FileExplorerView(workspace: Workspace(
        path: "C:\\projects\\same",
        additionalPaths: @["C:\\libraries\\same", "C:\\tools\\other\\"]))
      view.resetCursor()
      let root = view.cursor
      check root.childCount() == 3
      let child = VirtualFileSystemCursor(root.clone())
      require child.enterChild()
      check child.fieldName == "same"
      check child.fullPath == "ws0://"
      require child.moveNext()
      check child.fieldName == "same"
      check child.fullPath == "ws1://"
      let second = child.clone()
      require child.moveNext()
      check child.fieldName == "other"
      check child.fullPath == "ws2://"
      check not child.moveNext()
      require child.movePrev()
      check child.fullPath == "ws1://"
      require child.exitChild()
      check child.fullPath == root.fullPath
      let resolved = VirtualFileSystemCursor(root.resolveChild(second))
      require resolved != nil
      check resolved.fullPath == "ws1://"
      root.cache.listings["ws1://"] = @[
        VirtualFileSystemEntry(name: "main.nim", kind: FileKind.File)]
      require resolved.enterChild()
      check resolved.fullPath == "ws1://main.nim"
      require resolved.exitChild()
      check resolved.fullPath == "ws1://"
      require resolved.exitChild()
      check resolved.fullPath == root.fullPath

    test "root switching and refresh reflect workspace additions and removals":
      let workspace = Workspace(path: "C:\\project", additionalPaths: @["C:\\library"])
      let view = FileExplorerView(workspace: workspace)
      view.resetCursor()
      let workspaceRoot = view.cursor.fullPath
      view.selectRoot(VirtualFileSystemRoot)
      check view.cursor.fullPath == ""
      check view.cursor.fieldName == "Virtual File System"
      view.selectRoot(WorkspaceRoot)
      check view.cursor.fullPath == workspaceRoot
      check view.cursor.childCount() == 2
      workspace.additionalPaths.add "C:\\tools"
      check view.rootFolders != view.workspaceFolderPaths()
      view.resetCursor()
      check view.cursor.childCount() == 3
      workspace.path = "C:\\library"
      workspace.additionalPaths = @["C:\\tools"]
      view.resetCursor()
      let child = VirtualFileSystemCursor(view.cursor.clone())
      require child.enterChild()
      check child.fieldName == "library"
      check child.fullPath == "ws0://"
      require child.moveNext()
      check child.fieldName == "tools"
      check child.fullPath == "ws1://"
      check not child.moveNext()
      let empty = FileExplorerView()
      empty.resetCursor()
      check empty.cursor.childCount() == 0

    test "workspace mode renders every folder without a synthetic root row":
      let view = FileExplorerView(workspace: Workspace(
        path: "C:\\project", additionalPaths: @["C:\\library"]))
      view.resetCursor()
      var requests: IconRequests
      var builder = newBuilder(measureExplorerText)
      builder.rasterizeSvgFn = explorerSvg
      builder.svgUserData = requests.addr
      for mode in [WorkspaceRoot, VirtualFileSystemRoot, WorkspaceRoot]:
        view.selectRoot(mode)
        if mode == WorkspaceRoot:
          view.cursor.cache.listings["ws0://"] = @[]
          view.cursor.cache.listings["ws1://"] = @[]
        else:
          view.cursor.cache.listings[""] = @[]
        discard builder.beginUiFrame(600, 300)
        builder.layoutVertical("file-explorer-tree-" & $view.cursorVersion):
          discard builder.fillX().fillY()
          var options = defaultTreeTableOptions()
          options.columns = @[tableColumnFill(), tableColumnFit()]
          options.expandCollapseButtons = false
          options.hideRoot = mode == WorkspaceRoot
          builder.treeTable(view.cursor, options, renderFileExplorerRow)
        builder.endUiFrame()
        var folders, roots = 0
        for index in 0 ..< builder.frame.nodes.len:
          let text = builder.nodeText(index).text
          if text == "project".uiString or text == "library".uiString:
            inc folders
          elif text == "Virtual File System".uiString:
            inc roots
          check text != "Workspaces".uiString
        check folders == (if mode == WorkspaceRoot: 2 else: 0)
        check roots == (if mode == VirtualFileSystemRoot: 1 else: 0)

    test "extensions are case insensitive, directories and unknown files have fallbacks":
      check fileExplorerIcon("MAIN.NIM", FileKind.File) ==
        fileExplorerIcon("main.nim", FileKind.File)
      check fileExplorerIcon("main.tsx", FileKind.File) ==
        fileExplorerIcon("main.ts", FileKind.File)
      check fileExplorerIcon("main.nim", FileKind.File) !=
        fileExplorerIcon("photo.png", FileKind.File)
      check fileExplorerIcon("README", FileKind.File) ==
        fileExplorerIcon("unknown.xyz", FileKind.File)
      check fileExplorerIcon("folder.py", FileKind.Directory) ==
        fileExplorerIcon("folder", FileKind.Directory)
      check fileExplorerIcon("folder.py", FileKind.Directory) !=
        fileExplorerIcon("folder.py", FileKind.File)

    test "every built-in icon rasterizes visible pixels with Pixie at explorer size":
      for name in ["main.nim", "main.py", "main.js", "main.ts", "main.cpp",
          "index.html", "style.css", "config.json", "config.toml", "README.md", "notes.txt",
          "image.svg", "audio.wav", "video.mp4", "archive.tar.gz", "unknown"]:
        let source = fileExplorerIcon(name, FileKind.File)
        let image = pixieSvg.newImage(pixieSvg.parseSvg(source, 14, 14))
        var visible = false
        for pixel in image.data:
          visible = visible or pixel.a > 0
        check visible
      let folder = pixieSvg.newImage(pixieSvg.parseSvg(
        fileExplorerIcon("folder", FileKind.Directory), 14, 14))
      var visible = false
      for pixel in folder.data:
        visible = visible or pixel.a > 0
      check visible

    test "rows request file-type SVGs and retain file names":
      var requests: IconRequests
      var builder = newBuilder(measureExplorerText)
      builder.rasterizeSvgFn = explorerSvg
      builder.svgUserData = requests.addr
      discard builder.beginUiFrame(600, 300)
      builder.renderExplorerRow("main.nim", FileKind.File)
      builder.renderExplorerRow("photo.png", FileKind.File)
      builder.renderExplorerRow("folder.py", FileKind.Directory)
      builder.endUiFrame()
      check requests.sources == @[
        fileExplorerIcon("main.nim", FileKind.File),
        fileExplorerIcon("photo.png", FileKind.File),
        fileExplorerIcon("folder.py", FileKind.Directory)]
      check requests.sizes == @[(14, 14), (14, 14), (14, 14)]
      var names = 0
      var draws = 0
      for index in 0 ..< builder.frame.nodes.len:
        let text = builder.nodeText(index).text
        if text == "main.nim".uiString or text == "photo.png".uiString or
            text == "folder.py".uiString:
          inc names
      for command in builder.frameOutput.commands:
        if command.kind == CmdRawVertices and command.imageId.uint64 == 93:
          inc draws
          check command.premultipliedAlpha
      check names == 3 and draws == 3

    test "rendered icons use file-type colors and preserve theme opacity":
      var requests: IconRequests
      var builder = newBuilder(measureExplorerText)
      builder.rasterizeSvgFn = explorerSvg
      builder.svgUserData = requests.addr
      builder.themeTextStyle(UiStyleIndexMutedText).textColor = rgba(0.2, 0.3, 0.4, 0.5)
      discard builder.beginUiFrame(600, 300)
      builder.renderExplorerRow("main.nim", FileKind.File)
      builder.renderExplorerRow("main.ts", FileKind.File)
      builder.renderExplorerRow("photo.png", FileKind.File)
      builder.renderExplorerRow("folder.py", FileKind.Directory)
      builder.renderExplorerRow("unknown.xyz", FileKind.File)
      builder.renderExplorerRow("notes.txt", FileKind.File)
      builder.endUiFrame()
      var colors: seq[UiColor]
      for command in builder.frameOutput.commands:
        if command.kind == CmdRawVertices and command.imageId.uint64 == 93:
          colors.add command.vertexData[0].color
          for index in 0 ..< command.vertexCount:
            check command.vertexData[index].color.a == 0.5
      require colors.len == 6
      check colors[0].r > colors[0].g and colors[0].g > colors[0].b
      check colors[1].b > colors[1].g and colors[1].g > colors[1].r
      check colors[2].g > colors[2].r and colors[2].g > colors[2].b
      check colors[3].r > colors[3].g and colors[3].g > colors[3].b
      check colors[0] != colors[3]
      check colors[4] == rgba(0.1, 0.15, 0.2, 0.5)
      check colors[5] == colors[4]

    test "tree rows round fractional content heights and padding up to whole pixels":
      var requests: IconRequests
      var builder = newBuilder(measureFractionalExplorerText)
      builder.rasterizeSvgFn = explorerSvg
      builder.svgUserData = requests.addr
      let cursor = VirtualFileSystemCursor(cache: VirtualFileSystemCursorCache(
        listings: initTable[string, seq[VirtualFileSystemEntry]]()))
      cursor.cache.listings["sample"] = @[]
      cursor.applyLocation(VirtualFileSystemCursorLocation(
        fullPath: "sample", fieldName: "main.nim", kind: FileKind.File))
      discard builder.beginUiFrame(600, 300)
      builder.node:
        discard builder.fillX().fillY()
        var options = defaultTreeTableOptions()
        options.columns = @[tableColumnFill(), tableColumnFit()]
        options.expandCollapseButtons = false
        builder.treeTable(cursor, options, renderFileExplorerRow)
      builder.endUiFrame()
      var rows = 0
      for index in 0 ..< builder.frame.nodes.len:
        if builder.nodeText(index).text == "main.nim".uiString:
          let row = builder.frame.nodes[
            builder.frame.nodes[index].parent].parent
          check builder.frame.nodes[row].size.y ==
            ceil(ceil(17.25'f32) + builder.nodeStyle(row).paddingY * 2)
          inc rows
      check rows == 1

    test "odd row heights and fractional ancestor offsets keep SVG texels pixel aligned":
      for mesh in [false, true]:
        var requests: IconRequests
        var builder = newBuilder(measureOddExplorerText)
        builder.rasterizeSvgFn = explorerSvg
        builder.svgUserData = requests.addr
        discard builder.beginUiFrame(600, 300)
        builder.node:
          discard builder.position(3.25, 5.4).size(400, 200).padding(2.25)
          builder.renderExplorerRow("main.nim", FileKind.File)
        builder.endUiFrame(buildMeshRenderCommands = mesh)
        var draws = 0
        for command in builder.frameOutput.commands:
          if command.kind == CmdRawVertices and command.imageId.uint64 == 93:
            inc draws
            for i in 0 ..< command.vertexCount:
              let position = command.vertexData[i].pos
              check abs(position.x - round(position.x)) < 0.0001
              check abs(position.y - round(position.y)) < 0.0001
            let size = command.vertexData[2].pos - command.vertexData[0].pos
            check size == vecmath.vec2(14, 14)
        check draws == 1

    test "terminal and missing SVG provider keep the folder and file text icons":
      for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
        var requests: IconRequests
        var builder = newBuilder(measureExplorerText)
        builder.backendType = backend
        if backend == UiBackendType.Terminal:
          builder.rasterizeSvgFn = explorerSvg
          builder.svgUserData = requests.addr
        discard builder.beginUiFrame(600, 300)
        builder.renderExplorerRow("main.nim", FileKind.File)
        builder.renderExplorerRow("folder", FileKind.Directory)
        builder.endUiFrame()
        var files, folders = 0
        for index in 0 ..< builder.frame.nodes.len:
          let text = builder.nodeText(index).text
          if text == "📄".uiString:
            inc files
          elif text == "📁".uiString:
            inc folders
        check files == 1 and folders == 1
        check requests.sources.len == 0
