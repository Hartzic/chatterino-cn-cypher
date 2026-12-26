-- Reading: finds encrypted messages in watched channels and swaps in readable ones.
local crypto = require("crypto")
local notice = require("notice")
local storage = require("storage")
local emotes = require("emotes")
local previews = require("previews")
local card = require("card")
local native = require("native")
local mentions = require("mentions")

local M = {}

local POLL_MS = 300
-- Not "%s": on macOS it also matches bytes 0x85 and 0xA0, which occur inside
-- the encrypted characters, so removing them would damage the message.
local ASCII_SPACE = "[ \t\r\n]"
local RECENT = 1000 -- looked at 3 times a second; older messages are done once
local BUDGET = 100 -- decryptions per check, so a long history doesn't freeze Chatterino
local MARK = "🔒 " -- sent inside the text by older versions, hidden when reading
M.MARK = MARK

M.DEFAULT_LIMIT = 1000 -- also covers messages filled in after a reconnect
M.MAX_LIMIT = 100000 -- Chatterino's own scrollback maximum
M.DEFAULT_HIGHLIGHT = "#7f3f497f" -- #RRGGBBAA like Chatterino, see-through dark red
M.limit = M.DEFAULT_LIMIT -- changed with /decrypt limit
M.previewMode = "click" -- or "hover", changed with /preview mode
M.highlightColor = M.DEFAULT_HIGHLIGHT -- changed with /highlight-color
M.checks, M.lastError = 0, nil -- shown by /debug status
M.decrypted = {} -- message id -> true
M.failed = {} -- message id -> why it could not be replaced

local watched = {} -- channel name -> true
local cache, cacheSize = {}, 0 -- encrypted text -> plain text or false
local deepDone = {} -- channel name -> true once everything up to the limit was tried
local originals = {} -- channel name -> { byId = {id -> encrypted message}, ids = {} }
local decrypted, failed = M.decrypted, M.failed
local listeners = {} -- channel name -> { channel, connection }
local pending = {} -- channel name -> true while a new message waits to be decrypted
local shownVersion = {} -- channel name -> emotes.version its messages were built with

-- how many of the newest messages are looked at each time
function M.recentCount()
    return math.min(M.limit, RECENT)
end

-- The message's text without spaces and the invisible duplicate-bypass
-- character, or nil if it cannot be an encrypted message.
function M.encryptedText(msg)
    local raw = msg.message_text
    -- all characters used for encryption start with one of these bytes
    if not raw:find("[\228\229]") then
        return nil -- most messages: nothing to clean up
    end
    -- a reply can start with "@name", depending on a Chatterino setting
    local text = raw:gsub("^@[%w_]+ +", ""):gsub("\243\160\128\128", ""):gsub(ASCII_SPACE, "")
    local first = text:byte(1)
    if first == 0xE4 or first == 0xE5 then
        return text
    end
    return nil
end

function M.decodeAny(text, list)
    for _, key in ipairs(list) do
        local plain = crypto.decode(text, key)
        if plain then
            return plain
        end
    end
    return nil
end

-- Messages want #AARRGGBB, people type #RRGGBBAA like in Chatterino.
local function toArgb(color)
    if #color == 9 then
        return "#" .. color:sub(8) .. color:sub(2, 7)
    end
    return color
end

local function asciiLower(s)
    return (s:gsub("[A-Z]", string.lower)) -- leaves ä, ö and other bytes alone
end

-- True if the text names the logged-in user, as a whole word, with or without @.
local function mentionsMe(plain, sender)
    local account = c2.current_account()
    if account:is_anon() then
        return false
    end
    local me = asciiLower(account:login())
    if me == "" or asciiLower(sender) == me then
        return false
    end
    -- not %w: what it matches depends on the system
    for word in asciiLower(plain):gmatch("[a-z0-9_]+") do
        if word == me then
            return true
        end
    end
    return false
end

-- The address a word links to, or nil if it is not a web address.
local function linkTarget(word)
    local lower = asciiLower(word)
    local url = word:gsub("[%.,;:!%?%)%]\"']+$", "")
    if lower:find("^https?://[^/]") then
        return url
    end
    if lower:find("^www%.[^%.]+%.") then
        return "https://" .. url
    end
    return nil
end

-- what of the text is shown as emotes or with a preview right now
local function extras(channelName, plain)
    local found = {}
    for word in plain:gmatch("[^ \t\r\n]+") do
        local url = linkTarget(word)
        if url then
            if M.previewMode == "hover" then
                local shown = word:gsub("[%.,;:!%?%)%]\"']+$", "")
                local fallback = not native.element(shown) and previews.get(url)
                found[#found + 1] = "hover:" .. url .. (fallback and "+" or "")
            elseif previews.get(url) then
                found[#found + 1] = url
            end
        elseif mentions.split(word) then
            local name = mentions.split(word)
            found[#found + 1] = "@" .. name .. "=" .. (mentions.color(name) or "")
        else
            local emote = emotes.find(channelName, word)
            if emote then
                found[#found + 1] = word .. (emotes.original(emote) and "*" or "")
            end
        end
    end
    return table.concat(found, " ")
end

-- the text as elements, with web addresses and emotes in their own ones.
-- Also returns which of the copied elements a space must or must not follow.
local function textElements(plain, channelName, messageId)
    local elements, words, joined = {}, {}, {}
    local function flush()
        if #words > 0 then
            elements[#elements + 1] = { type = "text", text = table.concat(words, " "), color = "text" }
            words = {}
        end
    end
    for word in plain:gmatch("[^ \t\r\n]+") do
        local url = linkTarget(word)
        local found = not url and emotes.find(channelName, word)
        local original = found and emotes.original(found)
        local image = found and not original and emotes.element(found)
        local name, tail
        if not url and not found then
            name, tail = mentions.split(word)
        end
        if original then
            flush()
            elements[#elements + 1] = original
            joined[#elements] = false
        elseif image then
            flush()
            elements[#elements + 1] = image
        elseif name then
            flush()
            elements[#elements + 1] = {
                type = "mention",
                display_name = "@" .. name, -- clicking opens the user card
                login_name = name:lower(),
                fallback_color = "text",
                user_color = mentions.color(name) or "text",
                trailing_space = tail == "",
            }
            if tail ~= "" then
                elements[#elements + 1] = { type = "text", text = tail, color = "text" }
            end
        elseif url then
            flush()
            local shown = word:gsub("[%.,;:!%?%)%]\"']+$", "")
            local hover = M.previewMode == "hover"
            local element = hover and native.element(shown)
            if element then
                elements[#elements + 1] = element
                if #shown < #word then -- punctuation behind the link
                    joined[#elements] = true
                    elements[#elements + 1] = { type = "text", text = word:sub(#shown + 1), color = "text" }
                end
            else
                elements[#elements + 1] = {
                    type = "text",
                    text = word,
                    color = "link",
                    link = { type = c2.LinkType.Url, value = url },
                    preview = previews.get(url),
                }
            end
            if not hover and previews.thumbnail(url) then
                elements[#elements + 1] = {
                    type = "text",
                    text = card.SYMBOL,
                    color = "system",
                    link = { type = c2.LinkType.UserAction, value = card.command(url, messageId) },
                    preview = "Show preview",
                }
            end
        else
            words[#words + 1] = word
        end
    end
    flush()
    return elements, joined
end

-- The quoted text of a reply, decrypted, or nil if it is not encrypted or no
-- password fits. It can start with "@name".
local function quoted(element, list)
    local words = element.type == "single-line-text" and element.words
    if not words then
        return nil
    end
    local mention, rest = {}, {}
    for index = 1, #words do
        local word = words[index]
        if #rest == 0 and word:sub(1, 1) == "@" then
            mention[#mention + 1] = word
        else
            rest[#rest + 1] = word
        end
    end
    local text = M.encryptedText({ message_text = table.concat(rest) })
    local plain = text and M.decodeAny(text, list)
    if not plain then
        return nil
    end
    if plain:sub(1, #MARK) == MARK then
        plain = plain:sub(#MARK + 1)
    end
    mention[#mention + 1] = MARK .. plain
    local copy = {
        type = "single-line-text",
        text = table.concat(mention, " "),
        flags = element.flags,
        color = element.color,
        style = element.style,
    }
    local link = element.link
    if link and link.value ~= "" then
        copy.link = { type = c2.LinkType.JumpToMessage, value = link.value }
    end
    return copy
end

-- The original reply line, time, moderation buttons, badges and name, with the
-- lock put before the name, and the reply buttons that come after the text.
-- nil if the message has no name element.
local function headElements(msg, list)
    if not msg.elements then
        return nil
    end
    local flag = c2.MessageElementFlag
    local reply = flag.RepliedMessage or (1 << 32)
    local replyButton = flag.ReplyButton or (1 << 33)
    local head, buttons, named = {}, {}, false
    local elements = msg:elements()
    for index = 1, #elements do
        local element = elements[index]
        local flags = element.flags
        if flags & reply ~= 0 then
            head[#head + 1] = list and quoted(element, list) or element
        elseif flags & replyButton ~= 0 then
            -- Chatterino shows or hides it itself ("Show message reply button")
            buttons[#buttons + 1] = element
        elseif not named then
            if flags & flag.Username ~= 0 then
                head[#head + 1] = { type = "text", text = "🔒" }
                named = true
            end
            head[#head + 1] = element
        end
    end
    if not named then
        return nil
    end
    return head, buttons
end

-- A copy of the message with other elements. Unlike a new message it keeps the
-- reply thread, which the thread button needs. nil if Chatterino can't do that.
local function cloned(msg, fields, elements)
    local ok, copy = pcall(function()
        local copy = msg:clone()
        local list = copy:elements()
        while #list > 0 do
            list:erase(#list)
        end
        for _, element in ipairs(elements) do
            copy:append_element(element)
        end
        copy.flags = fields.flags
        copy.highlight_color = fields.highlight_color
        copy.message_text = fields.message_text
        copy.search_text = fields.search_text
        return copy
    end)
    return ok and copy or nil
end

-- Plugins can't edit a shown message, so build a readable copy and swap it in.
local function readableCopy(msg, plain, channelName)
    local name = msg.display_name
    if name == "" then
        name = msg.login_name
    end
    local color = msg.username_color
    if color == "" then
        color = "text"
    end
    local time = msg.timestamp or msg.server_received_time -- renamed in Nightly
    local flags, highlight = msg.flags, msg.highlight_color
    if mentionsMe(plain, msg.login_name) then
        flags = flags | c2.MessageFlag.Highlighted
        highlight = toArgb(M.highlightColor)
    end
    local head, buttons = headElements(msg, storage.readingKeys(channelName))
    local elements = head or {
        { type = "timestamp", time = time },
        { type = "twitch-moderation" },
        { type = "text", text = "🔒" },
        {
            type = "mention",
            display_name = name .. ":",
            login_name = msg.login_name,
            fallback_color = "text",
            user_color = color,
        },
    }
    local words, joined = textElements(plain, channelName, msg.id)
    local before = #elements
    for _, element in ipairs(words) do
        elements[#elements + 1] = element
    end
    for _, button in ipairs(buttons or {}) do
        elements[#elements + 1] = button
    end
    local fields = {
        id = msg.id,
        flags = flags,
        login_name = msg.login_name,
        display_name = msg.display_name,
        user_id = msg.user_id,
        channel_name = msg.channel_name,
        username_color = msg.username_color,
        server_received_time = time,
        timestamp = time,
        highlight_color = highlight,
        -- Chatterino quotes this in "Replying to", so the lock is part of it
        message_text = MARK .. plain,
        search_text = msg.login_name .. ": " .. plain,
        elements = elements,
    }
    local copy = head and cloned(msg, fields, elements) or c2.Message.new(fields)
    -- an element with a link only takes a tooltip after it was made
    for index, element in ipairs(elements) do
        if type(element) == "table" and element.preview then
            pcall(function() -- without it the link still works
                copy:elements()[index].tooltip = element.preview
            end)
        end
    end
    for index, tight in pairs(joined) do
        pcall(function()
            copy:elements()[before + index].trailing_space = not tight
        end)
    end
    return copy
end

-- Every message on screen is looked at each time, so an encrypted message that
-- shows up again is replaced again. Results are cached to keep this cheap.
local function lookUp(text, list, budget)
    local entry = list.id .. text -- channels can have different keys
    local plain = cache[entry]
    if plain == nil then
        if budget.left == 0 then
            budget.ranOut = true
            return nil
        end
        budget.left = budget.left - 1
        plain = M.decodeAny(text, list) or false
        if cacheSize >= 2 * M.MAX_LIMIT then
            cache, cacheSize = {}, 0
        end
        cache[entry], cacheSize = plain, cacheSize + 1
    end
    return plain
end

-- kept so /decrypt off can put the encrypted messages back
local function keepOriginal(name, msg, plain)
    local kept = originals[name]
    if not kept then
        kept = { byId = {}, ids = {}, first = 1, last = 0 }
        originals[name] = kept
    end
    if not kept.byId[msg.id] then
        kept.last = kept.last + 1
        kept.ids[kept.last] = msg.id
        -- no more than can be on screen
        if kept.last - kept.first >= M.MAX_LIMIT then
            kept.byId[kept.ids[kept.first]] = nil
            kept.ids[kept.first] = nil
            kept.first = kept.first + 1
        end
    end
    kept.byId[msg.id] = { msg = msg, plain = plain, emotes = extras(name, plain) }
end

function M.restore(channel)
    local name = channel:get_name()
    pcall(card.close, name)
    local kept = originals[name]
    if not kept then
        return
    end
    for _, msg in ipairs(channel:message_snapshot(M.MAX_LIMIT)) do
        local original = kept.byId[msg.id] and kept.byId[msg.id].msg
        if original and msg.message_text ~= original.message_text then
            local ok, err = pcall(channel.replace_message, channel, msg, original)
            if ok then
                decrypted[msg.id] = nil
            else
                M.lastError = "restore failed: " .. tostring(err)
                c2.log(c2.LogLevel.Warning, M.lastError)
            end
        end
    end
    originals[name] = nil
    deepDone[name] = nil
end

-- Builds decrypted messages again when more is known about their words (emotes,
-- link previews, name colors). Returns false if some are left for the next check.
local function refresh(channel)
    local name = channel:get_name()
    local kept = originals[name]
    if not kept then
        return true
    end
    local done = 0
    for _, msg in ipairs(channel:message_snapshot(M.limit)) do
        local entry = kept.byId[msg.id]
        if entry and msg.message_text == MARK .. entry.plain then
            local names = extras(name, entry.plain)
            if names ~= entry.emotes then
                if done == BUDGET then
                    return false
                end
                done = done + 1
                local ok, err = pcall(function()
                    channel:replace_message(msg, readableCopy(entry.msg, entry.plain, name))
                end)
                if ok then
                    entry.emotes = names
                else
                    M.lastError = "emote update failed: " .. tostring(err)
                    c2.log(c2.LogLevel.Warning, M.lastError)
                end
            end
        end
    end
    return true
end

-- Looks at the newest messages, or with deep at everything up to the limit.
-- Returns how many it replaced, how many it could not read, and false if it
-- ran out of budget before it was through.
function M.scan(channel, list, deep)
    local replaced, unreadable = 0, 0
    local budget = { left = BUDGET }
    local messages = channel:message_snapshot(deep and M.limit or M.recentCount())
    for index = #messages, 1, -1 do -- newest first
        local msg = messages[index]
        local id = msg.id
        if id ~= "" then
            local text = M.encryptedText(msg)
            local plain = text and lookUp(text, list, budget)
            if plain == false then
                local length = utf8.len(text)
                if length and length >= 32 and length % 16 == 0 then
                    unreadable = unreadable + 1
                end
            end
            if plain then
                -- this plugin shows its own 🔒, so don't show two locks
                if plain:sub(1, #MARK) == MARK then
                    plain = plain:sub(#MARK + 1)
                end
                decrypted[id] = true
                local ok, err = pcall(function()
                    channel:replace_message(msg, readableCopy(msg, plain, channel:get_name()))
                    local now = channel:find_message_by_id(id)
                    assert(now and now.message_text == MARK .. plain, "the channel kept the old message")
                end)
                if ok then
                    keepOriginal(channel:get_name(), msg, plain)
                    failed[id] = nil
                    replaced = replaced + 1
                else
                    M.lastError = "replace failed: " .. tostring(err)
                    if not failed[id] then
                        -- still show the text, once
                        notice(channel, "🔒 " .. msg.login_name .. ": " .. plain)
                        c2.log(c2.LogLevel.Warning, M.lastError)
                    end
                    failed[id] = tostring(err)
                end
            end
        end
    end
    return replaced, unreadable, not budget.ranOut
end

local function scanNew(name)
    pending[name] = nil
    local channel = M.isWatched(name) and c2.Channel.by_name(name)
    local list = channel and storage.readingKeys(name)
    if list then
        local ok, err = pcall(M.scan, channel, list)
        if not ok then
            M.lastError = name .. ": " .. tostring(err)
            c2.log(c2.LogLevel.Warning, "scan failed:", err)
        end
    end
end

-- Decrypts new messages at once instead of at the next check.
local function listen(name, channel)
    local current = listeners[name]
    if current and current.channel == channel and current.connection:is_connected() then
        return
    end
    if not channel.on_message_appended then
        return -- new messages are then found by the regular check
    end
    if current then
        current.connection:disconnect()
    end
    local connection = channel:on_message_appended(function(msg)
        emotes.learn(msg)
        mentions.learn(msg)
        if not pending[name] and M.encryptedText(msg) then
            pending[name] = true
            -- not from inside the event: the message is still being added
            c2.later(function()
                scanNew(name)
            end, 1)
        end
    end)
    listeners[name] = { channel = channel, connection = connection }
    -- emotes of the messages that were there before
    for _, msg in ipairs(channel:message_snapshot(M.recentCount())) do
        emotes.learn(msg)
        mentions.learn(msg)
    end
end

local function prepare(name, channel)
    local ok, err = pcall(function()
        listen(name, channel)
        emotes.load(channel)
    end)
    if not ok then
        M.lastError = name .. ": " .. tostring(err)
        c2.log(c2.LogLevel.Warning, M.lastError)
    end
end

local function checkChannels()
    for name in pairs(watched) do
        -- looked up every time, so closed and reopened channels work
        local channel = c2.Channel.by_name(name)
        local list = channel and storage.readingKeys(name)
        if not channel then
            deepDone[name] = nil -- a reopened channel is gone through again
        end
        if list then
            prepare(name, channel)
            local deep = not deepDone[name]
            local ok, err, _, through = pcall(M.scan, channel, list, deep)
            if ok then
                if deep and through then
                    deepDone[name] = true
                end
            else
                M.lastError = name .. ": " .. tostring(err)
                c2.log(c2.LogLevel.Warning, "scan failed:", err)
            end
            local version = emotes.version + previews.version + mentions.version
            if shownVersion[name] ~= version then
                local fine, all = pcall(refresh, channel)
                if not fine or all then
                    shownVersion[name] = version
                end
            end
        end
    end
end

function M.poll()
    -- schedule the next run first, so no error can stop the checking
    c2.later(M.poll, POLL_MS)
    M.checks = M.checks + 1
    storage.tick()
    local ok, err = pcall(checkChannels)
    if not ok then
        M.lastError = tostring(err)
        c2.log(c2.LogLevel.Warning, "check failed:", err)
    end
end

local function saveChannels()
    local names = {}
    for name in pairs(watched) do
        names[#names + 1] = name
    end
    if not storage.write("channels.txt", names) then
        c2.log(c2.LogLevel.Warning, "could not save the channel list")
    end
end

function M.load()
    for name in (storage.read("channels.txt") or ""):gmatch("[^\r\n]+") do
        watched[name] = true
    end
end

-- decrypt this channel from now on
function M.watch(channel)
    local name = channel:get_name()
    if not watched[name] then
        watched[name] = true
        saveChannels()
    end
    prepare(name, channel)
end

function M.unwatch(channel)
    local listener = listeners[channel:get_name()]
    if listener then
        listener.connection:disconnect()
        listeners[channel:get_name()] = nil
    end
    watched[channel:get_name()] = nil
    saveChannels()
    M.restore(channel)
end

function M.isWatched(name)
    return watched[name] == true
end

function M.watchedNames()
    local names = {}
    for name in pairs(watched) do
        names[#names + 1] = name
    end
    table.sort(names)
    return names
end

-- forget earlier results, so messages on screen are tried again
function M.rescan()
    cache, cacheSize = {}, 0
    deepDone = {}
end

function M.setLimit(n)
    M.limit = n
    deepDone = {}
end

function M.start()
    c2.later(M.poll, POLL_MS)
end

return M
