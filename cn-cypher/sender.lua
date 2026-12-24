-- Sending: encrypts messages and splits long ones.
local crypto = require("crypto")

local M = {}

M.MAX_BYTES = 479 -- 16 byte IV + 480 byte ciphertext fits in 500 chars
M.TWITCH_MAX = 500 -- longest normal message
M.DEFAULT_PARTS, M.PARTS_CAP = 4, 12 -- 12 stays under Twitch's rate limit
M.maxParts = M.DEFAULT_PARTS -- changed with /split max
local PART_DELAY_MS = 1500

local counter = 0
local sending = false -- parts of a long message are still going out

-- Plugins have no secure random generator, so hash together things that
-- differ per message and are unknown without the key.
local function makeIV(key, plain, channel)
    counter = counter + 1
    local last = channel:last_message()
    local seed = string.pack("<i8i8", counter, math.random(0))
        .. tostring({})
        .. (last and (last.id .. tostring((last.timestamp or last.server_received_time))) or "")
    return crypto.blake2b256(key .. seed .. plain):sub(1, 16)
end

-- Where to end a part of at most max bytes: returns the last byte of the part
-- and the first byte of the rest.
local function cutPoint(text, max, smart)
    local sentence, pause, word
    local space = text:find(" ", 1, true)
    while space and space <= max + 1 do
        local before = text:sub(space - 1, space - 1)
        if before:find("^[%.!%?]") then
            sentence = space
        elseif before:find("^[,;:]") then
            pause = space
        end
        word = space
        space = text:find(" ", space + 1, true)
    end
    if smart then
        -- only if the part stays reasonably full
        if sentence and sentence - 1 >= max // 2 then
            word = sentence
        elseif pause and pause - 1 >= max // 2 then
            word = pause
        end
    end
    if word and word > 1 then
        return word - 1, word + 1
    end
    -- one very long word: cut it, but not inside a UTF-8 character
    local last = max
    while last > 1 and (text:byte(last + 1) or 0) & 0xC0 == 0x80 do
        last = last - 1
    end
    return last, last + 1
end

local function splitWith(text, max, smart)
    local parts = {}
    while #text > max do
        local last, nextStart = cutPoint(text, max, smart)
        parts[#parts + 1] = text:sub(1, last)
        text = text:sub(nextStart)
    end
    if text ~= "" then
        parts[#parts + 1] = text
    end
    return parts
end

-- nil if the text needs more than M.maxParts messages
local function splitMessage(text)
    local max = M.MAX_BYTES - #"(12/12) "
    local parts = splitWith(text, max, true)
    if #parts > M.maxParts then
        parts = splitWith(text, max, false) -- packs more tightly
    end
    if #parts > M.maxParts then
        return nil
    end
    for i, part in ipairs(parts) do
        parts[i] = "(" .. i .. "/" .. #parts .. ") " .. part
    end
    return parts
end

local function sendParts(channel, parts, key)
    local name = channel:get_name()
    local texts = {}
    for i, part in ipairs(parts) do
        -- without a key the parts go out as they are
        texts[i] = key and crypto.encode(part, key, makeIV(key, part, channel)) or part
    end
    sending = #texts > 1
    for i = 2, #texts do
        c2.later(function()
            if i == #texts then
                sending = false
            end
            local target = c2.Channel.by_name(name)
            if target then
                target:send_message(texts[i])
            else
                c2.log(c2.LogLevel.Warning, "channel closed, part not sent")
            end
        end, (i - 1) * PART_DELAY_MS)
    end
    return texts[1]
end

-- Both return the message for the command to hand back to Chatterino, which
-- sends it, as a reply if the user was replying.

-- one encrypted message
function M.encrypt(channel, plain, key)
    return crypto.encode(plain, key, makeIV(key, plain, channel))
end

-- A long text in parts, encrypted if there is a key. The parts after the first
-- are sent from here. Returns the first part, or nil and why nothing is sent.
function M.sendLong(channel, text, key)
    if sending then
        return nil, "still sending the last long message, try again in a few seconds"
    end
    local parts = splitMessage(text)
    if not parts then
        return nil, "message too long even for " .. M.maxParts .. " parts, nothing sent"
    end
    return sendParts(channel, parts, key)
end

return M
