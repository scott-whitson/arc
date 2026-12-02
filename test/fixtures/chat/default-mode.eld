;; A default session mode, set at startup and accepted.  The agent is
;; already in it; agent-shell asks anyway.
(:prompt "Hello."
 :default-mode "plan"
 :new-result (:sessionId "fake-1"
              :modes (:currentModeId "plan"
                      :availableModes [(:id "default" :name "Default")
                                       (:id "plan" :name "Plan")]))
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Hi.")))
   (:stop "end_turn"))))
