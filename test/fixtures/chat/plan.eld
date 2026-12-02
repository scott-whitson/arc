;; A plan, then an update of it.
(:prompt "Make a plan."
 :turns
 (((:update (:sessionUpdate "plan"
             :entries [(:content "Read the code" :priority "high" :status "completed")
                       (:content "Write the test" :priority "medium" :status "in_progress")
                       (:content "Ship it" :priority "low" :status "pending")]))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Plan made.")))
   (:stop "end_turn"))))
