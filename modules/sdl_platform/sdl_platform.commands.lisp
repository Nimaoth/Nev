(
  (context sdl)

  (inject self SdlPlatform "getSdlPlatform()")

  (command screenshot sdlScreenshot [(path string "")] string "
    Save the next rendered frame as a PNG and return its path.
    Defaults to screenshots/screenshot-<timestamp>.png (relative to the working directory).")
  (command startRecording sdlStartRecording [(dir string "") (seconds float 0) (maxFrames int 0)] string "
    Save every rendered frame as a PNG into `dir` until stop-recording is run, or
    `seconds`/`maxFrames` is reached (0 = unlimited). Returns the directory.
    Defaults to screenshots/recording-<timestamp>. Frames are only rendered when
    something changes; index.txt lists each frame with its time since the start.")
  (command mouse sdlMouse [(action string) (x float 0) (y float 0) (button string "left") (amount float 0)] string "
    Inject mouse events at window position (x, y) in pixels. `action` is one of move, down, up,
    click, double-click, triple-click, scroll, scroll-x. `button` is left, middle or right.
    `amount` is the wheel delta for scroll/scroll-x (positive = up/right).")
  (command text sdlText [(text string)] string "
    Inject SDL text input, e.g. to type into a focused text field of the UI.")
  (command key sdlKey [(key string) (ctrl bool false)] string "
    Inject a key press for the UI: enter, escape, tab, backspace, delete or a single letter.")
  (command stopRecording sdlStopRecording [] string "
    Stop the current recording and return its directory.")
)
