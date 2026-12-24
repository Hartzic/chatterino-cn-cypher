-- Hover mode: Chatterino's own link element, so hovering shows its preview with the
-- thumbnail. Plugins can't create one, but Chatterino does for a link in a
-- system message. So one is posted in the AutoMod tab, the element is kept for
-- copying and the message is blanked.
local M = {}

M.status = "not tried yet" -- for /debug status

local known = {} -- link as written -> element, or false if it did not work

local function take(shown)
    local tab = c2.Channel.by_name("/automod")
    if not tab then
        return nil, "no AutoMod tab"
    end
    tab:add_system_message(shown)
    local message = tab:last_message()
    if not message or message.message_text ~= shown then
        return nil, "the temporary message was not found" -- blank nothing else
    end
    local found
    local elements = message:elements()
    for index = 1, #elements do
        if elements[index].type == "link" then
            found = elements[index]
        end
    end
    -- the element stays usable after its message is replaced
    tab:replace_message(message, c2.Message.new({
        flags = c2.MessageFlag.System | c2.MessageFlag.DoNotLog,
        message_text = "",
        search_text = "",
        elements = {},
    }))
    return found, not found and "Chatterino made no link element" or nil
end

-- the element for this link, or nil: then the plugin's own one is used
function M.element(shown)
    if known[shown] == nil then
        local ok, found, problem = pcall(take, shown)
        if ok and found then
            known[shown], M.status = found, "working"
        else
            known[shown], M.status = false, tostring(ok and problem or found)
        end
    end
    return known[shown] or nil
end

return M
