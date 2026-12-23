-- Random passwords for /pw-generate.
local crypto = require("crypto")

local M = {}

local LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
-- no ":", which Chatterino could turn into an emoji when typed
local SYMBOLS = "!#$%&*+-=?@_"
M.DEFAULT_LENGTH, M.MIN_LENGTH, M.MAX_LENGTH = 20, 8, 64
local counter = 0

-- Plugins have no secure random generator, so this hashes together everything
-- that is hard to guess. It only shows the password, /pw sets it.
-- "salt" is anything else hard to guess, "length" and "symbols" what was asked for
function M.generate(salt, length, symbols)
    local letters = symbols and LETTERS .. SYMBOLS or LETTERS
    local even = 256 - 256 % #letters -- bytes above this would favour some letters
    local chosen = {}
    while #chosen < length do
        counter = counter + 1
        local bytes = crypto.blake2b256(string.pack("<i8i8i8", counter, math.random(0), math.random(0))
            .. tostring({}) .. salt)
        for i = 1, #bytes do
            local byte = bytes:byte(i)
            if byte < even and #chosen < length then
                local at = byte % #letters + 1
                chosen[#chosen + 1] = letters:sub(at, at)
            end
        end
    end
    return table.concat(chosen)
end

return M
