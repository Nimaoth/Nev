import std/[algorithm, os, osproc, strutils, json, tables, streams]
import regex
import misc/[custom_regex, util, item_tree]

{.push gcsafe.}
{.push raises: [].}

## Workspace search and replace, meant to run on background threads. Everything here only works on plain data:
## the search runs `rg`, parses its output, computes the matched ranges and builds an `ItemTree` of
## workspace > file > line items. Replacing reruns the same search for the requested scope and rewrites the
## files. The UI thread only moves these values around and handles open documents.

proc searchPattern*(query: string, useRegex: bool, wholeWord: bool): string =
  ## Builds the regular expression matching `query`. Literal queries are escaped.
  let base = if useRegex: query else: query.escapeRegex
  if wholeWord: "\\b(?:" & base & ")\\b" else: base

proc expandReplacement*(replacement: string, text: string, m: RegexMatch2, useRegex: bool): string =
  ## Expands `$&`, `$N` and `$$` in regex mode; literal replacement otherwise.
  if not useRegex or '$' notin replacement:
    return replacement
  var i = 0
  while i < replacement.len:
    let c = replacement[i]
    if c == '$' and i + 1 < replacement.len:
      let next = replacement[i + 1]
      if next == '$':
        result.add '$'
        i += 2
        continue
      if next == '&':
        result.add text[m.boundaries]
        i += 2
        continue
      if next in {'0' .. '9'}:
        let index = ord(next) - ord('0')
        if index == 0:
          result.add text[m.boundaries]
        elif index <= m.groupsCount:
          result.add text[m.group(index - 1)]
        i += 2
        continue
    result.add c
    inc i

proc replaceInLine*(line: string, regex: Regex2, replacement: string, useRegex: bool): string =
  ## Replaces all non-empty matches of `regex` in `line`.
  var last = 0
  for m in findAll(line, regex):
    let bounds = m.boundaries
    if bounds.b < bounds.a:
      continue
    result.add line[last ..< bounds.a]
    result.add expandReplacement(replacement, line, m, useRegex)
    last = bounds.b + 1
  if last == 0:
    return line
  result.add line[last .. ^1]

const
  SearchLineMaxLen = 240
  SearchLineContext = 60

type
  SearchItemKind* = enum
    SearchWorkspace
    SearchFile
    SearchLine

  SearchItem* = object
    ## Item of a search result tree: workspace > file > matching line.
    kind*: SearchItemKind
    key*: string ## Unique among siblings.
    name*: string ## Workspace label, file name, or the clipped text of a line.
    path*: string ## Path of the file, for files and lines.
    detail*: string ## Directory of a file, relative to its workspace folder.
    lineNumber*: int ## 1-based, lines only.
    column*: int ## Byte offset of the first match in the line, lines only.
    ranges*: seq[Slice[int]] ## Matched ranges in `name`, lines only.
    count*: int ## Number of matches below the item.

  SearchRoot* = tuple[path, label: string]

  SearchRequest* = object
    query*: string
    caseSensitive*: bool
    wholeWord*: bool
    useRegex*: bool
    roots*: seq[SearchRoot] ## Workspace folders. Results are grouped by them.
    paths*: seq[string] ## Searched instead of the roots when not empty, e.g. to replace in a single file.
    includeGlobs*: seq[string] ## If not empty, only files matching one of these globs are searched.
    excludeGlobs*: seq[string] ## Files matching one of these globs are not searched.
    noIgnoreFiles*: bool ## Also searches files excluded by .gitignore, .ignore and .rgignore.
    line*: int ## Only this 1-based line of the searched files, if not zero.
    maxMatches*: int ## Stops after this many matches, if not zero.

  SearchOutcome* = object
    error*: string
    tree*: ItemTree[SearchItem]
    fileCount*: int
    matchCount*: int
    limited*: bool ## Stopped at `maxMatches`.

  ReplaceRequest* = object
    search*: SearchRequest ## Selects the matches to replace, `maxMatches` is ignored.
    replacement*: string
    skipFiles*: seq[string] ## Files which are not written, e.g. because they have unsaved changes.

  ReplaceOutcome* = object
    error*: string
    changedFiles*: seq[string]
    replacedLines*: int

  LineMatch = object
    number: int
    column: int
    text: string
    ranges: seq[Slice[int]]

  FileMatches = object
    path: string
    lines: seq[LineMatch]
    count: int

proc unixPath(path: string): string =
  ## Same normalization as `vfs.normalizePathUnix`, which can't be imported here without pulling in the VFS.
  result = path.normalizedPath.replace('\\', '/').strip(leading = false, chars = {'/'})
  if result.len >= 2 and result[1] == ':':
    result[0] = result[0].toUpperAscii

proc alignToCharBoundary(text: string, index: int): int =
  result = clamp(index, 0, text.len)
  while result < text.len and result > 0 and (text[result].ord and 0xC0) == 0x80:
    dec result

proc makeLineMatch(number: int, raw: string, matches: seq[Slice[int]]): LineMatch =
  ## Clips long lines around the first match and drops the indentation.
  let text = raw.strip(leading = false, chars = {'\r', '\n'})
  let first = matches[0].a
  let start = alignToCharBoundary(text, if text.len > SearchLineMaxLen: max(0, first - SearchLineContext) else: 0)
  let stop = if start + SearchLineMaxLen < text.len:
    alignToCharBoundary(text, start + SearchLineMaxLen)
  else:
    text.len
  var shown = text[start ..< stop]
  var lead = 0
  while lead < shown.len and shown[lead] in {' ', '\t'}:
    inc lead
  shown = shown[lead .. ^1]
  let shift = start + lead
  var ranges: seq[Slice[int]]
  for m in matches:
    if m.a >= shift and m.b < shift + shown.len:
      ranges.add (m.a - shift)..(m.b - shift)
  LineMatch(number: number, column: first, text: shown, ranges: ranges)

proc parseGlobList*(text: string): seq[string] =
  ## Splits a comma separated list of globs, e.g. "*.nim, src/**/*.ts".
  for part in text.split(','):
    let glob = part.strip
    if glob.len > 0:
      result.add glob

proc compileQuery(request: SearchRequest): Regex2 {.raises: [RegexError].} =
  ## Raises `RegexError` if the query isn't a valid regular expression.
  var flags: RegexFlags = {}
  if not request.caseSensitive:
    flags.incl regexCaseless
  re2(searchPattern(request.query, request.useRegex, request.wholeWord), flags)

proc anchorGlobs(globs: seq[string], roots: seq[SearchRoot]): seq[string] =
  ## Globs with a slash are relative to the workspace folders, `rg` would otherwise match them against the working directory.
  for glob in globs:
    if '/' in glob and roots.len > 0:
      for root in roots:
        result.add root.path.unixPath & "/" & glob.strip(leading = true, chars = {'/'})
    else:
      result.add glob

proc collectMatches(request: SearchRequest, regex: Regex2, limit: int, error: var string):
    tuple[files: seq[FileMatches], limited: bool] =
  ## Runs `rg` and returns the matching lines of each file, in the order `rg` reported them.
  ## Lines which `regex` doesn't match (e.g. because `rg` and the regex dialects differ) are skipped.
  if request.paths.len == 0 and request.roots.len == 0:
    error = "Nothing to search"
    return
  try:
    var args = @["--json", "--no-config", "--max-columns=1000", "--max-columns-preview"]
    args.add(if request.caseSensitive: "--case-sensitive" else: "--ignore-case")
    if not request.useRegex:
      args.add "--fixed-strings"
    if request.wholeWord:
      args.add "--word-regexp"
    if request.noIgnoreFiles:
      args.add "--no-ignore"
    for glob in anchorGlobs(request.includeGlobs, request.roots):
      args.add ["-g", glob]
    for glob in anchorGlobs(request.excludeGlobs, request.roots):
      args.add ["-g", "!" & glob]
    args.add ["-e", request.query, "--"]
    if request.paths.len > 0:
      args.add request.paths
    else:
      for root in request.roots:
        args.add root.path

    let process = startProcess("rg", args = args, options = {poUsePath, poStdErrToStdOut})
    defer:
      process.close()
    let output = process.outputStream
    var indexByPath = initTable[string, int]()
    var total = 0
    var line = ""
    while output.readLine(line):
      if line.len == 0 or line[0] != '{':
        continue
      let message = parseJson(line)
      if message{"type"}.getStr != "match":
        continue
      let data = message["data"]
      let path = data["path"]{"text"}.getStr.unixPath
      let number = data["line_number"].getInt
      if path.len == 0 or (request.line > 0 and number != request.line):
        continue

      var matches: seq[Slice[int]]
      let text = data["lines"]{"text"}.getStr.strip(leading = false, chars = {'\r', '\n'})
      for m in findAll(text, regex):
        let bounds = m.boundaries
        if bounds.b >= bounds.a:
          matches.add bounds
      if matches.len == 0:
        continue

      if path notin indexByPath:
        indexByPath[path] = result.files.len
        result.files.add FileMatches(path: path)
      let index = indexByPath[path]
      result.files[index].lines.add makeLineMatch(number, text, matches)
      result.files[index].count += matches.len
      total += matches.len
      if limit > 0 and total >= limit:
        result.limited = true
        break

    if result.limited:
      process.terminate()
    discard process.waitForExit()
  except CatchableError as e:
    error = "Search failed: " & e.msg

proc buildSearchTree(files: var seq[FileMatches], roots: seq[SearchRoot]): ItemTree[SearchItem] =
  ## Files are grouped by the workspace folder which contains them (the first one if none does).
  var roots = roots
  for root in roots.mitems:
    root.path = root.path.unixPath
  files.sort(proc(a, b: FileMatches): int = cmp(a.path, b.path))
  for file in files.mitems:
    file.lines.sort(proc(a, b: LineMatch): int = cmp(a.number, b.number))

  var rootFiles = newSeq[seq[int]](roots.len)
  for i, file in files:
    if roots.len == 0:
      break
    var best = -1
    for r, root in roots:
      if file.path.startsWith(root.path & "/") and (best < 0 or root.path.len > roots[best].path.len):
        best = r
    rootFiles[max(best, 0)].add i

  var rootBuilder = TreeBuilder[SearchItem]()
  for r, root in roots:
    if rootFiles[r].len == 0:
      continue
    var workspaceCount = 0
    var fileBuilder = TreeBuilder[SearchItem]()
    for i in rootFiles[r]:
      let file = files[i]
      workspaceCount += file.count
      var lineBuilder = TreeBuilder[SearchItem]()
      for line in file.lines:
        discard lineBuilder.add SearchItem(kind: SearchLine, key: "L" & $line.number, name: line.text,
          path: file.path, lineNumber: line.number, column: line.column, ranges: line.ranges, count: line.ranges.len)
      var directory = ""
      if file.path.startsWith(root.path & "/"):
        directory = file.path[root.path.len + 1 .. ^1].parentDir
        if directory == ".":
          directory = ""
      let fileIndex = fileBuilder.add SearchItem(kind: SearchFile, key: file.path, name: file.path.extractFilename,
        path: file.path, detail: directory, count: file.count)
      fileBuilder.addChild(fileIndex, lineBuilder.build())
    let workspaceIndex = rootBuilder.add SearchItem(kind: SearchWorkspace, key: root.path, name: root.label,
      count: workspaceCount)
    rootBuilder.addChild(workspaceIndex, fileBuilder.build())
  rootBuilder.build()

proc searchFiles*(request: SearchRequest): SearchOutcome =
  ## Searches the workspace and builds the result tree. Runs on a background thread.
  try:
    let regex = compileQuery(request)
    var (files, limited) = collectMatches(request, regex, request.maxMatches, result.error)
    if result.error.len > 0:
      return
    result.limited = limited
    result.fileCount = files.len
    for file in files:
      result.matchCount += file.count
    result.tree = buildSearchTree(files, request.roots)
  except RegexError as e:
    result.error = "Invalid regular expression: " & e.msg

proc replaceInFiles*(request: ReplaceRequest): ReplaceOutcome =
  ## Replaces every match selected by `request.search` and writes the changed files. Runs on a background thread.
  try:
    let regex = compileQuery(request.search)
    let (files, _) = collectMatches(request.search, regex, 0, result.error)
    if result.error.len > 0:
      return
    for file in files:
      if file.path in request.skipFiles:
        continue
      var lines = readFile(file.path).split('\n')
      var changed = 0
      for line in file.lines:
        let index = line.number - 1
        if index < 0 or index >= lines.len:
          continue
        let replaced = replaceInLine(lines[index], regex, request.replacement, request.search.useRegex)
        if replaced != lines[index]:
          lines[index] = replaced
          inc changed
      if changed > 0:
        writeFile(file.path, lines.join("\n"))
        result.changedFiles.add file.path
        result.replacedLines += changed
  except RegexError as e:
    result.error = "Invalid regular expression: " & e.msg
  except CatchableError as e:
    result.error = "Replace failed: " & e.msg
