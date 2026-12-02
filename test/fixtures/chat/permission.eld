;; A permission request with a diff; the test answers allow_once.
(:prompt "Write the file."
 :turns
 (((:update (:sessionUpdate "tool_call" :toolCallId "call-write" :title "Write src/new.el"
             :kind "edit" :status "pending"
             :rawInput (:file_path "/project/src/new.el" :content "(provide 'new)\n")
             :locations [(:path "/project/src/new.el")]))
   (:request "session/request_permission"
             (:sessionId "fake-1"
              :toolCall (:toolCallId "call-write" :title "Write src/new.el" :kind "edit"
                         :status "pending"
                         :rawInput (:file_path "/project/src/new.el" :content "(provide 'new)\n")
                         :content [(:type "diff" :path "/project/src/new.el"
                                    :oldText :null :newText "(provide 'new)\n")])
              :options [(:optionId "allow-always" :name "Always allow" :kind "allow_always")
                        (:optionId "allow" :name "Allow" :kind "allow_once")
                        (:optionId "reject" :name "Reject" :kind "reject_once")]))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-write" :status "completed"))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Wrote it.")))
   (:stop "end_turn"))))
