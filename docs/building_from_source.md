# Building from source

## Requirements

- Nim 2.2.6 or newer, Git, and Rust/Cargo
- Clang, a native C/C++ toolchain, CMake, and a CMake build tool (such as Make, Ninja, or MSBuild)
- Nimgen 0.5.4 from Nimaoth's fork (not the upstream nimgen package), which must be on `PATH`:
  `nimble install https://github.com/Nimaoth/nimgen@0.5.4 -y`
- OpenGL 4.1 for the desktop GUI
- Windows: LLVM with `llvm-rc` on `PATH` and a Windows SDK
- WebAssembly: Nim 2.4, an activated Emscripten SDK, Ninja, and Nuigi's SDL source checkout

## Build commands

| Build | Command |
| --- | --- |
| Desktop GUI (static) | PowerShell: `.\build.ps1`; Bash: `bash ./build.sh` |
| WebAssembly (debug) | `nim .\tools\nev_build.nims nuigi-deps-wasm`, then `nim .\tools\nev_build.nims build-wasm` |
| WebAssembly (release) | `nim .\tools\nev_build.nims nuigi-deps-wasm`, then `nim .\tools\nev_build.nims build-wasm-release` |

Build-script options can be passed through either wrapper.
