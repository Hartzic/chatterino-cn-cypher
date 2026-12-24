-- The preview that a click on the symbol after a link puts into the chat. Only you
-- see it. Plugins can't remove a message, so closing swaps in an empty one.
local crypto = require("crypto")
local notice = require("notice")
local previews = require("previews")

local M = {}

M.COMMAND = "/cypher-preview"

local urls = {} -- short code -> url, so the click carries no address
local open -- the one card on screen: { channel, id, code }
local made = 0

-- The symbol to click. Lua's first config line is the folder separator, "\\" only
-- on Windows. macOS and Linux share "/" and get the symbol more fonts have.
M.SYMBOL = (package.config or ""):sub(1, 1) == "\\" and "🛈" or "ⓘ"
local NEAR = 10 -- within this many newest messages the card counts as in view

local FULL_WIDTH = 300 -- what "large" shows, about

-- the names in menu order, and the width each one shows. Small to large are the
-- steps of Chatterino's own setting
M.PRESETS = {
    { "mini", "Mini", 60 },
    { "small", "Small", 100 },
    { "medium", "Medium", 200 },
    { "large", "Large", 300 },
    { "extra-large", "Extra Large", 450 },
}
M.SIZES = {} -- name -> how much the picture is scaled
for _, preset in ipairs(M.PRESETS) do
    M.SIZES[preset[1]] = preset[3] / FULL_WIDTH
end
M.size = "large" -- changed with /preview size: a name or a width
M.MIN_WIDTH, M.MAX_WIDTH = 20, 2000
-- how much the picture is scaled for this size, or nil if it is not a size
function M.factor(size)
    if M.SIZES[size] then
        return M.SIZES[size]
    end
    local width = size and size:find("^%d+$") and tonumber(size)
    if width and width >= M.MIN_WIDTH and width <= M.MAX_WIDTH then
        return width / FULL_WIDTH
    end
    return nil
end

-- what a click on the symbol runs. The message id is part of the code, so the same
-- link posted twice gives two different buttons
function M.command(url, messageId)
    local code = crypto.blake2b256(messageId .. "\0" .. url):sub(1, 6):gsub(".", function(c)
        return string.format("%02x", c:byte())
    end)
    urls[code] = url
    return M.COMMAND .. " " .. code
end

local function message(id, elements)
    return c2.Message.new({
        id = id,
        flags = c2.MessageFlag.System | c2.MessageFlag.DoNotLog | c2.MessageFlag.DoNotTriggerNotification,
        message_text = "",
        search_text = "",
        elements = elements,
    })
end

local function build(id, url)
    local flags = c2.MessageElementFlag.Text
    local elements = {
        {
            type = "text",
            text = "✕ Close preview",
            color = "link",
            link = { type = c2.LinkType.UserAction, value = M.COMMAND .. " close" },
        },
    }
    pcall(function() -- without the picture there is still the close button
        -- the ending keeps one picture per size apart, it is not sent anywhere;
        -- the 300x169 is replaced by the real size when the picture is here
        local image = c2.Image.from_url(previews.thumbnail(url) .. "#cypher-" .. M.size, M.factor(M.size), { 300, 169 })
        elements[#elements + 1] = { type = "linebreak", flags = flags }
        elements[#elements + 1] = { type = "image", image = image, flags = flags,
            link = { type = c2.LinkType.Url, value = url } }
    end)
    local card = message(id, elements)
    pcall(function() -- the button already says what it does
        card:elements()[1].tooltip = ""
    end)
    return card
end

-- closes the card, or only if it is in this channel
function M.close(channelName)
    if not open or (channelName and open.channel ~= channelName) then
        return
    end
    local card = open
    open = nil
    local channel = c2.Channel.by_name(card.channel)
    local shown = channel and channel:find_message_by_id(card.id)
    if shown then
        channel:replace_message(shown, message(card.id, {}))
    end
end

local function inView(channel, id)
    for _, msg in ipairs(channel:message_snapshot(NEAR)) do
        if msg.id == id then
            return true
        end
    end
    return false
end

-- "/cypher-preview <code>" or "close". A click sends what this returns to
-- chat, so it must never return anything.
function M.run(ctx)
    local code = ctx.words[2]
    if code == "close" then
        M.close()
        return
    end
    local url = urls[code]
    if not url or not previews.thumbnail(url) then
        notice(ctx.channel, "this preview is gone. /decrypt off and on brings it back")
        return
    end
    local name = ctx.channel:get_name()
    local same = open and open.channel == name and open.code == code
        and inView(ctx.channel, open.id)
    M.close()
    if same then
        return -- a second click on the same symbol closes it
    end
    made = made + 1
    local id = "cypher-preview-" .. made .. "-" .. code
    ctx.channel:add_message(build(id, url), c2.MessageContext.Repost)
    open = { channel = name, id = id, code = code }
end

return M
