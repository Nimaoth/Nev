discard """
  action: "run"
  cmd: "nim $target --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 60
  targets: "c"
  matrix: ""
"""

import std/[unittest, options, json, sequtils, strformat, strutils]
import misc/[util, rope_utils, arena]
import nimsumtree/[rope, sumtree, buffer, clock]
import text/[display_map, wrap_map, tab_map]

var debug = false
template log(msg: untyped) =
  if debug:
    echo msg

const file = """

0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkkllllllllll0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkklllllllll

aa
"""
const fileMapRanges = @[
  WrapMapChunk(src: tabPoint(1, 122), dst: wrapPoint(1, 122)),
  WrapMapChunk(src: tabPoint(0, 0), dst: wrapPoint(1, 4)),
  WrapMapChunk(src: tabPoint(0, 118), dst: wrapPoint(0, 118)),
  WrapMapChunk(src: tabPoint(0, 0), dst: wrapPoint(1, 4)),
  WrapMapChunk(src: tabPoint(3, 0), dst: wrapPoint(3, 0)),
]

suite "Wrap map":
  proc prepareData(content: string): (Buffer, DisplayMap) =
    var b = initBuffer(content = content)
    check $b.visibleText == content

    var dm = DisplayMap.new()
    dm.setBuffer(b.snapshot.clone())
    let wm = dm.wrapMap
    wm.wrapWidth = 122
    wm.wrappedIndent = 4
    wm.snapshot.update(wm.snapshot.input.clone(), wm.wrapWidth, wm.wrappedIndent)
    (b, dm)

  proc testEdit(content: string, edits: openArray[(Range[Point], string)], expect: seq[WrapMapChunk]): bool =
    log &"===================== testEdit {edits}"
    log content
    log "====================="
    var (b, dm) = prepareData(content)
    let wm = dm.wrapMap
    discard b.edit edits
    log b.visibleText
    log "====================="
    for p in b.patches:
      let patch = p.patch.convert(Point, dm.buffer.visibleText, b.visibleText)
      log patch
      dm.edit(b.snapshot.clone(), patch)
      log wm.snapshot
      let actual = wm.snapshot.map.toSeq()
      check actual == expect
      if actual != expect:
        return false

    return true

  proc testEdit(content: string, edits: openArray[(Range[Point], string)], expect: seq[(Point, Point)]): bool =
    let expect = expect.mapIt(WrapMapChunk(src: it[0].TabPoint, dst: it[1].WrapPoint))
    testEdit(content, edits, expect)

  test "Initial update":
    let (b, dm) = prepareData(file)
    check dm.wrapMap.snapshot.map.toSeq() == fileMapRanges

  test "replacement edits keep the interpolated map consistent with its input":
    let content = "x".repeat(200) & "\n" & "y".repeat(200) & "\nlast"
    for edit in [
        (point(0, 54)...point(2, 4), "replacement\nnew line\nend"),
        (point(0, 54)...point(1, 150), "replacement\nnew line\nend"),
        (point(0, 54)...point(0, 150), "replacement\nnew line\nend"),
        (point(0, 0)...point(2, 4), "all new\ntext"),
        (point(0, 54)...point(0, 58), "abcd")]:
      var (b, dm) = prepareData(content)
      discard b.edit([edit])
      for p in b.patches:
        let patch = p.patch.convert(Point, dm.buffer.visibleText, b.visibleText)
        dm.edit(b.snapshot.clone(), patch)
      check dm.wrapMap.snapshot.validate()
      var snapshot = dm.wrapMap.snapshot.clone()
      var arena = initArena()
      var iter = snapshot.iter(arena.addr)
      iter.seekLine(0)
      var text = ""
      var finished = false
      for _ in 0..<1000:
        let chunk = iter.next()
        if chunk.isNone:
          finished = true
          break
        check chunk.get.wrapPoint == snapshot.toWrapPoint(chunk.get.inputChunk.outputPoint)
        for c in chunk.get.toOpenArray:
          text.add c
      check finished
      check text == ($b.visibleText).replace("\n", "")

  test "full replacement in an unwrapped map uses the new input once":
    var (b, dm) = prepareData("short")
    discard b.edit([(point(0, 0)...point(0, 5), "replacement\ntext")])
    for p in b.patches:
      let patch = p.patch.convert(Point, dm.buffer.visibleText, b.visibleText)
      dm.edit(b.snapshot.clone(), patch)
    check dm.wrapMap.snapshot.validate()
    check dm.wrapMap.snapshot.toWrapPoint(point(1, 4)) == wrapPoint(1, 4)

  test "multiple replacements interpolate at their shifted positions":
    let content = "x".repeat(200) & "\n" & "y".repeat(200) & "\nlast"
    var (b, dm) = prepareData(content)
    discard b.edit([
      (point(0, 40)...point(0, 160), "new\nfirst"),
      (point(1, 30)...point(1, 170), "new\nsecond")])
    for p in b.patches:
      let patch = p.patch.convert(Point, dm.buffer.visibleText, b.visibleText)
      dm.edit(b.snapshot.clone(), patch)
    check dm.wrapMap.snapshot.validate()

  test "Insert 0:0 'x'":
    check testEdit(file,
      edits = [(point(0, 0)...point(0, 0), "x")],
      expect = fileMapRanges)

  test "Insert 1:0 'x'":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 0), "x")],
      expect = @[
        (point(1, 123), point(1, 123)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:10 'x'":
    check testEdit(file,
      edits = [(point(1, 10)...point(1, 10), "xx")],
      expect = @[
        (point(1, 124), point(1, 124)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:122 'x'":
    check testEdit(file,
      edits = [(point(1, 122)...point(1, 122), "x")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 119), point(0, 119)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:244 'x'":
    check testEdit(file,
      edits = [(point(1, 244)...point(1, 244), "x")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 2:0 'x'":
    check testEdit(file,
      edits = [(point(2, 0)...point(2, 0), "x")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 3:0 'x'":
    check testEdit(file,
      edits = [(point(3, 0)...point(3, 0), "x")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 4:0 'x'":
    check testEdit(file,
      edits = [(point(4, 0)...point(4, 0), "x")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 1), point(3, 1)),
      ])

  test "Insert 0:0 '\\n'":
    check testEdit(file,
      edits = [(point(0, 0)...point(0, 0), "\n")],
      expect = @[
        (point(2, 122), point(2, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:0 '\\n'":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 0), "\n")],
      expect = @[
        (point(2, 122), point(2, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:10 '\\n'":
    check testEdit(file,
      edits = [(point(1, 10)...point(1, 10), "\n")],
      expect = @[
        (point(2, 112), point(2, 112)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:122 '\\n'":
    check testEdit(file,
      edits = [(point(1, 122)...point(1, 122), "\n")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(1, 118), point(1, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 1:244 '\\n'":
    check testEdit(file,
      edits = [(point(1, 244)...point(1, 244), "\n")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(4, 0), point(4, 0)),
      ])

  test "Insert 2:0 '\\n'":
    check testEdit(file,
      edits = [(point(2, 0)...point(2, 0), "\n")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(4, 0), point(4, 0)),
      ])

  test "Insert 3:0 '\\n'":
    check testEdit(file,
      edits = [(point(3, 0)...point(3, 0), "\n")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(4, 0), point(4, 0)),
      ])

  test "Insert 4:0 '\\n'":
    check testEdit(file,
      edits = [(point(4, 0)...point(4, 0), "\n")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(4, 0), point(4, 0)),
      ])

  test "Insert 0:0, 1:0, 1:10, 1:122, 1:244, 2:0, 3:0 'x'":
    let ps = [point(0, 0), point(1, 0), point(1, 10), point(1, 122), point(1, 244), point(2, 0), point(3, 0)]
    check testEdit(file,
      edits = ps.mapIt((it...it, "x")),
      expect = @[
        (point(1, 124), point(1, 124)),
        (point(0, 0), point(1, 4)),
        (point(0, 119), point(0, 119)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Insert 0:0, 1:0, 1:10, 1:122, 1:244, 2:0, 3:0, 4:0 'x'":
    let ps = [point(0, 0), point(1, 0), point(1, 10), point(1, 122), point(1, 244), point(2, 0), point(3, 0), point(4, 0)]
    check testEdit(file,
      edits = ps.mapIt((it...it, "x")),
      expect = @[
        (point(1, 124), point(1, 124)),
        (point(0, 0), point(1, 4)),
        (point(0, 119), point(0, 119)),
        (point(0, 0), point(1, 4)),
        (point(3, 1), point(3, 1)),
      ])

  # test "Delete 0:0 ''":
  #   check testEdit(file,
  #     edits = [(point(0, 0)...point(0, 0), "")],
  #     expect = @[
  #       (point(2, 122), point(2, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(0, 122), point(0, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(3, 0), point(3, 0)),
  #     ])

  test "Delete 1:0-1:1":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 1), "")],
      expect = @[
        (point(1, 121), point(1, 121)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:10-1:11":
    check testEdit(file,
      edits = [(point(1, 10)...point(1, 11), "")],
      expect = @[
        (point(1, 121), point(1, 121)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:122-1:123":
    check testEdit(file,
      edits = [(point(1, 122)...point(1, 123), "")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 117), point(0, 117)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:244-1:245":
    check testEdit(file,
      edits = [(point(1, 244)...point(1, 245), "")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  # test "Delete 2:0-2:0":
  #   check testEdit(file,
  #     edits = [(point(2, 0)...point(2, 0), "")],
  #     expect = @[
  #       (point(1, 122), point(1, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(0, 122), point(0, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(3, 0), point(3, 0)),
  #     ])

  test "Delete 3:0-3:1":
    check testEdit(file,
      edits = [(point(3, 0)...point(3, 1), "")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  # test "Delete 4:0-4:0":
  #   check testEdit(file,
  #     edits = [(point(4, 0)...point(4, 0), "")],
  #     expect = @[
  #       (point(1, 122), point(1, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(0, 122), point(0, 122)),
  #       (point(0, 0), point(1, 4)),
  #       (point(3, 0), point(3, 0)),
  #     ])





  test "Delete 3:0-4:0, 4:1-5:0":
    let file = """

0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkkllllllllll0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkklllllllll


a
a
"""

    check testEdit(file,
      edits = [(point(3, 0)...point(4, 0), ""), (point(4, 1)...point(5, 0), "")],
      expect = @[
        (point(1, 122), point(1, 122)),
        (point(0, 0), point(1, 4)),
        (point(0, 118), point(0, 118)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:0-1:259":
    # debug = true
    # debugWrapMap = true
    let file = """

0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkkllllllllll0123456789+-aaaaaaaa+bbbbbbbbbccccccccccddddddddddeeeeeeeeeeffffffffffgggggggggghhhhhhhhhhiiiiiiiiiijjjjjjjjjjkkkkkkkkkklllllllll

aa
"""
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 259), "")],
      expect = @[
        (point(1, 0), point(1, 0)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:0-1:243":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 243), "")],
      expect = @[
        (point(1, 0), point(1, 0)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:0-1:244":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 244), "")],
      expect = @[
        (point(1, 0), point(1, 0)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:0-1:245":
    check testEdit(file,
      edits = [(point(1, 0)...point(1, 245), "")],
      expect = @[
        (point(1, 0), point(1, 0)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:1-1:243":
    check testEdit(file,
      edits = [(point(1, 1)...point(1, 243), "")],
      expect = @[
        (point(1, 1), point(1, 1)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:1-1:244":
    check testEdit(file,
      edits = [(point(1, 1)...point(1, 244), "")],
      expect = @[
        (point(1, 1), point(1, 1)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])

  test "Delete 1:1-1:245":
    check testEdit(file,
      edits = [(point(1, 1)...point(1, 245), "")],
      expect = @[
        (point(1, 1), point(1, 1)),
        (point(0, 0), point(1, 4)),
        (point(3, 0), point(3, 0)),
      ])
