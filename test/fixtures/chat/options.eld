;; Config options at session/new (a model and a thought level), then slash
;; commands that arrive after Ready.
(:prompt "Show options."
 :new-result (:sessionId "fake-1"
              :configOptions [(:id "model" :name "Model" :category "model" :type "select"
                               :currentValue "sonnet"
                               :options [(:value "sonnet" :name "Sonnet" :description "Fast")
                                         (:value "opus" :name "Opus")])
                              (:id "effort" :name "Effort" :description "How hard to think"
                               :category "thought_level" :type "select" :currentValue "high"
                               :options [(:value "low" :name "Low") (:value "high" :name "High")])])
 :turns
 (((:update (:sessionUpdate "available_commands_update"
             :availableCommands [(:name "review" :description "Review the code")
                                 (:name "init" :description "Write CLAUDE.md")]))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Here.")))
   (:stop "end_turn"))))
