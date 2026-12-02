;; A session resumed through session/load with a default session mode,
;; which is set after the load as on a new session.
(:resume t
 :default-mode "plan"
 :capabilities (:loadSession t)
 :load-result (:modes (:currentModeId "default"
                       :availableModes [(:id "default" :name "Default")
                                        (:id "plan" :name "Plan")]))
 :load-updates
 ((:sessionUpdate "user_message_chunk" :content (:type "text" :text "Hello."))
  (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
   :content (:type "text" :text "Hi.")))
 :turns nil)
