;; A turn that ends on max_tokens, which agent-shell reports in a line.
(:prompt "Write a lot."
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Once upon a time")))
   (:stop "max_tokens"))))
