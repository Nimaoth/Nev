import misc/[custom_async, image_decoder, timer]

{.push gcsafe.}
{.push raises: [].}

type
  GifPlayer* = ref object
    decoder*: ImageDecoder
    active*: bool
    visible: bool
    visibleTimer: Timer

  GifFrameCallback* = proc(): bool {.closure, gcsafe, raises: [].}
  GifRefreshCallback* = proc() {.closure, gcsafe, raises: [].}
  GifErrorCallback* = proc(message: string) {.closure, gcsafe, raises: [].}

proc newGifPlayer*(data: string, animated = true): GifPlayer =
  GifPlayer(active: true, decoder: ImageDecoder(data: data, animated: animated))

proc stop*(self: GifPlayer) =
  if self != nil:
    self.active = false

proc markVisible*(self: GifPlayer) =
  if self != nil and self.active:
    self.visible = true
    self.visibleTimer = startTimer()

proc decodeFrame*(self: GifPlayer): Future[void] {.async.} =
  await spawnAsync(decodeNextImageFrame, self.decoder.addr)

proc play*(self: GifPlayer, onFrame: GifFrameCallback, onRefresh: GifRefreshCallback,
    onError: GifErrorCallback): Future[void] {.async.} =
  try:
    var frameTimer = startTimer()
    while self.active:
      let waitMs = if self.visible and self.visibleTimer.elapsed.ms <= 500: 20 else: 250
      await sleepAsync(waitMs.milliseconds)
      if not self.active:
        break
      if not self.visible or self.visibleTimer.elapsed.ms > 500:
        continue
      if frameTimer.elapsed.float64 < max(self.decoder.delay, 0.02):
        if self.visibleTimer.elapsed.ms > 200:
          onRefresh()
        continue
      await self.decodeFrame()
      if not self.active:
        break
      if self.decoder.error.len > 0 or self.decoder.frame == nil:
        onError(self.decoder.error)
        break
      if not onFrame():
        break
      frameTimer = startTimer()
      onRefresh()
  except CatchableError as e:
    if self.active:
      onError(e.msg)
