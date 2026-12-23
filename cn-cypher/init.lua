-- cn-cypher: sends and reads messages in Bajerino's format.
-- storage.lua keeps files and keys, reader.lua decrypts, sender.lua sends,
-- commands.lua holds the commands.
local storage = require("storage")
local reader = require("reader")
local sender = require("sender")
local commands = require("commands")

commands.VERSION = "1.0.0"

local function loadSettings()
    local limit = math.tointeger(tonumber((storage.readSetting("limit.txt") or ""):match("%d+")))
    if limit and limit >= 1 and limit <= reader.MAX_LIMIT then
        reader.limit = limit
    end
    sender.splitting = storage.readSetting("split.txt") ~= "off"
    local parts = math.tointeger(tonumber(storage.readSetting("split-max.txt")))
    if parts and parts >= 1 and parts <= sender.PARTS_CAP then
        sender.maxParts = parts
    end
    local color = storage.readSetting("highlight-rgba.txt")
    if commands.isColor(color) then
        reader.highlightColor = color
    end
end

commands.register()
storage.createPasswordFile()
reader.load()
loadSettings()
reader.start()
