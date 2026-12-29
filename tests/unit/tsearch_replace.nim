discard """
  action: "run"
  cmd: "nim $target --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 60
  targets: "c"
  matrix: ""
"""

import std/[unittest, os, strutils]
import regex
import misc/[search_replace, item_tree]

suite "Search Replace":

  test "Regex replacement expands capture groups":
    check replaceInLine("Doc Doc", re2"(D)oc", "[$1]oc", true) == "[D]oc [D]oc"

  test "Literal replacement is not expanded":
    check replaceInLine("Doc", re2"Doc", "$1", false) == "$1"

  test "Regex replacement expands whole match and escaped dollar":
    check replaceInLine("abc", re2"b", "[$&$$]", true) == "a[b$]c"

  test "Empty matches are skipped":
    check replaceInLine("abc", re2"x*", "-", true) == "abc"

  test "Whole word pattern does not match inside words":
    let pattern = re2(searchPattern("Doc", useRegex = false, wholeWord = true))
    check replaceInLine("TextDocument Doc", pattern, "X", false) == "TextDocument X"

  test "Literal pattern escapes regex characters":
    let pattern = re2(searchPattern("a.c", useRegex = false, wholeWord = false))
    check replaceInLine("abc a.c", pattern, "X", false) == "abc X"

suite "Workspace search":

  let dir = getTempDir() / "nev-search-replace-test"
  let root = (path: dir.replace('\\', '/'), label: "ws")

  proc request(query: string): SearchRequest =
    SearchRequest(query: query, roots: @[root])

  setup:
    removeDir(dir)
    createDir(dir / "sub")
    writeFile(dir / "a.txt", "foo bar\nno\nfoo foo\n")
    writeFile(dir / "sub" / "b.txt", "xfoo\n")

  test "Include and exclude globs apply on top of ignore files":
    check parseGlobList(" *.ts, src/**/include ,,") == @["*.ts", "src/**/include"]
    writeFile(dir / ".ignore", "sub/\n")
    check searchFiles(request("foo")).fileCount == 1
    var req = request("foo")
    req.noIgnoreFiles = true
    check searchFiles(req).fileCount == 2
    req.excludeGlobs = @["sub/**"]
    check searchFiles(req).fileCount == 1
    req.excludeGlobs = @[]
    req.includeGlobs = @["*.txt"]
    check searchFiles(req).fileCount == 2

  test "Results are a tree of workspace, file and line items":
    let outcome = searchFiles(request("foo"))
    check outcome.error == ""
    check outcome.matchCount == 4
    check outcome.fileCount == 2
    check outcome.tree.len == 1
    check outcome.tree[0].kind == SearchWorkspace
    check outcome.tree[0].count == 4
    let files = outcome.tree.child(0)
    check files.len == 2
    check files[1].detail == "sub"
    let lines = files.child(0)
    check lines.len == 2
    check lines[0].lineNumber == 1
    check lines[0].ranges == @[0..2]

  test "Replace skips files which are passed as skipped":
    let skipped = (dir / "sub" / "b.txt").replace('\\', '/')
    let outcome = replaceInFiles(ReplaceRequest(search: request("foo"), replacement: "X", skipFiles: @[skipped]))
    check outcome.error == ""
    check outcome.changedFiles.len == 1
    check outcome.replacedLines == 2
    check readFile(dir / "a.txt") == "X bar\nno\nX X\n"
    check readFile(dir / "sub" / "b.txt") == "xfoo\n"

  test "Replace of a single line only touches that line":
    let search = SearchRequest(query: "foo", roots: @[root], paths: @[(dir / "a.txt").replace('\\', '/')], line: 3)
    let outcome = replaceInFiles(ReplaceRequest(search: search, replacement: "X"))
    check outcome.replacedLines == 1
    check readFile(dir / "a.txt") == "foo bar\nno\nX X\n"

  test "Invalid regular expression is reported as error":
    var search = request("(")
    search.useRegex = true
    check searchFiles(search).error.startsWith("Invalid regular expression")
