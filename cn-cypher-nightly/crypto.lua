-- AES-128-CBC + BLAKE2b in plain Lua 5.4, compatible with Bajerino.
local M = {}

---------------------------------------------------------------- BLAKE2b-256
local IV = {
    0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
    0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
}
local SIGMA = {
    { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 },
    { 15, 11, 5, 9, 10, 16, 14, 7, 2, 13, 1, 3, 12, 8, 6, 4 },
    { 12, 9, 13, 1, 6, 3, 16, 14, 11, 15, 4, 7, 8, 2, 10, 5 },
    { 8, 10, 4, 2, 14, 13, 12, 15, 3, 7, 6, 11, 5, 1, 16, 9 },
    { 10, 1, 6, 8, 3, 5, 11, 16, 15, 2, 12, 13, 7, 9, 4, 14 },
    { 3, 13, 7, 11, 1, 12, 9, 4, 5, 14, 8, 6, 16, 15, 2, 10 },
    { 13, 6, 2, 16, 15, 14, 5, 11, 1, 8, 7, 4, 10, 3, 9, 12 },
    { 14, 12, 8, 15, 13, 2, 4, 10, 6, 1, 16, 5, 9, 7, 3, 11 },
    { 7, 16, 15, 10, 12, 4, 1, 9, 13, 3, 14, 8, 2, 5, 11, 6 },
    { 11, 3, 9, 5, 8, 7, 2, 6, 16, 12, 10, 15, 4, 13, 14, 1 },
}

local function rotr(x, n)
    return (x >> n) | (x << (64 - n))
end

function M.blake2b256(data)
    local h = { table.unpack(IV) }
    h[1] = h[1] ~ 0x01010020 -- 32 byte digest, no key
    local total, pos = #data, 1
    repeat
        local block = data:sub(pos, pos + 127)
        pos = pos + 128
        local last = pos > total
        local count = last and total or pos - 1
        block = block .. string.rep("\0", 128 - #block)
        local m = { string.unpack("<i8i8i8i8i8i8i8i8i8i8i8i8i8i8i8i8", block) }
        local v = {}
        for i = 1, 8 do
            v[i], v[i + 8] = h[i], IV[i]
        end
        v[13] = v[13] ~ count
        if last then
            v[15] = ~v[15]
        end
        local function G(a, b, c, d, x, y)
            v[a] = v[a] + v[b] + x
            v[d] = rotr(v[d] ~ v[a], 32)
            v[c] = v[c] + v[d]
            v[b] = rotr(v[b] ~ v[c], 24)
            v[a] = v[a] + v[b] + y
            v[d] = rotr(v[d] ~ v[a], 16)
            v[c] = v[c] + v[d]
            v[b] = rotr(v[b] ~ v[c], 63)
        end
        for r = 0, 11 do
            local s = SIGMA[r % 10 + 1]
            G(1, 5, 9, 13, m[s[1]], m[s[2]])
            G(2, 6, 10, 14, m[s[3]], m[s[4]])
            G(3, 7, 11, 15, m[s[5]], m[s[6]])
            G(4, 8, 12, 16, m[s[7]], m[s[8]])
            G(1, 6, 11, 16, m[s[9]], m[s[10]])
            G(2, 7, 12, 13, m[s[11]], m[s[12]])
            G(3, 8, 9, 14, m[s[13]], m[s[14]])
            G(4, 5, 10, 15, m[s[15]], m[s[16]])
        end
        for i = 1, 8 do
            h[i] = h[i] ~ v[i] ~ v[i + 8]
        end
    until last
    return string.pack("<i8i8i8i8", h[1], h[2], h[3], h[4])
end

---------------------------------------------------------------- AES-128
local function xtime(a)
    a = a << 1
    if a > 255 then
        a = a ~ 0x11b
    end
    return a
end

local function mul(a, b)
    local r = 0
    while b > 0 do
        if b & 1 == 1 then
            r = r ~ a
        end
        a, b = xtime(a), b >> 1
    end
    return r
end

-- build the S-box from its definition (inverse in GF(2^8) + affine map)
local SBOX, INVSBOX = {}, {}
do
    local exp, log = {}, {}
    local x = 1
    for i = 0, 254 do
        exp[i], log[x] = x, i
        x = x ~ xtime(x) -- multiply by 3
    end
    for i = 0, 255 do
        local inv = i == 0 and 0 or exp[(255 - log[i]) % 255]
        local s = inv
        for n = 1, 4 do
            s = s ~ (((inv << n) | (inv >> (8 - n))) & 255)
        end
        s = s ~ 0x63
        SBOX[i], INVSBOX[s] = s, i
    end
end

local MUL = {}
for _, n in ipairs({ 1, 2, 3, 9, 11, 13, 14 }) do
    MUL[n] = {}
    for i = 0, 255 do
        MUL[n][i] = mul(i, n)
    end
end

local function expandKey(key)
    local w = { key:byte(1, 16) }
    local rcon = 1
    for i = 17, 176, 4 do
        local a, b, c, d = w[i - 4], w[i - 3], w[i - 2], w[i - 1]
        if (i - 1) % 16 == 0 then
            a, b, c, d = SBOX[b] ~ rcon, SBOX[c], SBOX[d], SBOX[a]
            rcon = xtime(rcon)
        end
        w[i], w[i + 1] = w[i - 16] ~ a, w[i - 15] ~ b
        w[i + 2], w[i + 3] = w[i - 14] ~ c, w[i - 13] ~ d
    end
    return w
end

local function addRoundKey(s, w, round)
    for i = 1, 16 do
        s[i] = s[i] ~ w[round * 16 + i]
    end
end

-- state is column major; row r is shifted by r columns
local function shiftRows(s, box, dir)
    local t = {}
    for c = 0, 3 do
        for r = 0, 3 do
            t[c * 4 + r + 1] = box[s[((c + dir * r) % 4) * 4 + r + 1]]
        end
    end
    return t
end

local function mixColumns(s, a, b, c, d)
    local A, B, C, D = MUL[a], MUL[b], MUL[c], MUL[d]
    for i = 1, 13, 4 do
        local p, q, r, t = s[i], s[i + 1], s[i + 2], s[i + 3]
        s[i] = A[p] ~ B[q] ~ C[r] ~ D[t]
        s[i + 1] = D[p] ~ A[q] ~ B[r] ~ C[t]
        s[i + 2] = C[p] ~ D[q] ~ A[r] ~ B[t]
        s[i + 3] = B[p] ~ C[q] ~ D[r] ~ A[t]
    end
end

local function encryptBlock(s, w)
    addRoundKey(s, w, 0)
    for round = 1, 10 do
        s = shiftRows(s, SBOX, 1)
        if round < 10 then
            mixColumns(s, 2, 3, 1, 1)
        end
        addRoundKey(s, w, round)
    end
    return s
end

local function decryptBlock(s, w)
    addRoundKey(s, w, 10)
    for round = 9, 0, -1 do
        s = shiftRows(s, INVSBOX, -1)
        addRoundKey(s, w, round)
        if round > 0 then
            mixColumns(s, 14, 11, 13, 9)
        end
    end
    return s
end

---------------------------------------------------------------- CBC
function M.cbcEncrypt(plain, key, iv)
    local w = expandKey(key)
    local pad = 16 - #plain % 16
    plain = plain .. string.rep(string.char(pad), pad)
    local prev, out = { iv:byte(1, 16) }, {}
    for pos = 1, #plain, 16 do
        local s = { plain:byte(pos, pos + 15) }
        for i = 1, 16 do
            s[i] = s[i] ~ prev[i]
        end
        prev = encryptBlock(s, w)
        out[#out + 1] = string.char(table.unpack(prev))
    end
    return table.concat(out)
end

-- returns nil if the padding is wrong (usually: wrong password)
function M.cbcDecrypt(data, key, iv)
    if #data == 0 or #data % 16 ~= 0 then
        return nil
    end
    local w = expandKey(key)
    local function block(pos)
        local s = decryptBlock({ data:byte(pos, pos + 15) }, w)
        local prev = pos == 1 and { iv:byte(1, 16) } or { data:byte(pos - 16, pos - 1) }
        for i = 1, 16 do
            s[i] = s[i] ~ prev[i]
        end
        return string.char(table.unpack(s))
    end
    -- the padding is in the last block, so a wrong key is rejected right away
    local last = block(#data - 15)
    local pad = last:byte(-1)
    if pad < 1 or pad > 16 or last:sub(-pad) ~= string.rep(string.char(pad), pad) then
        return nil
    end
    local out = {}
    for pos = 1, #data - 16, 16 do
        out[#out + 1] = block(pos)
    end
    out[#out + 1] = last:sub(1, -pad - 1)
    return table.concat(out)
end

---------------------------------------------------------------- message format
-- every byte becomes one character in U+4E00..U+4EFF, IV first
function M.deriveKey(password)
    return M.blake2b256(password):sub(1, 16)
end

function M.encode(plain, key, iv)
    local data = iv .. M.cbcEncrypt(plain, key, iv)
    return (data:gsub(".", function(c)
        return utf8.char(0x4E00 + c:byte())
    end))
end

function M.decode(text, key)
    if not utf8.len(text) then
        return nil
    end
    local bytes = {}
    for _, cp in utf8.codes(text) do
        if cp < 0x4E00 or cp > 0x4EFF then
            return nil
        end
        bytes[#bytes + 1] = string.char(cp - 0x4E00)
    end
    if #bytes < 32 or #bytes % 16 ~= 0 then
        return nil
    end
    local data = table.concat(bytes)
    local plain = M.cbcDecrypt(data:sub(17), key, data:sub(1, 16))
    if plain and utf8.len(plain) then
        return plain
    end
    return nil
end

return M
