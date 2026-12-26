-- "Translate" in the right-click menu. The text of the clicked message is sent
-- to MyMemory, and the answer is shown only to you. Nothing is sent without a
-- click.
local notice = require("notice")
local storage = require("storage")

local M = {}

local SERVICE = "https://api.mymemory.translated.net/get?q="
local MAX_BYTES = 500 -- the most MyMemory takes at once

M.language = "en" -- translated into this

local ok, json = pcall(require, "chatterino.json")

-- "de" or "zh-CN" as typed, else nil
function M.languageFrom(value)
    value = value or ""
    local main, region = value:match("^(%a%a%a?)%-(%a%a)$")
    if main then
        return main:lower() .. "-" .. region:upper()
    end
    return value:match("^%a%a%a?$") and value:lower() or nil
end

function M.available()
    return ok and c2.HTTPRequest ~= nil
end

local function encode(text)
    return (text:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

-- the answer can hold "&#39;" and the like
local function plainText(text)
    text = text:gsub("&(#?)(%w+);", function(number, name)
        if number == "" then
            return ENTITIES[name]
        end
        local code = tonumber(name) or tonumber("0" .. name)
        return code and code <= 0x10FFFF and utf8.char(code) or nil
    end)
    return (text:gsub("%s+", " "))
end

-- shows the translation of text in channel; author is who wrote it
function M.run(channel, author, text)
    local function say(line)
        pcall(notice, channel, line)
    end
    if #text > MAX_BYTES then
        say("too long to translate (" .. #text .. "/" .. MAX_BYTES .. " bytes)")
        return
    end
    local function failed(why)
        say("could not translate: " .. why)
    end
    local target = M.language
    local fine = pcall(function()
        local req = c2.HTTPRequest.create(c2.HTTPMethod.Get,
            SERVICE .. encode(text) .. "&langpair=" .. encode("autodetect|" .. target))
        req:on_success(function(res)
            local read = pcall(function()
                local root = json.parse(res:data())
                local data = root.responseData
                if tonumber(root.responseStatus) ~= 200 then
                    local why = root.responseDetails
                    failed(type(why) == "string" and why ~= "" and why or "the service refused")
                    return
                end
                local from = type(data.detectedLanguage) == "string" and data.detectedLanguage or "?"
                say("translation of " .. author .. " (" .. from .. " → " .. target .. "): "
                    .. plainText(data.translatedText))
            end)
            if not read then
                failed("unreadable answer")
            end
        end)
        req:on_error(function(res)
            local got, status = pcall(function()
                return res:status()
            end)
            failed(got and status and ("status " .. status) or "no answer")
        end)
        req:execute()
    end)
    if not fine then
        failed("the request could not be made")
    end
end

function M.load()
    M.language = M.languageFrom(storage.readSetting("translate-lang")) or "en"
end

return M
