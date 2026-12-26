-- What each command does and says.
local crypto = require("crypto")
local notice = require("notice")
local storage = require("storage")
local reader = require("reader")
local previews = require("previews")
local sender = require("sender")
local generator = require("generator")

local M = {}

local function say(ctx, text)
    notice(ctx.channel, text)
end

local usage -- "Usage: /pw <password>", taken from COMMANDS further down

local function sayNoPassword(ctx)
    say(ctx, "set a password first")
end

local function channelName(ctx)
    return ctx.channel:get_name()
end

-- everything typed after the command
local function rest(ctx)
    return table.concat(ctx.words, " ", 2)
end

-- the text of a whole number from min to max, or nil
local function wholeNumber(value, min, max)
    local n = math.tointeger(tonumber(value))
    if n and n >= min and n <= max then
        return n
    end
    return nil
end

local function notSaved(saved, text)
    return saved and "" or text or ", but it could not be saved"
end

---------------------------------------------------------------- sending
local function send(ctx)
    local plain = rest(ctx)
    if plain == "" then
        notice(ctx.channel, usage("/e"))
        return
    end
    local key = storage.writingKey(channelName(ctx))
    if not key then
        sayNoPassword(ctx)
        return
    end
    local long = #plain > sender.MAX_BYTES
    if long and not sender.splitting then
        say(ctx, "message too long (" .. #plain .. "/" .. sender.MAX_BYTES .. " bytes). Use /split on - to send it in parts")
        return
    end
    local text, problem
    if long then
        text, problem = sender.sendLong(ctx.channel, plain, key)
        if not text then
            say(ctx, problem)
            return
        end
    else
        text = sender.encrypt(ctx.channel, plain, key)
    end
    reader.watch(ctx.channel)
    return text
end

-- /split <message>: a normal, unencrypted message, in parts if it is too long
local function sendPlain(ctx, text)
    if #text <= sender.TWITCH_MAX then
        return text
    end
    local first, problem = sender.sendLong(ctx.channel, text)
    if not first then
        say(ctx, problem)
    end
    return first
end

local function setMaxParts(ctx, value)
    local n = wholeNumber(value, 1, sender.PARTS_CAP)
    if not n then
        say(ctx, "long messages are split into up to " .. sender.maxParts
            .. " parts. Usage: /split max <number 1-" .. sender.PARTS_CAP .. ">")
        return
    end
    sender.maxParts = n
    local saved = storage.writeSetting("split-max", n)
    say(ctx, "long messages are now split into up to " .. n .. " parts" .. notSaved(saved))
end

local function setSplit(ctx)
    local text = rest(ctx):match("^ *(.-) *$")
    -- "max" alone or with a number is the setting, "max payne ..." is a message
    local value = text == "max" and "" or text:match("^max +(%S+)$")
    if value and (value == "" or tonumber(value)) then
        setMaxParts(ctx, value)
    elseif text == "" then
        say(ctx, sender.splitting and "splitting long messages is on. Turn it off with /split off"
            or "splitting long messages is off. Turn it on with /split on")
    elseif text == "on" or text == "off" then
        sender.splitting = text == "on"
        local saved = storage.writeSetting("split", text)
        say(ctx, "splitting long messages is now " .. text .. notSaved(saved))
    else
        return sendPlain(ctx, text)
    end
end

---------------------------------------------------------------- reading
local function watch(ctx)
    if not storage.readingKeys(channelName(ctx)) then
        sayNoPassword(ctx)
        return
    end
    reader.watch(ctx.channel)
    say(ctx, "messages here are now decrypted")
end

local function unwatch(ctx)
    reader.unwatch(ctx.channel)
    say(ctx, "stopped decrypting here")
end

local function setLimit(ctx)
    local n = wholeNumber(ctx.words[2], 1, reader.MAX_LIMIT)
    if not n then
        say(ctx, "decrypting the newest " .. reader.limit .. " messages. " .. usage("/decrypt", "limit"))
        return
    end
    reader.setLimit(n)
    if storage.writeSetting("limit", n) then
        say(ctx, "now decrypting the newest " .. n .. " messages in each channel")
    else
        say(ctx, "limit set to " .. n .. ", but it could not be saved")
    end
end

-- Shows a short code for the password. Computers with the same code can read
-- each other. It is only shown locally, never sent to chat.
local function check(ctx)
    local name = channelName(ctx)
    local key = storage.writingKey(name)
    if not key then
        sayNoPassword(ctx)
        return
    end
    local state = reader.isWatched(name) and "on" or "off"
    local which = storage.channelPasswords()[name] and " (this channel's own)" or " (main)"
    say(ctx, "password code " .. storage.passwordCode(key) .. which .. ", decryption here is " .. state)
end

local function setHighlightColor(ctx)
    local value = ctx.words[2]
    if value == "reset" then
        value = reader.DEFAULT_HIGHLIGHT
    end
    if not M.isColor(value) then
        say(ctx, "highlight color is " .. reader.highlightColor .. ". " .. usage("/highlight-color"))
        return
    end
    reader.highlightColor = value
    local saved = storage.writeSetting("highlight-rgba", value)
    say(ctx, "highlight color set to " .. value .. notSaved(saved, " (not saved)")
        .. ". To recolor messages already shown, use /decrypt off and then /decrypt on")
end

-- #RRGGBB or #RRGGBBAA
function M.isColor(value)
    local digits = value and value:match("^#([0-9a-fA-F]+)$")
    return digits ~= nil and (#digits == 6 or #digits == 8)
end

---------------------------------------------------------------- passwords
-- after a password changed: keep the old one, look at everything again
local function passwordChanged(ctx, scope, before, now)
    if before and before ~= now then
        storage.remember(ctx.channel, scope, before)
    end
    storage.forget()
    reader.rescan()
end

local function setPassword(ctx)
    local password = rest(ctx)
    if password == "" then
        say(ctx, usage("/pw"))
        return
    end
    if password == storage.PLACEHOLDER then
        say(ctx, "choose a different password - placeholder used")
        return
    end
    local before = storage.mainPassword()
    if not storage.saveMainPassword(password) then
        say(ctx, "could not write password.txt - check permissions")
        return
    end
    passwordChanged(ctx, "*", before, password)
    reader.watch(ctx.channel)
    -- never show the password itself
    say(ctx, "main password changed, code " .. storage.passwordCode(storage.writingKey()))
end

local function setChannelPassword(ctx)
    local password = rest(ctx)
    if password == "" then
        say(ctx, usage("/pwc"))
        return
    end
    if password == storage.PLACEHOLDER then
        say(ctx, "choose a different password")
        return
    end
    local name = channelName(ctx)
    local list = storage.channelPasswords()
    local before = list[name] or storage.mainPassword() -- what was used here until now
    list[name] = password
    if not storage.saveChannelPasswords(list) then
        say(ctx, "could not save the channel password")
        return
    end
    passwordChanged(ctx, name, before, password)
    reader.watch(ctx.channel)
    say(ctx, "this channel now has its own password, code " .. storage.passwordCode(storage.writingKey(name)))
end

local function removeChannelPassword(ctx)
    local name = channelName(ctx)
    local list = storage.channelPasswords()
    local before = list[name]
    if not before then
        say(ctx, "this channel has no password of its own")
        return
    end
    list[name] = nil
    if not storage.saveChannelPasswords(list) then
        say(ctx, "could not remove the channel password")
        return
    end
    passwordChanged(ctx, name, before)
    say(ctx, "this channel uses your main password again")
end

local function clearHistory(ctx)
    if not storage.clearHistory() then
        say(ctx, "could not clear the password history")
        return
    end
    storage.forget()
    reader.rescan()
    say(ctx, "old passwords deleted. Messages already decrypted stay readable")
end

local PW_GENERATE_INPUTS = "[length " .. generator.MIN_LENGTH .. "-" .. generator.MAX_LENGTH .. "] [symbols]"

-- only shows the password, /pw sets it
local function generatePassword(ctx)
    local length, symbols = generator.DEFAULT_LENGTH, false
    for i = 2, #ctx.words do
        local word = ctx.words[i]
        local n = wholeNumber(word, generator.MIN_LENGTH, generator.MAX_LENGTH)
        if n then
            length = n
        elseif word == "symbols" then
            symbols = true
        elseif word ~= "" then
            say(ctx, usage("/pw-generate"))
            return
        end
    end
    local salt = { storage.writingKey(channelName(ctx)) or "" }
    for _, msg in ipairs(ctx.channel:message_snapshot(50)) do
        salt[#salt + 1] = msg.id .. tostring(msg.timestamp or msg.server_received_time)
    end
    say(ctx, "password generated: " .. generator.generate(table.concat(salt), length, symbols))
    say(ctx, "it is not used yet. Send it to your friends privately, then type /pw <password>")
end

---------------------------------------------------------------- debugging
local function debugStatus(ctx)
    local key = storage.writingKey(channelName(ctx))
    local names = reader.watchedNames()
    say(ctx, "version " .. M.VERSION .. ", password " .. (key and ("set, code " .. storage.passwordCode(key)) or "not set"))
    say(ctx, "decryption here is " .. (reader.isWatched(channelName(ctx)) and "on" or "off")
        .. ". Watched channels: " .. (#names > 0 and table.concat(names, ", ") or "none"))
    say(ctx, "last link preview problem: " .. (previews.failure or "none"))
    say(ctx, "checks run: " .. reader.checks .. ", last error: " .. (reader.lastError or "none"))
end

local function debugTest(ctx)
    local hash = crypto.blake2b256("abc"):sub(1, 8):gsub(".", function(c)
        return string.format("%02x", c:byte())
    end)
    local key = crypto.deriveKey("test")
    local sample = "test äö 🔒"
    local ok = hash == "bddd813c63423972" and crypto.decode(crypto.encode(sample, key, string.rep("\1", 16)), key) == sample
    say(ctx, ok and "self-test passed" or "SELF-TEST FAILED")
end

-- explains what happened to the newest message with encrypted-looking text
local function debugLast(ctx)
    local keys = storage.readingKeys(channelName(ctx))
    if not keys then
        say(ctx, "no password set")
        return
    end
    local result
    for _, msg in ipairs(ctx.channel:message_snapshot(reader.recentCount())) do
        if msg.id ~= "" then
            local text = reader.encryptedText(msg) or ""
            local inside, total = 0, 0
            if utf8.len(text) then
                for _, cp in utf8.codes(text) do
                    total = total + 1
                    if cp >= 0x4E00 and cp <= 0x4EFF then
                        inside = inside + 1
                    end
                end
            end
            local found
            if reader.failed[msg.id] then
                found = "was decrypted, but replacing it failed: " .. reader.failed[msg.id]
            elseif reader.decrypted[msg.id] and inside < 16 then
                found = "was replaced with readable text. If you still see Chinese characters, the screen did not update"
            elseif reader.decrypted[msg.id] then
                found = "was decrypted, but the channel still holds the encrypted text"
            elseif inside >= 16 then
                if inside < total then
                    found = "has other characters mixed in, so it is skipped"
                elseif total < 32 or total % 16 ~= 0 then
                    found = "has " .. total .. " characters, so it is cut off or not encrypted"
                elseif reader.decodeAny(text, keys) then
                    found = "can be decrypted with your current or an old password"
                else
                    found = "cannot be decrypted: different password or damaged message"
                end
            end
            if found then
                local who = msg.login_name ~= "" and msg.login_name or "unknown"
                result = "newest encrypted message (from " .. who .. ") " .. found
            end
        end
    end
    say(ctx, result or "no encrypted message found here")
end

-- the newest chat messages exactly as the plugin sees them
local function debugList(ctx)
    local rows = {}
    for _, msg in ipairs(ctx.channel:message_snapshot(reader.recentCount())) do
        if msg.login_name ~= "" then
            local text = msg.message_text:gsub("^🔒 ", "") -- the plugin's own lock
            local start = text:sub(1, (utf8.offset(text, 7) or #text + 1) - 1)
            local first = text:byte(1)
            local kind = (first == 0xE4 or first == 0xE5) and "ENCRYPTED" or "readable"
            rows[#rows + 1] = msg.login_name .. " | " .. kind .. " | " .. start
                .. (msg.id == "" and " | no id" or "")
                .. (reader.decrypted[msg.id] and " | replaced by plugin" or "")
        end
    end
    if #rows == 0 then
        say(ctx, "the plugin sees no chat messages here")
        return
    end
    for i = math.max(1, #rows - 5), #rows do
        say(ctx, rows[i])
    end
end

-- like /decrypt on, but also forgets earlier results and reports at once
local function debugRescan(ctx)
    local keys = storage.readingKeys(channelName(ctx))
    if not keys then
        sayNoPassword(ctx)
        return
    end
    reader.watch(ctx.channel)
    reader.rescan()
    local replaced, unreadable, through = reader.scan(ctx.channel, keys, true)
    say(ctx, "decryption is on. Decrypted " .. replaced .. " more messages, could not read " .. unreadable
        .. (through and "" or ". Older messages follow in a moment"))
end

---------------------------------------------------------------- the command list
local COMMANDS

-- how to type a command, like "/decrypt limit <number 1-100000>"
local function usageOf(command)
    local text = command[1]
    if command[2] then
        text = text .. " " .. command[2]
    end
    if command[3] ~= "" then
        text = text .. " " .. command[3]
    end
    return text
end

usage = function(name, word)
    for _, command in ipairs(COMMANDS) do
        if command[1] == name and command[2] == word then
            return "Usage: " .. usageOf(command)
        end
    end
end

local function listCommands(channel, name)
    for _, command in ipairs(COMMANDS) do
        if command[4] and (not name or command[1] == name) then
            notice(channel, "Usage: " .. usageOf(command) .. ". "
                .. command[4]:sub(1, 1):upper() .. command[4]:sub(2))
        end
    end
end

-- "/help cn-cypher" lists the commands. Any other /help goes to chat, as it
-- would without this plugin.
local function help(ctx)
    if rest(ctx):match("^ *(.-) *$") == "cn-cypher" then
        listCommands(ctx.channel)
    else
        ctx.channel:send_message(table.concat(ctx.words, " "))
    end
end

-- command, word after it (or nil), inputs, what it does, function.
-- /help cn-cypher lists those that have a description.
COMMANDS = {
    { "/e", nil, "<message>", "send an encrypted message", send },
    { "/decrypt", "on", "", "decrypt messages in this channel", watch },
    { "/decrypt", "off", "", "stop, and show the encrypted messages again", unwatch },
    { "/decrypt", "limit", "[number 1-" .. reader.MAX_LIMIT .. "]", "how many of the newest messages to decrypt", setLimit },
    { "/enccheck", nil, "", "show your password code", check },
    { "/pw", nil, "<password>", "change your main (global) password. chat-passwords will override your main password in the specific chat", setPassword },
    { "/pwc", nil, "<password>", "use a different password in this chat", setChannelPassword },
    { "/pwc-remove", nil, "", "write with the main password here again", removeChannelPassword },
    { "/pw-generate", nil, PW_GENERATE_INPUTS, "show a new random password", generatePassword },
    { "/pw-history-clear", nil, "", "delete saved old passwords", clearHistory },
    { "/split", nil, "[on | off | max [number 1-" .. sender.PARTS_CAP .. "] | message]", "split a long message into multiple parts: Encrypted messages sent with /e are split automatically. To split an unencrypted message use /split <message>", setSplit },
    { "/highlight-color", nil, "[#RRGGBBAA | reset]", "color for messages that name you", setHighlightColor },
    { "/help", nil, "cn-cypher", nil, help },
    { "/debug", "status", "", "version, settings and last error", debugStatus },
    { "/debug", "selftest", "", "check the encryption code", debugTest },
    { "/debug", "last", "", "explain the newest encrypted message", debugLast },
    { "/debug", "list", "", "newest messages as the plugin sees them", debugList },
    { "/debug", "rescan", "", "decrypt again and report the result", debugRescan },
}

-- For commands with a second word. The handler sees "/decrypt limit" as one
-- word, so its inputs are at the same place as for the other commands.
local function dispatcher(name, handlers)
    return function(ctx)
        local choice = ctx.words[2]
        local handler = choice and handlers[choice]
        if not handler then
            listCommands(ctx.channel, name)
            return
        end
        local words = { name .. " " .. choice }
        for i = 3, #ctx.words do
            words[#words + 1] = ctx.words[i]
        end
        return handler({ words = words, channel = ctx.channel })
    end
end

-- a command always reads the password files anew
local function fresh(handler)
    return function(ctx)
        storage.forget()
        return handler(ctx) -- text that Chatterino is to send
    end
end

function M.register()
    local names, functions = {}, {} -- command -> function, or second word -> function
    for _, command in ipairs(COMMANDS) do
        local name, word = command[1], command[2]
        if not functions[name] then
            names[#names + 1] = name
            functions[name] = word and {} or command[5]
        end
        if word then
            functions[name][word] = command[5]
        end
    end

    for _, name in ipairs(names) do
        local handler = functions[name]
        if type(handler) == "table" then
            handler = dispatcher(name, handler)
        end
        if not c2.register_command(name, fresh(handler)) then
            c2.log(c2.LogLevel.Warning, "command already exists:", name)
        end
    end
end

return M
