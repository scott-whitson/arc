;; A session resumed through session/load, three turns replayed, under
;; the default restore verbosity (minimal, which falls forward to
;; first-last for an agent that loads but cannot resume).  No prompt.
(:resume t
 :capabilities (:loadSession t)
 :load-updates
 ((:sessionUpdate "user_message_chunk" :content (:type "text" :text "Show me some markdown."))
  (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
   :content (:type "text" :text "Here is **bold** text and a [link](https://example.com).\n\n"))
  (:sessionUpdate "user_message_chunk" :content (:type "text" :text "And a tool?"))
  (:sessionUpdate "tool_call" :toolCallId "call-read" :title "Read src/main.el" :kind "read"
   :status "completed" :rawInput (:file_path "/project/src/main.el"))
  (:sessionUpdate "tool_call_update" :toolCallId "call-read" :status "completed"
   :content [(:type "content" :content (:type "text" :text "(provide 'main)\n"))])
  (:sessionUpdate "agent_message_chunk" :messageId "msg-2"
   :content (:type "text" :text "Read it."))
  (:sessionUpdate "user_message_chunk" :content (:type "text" :text "Now a table."))
  (:sessionUpdate "agent_message_chunk" :messageId "msg-3"
   :content (:type "text" :text "| Name | Value |\n|------|-------|\n| a    | 1     |\n")))
 :turns nil)
