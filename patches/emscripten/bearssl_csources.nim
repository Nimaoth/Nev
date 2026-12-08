## Nim-BearSSL
## Copyright (c) 2018-2022 Status Research & Development GmbH
## Licensed under either of
##  * Apache License, version 2.0, ([LICENSE-APACHE](LICENSE-APACHE))
##  * MIT license ([LICENSE-MIT](LICENSE-MIT))
## at your option.
## This file may not be copied, modified, or distributed except according to
## those terms.

import std/[os, strutils]

export os

static: doAssert sizeof(csize_t) == sizeof(int)
const
  # patchFile relocates this module, so resolve the original ABI directory from here.
  bearAbiPath = currentSourcePath.replace('\\', '/').rsplit('/', 1)[0] &
    "/../../deps/bearssl/bearssl/abi"
  bearPath* = bearAbiPath & "/../csources/"
  bearIncPath* = bearPath & "inc/"
  bearSrcPath* = bearPath & "src/"
  bearToolsPath* = bearPath & "tools/"

{.passc: "-I\"" & bearAbiPath & "\"".}
{.passc: "-I\"" & bearSrcPath & "\"".}
{.passc: "-I\"" & bearIncPath & "\"".}
{.passc: "-I\"" & bearToolsPath & "\"".}

when defined(windows):
  {.passc: "-DBR_USE_WIN32_TIME=1".}
  {.passc: "-DBR_USE_WIN32_RAND=1".}
else:
  {.passc: "-DBR_USE_UNIX_TIME=1".}
  {.passc: "-DBR_USE_URANDOM=1".}

when defined(i386) or defined(amd64) or defined(arm64):
  {.passc: "-DBR_LE_UNALIGNED=1".}
elif defined(powerpc) or defined(powerpc64):
  {.passc: "-DBR_BE_UNALIGNED=1".}
elif defined(powerpc64el):
  {.passc: "-DBR_LE_UNALIGNED=1".}

when sizeof(int) == 8:
  {.passc: "-DBR_64=1".}
  when hostCPU == "amd64":
    {.passc: "-DBR_amd64=1".}
  when defined(vcc):
    {.passc: "-DBR_UMUL128=1".}
  else:
    {.passc: "-DBR_INT128=1".}
