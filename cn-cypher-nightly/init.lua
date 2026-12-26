-- cn-cypher: sends and reads messages in Bajerino's format.
-- storage.lua keeps files and keys, reader.lua decrypts, sender.lua sends,
-- commands.lua holds the commands. emotes, mentions, previews, card and native
-- are the extras for decrypted messages.
local storage = require("storage")
local reader = require("reader")
local sender = require("sender")
local commands = require("commands")
local card = require("card")
local translate = require("translate")

commands.VERSION = "1.2.0"

local function loadSettings()
    local limit = math.tointeger(tonumber((storage.readSetting("limit") or ""):match("%d+")))
    if limit and limit >= 1 and limit <= reader.MAX_LIMIT then
        reader.limit = limit
    end
    sender.splitting = storage.readSetting("split") ~= "off"
    local parts = math.tointeger(tonumber(storage.readSetting("split-max")))
    if parts and parts >= 1 and parts <= sender.PARTS_CAP then
        sender.maxParts = parts
    end
    if storage.readSetting("preview-mode") == "hover" then
        reader.previewMode = "hover"
    end
    local size = storage.readSetting("preview-size")
    if card.factor(size) then
        card.size = size
    end
    local color = storage.readSetting("highlight-rgba")
    if commands.isColor(color) then
        reader.highlightColor = color
    end
end

commands.register()
storage.createPasswordFile()
storage.moveOldSettings()
reader.load()
loadSettings()
translate.load()
reader.start()
