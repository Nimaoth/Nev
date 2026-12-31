(
  (context language-server-view)

  (inject view LanguageServerView "getLanguageServerView()")

  (command toggle languageServerViewToggle [] () "Toggle the language server view")
  (command toggle-verbose languageServerViewToggleVerbose [] () "Toggle verbose logging for language servers")
)
