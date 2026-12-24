-- Emotes for decrypted messages. 7TV, BetterTTV and FrankerFaceZ lists are
-- downloaded. Twitch emotes come from api.ivr.fi (global ones and those of
-- watched channels) and are learned from messages Chatterino has shown.
local storage = require("storage")

local M = {}

local LOOKUPS = 5 -- emote lookups running at once
local LIST_FILE = "emote-channels.txt"
local EVENTS = "wss://events.7tv.io/v3"

M.version = 0 -- goes up whenever new emotes are known

local PROVIDERS = { "ffz", "bttv", "seventv" } -- Chatterino's order
local global = { ffz = {}, bttv = {}, seventv = {} }
local channels = {} -- channel name -> { ffz = {}, bttv = {}, seventv = {} }
local twitch = {} -- name -> emote
local globalRequested = false
local subs = {} -- channel login -> true once its sub emotes were asked for
local lookups, looking, lookedUp = {}, 0, {} -- emote ids waiting for their channel
local failed = {} -- what could not be downloaded -> status
local sevenSets = {} -- 7TV emote set id -> channel name, followed live
local socket, socketOpen = nil, false

local ok, json = pcall(require, "chatterino.json")
if not ok then
    json = nil
end

-- the value if it is a table, else an empty one (JSON null is not a table)
local function tbl(value)
    return type(value) == "table" and value or {}
end

local function str(value)
    return type(value) == "string" and value or nil
end

local function emote(name, kind, urls, size)
    local shown = name:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }) -- "<3" is an emote
    return { name = name, tooltip = shown .. "<br>" .. kind, urls = urls, size = size }
end

local function sevenTv(list, kind)
    local found = {}
    for _, active in ipairs(tbl(list)) do
        local data = tbl(tbl(active).data)
        local host = tbl(data.host)
        local name, base = str(tbl(active).name), str(host.url)
        if name and base then
            local urls, width, size = {}, nil, nil
            for _, file in ipairs(tbl(host.files)) do
                file = tbl(file)
                if file.format == "WEBP" and str(file.name) and tonumber(file.width) and #urls < 3 then
                    width = width or file.width
                    size = size or { math.floor(file.width), math.floor(tonumber(file.height) or file.width) }
                    urls[#urls + 1] = { "https:" .. base .. "/" .. file.name, width / file.width }
                end
            end
            if #urls > 0 then
                found[name] = emote(name, kind, urls, size)
            end
        end
    end
    return found
end

local function betterTtv(found, list, kind)
    for _, item in ipairs(tbl(list)) do
        local id, name = str(tbl(item).id), str(tbl(item).code)
        if id and name then
            local base = "https://cdn.betterttv.net/emote/" .. id .. "/"
            found[name] = emote(name, kind,
                { { base .. "1x.webp", 1 }, { base .. "2x.webp", 0.5 }, { base .. "3x.webp", 0.25 } },
                { 28, 28 })
        end
    end
    return found
end

local function frankerFaceZ(found, set, kind)
    for _, item in ipairs(tbl(tbl(set).emoticons)) do
        item = tbl(item)
        local name = str(item.name)
        local sources = type(item.animated) == "table" and item.animated or tbl(item.urls)
        local urls = {}
        for _, part in ipairs({ { "1", 1 }, { "2", 0.5 }, { "4", 0.25 } }) do
            local url = str(sources[part[1]])
            if url then
                urls[#urls + 1] = { (url:gsub("^//", "https://")), part[2] }
            end
        end
        if name and #urls > 0 then
            local size = { math.floor(tonumber(item.width) or 28), math.floor(tonumber(item.height) or 28) }
            found[name] = emote(name, kind, urls, size)
        end
    end
    return found
end

-- adds a list from api.ivr.fi to target, keeping what is already there
local function ivrEmotes(target, list, kind, from)
    for _, item in ipairs(tbl(list)) do
        local id, name = str(tbl(item).id), str(tbl(item).code)
        if id and name and id:find("^[%w_]+$") and not target[name] then
            local base = "https://static-cdn.jtvnw.net/emoticons/v2/" .. id .. "/default/dark/"
            target[name] = emote(name, kind,
                { { base .. "1.0", 1 }, { base .. "2.0", 0.5 }, { base .. "3.0", 0.25 } }, { 28, 28 })
            target[name].from = from
        end
    end
end

-- label names the download in /debug status, done runs after success or failure
local function fetch(url, label, use, done)
    local function finish()
        if done then
            done()
        end
    end
    local fine, err = pcall(function()
        local request = c2.HTTPRequest.create(c2.HTTPMethod.Get, url)
        request:on_success(function(res)
            local good, why = pcall(function()
                use(tbl(json.parse(res:data())))
                M.version = M.version + 1
            end)
            if label then
                failed[label] = not good and "unreadable" or nil
            end
            if not good then
                c2.log(c2.LogLevel.Warning, "could not read emote list", url, tostring(why))
            end
            finish()
        end)
        request:on_error(function(res)
            local fine2, status = pcall(function()
                return res:status()
            end)
            status = fine2 and status or nil
            -- a channel without this service answers 404, which is no failure
            if label and status ~= 404 then
                failed[label] = status and ("status " .. status) or "no answer"
            end
            finish()
        end)
        request:execute()
    end)
    if not fine then
        c2.log(c2.LogLevel.Warning, "could not load emotes:", tostring(err))
        finish()
    end
end

-- subscriber and bit emotes of a channel work in every chat
local function subEmotes(root, login)
    for _, product in ipairs(tbl(root.subProducts)) do
        ivrEmotes(twitch, tbl(product).emotes, "Twitch emote of " .. login, login)
    end
    ivrEmotes(twitch, root.bitEmotes, "Twitch emote of " .. login, login)
end

local function loadSubs(login)
    if subs[login] then
        return
    end
    subs[login] = true
    fetch("https://api.ivr.fi/v2/twitch/emotes/channel/" .. login, "sub emotes of " .. login, function(root)
        subEmotes(root, login)
    end)
end

-- Asks which channel a posted Twitch emote is from and loads all of that
-- channel's sub emotes. Only used for emotes from unencrypted messages.
local function lookUpNext()
    while looking < LOOKUPS and #lookups > 0 do
        local id = table.remove(lookups, 1)
        looking = looking + 1
        fetch("https://api.ivr.fi/v2/twitch/emotes/" .. id .. "?id=true", nil, function(root)
            local login = str(root.channelLogin)
            if login and login:find("^[%w_]+$") and (root.emoteType == "SUBSCRIPTIONS" or root.emoteType == "BITS") then
                loadSubs(login)
            end
        end, function()
            looking = looking - 1
            lookUpNext()
        end)
    end
end

-- 7TV tells about added, removed and renamed emotes of the followed sets
local function subscribe(setId)
    if socket and socketOpen then
        socket:send_text(json.stringify({ op = 35, d = { type = "emote_set.update", condition = { object_id = setId } } }))
    end
end

local function applyUpdate(text)
    local message = tbl(json.parse(text))
    local data = tbl(message.d)
    if message.op ~= 0 or data.type ~= "emote_set.update" then
        return
    end
    local body = tbl(data.body)
    local name = sevenSets[body.id]
    local sets = name and channels[name]
    if not sets then
        return
    end
    local function change(list, remove, add)
        for _, entry in ipairs(tbl(list)) do
            entry = tbl(entry)
            if entry.key == "emotes" then
                local old = remove and str(tbl(entry.old_value).name)
                if old then
                    sets.seventv[old] = nil
                end
                if add then
                    for emoteName, found in pairs(sevenTv({ entry.value }, "Channel 7TV emote")) do
                        sets.seventv[emoteName] = found
                    end
                end
            end
        end
    end
    change(body.pulled, true, false)
    change(body.updated, true, true)
    change(body.pushed, false, true)
    M.version = M.version + 1
end

local function connect()
    if socket or not c2.WebSocket or not next(sevenSets) then
        return
    end
    local fine, err = pcall(function()
        socket = c2.WebSocket.new(EVENTS, {
            on_open = function()
                socketOpen = true
                for setId in pairs(sevenSets) do
                    subscribe(setId)
                end
            end,
            on_text = function(text)
                local good, why = pcall(applyUpdate, text)
                if not good then
                    c2.log(c2.LogLevel.Warning, "7TV update failed:", tostring(why))
                end
            end,
            on_close = function()
                socket, socketOpen = nil, false
                c2.later(connect, 30000)
            end,
        })
    end)
    if not fine then
        c2.log(c2.LogLevel.Warning, "no live 7TV updates:", tostring(err))
    end
end

local function follow(setId, name)
    if not setId or sevenSets[setId] == name then
        return
    end
    sevenSets[setId] = name
    if socket then
        subscribe(setId)
    else
        connect()
    end
end

local function loadGlobal()
    globalRequested = true
    fetch("https://api.ivr.fi/v2/twitch/emotes/sets?set_id=0", "Twitch global emotes", function(root)
        ivrEmotes(twitch, tbl(root[1]).emoteList, "Twitch emote")
    end)
    fetch("https://7tv.io/v3/emote-sets/global", "7TV global emotes", function(root)
        global.seventv = sevenTv(root.emotes, "Global 7TV emote")
    end)
    fetch("https://api.betterttv.net/3/cached/emotes/global", "BTTV global emotes", function(root)
        global.bttv = betterTtv({}, root, "Global BetterTTV emote")
    end)
    fetch("https://api.frankerfacez.com/v1/set/global", "FFZ global emotes", function(root)
        local found = {}
        for _, id in ipairs(tbl(root.default_sets)) do
            frankerFaceZ(found, tbl(root.sets)[tostring(math.floor(id))], "Global FFZ emote")
        end
        global.ffz = found
    end)
end

local function loadChannel(name, id)
    local sets = { ffz = {}, bttv = {}, seventv = {}, follower = {} }
    channels[name] = sets
    subs[name] = true
    fetch("https://api.ivr.fi/v2/twitch/emotes/channel/" .. name, "sub emotes of " .. name, function(root)
        subEmotes(root, name)
        -- follower emotes only work in their own channel
        for _, group in ipairs(tbl(root.localEmotes)) do
            ivrEmotes(sets.follower, tbl(group).emotes, "Follower emote")
        end
    end)
    fetch("https://7tv.io/v3/users/twitch/" .. id, "7TV emotes of " .. name, function(root)
        sets.seventv = sevenTv(tbl(root.emote_set).emotes, "Channel 7TV emote")
        follow(str(tbl(root.emote_set).id), name)
    end)
    fetch("https://api.betterttv.net/3/cached/users/twitch/" .. id, "BTTV emotes of " .. name, function(root)
        local found = betterTtv({}, root.channelEmotes, "Channel BetterTTV emote")
        sets.bttv = betterTtv(found, root.sharedEmotes, "Shared BetterTTV emote")
    end)
    fetch("https://api.frankerfacez.com/v1/room/id/" .. id, "FFZ emotes of " .. name, function(root)
        local found = {}
        for _, set in pairs(tbl(root.sets)) do
            frankerFaceZ(found, set, "Channel FFZ emote")
        end
        sets.ffz = found
    end)
end

-- the streamers added with /emote-channel
function M.listChannels()
    local names = {}
    for name in (storage.read(LIST_FILE) or ""):gmatch("[^\r\n]+") do
        names[#names + 1] = name
    end
    return names
end

function M.addChannel(login)
    local names = M.listChannels()
    for _, name in ipairs(names) do
        if name == login then
            return true
        end
    end
    names[#names + 1] = login
    if not storage.write(LIST_FILE, names) then
        return false
    end
    if json and c2.HTTPRequest then
        subs[login] = nil -- ask again, in case it failed before
        loadSubs(login)
    end
    return true
end

-- returns whether it was on the list; emotes already loaded stay until restart
function M.removeChannel(login)
    local names, found = {}, false
    for _, name in ipairs(M.listChannels()) do
        if name == login then
            found = true
        else
            names[#names + 1] = name
        end
    end
    if found then
        storage.write(LIST_FILE, names)
    end
    return found
end

local listLoaded = false

-- downloads what is still missing for this channel
function M.load(channel)
    if not json or not c2.HTTPRequest then
        return
    end
    if not globalRequested then
        loadGlobal()
    end
    if not listLoaded then
        listLoaded = true
        for _, login in ipairs(M.listChannels()) do
            loadSubs(login)
        end
    end
    local name = channel:get_name()
    if not channels[name] then
        local id = channel:get_twitch_id()
        if id and id ~= "" then -- not known right after starting
            loadChannel(name, id)
        end
    end
end

function M.reload()
    channels, globalRequested = {}, false
    subs, lookedUp, failed, listLoaded = {}, {}, {}, false
end

-- Chatterino's own emote elements from the chat: only those show the picture on
-- hover, and plugins can only copy them, not make them.
local originals = {} -- provider and emote id -> element

local function identity(url)
    local id = url:match("/emoticons/v2/([%w_]+)/")
    if id then
        return "twitch:" .. id
    end
    local host, other = url:match("//cdn%.(%w+)%.%w+/emote/([%w_]+)")
    return host and (host .. ":" .. other)
end

local function keep(element, data)
    local first = str(tbl(tbl(data.emote).images)["1x"])
    local key = first and identity(first)
    if key and not originals[key] then
        originals[key] = element
        M.version = M.version + 1
    end
end

-- the element to copy for this emote, or nil if it was not seen in chat
function M.original(found)
    local source = found.urls and found.urls[1]
    local key = source and identity(source[1])
    return key and originals[key]
end

local function learnOne(data)
    data = tbl(data)
    local name, images = str(data.name), tbl(data.images)
    local first = str(images["1x"])
    if not name or not first or twitch[name] or not first:find("^https://static%-cdn%.jtvnw%.net/") then
        return
    end
    local urls = {}
    for _, part in ipairs({ { "1x", 1 }, { "2x", 0.5 }, { "3x", 0.25 } }) do
        if str(images[part[1]]) then
            urls[#urls + 1] = { images[part[1]], part[2] }
        end
    end
    twitch[name] = emote(name, "Twitch emote", urls, { 28, 28 })
    M.version = M.version + 1
    local id = first:match("/emoticons/v2/([%w_]+)/")
    if id and not lookedUp[id] and c2.HTTPRequest then
        lookedUp[id] = true
        lookups[#lookups + 1] = id
        lookUpNext()
    end
end

local seen = {} -- channel and tooltip -> true once that emote was read

-- remembers the Twitch emotes in a message
function M.learn(msg)
    if not json or not c2.MessageElementFlag or not msg.elements then
        return
    end
    local emoteFlags = c2.MessageElementFlag.EmoteImage
    local elements = msg:elements()
    for index = 1, #elements do
        local element = elements[index]
        if element.flags & emoteFlags ~= 0 and element.type:find("emote") then
            -- the tooltip names the emote; reading it is far cheaper than to_json.
            -- Stacked emotes have none and are read every time
            local tooltip = element.tooltip
            local key = tooltip and tooltip ~= "" and (tostring(msg.channel_name) .. "\n" .. tooltip)
            if key and seen[key] then
                goto continue
            end
            local fine, data = pcall(function()
                return json.parse(element:to_json())
            end)
            if fine then
                if key then
                    seen[key] = true
                end
                if element.type == "emote" then
                    keep(element, tbl(data))
                end
                learnOne(tbl(data).emote)
                for _, layer in ipairs(tbl(tbl(data).emotes)) do
                    learnOne(tbl(layer).emote)
                end
            end
        end
        ::continue::
    end
end

-- the emote this word stands for in that channel, or nil
function M.find(channelName, word)
    if twitch[word] then
        return twitch[word]
    end
    local own = channels[channelName]
    if own and own.follower[word] then
        return own.follower[word]
    end
    for _, sets in ipairs({ own or {}, global }) do
        for _, provider in ipairs(PROVIDERS) do
            local found = sets[provider] and sets[provider][word]
            if found then
                return found
            end
        end
    end
    return nil
end

-- the emote as a message element, or nil if it cannot be shown
function M.element(found)
    if found.images == nil then
        local fine, images = pcall(function()
            local list = {}
            for i = 1, 3 do
                local source = found.urls[i]
                if source then
                    local size = found.size and { math.floor(found.size[1] / source[2]), math.floor(found.size[2] / source[2]) }
                    list[i] = c2.Image.from_url(source[1], source[2], size)
                else
                    list[i] = list[i - 1]
                end
            end
            return c2.ImageSet.new(list[1], list[2], list[3])
        end)
        found.images = fine and images or false
    end
    if not found.images then
        return nil
    end
    return {
        type = "scaling-image",
        images = found.images,
        flags = c2.MessageElementFlag.EmoteImage,
        tooltip = found.tooltip, -- Chatterino ignores it if a link is set too
    }
end

-- what could not be downloaded, for /debug status
function M.failures()
    local list = {}
    for label, status in pairs(failed) do
        list[#list + 1] = label .. " (" .. status .. ")"
    end
    table.sort(list)
    return list
end

function M.counts()
    local counts = { twitch = 0, ffz = 0, bttv = 0, seventv = 0 }
    for _ in pairs(twitch) do
        counts.twitch = counts.twitch + 1
    end
    local all = { global }
    for _, sets in pairs(channels) do
        all[#all + 1] = sets
    end
    for _, sets in pairs(channels) do
        for _ in pairs(sets.follower) do
            counts.twitch = counts.twitch + 1
        end
    end
    for _, sets in ipairs(all) do
        for _, provider in ipairs(PROVIDERS) do
            for _ in pairs(sets[provider]) do
                counts[provider] = counts[provider] + 1
            end
        end
    end
    return counts
end

return M
