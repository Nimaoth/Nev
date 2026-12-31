(
  (context lsp)

  (command lspLogVerbose [(val bool)] () "Enable the raw debug log of all language server clients")

  (inject self LanguageServerLspService "getServiceChecked(LanguageServerLspService)")

  (command list listLanguageServers [] () "List all language servers (excluding builtins)")
)
