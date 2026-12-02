;; A prompt queued while the turn runs.  The turn stops on max_tokens, so
;; agent-shell keeps the queue and lists it in a pending block.
(:prompt "Write a lot."
 :queue "And keep it short."
 :turns
 (((:sleep 0.5)
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Once upon a time")))
   (:stop "max_tokens"))))
