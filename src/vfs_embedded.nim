import std/[algorithm, options, os, strutils, tables]
import nimsumtree/[arc, rope]
import misc/[custom_async, custom_logger, custom_regex]
import compilation_config, vfs

{.push gcsafe.}
{.push raises: [].}

logCategory "vfs-embedded"

type VFSEmbedded2* = object
  files: Table[string, string]

const embeddedAssets = block:
  let root = currentSourcePath().replace('\\', '/').parentDir.parentDir
  var paths: seq[string]
  for directory in ["config", "themes"]:
    for path in walkDirRec(root / directory):
      paths.add path
  # SDL startup fonts, configured editor/UI defaults, and application fallbacks.
  for asset in [
    "DejaVuSansMono.ttf",
    "DejaVuSansMono-Bold.ttf",
    "DejaVuSansMono-Oblique.ttf",
    "DejaVuSansMono-BoldOblique.ttf",
    "Ubuntu/Ubuntu-Regular.ttf",
    "Ubuntu/Ubuntu-Bold.ttf",
    "Ubuntu/Ubuntu-Italic.ttf",
    "Ubuntu/Ubuntu-BoldItalic.ttf",
    "Noto_Sans/static/NotoSans-Regular.ttf",
    "Noto_Sans/static/NotoSans-Bold.ttf",
    "Noto_Sans/static/NotoSans-Italic.ttf",
    "Noto_Sans/static/NotoSans-BoldItalic.ttf",
    "Noto_Sans_Symbols_2/NotoSansSymbols2-Regular.ttf",
    "NotoEmoji/NotoEmoji.otf",
    "DejaVu Fonts License.txt",
    "Ubuntu/UFL.txt",
    "Noto_Sans/OFL.txt",
    "Noto_Sans_Symbols_2/OFL.txt",
    "NotoEmoji/LICENSE.txt",
  ]:
    paths.add root / "fonts" / asset
  for kind, path in walkDir(root / "languages"):
    let languagePath = path.replace('\\', '/')
    if kind == pcDir and useBuiltinTreesitterLanguage(languagePath.extractFilename):
      for path in walkDirRec(languagePath / "queries"):
        paths.add path
  paths.sort()
  var files: Table[string, string]
  for path in paths:
    files[relativePath(path, root).replace('\\', '/')] = staticRead(path)
  files

proc embeddedPath(path: string): string =
  result = path.replace('\\', '/').normalizedPath.strip(chars = {'/'})
  if result == ".":
    result = ""

proc embeddedName(self: VFS): string = "VFSEmbedded"

proc embeddedNormalize(self: VFS, path: string): string = embeddedPath(path)

proc embeddedRead(self: VFS, path: string, flags: set[ReadFlag]): Future[string] {.async: (raises: [IOError]).} =
  let data = cast[ptr VFSEmbedded2](self.get.impl)
  let path = embeddedPath(path)
  data.files.withValue(path, content):
    return content[]
  raise newException(FileNotFoundError, "Embedded asset not found '" & path & "'")

proc embeddedReadRope(self: VFS, path: string, target: ptr Rope): Future[void] {.async: (raises: [IOError]).} =
  target[] = Rope.new(await self.embeddedRead(path, {}))

proc embeddedWrite(self: VFS, path: string, content: string): Future[void] {.async: (raises: [IOError]).} =
  raise newException(IOError, "Embedded assets are read-only: '" & path & "'")

proc embeddedWriteRope(self: VFS, path: string, content: sink RopeSlice[int]): Future[void] {.async: (raises: [IOError]).} =
  raise newException(IOError, "Embedded assets are read-only: '" & path & "'")

proc embeddedCreateDir(self: VFS, path: string): Future[void] {.async: (raises: [IOError]).} =
  raise newException(IOError, "Embedded assets are read-only: '" & path & "'")

proc embeddedDelete(self: VFS, path: string): Future[bool] {.async: (raises: []).} =
  log lvlError, "Cannot delete read-only embedded asset '", path, "'"
  return false

proc embeddedSetAttributes(self: VFS, path: string, attributes: FileAttributes): Future[void] {.async: (raises: [IOError]).} =
  raise newException(IOError, "Embedded assets are read-only: '" & path & "'")

proc embeddedCopyFile(self: VFS, src, dest: string): Future[void] {.async: (raises: [IOError]).} =
  raise newException(IOError, "Embedded assets are read-only: '" & dest & "'")

proc embeddedKind(self: VFS, path: string): Future[Option[FileKind]] {.async: (raises: []).} =
  let data = cast[ptr VFSEmbedded2](self.get.impl)
  let path = embeddedPath(path)
  if path in data.files:
    return FileKind.File.some
  let prefix = if path.len == 0: "" else: path & "/"
  for file in data.files.keys:
    if file.startsWith(prefix):
      return FileKind.Directory.some
  return FileKind.none

proc embeddedAttributes(self: VFS, path: string): Future[Option[FileAttributes]] {.async: (raises: []).} =
  if (await self.embeddedKind(path)).isSome:
    return FileAttributes(readable: true, writable: false).some
  return FileAttributes.none

proc embeddedListing(self: VFS, path: string): Future[DirectoryListing] {.async: (raises: []).} =
  let data = cast[ptr VFSEmbedded2](self.get.impl)
  let path = embeddedPath(path)
  let prefix = if path.len == 0: "" else: path & "/"
  for file in data.files.keys:
    if not file.startsWith(prefix):
      continue
    let relative = file[prefix.len .. ^1]
    let separator = relative.find('/')
    if separator < 0:
      result.files.add relative
    else:
      let folder = relative[0 ..< separator]
      if folder notin result.folders:
        result.folders.add folder
  result.files.sort()
  result.folders.sort()

proc embeddedFindFiles(self: VFS, root: string, filenameRegex: string,
    maxResults: int = int.high, options: FindFilesOptions = FindFilesOptions()): Future[seq[string]] {.async: (raises: []).} =
  let data = cast[ptr VFSEmbedded2](self.get.impl)
  let root = embeddedPath(root)
  let prefix = if root.len == 0: "" else: root & "/"
  let limit = min(maxResults, options.maxResults)
  if limit <= 0 or options.maxDepth < 0:
    return
  try:
    let pattern = re(filenameRegex)
    for file in data.files.keys:
      if not file.startsWith(prefix):
        continue
      let relative = file[prefix.len .. ^1]
      if relative.count('/') <= options.maxDepth and relative.extractFilename.contains(pattern):
        result.add relative
        if result.len >= limit:
          break
    result.sort()
  except RegexError as error:
    log lvlError, "Failed to search embedded assets: ", error.msg

proc newVFSEmbedded*(): VFS =
  let data = create(VFSEmbedded2)
  data.files = embeddedAssets
  result = newVFS()
  result.getMutUnsafe.impl = data
  result.getMutUnsafe.nameImpl = embeddedName
  result.getMutUnsafe.normalizeImpl = embeddedNormalize
  result.getMutUnsafe.readImpl = embeddedRead
  result.getMutUnsafe.readRopeImpl = embeddedReadRope
  result.getMutUnsafe.writeImpl = embeddedWrite
  result.getMutUnsafe.writeRopeImpl = embeddedWriteRope
  result.getMutUnsafe.createDirImpl = embeddedCreateDir
  result.getMutUnsafe.deleteImpl = embeddedDelete
  result.getMutUnsafe.getFileKindImpl = embeddedKind
  result.getMutUnsafe.getFileAttributesImpl = embeddedAttributes
  result.getMutUnsafe.setFileAttributesImpl = embeddedSetAttributes
  result.getMutUnsafe.copyFileImpl = embeddedCopyFile
  result.getMutUnsafe.getDirectoryListingImpl = embeddedListing
  result.getMutUnsafe.findFilesImpl = embeddedFindFiles
