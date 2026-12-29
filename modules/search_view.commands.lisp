(
  (context search-view)

  (inject view SearchView "getSearchView()")

  (command toggle searchViewToggle [] () "Toggle the search view")
  (command focus searchViewFocus [] () "Focus the search input of the search view")
  (command search searchViewSearch [(query string "")] () "Show the search view and search the workspace for a query")
  (command toggle-case-sensitive searchViewToggleCaseSensitive [] () "Toggle match case in the search view")
  (command toggle-whole-word searchViewToggleWholeWord [] () "Toggle whole word matching in the search view")
  (command toggle-regex searchViewToggleRegex [] () "Toggle regular expression matching in the search view")
  (command replace-all searchViewReplaceAll [(replacement string "")] () "Replace all search results with the given text")
)
