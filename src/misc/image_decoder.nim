import pixie
import misc/gif as animatedGif

type
  ImageDecoder* = object
    data*: string
    animated*: bool
    frame*: Image
    delay*: float
    error*: string
    frames: iterator(decoder: ptr ImageDecoder): tuple[image: Image, timestamp: float] {.closure, raises: [PixieError].}

iterator gifFrames(decoder: ptr ImageDecoder): tuple[image: Image, timestamp: float] {.closure, raises: [PixieError].} =
  for frame in animatedGif.decodeGif(decoder.data):
    yield frame

proc decodeNextImageFrame*(decoder: ptr ImageDecoder) {.gcsafe, raises: [].} =
  ## Called serially on a worker; the caller owns the decoder until it returns.
  {.cast(gcsafe).}:
    decoder.frame = nil
    decoder.error = ""
    try:
      if not decoder.animated:
        decoder.frame = decodeImage(decoder.data)
        return
      if decoder.frames == nil:
        decoder.frames = gifFrames
      var frame = decoder.frames(decoder)
      if finished(decoder.frames):
        decoder.frames = gifFrames
        frame = decoder.frames(decoder)
        if finished(decoder.frames):
          decoder.error = "GIF contains no image frames"
          return
      decoder.frame = frame.image
      decoder.delay = frame.timestamp
    except PixieError as e:
      decoder.error = e.msg
