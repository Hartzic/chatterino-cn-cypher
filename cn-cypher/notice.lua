-- A message only you see, like a system message but kept out of the chat logs.
return function(channel, text)
    channel:add_message(c2.Message.new({
        flags = c2.MessageFlag.System | c2.MessageFlag.DoNotLog | c2.MessageFlag.DoNotTriggerNotification,
        message_text = text,
        search_text = text,
        elements = { { type = "timestamp" }, { type = "text", text = text, color = "system" } },
    }))
end
