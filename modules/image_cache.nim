import std/[tables, strutils, os]
import service, vfs, platform
from scripting_api import Backend
import misc/[custom_async, custom_logger, event, gif_player, util]
from nuigi import UiImageId

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}
logCategory "image-cache"

type CachedImage* = ref object
  path*: string
  image*: UiImageId
  width*, height*: int
  loaded*: bool
  onChanged*: Event[void]
  player: GifPlayer
  vfs: VFS
  platform: Platform
  references: int
  generation: int

{.push modrtl.}
proc acquireImage*(vfs: VFS, path: string): CachedImage
proc releaseImage*(image: CachedImage)
proc markVisible*(image: CachedImage)
proc clearImageCache*()
{.pop.}

proc imageExtension*(path: string): string =
  let suffix = path.find({'?', '#'})
  let filename = if suffix >= 0: path[0 ..< suffix] else: path
  filename.splitFile.ext.toLowerAscii

proc resolveCachedImagePath*(vfs: VFS, path: string, basePath = "",
    remaps: seq[seq[string]] = @[]): string =
  result = path
  for remap in remaps:
    if remap.len != 2:
      log lvlError, &"Invalid markdown image path remap: {remap}"
    elif result.startsWith(remap[0]):
      result = remap[1] & result[remap[0].len .. ^1]
      break
  if result.startsWith("https://"):
    return
  if not result.isAbsolute and not result.startsWith("/") and
      not result.startsWith("\\") and not result.contains("://"):
    result = basePath // result
  result = vfs.normalize(result)

when implModule:
  var images: Table[string, CachedImage]

  proc invalidate(image: CachedImage) =
    inc image.generation
    image.player.stop()
    image.player = nil
    if image.image.uint64 != 0:
      image.platform.destroyImage(image.image)
    image.image = UiImageId(0)
    image.loaded = false

  proc changed(image: CachedImage) =
    image.onChanged.invoke()
    image.platform.requestRender(redrawEverything = true)

  proc load(image: CachedImage) {.async.} =
    let generation = image.generation
    try:
      let data = await image.vfs.read(image.path, {Binary})
      if image.generation != generation:
        return
      let animated = image.path.imageExtension == ".gif"
      let player = newGifPlayer(data, animated)
      image.player = player
      await player.decodeFrame()
      if image.generation != generation:
        return
      if player.decoder.error.len > 0 or player.decoder.frame == nil:
        log lvlError, &"Failed to decode image '{image.path}': {player.decoder.error}"
        return
      let frame = player.decoder.frame
      image.width = frame.width
      image.height = frame.height
      image.image = image.platform.uploadImagePixels(UiImageId(0), frame.width, frame.height, frame.data)
      if image.image.uint64 == 0:
        log lvlError, &"Failed to upload image '{image.path}'"
        return
      image.loaded = true
      if not animated:
        image.player = nil
      image.changed()
      if animated:
        await player.play(
          proc(): bool =
            let frame = player.decoder.frame
            if frame.width != image.width or frame.height != image.height or
                image.platform.uploadImagePixels(image.image, frame.width, frame.height, frame.data).uint64 == 0:
              log lvlError, &"Failed to update GIF '{image.path}'"
              return false
            true,
          proc() = image.changed(),
          proc(message: string) =
            log lvlError, &"Failed to decode GIF '{image.path}': {message}")
    except CatchableError as e:
      if image.generation == generation:
        log lvlError, &"Failed to load image '{image.path}': {e.msg}"

  proc acquireImage*(vfs: VFS, path: string): CachedImage =
    let key = vfs.resolveCachedImagePath(path)
    {.cast(gcsafe).}:
      result = images.getOrDefault(key)
      if result != nil:
        inc result.references
        return
      let platform = getServiceChecked(PlatformService).platform
      result = CachedImage(path: key, vfs: vfs, platform: platform, references: 1)
      images[key] = result
    if result.platform.backend == Backend.Gui and result.platform.uploadImagePixelsImpl != nil:
      asyncSpawn result.load()

  proc releaseImage*(image: CachedImage) =
    if image == nil:
      return
    dec image.references
    if image.references == 0:
      image.invalidate()
      {.cast(gcsafe).}:
        images.del(image.path)

  proc markVisible*(image: CachedImage) =
    if image != nil:
      image.player.markVisible()

  proc clearImageCache*() =
    var pending: seq[CachedImage]
    {.cast(gcsafe).}:
      for image in images.values:
        pending.add image
    for image in pending:
      image.invalidate()
      image.changed()
      if image.references > 0 and image.platform.backend == Backend.Gui and
          image.platform.uploadImagePixelsImpl != nil:
        asyncSpawn image.load()
