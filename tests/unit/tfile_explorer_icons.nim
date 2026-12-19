discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types $options $file"
"""

when defined(nimony):
  import std/syncio
  echo "Skipping file explorer SVG tests: Pixie requires Nim."
else:
  import file_explorer {.all.}
  import std/[importutils, options, unittest]
  from vfs import FileKind, newVFS
  from workspace import Workspace, WorkspaceFileItem
  import misc/[item_tree, custom_async, event]
  import tree_view, file_icons
  import nuigi
  import nuigi/core/[array_view, vecmath]
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import pixie/fileformats/svg as pixieSvg

  privateAccess(FileExplorerView)

  type Item = WorkspaceFileItem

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
    builder.node:
      discard builder.size(300, 24)
      renderFileExplorerRow(builder, nil, WorkspaceRoot,
        Item(name: name, path: name, isDirectory: kind == FileKind.Directory), TreeViewRow())

  proc folderTree(names: openArray[string]): ItemTree[Item] =
    var builder = TreeBuilder[Item]()
    for name in names:
      builder.add Item(name: name, path: "C:/" & name, isDirectory: true)
    builder.build()

  proc settle(tree: TreeView[Item]) =
    var tries = 0
    while tree.isFiltering and tries < 3000:
      waitFor sleepAsync(1.milliseconds)
      inc tries
    check not tree.isFiltering

  proc explorerFrame(builder: var UiBuilder, tree: TreeView[Item]) =
    discard builder.beginUiFrame(600, 300)
    builder.layoutVertical("file-explorer-tree"):
      discard builder.fillX().fillY()
      builder.build(tree)
    builder.endUiFrame()

  proc textCount(builder: UiBuilder, text: string): int =
    for index in 0 ..< builder.frame.nodes.len:
      if builder.nodeText(index).text == text.uiString:
        inc result

  suite "File explorer":
    teardown:
      var tries = 0
      while searchesInFlight() > 0 and tries < 3000:
        waitFor sleepAsync(1.milliseconds)
        inc tries

    test "all workspace folders are top-level rows without a synthetic root row":
      let workspace = Workspace(path: "C:/project", additionalPaths: @["C:/library", "C:/other"],
        fileTree: some(folderTree(["project", "library", "other"])))
      let view = newFileExplorerView(workspace, newVFS())
      defer: view.closeFileExplorer()
      let tree = view.trees[WorkspaceRoot]
      tree.settle()
      var builder = newBuilder(measureExplorerText)
      builder.explorerFrame(tree)
      check builder.textCount("project") == 1
      check builder.textCount("library") == 1
      check builder.textCount("other") == 1
      check builder.textCount("Workspaces") == 0
      check builder.textCount("Virtual File System") == 0

    test "root switching and a new scan reflect workspace additions and removals":
      let workspace = Workspace(path: "C:/project", additionalPaths: @["C:/library"])
      let view = newFileExplorerView(workspace, newVFS())
      defer: view.closeFileExplorer()
      check view.root == WorkspaceRoot
      check workspace.fileTree.isNone # scanning
      view.trees[WorkspaceRoot].settle()
      check view.trees[WorkspaceRoot].view.len == 0

      workspace.fileTree = some(folderTree(["project", "library"]))
      workspace.onCachedFilesUpdated.invoke()
      view.trees[WorkspaceRoot].settle()
      check view.trees[WorkspaceRoot].view.len == 2

      view.selectRoot(VirtualFileSystemRoot)
      check view.root == VirtualFileSystemRoot
      check not view.vfsTree.isNil
      view.trees[VirtualFileSystemRoot].settle()
      view.selectRoot(WorkspaceRoot)
      check view.root == WorkspaceRoot

      workspace.fileTree = some(folderTree(["library", "tools", "extra"]))
      workspace.onCachedFilesUpdated.invoke()
      view.trees[WorkspaceRoot].settle()
      check view.trees[WorkspaceRoot].view.len == 3

    test "extensions are case insensitive, directories and unknown files have fallbacks":
      check fileIcon("MAIN.NIM", false) == fileIcon("main.nim", false)
      check fileIcon("main.tsx", false) == fileIcon("main.ts", false)
      check fileIcon("main.nim", false) != fileIcon("photo.png", false)
      check fileIcon("README", false) == fileIcon("unknown.xyz", false)
      check fileIcon("folder.py", true) == fileIcon("folder", true)
      check fileIcon("folder.py", true) != fileIcon("folder.py", false)

    test "every built-in icon rasterizes visible pixels with Pixie at explorer size":
      for name in ["main.nim", "main.py", "main.js", "main.ts", "main.cpp",
          "index.html", "style.css", "config.json", "config.toml", "README.md", "notes.txt",
          "image.svg", "audio.wav", "video.mp4", "archive.tar.gz", "unknown"]:
        let source = fileIcon(name, false)
        let image = pixieSvg.newImage(pixieSvg.parseSvg(source, 14, 14))
        var visible = false
        for pixel in image.data:
          visible = visible or pixel.a > 0
        check visible
      let folder = pixieSvg.newImage(pixieSvg.parseSvg(fileIcon("folder", true), 14, 14))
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
        fileIcon("main.nim", false),
        fileIcon("photo.png", false),
        fileIcon("folder.py", true)]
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
      var files = TreeBuilder[Item]()
      files.add Item(name: "main.nim", path: "C:/main.nim")
      let workspace = Workspace(path: "C:/", fileTree: some(files.build()))
      let view = newFileExplorerView(workspace, newVFS())
      defer: view.closeFileExplorer()
      let tree = view.trees[WorkspaceRoot]
      tree.settle()
      builder.explorerFrame(tree)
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
