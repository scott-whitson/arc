;; A thought, then the answer.
(:prompt "Think first."
 :turns
 (((:update (:sessionUpdate "agent_thought_chunk"
             :content (:type "text" :text "The user wants me to **think**.\n")))
   (:update (:sessionUpdate "agent_thought_chunk"
             :content (:type "text" :text "So I will think, then answer.")))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Done thinking.")))
   (:stop "end_turn"))))
