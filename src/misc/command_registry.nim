import std/[os, json, strutils, sysrand]
import misc/atomic_file

when defined(windows):
  import winim/lean
  proc ConvertStringSecurityDescriptorToSecurityDescriptorW(
    text: LPCWSTR, revision: DWORD, descriptor: ptr PSECURITY_DESCRIPTOR,
    size: ptr ULONG): WINBOOL {.stdcall, dynlib: "advapi32", importc.}

{.push gcsafe.}
{.push raises: [].}

proc commandRegistryDir*(): string =
  when defined(windows):
    getEnv("APPDATA") / "Nev" / "command-servers"
  elif defined(macosx):
    getDataDir() / "Nev" / "command-servers"
  else:
    getEnv("XDG_STATE_HOME", getEnv("HOME") / ".local" / "state") / "Nev" / "command-servers"

proc commandSecret*(): string {.raises: [OSError].} =
  for b in urandom(32):
    result.add toHex(b, 2).toLowerAscii

proc protectRegistryPath(path: string, directory: bool) {.raises: [OSError].} =
  when defined(windows):
    # A protected DACL prevents inherited permissions from exposing the token.
    let sddl = newWideCString("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;OW)")
    var descriptor: PSECURITY_DESCRIPTOR
    if ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, descriptor.addr, nil) == 0:
      raiseOSError(osLastError())
    defer: discard LocalFree(cast[HLOCAL](descriptor))
    if SetFileSecurityW(newWideCString(path), cast[SECURITY_INFORMATION](0x80000004'u32), descriptor) == 0:
      raiseOSError(osLastError())
  else:
    setFilePermissions(path, if directory: {fpUserRead, fpUserWrite, fpUserExec}
      else: {fpUserRead, fpUserWrite})

proc writeCommandRegistry*(path: string, entry: JsonNode) {.raises: [OSError, IOError].} =
  let dir = path.parentDir
  createDir(dir)
  protectRegistryPath(dir, true)
  let temporary = path & ".tmp"
  try:
    writeFile(temporary, $entry)
    protectRegistryPath(temporary, false)
    moveFileAtomic(temporary, path)
  finally:
    if fileExists(temporary):
      removeFile(temporary)
