;; A session resumed through session/load, its turn replayed.  No prompt
;; is sent.
(:resume t
 :capabilities (:loadSession t)
 :load-updates
 ((:sessionUpdate "user_message_chunk" :content (:type "text" :text "Show me some markdown."))
  (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
   :content (:type "text" :text "Here is **bold** text and a [link](https://example.com).\n\n"))
  (:sessionUpdate "agent_message_chunk" :messageId "msg-2"
   :content (:type "text" :text "| Name | Value |\n|------|-------|\n| a    | 1     |\n")))
 :turns nil)
