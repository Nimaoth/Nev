discard """
  cmd: "nim $target --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
"""

import std/unittest
import misc/diff
import nimsumtree/rope

# Mirrors the edit construction in TextDocumentEditor.stageSelectedAsync (modules/text/text_editor.nim)
proc stageEdits(indexRope: Rope, mappings: seq[LineMapping], selFirst, selLast: Point): RopeDiff[Point] =
  let stagedRope = indexRope.clone()
  for mapping in mappings:
    var rangeOld: Range[Point]
    var rangeNew: Range[Point]
    rangeOld.a.row = mapping.source.first.uint32
    rangeOld.b.row = mapping.source.last.uint32
    rangeNew.a.row = mapping.target.first.uint32
    rangeNew.b.row = mapping.target.last.uint32
    let endOld = stagedRope.endPoint
    rangeOld.a = min(rangeOld.a, endOld)
    rangeOld.b = min(rangeOld.b, endOld)
    let insertAfterUnterminatedLine = rangeOld.a == endOld and endOld.column > 0

    if rangeNew.a <= selLast and rangeNew.b >= selFirst:
      var rangeNewClamped = rangeNew
      rangeNewClamped.a = max(rangeNew.a, selFirst)
      rangeNewClamped.b = min(rangeNew.b, selLast)

      var text = Rope.new("")
      for line in mapping.lines:
        text.add line
        text.add "\n"

      let rangeNewRel = (rangeNewClamped.a - rangeNew.a).toPoint...(rangeNewClamped.b - rangeNew.a).toPoint
      if selFirst == selLast or (selFirst <= rangeNew.a and selLast >= rangeNew.b):
        var textFull = Rope.new("")
        if insertAfterUnterminatedLine:
          textFull.add "\n"
        textFull.add text.toRope()
        result.edits.add (rangeOld, rangeNew, textFull.slice(Point))

      else:
        let textOld = stagedRope.slice(rangeOld)
        let diff = diff(textOld, text.slice(Point))
        let rangeOldRel = diff.newToOld(rangeNewRel)
        let rangeOldClamped = rangeOld.a + rangeOldRel

        var textClamped = Rope.new("")
        if rangeOldClamped.a == endOld and endOld.column > 0:
          textClamped.add "\n"
        textClamped.add text.slice(rangeNewRel).toRope()
        result.edits.add (rangeOldClamped, rangeNewClamped, textClamped.slice(Point))

suite "Staging a partial hunk":
  test "stage first lines of an addition appended after the last line":
    let index = Rope.new("line0\n")
    var addedLines: seq[string]
    for i in 0..<20:
      addedLines.add "add" & $i
    let mappings = @[LineMapping(source: (1, 1), target: (1, 21), lines: addedLines)]

    let ropeDiff = stageEdits(index, mappings, Point.init(1, 0), Point.init(4, 0))
    let staged = index.slice(Point).apply(ropeDiff)

    check $staged == "line0\nadd0\nadd1\nadd2\n"

  test "index without trailing newline, full stage":
    let index = Rope.new("line0")
    var addedLines = @["line0"]
    for i in 0..<20:
      addedLines.add "add" & $i
    let mappings = @[LineMapping(source: (0, 1), target: (0, 21), lines: addedLines)]

    let ropeDiff = stageEdits(index, mappings, Point.init(0, 0), Point.init(30, 0))
    let staged = index.slice(Point).apply(ropeDiff)

    var expected = "line0\n"
    for i in 0..<20:
      expected.add "add" & $i & "\n"
    check $staged == expected

  test "index without trailing newline, partial stage of the appended lines":
    let index = Rope.new("line0")
    var addedLines = @["line0"]
    for i in 0..<20:
      addedLines.add "add" & $i
    let mappings = @[LineMapping(source: (0, 1), target: (0, 21), lines: addedLines)]

    let ropeDiff = stageEdits(index, mappings, Point.init(1, 0), Point.init(4, 0))
    let staged = index.slice(Point).apply(ropeDiff)

    check $staged == "line0\nadd0\nadd1\nadd2\n"

  test "hunk past the end of an index without trailing newline (nprof README shape)":
    let index = Rope.new("a\nb\nc\nd\ne")
    let mappings = @[LineMapping(source: (6, 6), target: (6, 8), lines: @["x1", "x2"])]

    let ropeDiff = stageEdits(index, mappings, Point.init(5, 0), Point.init(9, 0))
    let staged = index.slice(Point).apply(ropeDiff)

    check $staged == "a\nb\nc\nd\ne\nx1\nx2\n"

  test "mappings from diffLines carry the new lines so a partial stage of an appended block works":
    let index = Rope.new("# t\n\nintro\n\nlink\n")
    let working = Rope.new("# t\n\nintro\n\nlink\n\nx1\nx2\nx3\nx4\n")
    let mappings = diffLines(index.slice(Point), working.slice(Point))
    check mappings.len == 1
    check mappings[0].lines.len == mappings[0].target.last - mappings[0].target.first

    let ropeDiff = stageEdits(index, mappings, Point.init(6, 0), Point.init(8, 0))
    let staged = index.slice(Point).apply(ropeDiff)

    check $staged == "# t\n\nintro\n\nlink\nx1\nx2\n"

  test "diffLines lines for a changed block with multibyte text and no trailing newline":
    let index = Rope.new("a\nb\n")
    let working = Rope.new("a\nüñí\nb\nlast ✓")
    let mappings = diffLines(index.slice(Point), working.slice(Point))
    var lines: seq[string]
    for m in mappings:
      lines.add m.lines
    check lines == @["üñí", "last ✓"]

  test "diffLines lines across several separated hunks":
    let index = Rope.new("a\nb\nc\nd\ne\nf\ng\n")
    let working = Rope.new("a\nB1\nB2\nc\nd\ne\nF\ng\nh\ni\n")
    let mappings = diffLines(index.slice(Point), working.slice(Point))
    check mappings.len == 3
    check mappings[0].lines == @["B1", "B2"]
    check mappings[1].lines == @["F"]
    check mappings[2].lines == @["h", "i"]

  test "diffLines accepts byte based rope slices":
    let index = Rope.new("a\nb\nc\n")
    let working = Rope.new("a\nB1\nc\nd")
    let mappings = diffLines(index.slice(), working.slice())
    var lines: seq[string]
    for m in mappings:
      lines.add m.lines
    check lines == @["B1", "d"]
