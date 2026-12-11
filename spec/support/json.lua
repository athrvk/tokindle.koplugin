-- Small JSON codec for the tests only. It mimics the parts of KOReader's
-- rapidjson binding the plugin relies on: a `null` sentinel, `array()` and
-- `object()` markers (metatable field __jsontype), and arrays decoded with the
-- array marker.

local M = {}

M.null = setmetatable({}, { __tostring = function() return "null" end })

function M.array(t)
    t = t or {}
    local mt = getmetatable(t) or {}
    mt.__jsontype = "array"
    return setmetatable(t, mt)
end

function M.object(t)
    t = t or {}
    local mt = getmetatable(t) or {}
    mt.__jsontype = "object"
    return setmetatable(t, mt)
end

function M.is_array(t)
    local mt = getmetatable(t)
    if mt and mt.__jsontype then
        return mt.__jsontype == "array"
    end
    return #t > 0
end

---------------------------------------------------------------- decode

local function decode_error(s, i, msg)
    error(string.format("json decode error at %d: %s", i, msg), 0)
end

local function skip_ws(s, i)
    local _, e = s:find("^[ \t\r\n]*", i)
    return e + 1
end

local decode_value

local function utf8_encode(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    else
        return string.char(0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
end

local ESC = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function decode_string(s, i)
    -- s:sub(i, i) == '"'
    local out = {}
    i = i + 1
    while true do
        local c = s:sub(i, i)
        if c == "" then
            decode_error(s, i, "unterminated string")
        elseif c == '"' then
            return table.concat(out), i + 1
        elseif c == "\\" then
            local e = s:sub(i + 1, i + 1)
            if e == "u" then
                local hex = s:sub(i + 2, i + 5)
                local cp = tonumber(hex, 16)
                if not cp then decode_error(s, i, "bad \\u escape") end
                i = i + 6
                if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i, i + 1) == "\\u" then
                    local lo = tonumber(s:sub(i + 2, i + 5), 16)
                    if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                        i = i + 6
                    end
                end
                out[#out + 1] = utf8_encode(cp)
            elseif ESC[e] then
                out[#out + 1] = ESC[e]
                i = i + 2
            else
                decode_error(s, i, "bad escape")
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
end

decode_value = function(s, i)
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == "{" then
        local obj = M.object({})
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "}" then return obj, i + 1 end
        while true do
            i = skip_ws(s, i)
            if s:sub(i, i) ~= '"' then decode_error(s, i, "expected key") end
            local k
            k, i = decode_string(s, i)
            i = skip_ws(s, i)
            if s:sub(i, i) ~= ":" then decode_error(s, i, "expected ':'") end
            local v
            v, i = decode_value(s, i + 1)
            obj[k] = v
            i = skip_ws(s, i)
            local d = s:sub(i, i)
            if d == "}" then return obj, i + 1 end
            if d ~= "," then decode_error(s, i, "expected ',' or '}'") end
            i = i + 1
        end
    elseif c == "[" then
        local arr = M.array({})
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "]" then return arr, i + 1 end
        while true do
            local v
            v, i = decode_value(s, i)
            arr[#arr + 1] = v
            i = skip_ws(s, i)
            local d = s:sub(i, i)
            if d == "]" then return arr, i + 1 end
            if d ~= "," then decode_error(s, i, "expected ',' or ']'") end
            i = i + 1
        end
    elseif c == '"' then
        return decode_string(s, i)
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return M.null, i + 4
    else
        local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
        if not num or num == "" then decode_error(s, i, "unexpected character") end
        return tonumber(num), i + #num
    end
end

--- Returns value, or nil and an error message (like rapidjson.decode).
function M.decode(s)
    if type(s) ~= "string" then
        return nil, "not a string"
    end
    local ok, v, i = pcall(decode_value, s, 1)
    if not ok then
        return nil, v
    end
    i = skip_ws(s, i)
    if i <= #s then
        return nil, "trailing data"
    end
    return v
end

---------------------------------------------------------------- encode

local function encode_string(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' end
        if c == "\\" then return "\\\\" end
        if c == "\n" then return "\\n" end
        if c == "\r" then return "\\r" end
        if c == "\t" then return "\\t" end
        return string.format("\\u%04x", c:byte())
    end) .. '"'
end

local encode_value

encode_value = function(v)
    if v == M.null or v == nil then
        return "null"
    end
    local t = type(v)
    if t == "boolean" then
        return tostring(v)
    elseif t == "number" then
        if v == math.floor(v) and math.abs(v) < 1e15 then
            return string.format("%d", v)
        end
        return string.format("%.14g", v)
    elseif t == "string" then
        return encode_string(v)
    elseif t == "table" then
        if M.is_array(v) then
            local out = {}
            for i = 1, #v do
                out[i] = encode_value(v[i])
            end
            return "[" .. table.concat(out, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do
            if type(k) == "string" then keys[#keys + 1] = k end
        end
        table.sort(keys)
        local out = {}
        for _, k in ipairs(keys) do
            out[#out + 1] = encode_string(k) .. ":" .. encode_value(v[k])
        end
        return "{" .. table.concat(out, ",") .. "}"
    end
    error("cannot encode " .. t)
end

--- Returns the JSON text, or nil and an error message (like rapidjson.encode).
function M.encode(v, _opts)
    local ok, r = pcall(encode_value, v)
    if not ok then
        return nil, r
    end
    return r
end

return M
