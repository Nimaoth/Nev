## Parse one file requested by the semantic checker in the worker's MEMFS.
from std/os import paramCount, paramStr
from bridge import parseFile

case paramCount()
of 0:
  # Older workers know only the fixed main module.
  parseFile("main.nim", "mai3r4ykk.p.nif", true, false, false)
of 2:
  parseFile(paramStr(1), paramStr(2), false, false, false)
else:
  quit "Error: expected a Nim source and an output path"
