;; A usage_update and a current_mode_update.
(:prompt "Switch mode."
 :new-result (:sessionId "fake-1"
              :modes (:currentModeId "default"
                      :availableModes [(:id "default" :name "Default" :description "Ask before edits")
                                       (:id "plan" :name "Plan" :description "Plan only")]))
 :turns
 (((:update (:sessionUpdate "current_mode_update" :currentModeId "plan"))
   (:update (:sessionUpdate "usage_update" :used 12000 :size 200000
             :cost (:amount 0.42 :currency "USD")))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Now in plan mode.")))
   (:stop "end_turn"))))
