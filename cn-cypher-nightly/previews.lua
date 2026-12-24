-- Link details for decrypted messages. The text and picture address come from
-- the service Chatterino uses; the text becomes the link's tooltip and the
-- picture is what the preview symbol shows. Links in decrypted messages are sent to that service.
local M = {}

local RESOLVER = "https://braize.pajlada.com/chatterino/link_resolver/"
local PARALLEL = 5

M.version = 0 -- goes up whenever a new preview arrived
M.failure = nil -- why the last preview did not arrive, for /debug status

local known = {} -- url -> preview text, or false while waiting or if there is none
local thumbnails = {} -- url -> address of its picture
local queue, running = {}, 0
local RETRIES, RETRY_MS = 3, 60000
local tries = {} -- url -> how often it failed

local ok, json = pcall(require, "chatterino.json")

local function encode(url)
    -- "/" and ":" too: the service answers 404 if they are left as they are
    return (url:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function decode(text)
    return (text:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local pump

-- asks again later, each time after a longer wait
local function failed(url, why)
    M.failure = why .. " for " .. url
    tries[url] = (tries[url] or 0) + 1
    if tries[url] <= RETRIES then
        c2.later(function()
            queue[#queue + 1] = url
            pump()
        end, RETRY_MS * tries[url])
    end
end

local function request(url)
    local function done()
        running = running - 1
        pump()
    end
    local fine = pcall(function()
        local req = c2.HTTPRequest.create(c2.HTTPMethod.Get, RESOLVER .. encode(url))
        req:on_success(function(res)
            local read = pcall(function()
                local root = json.parse(res:data())
                if root.status == 200 and type(root.tooltip) == "string" then
                    known[url] = decode(root.tooltip)
                    local picture = root.thumbnail
                    if type(picture) == "string" and picture:find("^https?://") then
                        thumbnails[url] = picture
                    end
                    M.version = M.version + 1
                    M.failure = nil
                else
                    failed(url, "no info")
                end
            end)
            if not read then
                failed(url, "unreadable answer")
            end
            done()
        end)
        req:on_error(function(res)
            local got, status = pcall(function()
                return res:status()
            end)
            failed(url, got and status and ("status " .. status) or "no answer")
            done()
        end)
        req:execute()
    end)
    if not fine then
        running = running - 1
    end
end

pump = function()
    while running < PARALLEL and #queue > 0 do
        running = running + 1
        request(table.remove(queue, 1))
    end
end

-- the address of the picture of a link whose preview is here, or nil
function M.thumbnail(url)
    return thumbnails[url]
end

-- the preview of this link if it is here, else nil (and it is asked for)
function M.get(url)
    if known[url] == nil and ok and c2.HTTPRequest then
        known[url] = false
        queue[#queue + 1] = url
        pump()
    end
    return known[url] or nil
end

return M
