(
  (context settings-editor)

  (inject view SettingsView "getSettingsView()")

  (command toggle settingsEditorToggle [] () "Toggle the settings editor")
  (command expandAll settingsEditorExpandAll [] () "Expand all groups")
  (command setScope settingsEditorSetScope [(scope string "")] () "Select where changes are saved, e.g. 'User', 'Workspace' or 'App'")
  (command setSetting settingsEditorSetSetting [(key string "") (value string "")] () "Set a setting (value is JSON text) in the config file of the selected scope")
)
