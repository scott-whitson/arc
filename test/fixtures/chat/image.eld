;; An image content block in an agent message.
(:prompt "Show an image."
 :turns
 (((:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "text" :text "Here it is:\n")))
   (:update (:sessionUpdate "agent_message_chunk" :messageId "msg-1"
             :content (:type "image" :mimeType "image/png"
                       :data "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==")))
   (:stop "end_turn"))))
