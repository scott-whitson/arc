;; Two agent messages with different messageIds; markdown with a fence, a
;; table and a link.
(:prompt "Show me some markdown."
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Here is **bold** text and a [link](https://example.com).\n\n")))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "```elisp\n(message \"hi\")\n```\n")))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-2"
             :content (:type "text" :text "| Name | Value |\n|------|-------|\n| a    | 1     |\n| b    | 2     |\n")))
   (:stop "end_turn"))))
