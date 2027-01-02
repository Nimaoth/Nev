import std/[algorithm, tables, strutils, unicode, uri]
import nimsumtree/[arc, rope]
import misc/[custom_async, custom_logger]
import vfs

const currentSourcePath2 = currentSourcePath()
include module_base

{.push modrtl, gcsafe, raises: [].}
proc newVFSHttps*(): VFS
proc newVFSHttp*(): VFS
{.pop.}

when implModule and defined(emscripten):
  {.push gcsafe, raises: [].}
  logCategory "vfs-https"

  type
    HttpsFetch = proc(url: string): Future[string].Raising([IOError]) {.gcsafe, raises: [].}
    VFSHttps2 = object
      cache: Table[string, Future[string].Raising([IOError])]
      fetch: HttpsFetch
      scheme: string

  when defined(emscripten):
    {.passL: "-sFETCH=1".}
    type BrowserFetch {.importc: "emscripten_fetch_t", header: "<emscripten/fetch.h>", bycopy.} = object
      data: pointer
      numBytes: uint64
      readyState: cushort
      status: cushort

    {.emit: """
    #include <emscripten/fetch.h>
    #include <string.h>
    static void nev_https_done(emscripten_fetch_t *fetch) {
      fetch->readyState = 4;
    }
    static emscripten_fetch_t *nev_https_fetch(const char *url) {
      emscripten_fetch_attr_t attr;
      emscripten_fetch_attr_init(&attr);
      strcpy(attr.requestMethod, "GET");
      attr.attributes = EMSCRIPTEN_FETCH_LOAD_TO_MEMORY | EMSCRIPTEN_FETCH_REPLACE;
      attr.timeoutMSecs = 120000;
      attr.onsuccess = nev_https_done;
      attr.onerror = nev_https_done;
      return emscripten_fetch(&attr, url);
    }
    """.}
    proc browserFetch(url: cstring): ptr BrowserFetch {.importc: "nev_https_fetch", nodecl.}
    proc browserClose(fetch: ptr BrowserFetch): cint {.importc: "emscripten_fetch_close", header: "<emscripten/fetch.h>".}

    proc fetchHttps(url: string): Future[string] {.async: (raises: [IOError]).} =
      let request = browserFetch(url.cstring)
      if request == nil:
        raise newException(IOError, "Failed to start HTTPS download: " & url)
      defer:
        discard browserClose(request)
      try:
        while request.readyState != 4:
          await sleepAsync(10.milliseconds)
        if request.status < 200 or request.status >= 300:
          raise newException(IOError, "HTTPS download failed (status " & $request.status &
            "; check network access and CORS): " & url)
        if request.numBytes > int.high.uint64:
          raise newException(IOError, "HTTPS resource is too large: " & url)
        result = newString(request.numBytes.int)
        if result.len > 0:
          if request.data == nil:
            raise newException(IOError, "HTTPS download returned no data: " & url)
          copyMem(result[0].addr, request.data, result.len)
      except CancelledError as e:
        raise newException(IOError, "HTTPS download cancelled: " & url, e)
  else:
    when defined(windows) and defined(clang):
      # Clang also defines _MSC_VER; keep BearSSL on its Clang intrinsic path.
      {.passC: "-DBR_MSC=0".}
    import chronos/apps/http/httpclient
    proc fetchHttps(url: string): Future[string] {.async: (raises: [IOError]).} =
      let session = HttpSessionRef.new()
      try:
        let (status, data) = await session.fetch(parseUri(url))
        if status < 200 or status >= 300:
          raise newException(IOError, "HTTPS download failed (status " & $status & "): " & url)
        result = newString(data.len)
        if data.len > 0:
          copyMem(result[0].addr, data[0].unsafeAddr, data.len)
      except HttpError as e:
        raise newException(IOError, "HTTPS download failed: " & url & ": " & e.msg, e)
      except CancelledError as e:
        raise newException(IOError, "HTTPS download cancelled: " & url, e)
      except ValueError as e:
        raise newException(IOError, "HTTPS download failed: " & url & ": " & e.msg, e)
      finally:
        await noCancel(session.closeWait())

  proc httpsName(self: VFS): string = "VFSHttps"

  proc httpsRead(self: VFS, path: string, flags: set[ReadFlag]): Future[string] {.async: (raises: [IOError]).} =
    let data = cast[ptr VFSHttps2](self.get.impl)
    let url = data.scheme & "://" & path
    try:
      let parsed = parseUri(url)
      if parsed.scheme != data.scheme or parsed.hostname.len == 0 or '\0' in path:
        raise newException(IOError, "Invalid HTTPS resource: " & url)
    except ValueError as e:
      raise newException(IOError, "Invalid HTTPS resource: " & url, e)
    if path notin data.cache:
      data.cache[path] = data.fetch(url)
    let pending = data.cache.getOrDefault(path)
    try:
      result = await noCancel(pending)
    except IOError as e:
      if data.cache.getOrDefault(path) == pending:
        data.cache.del(path)
      raise e
    if Binary notin flags and result.validateUtf8 >= 0:
      raise newException(InvalidUtf8Error, "Invalid UTF-8 in HTTPS resource: " & url)

  proc httpsReadRope(self: VFS, path: string, target: ptr Rope): Future[void] {.async: (raises: [IOError]).} =
    target[] = Rope.new(await self.httpsRead(path, {}))

  proc httpsWrite(self: VFS, path: string, content: string): Future[void] {.async: (raises: [IOError]).} =
    raise newException(IOError, "HTTPS resources are read-only: " & path)

  proc httpsWriteRope(self: VFS, path: string, content: sink RopeSlice[int]): Future[void] {.async: (raises: [IOError]).} =
    raise newException(IOError, "HTTPS resources are read-only: " & path)

  proc httpsCreateDir(self: VFS, path: string): Future[void] {.async: (raises: [IOError]).} =
    raise newException(IOError, "HTTPS resources are read-only: " & path)

  proc httpsDelete(self: VFS, path: string): Future[bool] {.async: (raises: []).} =
    log lvlError, "Cannot delete read-only HTTPS resource: ", path
    return false

  proc httpsSetAttributes(self: VFS, path: string, attributes: FileAttributes): Future[void] {.async: (raises: [IOError]).} =
    raise newException(IOError, "HTTPS resources are read-only: " & path)

  proc httpsCopyFile(self: VFS, src, dest: string): Future[void] {.async: (raises: [IOError]).} =
    raise newException(IOError, "HTTPS resources are read-only: " & dest)

  proc httpsGetDirectoryListing(self: VFS, path: string): Future[DirectoryListing] {.async: (raises: []).} =
    let data = cast[ptr VFSHttps2](self.get.impl)
    for file in data.cache.keys:
      result.files.add(file)
    result.files.sort()

  proc newVFSWithScheme(scheme: string): VFS =
    let data = create(VFSHttps2)
    data.scheme = scheme
    data.fetch = fetchHttps
    result = newVFS()
    result.getMutUnsafe.impl = data
    result.getMutUnsafe.nameImpl = httpsName
    result.getMutUnsafe.readImpl = httpsRead
    result.getMutUnsafe.readRopeImpl = httpsReadRope
    result.getMutUnsafe.writeImpl = httpsWrite
    result.getMutUnsafe.writeRopeImpl = httpsWriteRope
    result.getMutUnsafe.createDirImpl = httpsCreateDir
    result.getMutUnsafe.deleteImpl = httpsDelete
    result.getMutUnsafe.setFileAttributesImpl = httpsSetAttributes
    result.getMutUnsafe.copyFileImpl = httpsCopyFile
    result.getMutUnsafe.getDirectoryListingImpl = httpsGetDirectoryListing

  proc newVFSHttps*(): VFS = newVFSWithScheme("https")
  proc newVFSHttp*(): VFS = newVFSWithScheme("http")

  proc init_module_vfs_https*() {.cdecl, exportc, dynlib.} =
    discard

else:
  proc newVFSHttps*(): VFS =
    discard
  proc newVFSHttp*(): VFS =
    discard
