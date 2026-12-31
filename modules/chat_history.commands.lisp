(
  (context chat-history)
  (command toggle chatHistoryToggle [(slot string "")] () "Toggle the generic chat view")
  (command new chatHistoryNewView [] () "Create another generic chat view")
  (command sessions chatHistorySessions [] () "Show the chat session list")
  (command attach-file chatHistoryAttachFile [(path string)] () "Attach a file to the prompt of the current chat")
)
