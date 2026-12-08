discard """
  action: "run"
  cmd: "nim $target --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib --path:modules $options $file"
"""

import ../../modules/opencode_provider

static:
  doAssert declared(parseOpenCodeSessions)
  when defined(emscripten):
    doAssert not declared(init_module_opencode_provider)
    doAssert not declared(shutdown_module_opencode_provider)
  else:
    doAssert declared(init_module_opencode_provider)
    doAssert declared(shutdown_module_opencode_provider)
