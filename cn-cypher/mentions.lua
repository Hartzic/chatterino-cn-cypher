-- Colors for @names, learned from the messages in the chat. Nothing is sent
-- anywhere.
local M = {}

M.version = 0 -- goes up when a name that was mentioned gets a (new) color

local colors = {} -- login -> color
local wanted = {} -- login -> true once it was mentioned in a decrypted message

-- messages are oldest first; the newest color of each name counts
function M.learn(messages)
    local seen = {}
    for index = #messages, 1, -1 do
        local login, color = messages[index].login_name, messages[index].username_color
        if login and login ~= "" and color and color ~= "" then
            login = login:lower()
            if not seen[login] then
                seen[login] = true
                if colors[login] ~= color then
                    colors[login] = color
                    if wanted[login] then
                        M.version = M.version + 1
                    end
                end
            end
        end
    end
end

-- the color of this login name, or nil if it has not been seen
function M.color(login)
    login = login:lower()
    wanted[login] = true
    return colors[login]
end

-- the name and what follows it, if this word is an @name
function M.split(word)
    return word:match("^@([A-Za-z0-9_]+)([%.,;:!%?%)%]\"']*)$")
end

return M
