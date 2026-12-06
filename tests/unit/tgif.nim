discard """
  action: "run"
  cmd: "nim $target $options $file"
"""

import std/[base64, unittest, threadpool, options]
import nimsumtree/rope
import misc/[gif, image_decoder, rope_regex, custom_async]
import ../../modules/markdown_component

proc decodeOnWorker(decoder: ptr ImageDecoder): int {.gcsafe, raises: [].} =
  decodeNextImageFrame(decoder)
  getThreadId()

suite "GIF decoder":
  test "decodes and loops a frame":
    let data = decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==")
    let dimensions = decodeGifDimensions(data)
    check dimensions.width == 1
    check dimensions.height == 1
    var count = 0
    for (image, delay) in decodeGif(data, loop = true):
      check image.width == 1
      check image.height == 1
      check delay == 0
      inc count
      if count == 2:
        break
    check count == 2

  test "worker decodes successive GIF frames and loops":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
    let mainThread = getThreadId()
    for i in 0 .. 2:
      let worker = spawn decodeOnWorker(decoder.addr)
      check ^worker != mainThread
      check decoder.error == ""
      require decoder.frame != nil
      let pixel = decoder.frame.data[0]
      if i mod 2 == 0:
        check pixel.r == 255 and pixel.b == 0
        check abs(decoder.delay - 0.05) < 0.001
      else:
        check pixel.r == 0 and pixel.b == 255
        check abs(decoder.delay - 0.1) < 0.001

  test "invalid image reports a decode error":
    var decoder = ImageDecoder(animated: true, data: "not a GIF")
    let worker = spawn decodeOnWorker(decoder.addr)
    discard ^worker
    check decoder.frame == nil
    check decoder.error.len > 0

  test "truncated LZW data reports an error":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"))
    decodeNextImageFrame(decoder.addr)
    check decoder.frame == nil
    check decoder.error.len > 0

  test "background disposal displays the frame before clearing it":
    var data = decode("R0lGODlhAQABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7")
    data[11] = '\x01'
    data[22] = '\x08'
    var decoder = ImageDecoder(animated: true, data: data)
    decodeNextImageFrame(decoder.addr)
    check decoder.error == ""
    require decoder.frame != nil
    check decoder.frame.data[0].r == 255 and decoder.frame.data[0].b == 0
    decodeNextImageFrame(decoder.addr)
    check decoder.error == ""
    require decoder.frame != nil
    check decoder.frame.data[0].r == 0 and decoder.frame.data[0].b == 255

  test "restore-previous disposal preserves the canvas for later frames":
    var decoder = ImageDecoder(animated: true, data: decode(
      "R0lGODlhAgABAIAAAP8AAAAA/yH5BAAFAAAALAAAAAACAAEAAAICBAoAIfkEDAUAAAAsAAAAAAEAAQAAAgJMAQAh+QQABQAAACwBAAAAAQABAAACAkwBADs="))
    for i in 0 .. 2:
      decodeNextImageFrame(decoder.addr)
      check decoder.error == ""
      require decoder.frame != nil
      if i == 2:
        check decoder.frame.data[0].r == 255
        check decoder.frame.data[1].b == 255

suite "Markdown image links":
  test "accepts supported image paths and rejects other links":
    check markdownImagePath("[one](a.PNG)") == some("a.PNG")
    check markdownImagePath("[two](dir/b.gif)") == some("dir/b.gif")
    check markdownImagePath("[x](c.bmp)") == some("c.bmp")
    check markdownImagePath("[x](a.txt)").isNone

  test "searches rope snapshots with byte-accurate ranges":
    let content = Rope.new("é ![one](a.PNG)\n![two](dir/b.gif) [x](a.txt)")
    let ranges = waitFor findAllAsync(content.slice(int), "\\[.*?\\]\\(.*?\\)")
    require ranges.len == 3
    check ranges[0].a.row == 0 and ranges[0].a.column == 4
    check markdownImagePath($content[ranges[0]]) == some("a.PNG")
    check ranges[1].a.row == 1 and ranges[1].a.column == 1
    check markdownImagePath($content[ranges[1]]) == some("dir/b.gif")
    check markdownImagePath($content[ranges[2]]).isNone
