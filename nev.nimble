# Package

# This is required for LSP to work with this file and not show tons of errros
when defined(nimsuggest):
  import system/nimscript
  var commandLineParams: seq[string]

version       = "0.6.0"
author        = "Nimaoth"
description   = "Text Editor"
license       = "MIT"
srcDir        = "src"
bin           = @["nev"]

# Dependencies

requires "nim >= 2.2.6"
requires "https://github.com/Nimaoth/vmath#661bdaa"
requires "https://github.com/Nimaoth/pixie#7168ac52824fe2d3ad59171f8fb3b496add20e4d"
requires "https://github.com/treeform/chroma#8bf4a0933ff405f83dc3a176199f528601e5b796"
requires "https://github.com/khchen/winim#6fdee629140baa0d7060ddf86662457d11f50d35"
requires "https://github.com/nim-lang/fusion#0b0a0273b8df860cd54e3fcca7bb4c617244ac77"
requires "https://github.com/nitely/nim-regex#cb8b7bf"
requires "https://github.com/haltcase/glob#64f71af2fa4572c2bdf8987a56a427c1d88fc34f"
requires "https://github.com/andreaferretti/patty#31bb61b990b8b3bae1cba2f353fb978448942318"
requires "https://github.com/zevv/npeg#409f6796d0e880b3f0222c964d1da7de6e450811"
requires "https://github.com/status-im/nim-stew#b66168735d6f3841c5239c3169d3fe5fe98b1257"
requires "https://github.com/arnetheduck/nim-results#df8113dda4c2d74d460a8fa98252b0b771bf1f27"
requires "https://github.com/status-im/nim-chronos#0646c444fce7c7ed08ef6f2c9a7abfd172ffe655"
requires "https://github.com/Araq/malebolgia#ab17bef"
requires "https://github.com/Nimaoth/fsnotify#68c4994"
requires "https://github.com/Nimaoth/windy#e09b336"
requires "https://github.com/Nimaoth/lrucache.nim#479d4cf"
requires "https://github.com/Nimaoth/boxy#1ec24eb"
requires "https://github.com/Nimaoth/nimtreesitter-api#514432e49b6909baa136822873929e679717dbf7"
requires "https://github.com/Nimaoth/nimwasmtime#f81947711aa57d39a2594dbde9a674625b134060"
requires "https://github.com/Nimaoth/nimsumtree#25b53f397a25e69d9cb968cabcf0240f5bd88d88"
requires "https://github.com/Nimaoth/asynctools#214b057"
requires "https://github.com/Nimaoth/zippy#ab4d3d52e966b725cad2468aa0594da5db7fa2ac"
requires "https://github.com/ba0f3/libssh2.nim#a5cf5180cddf864b1bddbb0d35b3b5c499160176"
requires "https://github.com/ba0f3/ssh2.nim#b45447fa3892024eb5ceb5d1516beba57bd68d05"
requires "https://github.com/Nimaoth/nimtreesitter#91966c085afdf2aef7ab44b820be55d30f64966a"
requires "https://github.com/Nimaoth/nuigi#b4fe5991a66b4316a3322239786e402bc647679d"

# Put custom build commands which shouldn't be commited in nev.nimble
when withDir(thisDir(), fileExists("local-nimble.nim")):
  include "local-nimble.nim"
