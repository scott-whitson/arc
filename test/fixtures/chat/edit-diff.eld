;; An edit whose content is a diff.
(:prompt "Edit the file."
 :turns
 (((:update (:sessionUpdate "tool_call" :toolCallId "call-edit" :title "Edit src/main.el"
             :kind "edit" :status "in_progress"
             :rawInput (:file_path "/project/src/main.el" :old_string "(provide 'main)" :new_string "(provide 'core)")
             :locations [(:path "/project/src/main.el")]
             :content [(:type "diff" :path "/project/src/main.el"
                        :oldText ";;; main.el\n(provide 'main)\n"
                        :newText ";;; main.el\n(provide 'core)\n")]))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-edit" :status "completed"))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Edited.")))
   (:stop "end_turn"))))
