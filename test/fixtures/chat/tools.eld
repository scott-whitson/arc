;; One tool_call and a completing tool_call_update for each kind; the
;; fetch fails.
(:prompt "Use every tool."
 :turns
 (((:update (:sessionUpdate "tool_call" :toolCallId "call-read" :title "Read src/main.el"
             :kind "read" :status "pending"
             :rawInput (:file_path "/project/src/main.el")
             :locations [(:path "/project/src/main.el" :line 1)]))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-read" :status "completed"
             :content [(:type "content" :content (:type "text" :text "(provide 'main)\n"))]))
   (:update (:sessionUpdate "tool_call" :toolCallId "call-edit" :title "Edit src/main.el"
             :kind "edit" :status "pending"
             :rawInput (:file_path "/project/src/main.el" :old_string "main" :new_string "core")
             :locations [(:path "/project/src/main.el")]))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-edit" :status "completed"
             :content [(:type "content" :content (:type "text" :text "Edited 1 line."))]))
   (:update (:sessionUpdate "tool_call" :toolCallId "call-exec" :title "ls -la"
             :kind "execute" :status "pending"
             :rawInput (:command "ls -la" :description "List files")))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-exec" :status "completed"
             :content [(:type "content" :content (:type "text" :text "total 0\nmain.el\n"))]))
   (:update (:sessionUpdate "tool_call" :toolCallId "call-search" :title "grep provide"
             :kind "search" :status "pending"
             :rawInput (:pattern "provide" :path "/project")))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-search" :status "completed"
             :content [(:type "content" :content (:type "text" :text "src/main.el:1:(provide 'main)"))]))
   (:update (:sessionUpdate "tool_call" :toolCallId "call-fetch" :title "Fetch https://example.com"
             :kind "fetch" :status "pending"
             :rawInput (:url "https://example.com")))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-fetch" :status "failed"
             :content [(:type "content" :content (:type "text" :text "connection refused"))]))
   (:update (:sessionUpdate "tool_call" :toolCallId "call-other" :title "Do something"
             :kind "other" :status "pending"
             :rawInput (:anything "goes")))
   (:update (:sessionUpdate "tool_call_update" :toolCallId "call-other" :status "completed"
             :content [(:type "content" :content (:type "text" :text "ok"))]))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "All tools ran.")))
   (:stop "end_turn"))))
