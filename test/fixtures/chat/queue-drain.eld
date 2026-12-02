;; A prompt queued while the turn runs.  The turn finishes, so the queue
;; is sent as the next turn.
(:prompt "List the files."
 :queue "Sorted by size."
 :turns
 (((:sleep 0.5)
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Here they are.")))
   (:stop "end_turn"))
  ((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-2"
             :content (:type "text" :text "Sorted.")))
   (:stop "end_turn"))))
