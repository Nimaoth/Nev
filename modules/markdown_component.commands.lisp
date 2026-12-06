(
  (context markdown)

  (command change-image-scale changeImageScale [(value float)] () "Multiply the inline image scale")
  (command set-image-scale setImageScale [(value float)] () "Set the inline image scale")
  (command clear-image-cache clearImageCache [] () "Clear cached inline images")

  (map MarkdownComponent getMarkdownComponent)
  (inject (self MarkdownComponent))

  (active-command toggle-bold toggleBold [] (async) "")
  (active-command toggle-italic toggleItalic [] (async) "")
  (active-command toggle-code toggleCode [] (async) "")
  (active-command toggle-strikethrough toggleStrikethrough [] (async) "")
)