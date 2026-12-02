;; A default session mode the agent refuses.
(:prompt "Hello."
 :default-mode "plan"
 :mode-error (-32602 "No such mode")
 :new-result (:sessionId "fake-1"
              :modes (:currentModeId "default"
                      :availableModes [(:id "default" :name "Default")]))
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Hi.")))
   (:stop "end_turn"))))
