
# Run this file by clicking on the play icon on the `Build and run current Nim file` build task

import std/syncio

proc greet(name: string): string =
  "Hello, " & name & "!"

echo greet("Nev")

proc mandelbrot(width, height, maxIterations: int) =
  const shades = " .:-=+*#%@"
  for row in 0 ..< height:
    let ci = float(row) / float(height - 1) * 2.4 - 1.2
    var line = ""
    for col in 0 ..< width:
      let cr = float(col) / float(width - 1) * 3.0 - 2.2
      var x = 0.0
      var y = 0.0
      var i = 0
      while i < maxIterations and x * x + y * y <= 4.0:
        let nextX = x * x - y * y + cr
        y = 2.0 * x * y + ci
        x = nextX
        inc i
      line.add shades[i * (shades.len - 1) div maxIterations]
    echo line

mandelbrot(width = 78, height = 30, maxIterations = 50)
