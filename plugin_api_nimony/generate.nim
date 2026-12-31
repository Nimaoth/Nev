## Generates the guest bindings in this directory from `wit/v1`. Needs Nim and `wasm-tools`, not Nimony.
## Run with: nim c --compileOnly -d:witNimony generate.nim
import wit_guest

importWit "../wit/v0":
  world = "plugin-minimal"
  cacheFile = "plugin_api_guest.nim"
