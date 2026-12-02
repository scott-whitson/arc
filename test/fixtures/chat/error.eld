;; The prompt is answered with a JSON-RPC error.
(:prompt "Fail please."
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Starting...")))
   (:error -32603 "Internal error: model overloaded"))))
