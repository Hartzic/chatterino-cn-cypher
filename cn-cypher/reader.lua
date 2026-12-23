-- Reading: finds encrypted messages in watched channels and swaps in readable ones.
local crypto = require("crypto")
local storage = require("storage")

local M = {}

local POLL_MS = 300
-- Not "%s": on macOS it also matches bytes 0x85 and 0xA0, which occur inside
-- the encrypted characters, so removing them would damage the message.
local ASCII_SPACE = "[ \t\r\n]"
local RECENT = 1000 -- looked at 3 times a second; older messages are done once
local BUDGET = 100 -- decryptions per check, so a long history doesn't freeze Chatterino
local MARK = "🔒 " -- sent inside the text by older versions, hidden when reading

M.DEFAULT_LIMIT = 1000 -- also covers messages filled in after a reconnect
M.MAX_LIMIT = 100000 -- Chatterino's own scrollback maximum
M.DEFAULT_HIGHLIGHT = "#7f3f497f" -- #RRGGBBAA like Chatterino, see-through dark red
M.limit = M.DEFAULT_LIMIT -- changed with /decrypt limit
M.highlightColor = M.DEFAULT_HIGHLIGHT -- changed with /highlight-color
M.checks, M.lastError = 0, nil -- shown by /debug status
M.decrypted = {} -- message id -> true
M.failed = {} -- message id -> why it could not be replaced

local watched = {} -- channel name -> true
local cache, cacheSize = {}, 0 -- encrypted text -> plain text or false
local deepDone = {} -- channel name -> true once everything up to the limit was tried
local originals = {} -- channel name -> { byId = {id -> encrypted message}, ids = {} }
local decrypted, failed = M.decrypted, M.failed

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
    local text = raw:gsub("\243\160\128\128", ""):gsub(ASCII_SPACE, "")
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

-- the text as elements, with each web address in its own clickable one
local function textElements(plain)
    local elements, words = {}, {}
    local function flush()
        if #words > 0 then
            elements[#elements + 1] = { type = "text", text = table.concat(words, " "), color = "text" }
            words = {}
        end
    end
    for word in plain:gmatch("[^ \t\r\n]+") do
        local url = linkTarget(word)
        if url then
            flush()
            elements[#elements + 1] = {
                type = "text",
                text = word,
                color = "link",
                link = { type = c2.LinkType.Url, value = url },
            }
        else
            words[#words + 1] = word
        end
    end
    flush()
    return elements
end

-- Plugins can't edit a shown message, so build a readable copy and swap it in.
-- Badges are lost: the 2.5.5 plugin API can't copy them.
local function readableCopy(msg, plain)
    local name = msg.display_name
    if name == "" then
        name = msg.login_name
    end
    local color = msg.username_color
    if color == "" then
        color = "text"
    end
    local time = msg.server_received_time
    local flags, highlight = msg.flags, msg.highlight_color
    if mentionsMe(plain, msg.login_name) then
        flags = flags | c2.MessageFlag.Highlighted
        highlight = toArgb(M.highlightColor)
    end
    local elements = {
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
    for _, element in ipairs(textElements(plain)) do
        elements[#elements + 1] = element
    end
    return c2.Message.new({
        id = msg.id,
        flags = flags,
        login_name = msg.login_name,
        display_name = msg.display_name,
        user_id = msg.user_id,
        channel_name = msg.channel_name,
        username_color = msg.username_color,
        server_received_time = time,
        highlight_color = highlight,
        message_text = plain,
        search_text = msg.login_name .. ": " .. plain,
        elements = elements,
    })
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
local function keepOriginal(name, msg)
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
    kept.byId[msg.id] = msg
end

function M.restore(channel)
    local name = channel:get_name()
    local kept = originals[name]
    if not kept then
        return
    end
    for _, msg in ipairs(channel:message_snapshot(M.MAX_LIMIT)) do
        local original = kept.byId[msg.id]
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
                    channel:replace_message(msg, readableCopy(msg, plain))
                    local now = channel:find_message_by_id(id)
                    assert(now and now.message_text == plain, "the channel kept the old message")
                end)
                if ok then
                    keepOriginal(channel:get_name(), msg)
                    failed[id] = nil
                    replaced = replaced + 1
                else
                    M.lastError = "replace failed: " .. tostring(err)
                    if not failed[id] then
                        -- still show the text, once
                        channel:add_system_message("🔒 " .. msg.login_name .. ": " .. plain)
                        c2.log(c2.LogLevel.Warning, M.lastError)
                    end
                    failed[id] = tostring(err)
                end
            end
        end
    end
    return replaced, unreadable, not budget.ranOut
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
end

function M.unwatch(channel)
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
