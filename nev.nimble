# Package

# This is required for LSP to work with this file and not show tons of errros
when defined(nimsuggest):
  import system/nimscript
  var commandLineParams: seq[string]

version       = "0.6.0"
author        = "Nimaoth"
description   = "Text Editor"
license       = "MIT"

# Dependencies
# Nimble must not install any dependencies. `tools/nev_build.nims build` fetches the pinned
# dependencies (atlas.lock) into `deps/` and builds everything.

requires "nim >= 2.2.6"

# The executable lives in `bin/`, the data directories next to it (see `getAppRootDir`).
installDirs = @[
  "assets", "config", "fonts", "languages", "themes", "docs", "res", "plugins", "plugin_api",
  "patches", "LICENSES",
]
installFiles = @[
  when defined(windows): "bin/nev.exe" else: "bin/nev",
  "LICENSE",
]
when defined(windows):
  installFiles.add "bin/wasmtime.dll"

before install:
  exec "nim tools/nev_build.nims build"

after install:
  # Nimble only links binaries it builds itself, so add the launcher manually.
  let home = getEnv("USERPROFILE", getEnv("HOME"))
  let nimbleDir = getEnv("NIMBLE_DIR", home & "/.nimble")
  let binDir = nimbleDir & "/bin"
  mkDir binDir
  when defined(windows):
    writeFile(binDir & "/nev.cmd", "@echo off\r\n\"" & thisDir() & "/bin/nev.exe\" %*\r\n")
  else:
    exec "ln -sf '" & thisDir() & "/bin/nev' '" & binDir & "/nev'"
  echo "Installed nev to ", binDir

# Put custom build commands which shouldn't be commited in nev.nimble
when withDir(thisDir(), fileExists("local-nimble.nim")):
  include "local-nimble.nim"
