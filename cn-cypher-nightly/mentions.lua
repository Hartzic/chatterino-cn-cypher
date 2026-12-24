-- Colors for @names, learned from the chat like Chatterino does it. Nothing is
-- sent anywhere.
local M = {}

M.version = 0 -- goes up when a name that was mentioned gets a (new) color

local colors = {} -- login -> { color, shown }: shown if seen on a mention
local wanted = {} -- login -> true once it was mentioned in a decrypted message

local ok, json = pcall(require, "chatterino.json")

local function set(login, color, shown)
    login = login:lower()
    local known = colors[login]
    -- a color Chatterino showed on a mention can be your own for that user
    if known and (known.color == color or (known.shown and not shown)) then
        return
    end
    colors[login] = { color = color, shown = shown }
    if wanted[login] then
        M.version = M.version + 1
    end
end

function M.learn(msg)
    pcall(function()
        local login, color = msg.login_name, msg.username_color
        if login and login ~= "" and color and color ~= "" then
            set(login, color, false)
        end
    end)
    if not ok or not msg.elements then
        return
    end
    pcall(function()
        local elements = msg:elements()
        for index = 1, #elements do
            local element = elements[index]
            if element.type == "mention" then
                local data = json.parse(element:to_json())
                local color = tostring(data.userColor):match("^username:(#%x+)$")
                if color and type(data.userLoginName) == "string" and data.userLoginName ~= "" then
                    set(data.userLoginName, color, true)
                end
            end
        end
    end)
end

-- the color of this login name, or nil if it has not been seen
function M.color(login)
    login = login:lower()
    wanted[login] = true
    return colors[login] and colors[login].color
end

-- the name and what follows it, if this word is an @name
function M.split(word)
    return word:match("^@([A-Za-z0-9_]+)([%.,;:!%?%)%]\"']*)$")
end

return M
