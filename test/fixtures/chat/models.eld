;; Models in session/new's legacy `models' field, with no config options.
(:prompt "Which model?"
 :new-result (:sessionId "fake-1"
              :models (:currentModelId "m1"
                       :availableModels [(:modelId "m1" :name "Model One" :description "The first")
                                         (:modelId "m2" :name "Model Two")]))
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Model One.")))
   (:stop "end_turn"))))
