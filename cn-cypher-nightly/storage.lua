-- Everything kept in the plugin's data folder, and the keys made from it.
local crypto = require("crypto")

local M = {}

M.PLACEHOLDER = "PUT-YOUR-PASSWORD-HERE" -- older builds put this in a new file
local PASSWORD_FILE = "password.txt"
local CHANNEL_FILE = "channel-passwords.txt" -- one "channel<TAB>password" per line
local HISTORY_FILE = "password-history.txt" -- "ms<TAB>channel or *<TAB>password"
local MAX_OLD = 20
-- the background check reads the password files again this often, so hand edits count
local RELOAD_EVERY = 10

-- the whole file, or nil if there is none
function M.read(name)
    local file = io.open(name, "r")
    if not file then
        return nil
    end
    local text = file:read("a") or ""
    file:close()
    return text
end

-- replaces the file with these lines
function M.write(name, lines)
    local file = io.open(name, "w")
    if not file then
        return false
    end
    for _, line in ipairs(lines) do
        file:write(line, "\n")
    end
    file:close()
    return true
end

local SETTINGS_FILE = "settings.txt" -- one "name=value" per line
local SETTINGS = { "limit", "split", "split-max", "preview-mode", "preview-size", "highlight-rgba" }

local function settingLines()
    local lines = {}
    local text = (M.read(SETTINGS_FILE) or ""):gsub("^\239\187\191", "")
    for line in text:gmatch("[^\r\n]+") do
        lines[#lines + 1] = line
    end
    return lines
end

-- the name and value of a line, or nil for a line that is neither
local function parse(line)
    return line:match("^[ \t]*([%w%-]+)[ \t]*=[ \t]*(.-)[ \t]*$")
end

-- the value, or nil. A bad line only loses its own setting
function M.readSetting(name)
    local found
    for _, line in ipairs(settingLines()) do
        local key, value = parse(line)
        if key == name and value ~= "" then
            found = value
        end
    end
    return found
end

-- reads the file again first, so other lines edited by hand stay
function M.writeSetting(name, value)
    local lines, placed = {}, false
    for _, line in ipairs(settingLines()) do
        if parse(line) ~= name then
            lines[#lines + 1] = line
        elseif not placed then
            lines[#lines + 1] = name .. "=" .. tostring(value)
            placed = true
        end
    end
    if not placed then
        lines[#lines + 1] = name .. "=" .. tostring(value)
    end
    return M.write(SETTINGS_FILE, lines)
end

-- Older builds kept one file per setting. Their values are carried over once,
-- while there is no settings.txt. The old files are left alone.
function M.moveOldSettings()
    if M.read(SETTINGS_FILE) then
        return
    end
    local lines = {}
    for _, name in ipairs(SETTINGS) do
        local value = (M.read(name .. ".txt") or ""):match("[^\r\n]+")
        if value then
            lines[#lines + 1] = name .. "=" .. value
        end
    end
    if #lines > 0 then
        M.write(SETTINGS_FILE, lines)
    end
end

-- Creates an empty password.txt if it is missing. A file that only holds the
-- old placeholder is emptied, any other one is left alone.
function M.createPasswordFile()
    local text = M.read(PASSWORD_FILE)
    if not text or text:gsub("^\239\187\191", ""):gsub("[\r\n]+$", "") == M.PLACEHOLDER then
        M.write(PASSWORD_FILE, {})
    end
end

function M.mainPassword()
    local password = M.read(PASSWORD_FILE) -- relative to the data folder
    if not password then
        return nil
    end
    password = password:gsub("^\239\187\191", ""):gsub("[\r\n]+$", "")
    if password == "" or password == M.PLACEHOLDER then
        return nil
    end
    return password
end

function M.saveMainPassword(password)
    return M.write(PASSWORD_FILE, { password })
end

function M.channelPasswords()
    local list = {}
    for name, password in (M.read(CHANNEL_FILE) or ""):gmatch("([^\t\r\n]+)\t([^\r\n]+)") do
        list[name] = password
    end
    return list
end

function M.saveChannelPasswords(list)
    local lines = {}
    for name, password in pairs(list) do
        lines[#lines + 1] = name .. "\t" .. password
    end
    return M.write(CHANNEL_FILE, lines)
end

local function oldPasswords()
    local list = {}
    for ms, scope, password in (M.read(HISTORY_FILE) or ""):gmatch("(%d+)\t([^\t\r\n]+)\t([^\r\n]+)") do
        list[#list + 1] = { ms = tonumber(ms), scope = scope, password = password }
    end
    return list -- oldest first
end

local function writeHistory(list)
    local lines = {}
    for _, entry in ipairs(list) do
        lines[#lines + 1] = string.format("%d", entry.ms) .. "\t" .. entry.scope .. "\t" .. entry.password
    end
    return M.write(HISTORY_FILE, lines)
end

function M.clearHistory()
    return writeHistory({})
end

-- Plugins have no clock, so use the time of the newest message in the channel.
local function now(channel)
    local ms = 0
    for _, msg in ipairs(channel:message_snapshot(50)) do
        ms = math.max(ms, math.floor(msg.timestamp or msg.server_received_time or 0))
    end
    return ms
end

-- scope is a channel name, or "*" for the main password
function M.remember(channel, scope, password)
    local list = {}
    for _, entry in ipairs(oldPasswords()) do
        if entry.scope ~= scope or entry.password ~= password then
            list[#list + 1] = entry
        end
    end
    list[#list + 1] = { ms = now(channel), scope = scope, password = password }
    while #list > MAX_OLD do
        table.remove(list, 1)
    end
    if not writeHistory(list) then
        c2.log(c2.LogLevel.Warning, "could not save the password history")
    end
end

local derived = {} -- password -> key

local function keyFor(password)
    derived[password] = derived[password] or crypto.deriveKey(password)
    return derived[password]
end

-- The key this channel writes with: its own password's, otherwise the main one.
function M.writingKey(channelName)
    local password = M.channelPasswords()[channelName] or M.mainPassword()
    return password and keyFor(password)
end

-- a short code that is the same on computers with the same password
function M.passwordCode(key)
    return (crypto.blake2b256("check" .. key):sub(1, 3):gsub(".", function(c)
        return string.format("%02x", c:byte())
    end))
end

local readers, age = {}, 0 -- channel name -> reading keys, kept for a few checks

-- forget what was read, so the files are read again
function M.forget()
    readers, age = {}, 0
end

-- call once per background check
function M.tick()
    age = age + 1
    if age >= RELOAD_EVERY then
        M.forget()
    end
end

-- Every saved password can be used for reading. The one this channel writes
-- with comes first, then the main one, other channels' and old ones.
-- Returns { keys..., id = all of them joined }, or nil without any password.
function M.readingKeys(channelName)
    local found = readers[channelName]
    if found ~= nil then
        return found or nil
    end
    local list, seen = {}, {}
    local function add(password)
        if password and not seen[password] then
            seen[password] = true
            list[#list + 1] = keyFor(password)
        end
    end
    local channels = M.channelPasswords()
    add(channels[channelName])
    add(M.mainPassword())
    local names = {}
    for name in pairs(channels) do
        names[#names + 1] = name
    end
    table.sort(names) -- a steady order, so cached results can be found again
    for _, name in ipairs(names) do
        add(channels[name])
    end
    local old = oldPasswords()
    for i = #old, 1, -1 do
        add(old[i].password)
    end
    list.id = table.concat(list)
    readers[channelName] = #list > 0 and list or false
    return #list > 0 and list or nil
end

return M
