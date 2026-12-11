-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Builds the file name for a delivered book: "Author - Title.ext".

Pure Lua, no KOReader dependencies. The rules are shared with the toKindle
server and the Calibre plugin through spec/filename_cases.json (spec section 7).

Rules, applied in this order. A "character" is one Unicode code point.
 1. Invalid UTF-8 bytes are dropped.
 2. Tab, LF, VT, FF and CR become a space. Every other control character
    (U+0000-U+001F, U+007F-U+009F) is removed.
 3. The characters \ / : * ? " < > | are removed.
 4. Runs of spaces become one space.
 5. Each part (authors, title) on its own: runs of two or more dots become one
    dot, then leading and trailing dots and spaces are stripped.
 6. Authors: a list is joined with " & " (each author cleaned first, empty ones
    skipped). The non-empty parts are joined as "Authors - Title".
 7. The whole name, extension included, is capped at 120 characters. The cut
    is made in the base, never in the extension. Trailing dots and spaces
    left by the cut are stripped.
 8. An empty base becomes "Book".
 9. The extension comes from an allowlist of formats, never from the server's
    string as is. An unknown format is refused.
]]

local M = {}

M.MAX_CHARS = 120

-- format (lowercase, as the server reports it) -> extension written to disk
M.EXTENSIONS = {
    epub = "epub",
    pdf = "pdf",
    azw3 = "azw3",
    azw = "azw",
    mobi = "mobi",
    fb2 = "fb2",
    ["fb2.zip"] = "fb2.zip",
    fbz = "fb2.zip",
    djvu = "djvu",
    djv = "djvu",
    cbz = "cbz",
    cbr = "cbr",
}

--- Splits a string into a list of valid UTF-8 characters (each one a string).
-- Invalid bytes are dropped.
function M.chars(s)
    local out = {}
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        local len
        if c < 0x80 then
            len = 1
        elseif c >= 0xC2 and c <= 0xDF then
            len = 2
        elseif c >= 0xE0 and c <= 0xEF then
            len = 3
        elseif c >= 0xF0 and c <= 0xF4 then
            len = 4
        else
            len = nil
        end
        local ok = len ~= nil and i + len - 1 <= n
        if ok and len > 1 then
            for k = i + 1, i + len - 1 do
                local cc = s:byte(k)
                if cc < 0x80 or cc > 0xBF then
                    ok = false
                    break
                end
            end
            if ok then
                local c2 = s:byte(i + 1)
                -- reject overlongs, surrogates and code points past U+10FFFF
                if (c == 0xE0 and c2 < 0xA0) or (c == 0xED and c2 > 0x9F)
                    or (c == 0xF0 and c2 < 0x90) or (c == 0xF4 and c2 > 0x8F) then
                    ok = false
                end
            end
        end
        if ok then
            out[#out + 1] = s:sub(i, i + len - 1)
            i = i + len
        else
            i = i + 1
        end
    end
    return out
end

local FORBIDDEN = {
    ["\\"] = true, ["/"] = true, [":"] = true, ["*"] = true, ["?"] = true,
    ['"'] = true, ["<"] = true, [">"] = true, ["|"] = true,
}

local WHITESPACE_CONTROLS = {
    ["\t"] = true, ["\n"] = true, ["\v"] = true, ["\f"] = true, ["\r"] = true,
}

local function is_control(ch)
    if #ch == 1 then
        local b = ch:byte(1)
        return b < 0x20 or b == 0x7F
    end
    if #ch == 2 then
        -- U+0080-U+009F are encoded as C2 80 - C2 9F
        local b1, b2 = ch:byte(1, 2)
        return b1 == 0xC2 and b2 >= 0x80 and b2 <= 0x9F
    end
    return false
end

--- Steps 1-4 on one string.
local function clean_chars(s)
    local out = {}
    for _, ch in ipairs(M.chars(s)) do
        if WHITESPACE_CONTROLS[ch] then
            out[#out + 1] = " "
        elseif is_control(ch) or FORBIDDEN[ch] then -- luacheck: ignore 542
            -- removed
        else
            out[#out + 1] = ch
        end
    end
    local r = table.concat(out)
    r = r:gsub(" +", " ")
    return r
end

local function strip_edges(s)
    s = s:gsub("^[%. ]+", "")
    s = s:gsub("[%. ]+$", "")
    return s
end

--- Step 5 on one part.
local function clean_part(s)
    if type(s) ~= "string" then
        return ""
    end
    s = clean_chars(s)
    s = s:gsub("%.%.+", ".")
    return strip_edges(s)
end

local function authors_part(authors)
    if type(authors) == "string" then
        return clean_part(authors)
    end
    if type(authors) ~= "table" then
        return ""
    end
    local list = {}
    for _, a in ipairs(authors) do
        local c = clean_part(a)
        if c ~= "" then
            list[#list + 1] = c
        end
    end
    return table.concat(list, " & ")
end

--- Returns the extension for a server format string, or nil.
function M.extension(format)
    if type(format) ~= "string" then
        return nil
    end
    local f = format:lower():gsub("^%.", "")
    return M.EXTENSIONS[f]
end

--- Number of characters (code points) in a valid UTF-8 string.
function M.length(s)
    return #M.chars(s)
end

local function truncate_chars(s, max)
    local cs = M.chars(s)
    if #cs <= max then
        return s
    end
    return table.concat(cs, "", 1, math.max(max, 0))
end

--- Builds the shared-rule file name. Returns name, base, ext; or nil, err.
function M.build(title, authors, format)
    local ext = M.extension(format)
    if not ext then
        return nil, "unsupported_format"
    end
    local parts = {}
    local a = authors_part(authors)
    if a ~= "" then
        parts[#parts + 1] = a
    end
    local t = clean_part(title)
    if t ~= "" then
        parts[#parts + 1] = t
    end
    local base = table.concat(parts, " - ")
    local max_base = M.MAX_CHARS - (M.length(ext) + 1)
    base = truncate_chars(base, max_base)
    base = strip_edges(base)
    if base == "" then
        base = "Book"
    end
    return base .. "." .. ext, base, ext
end

--- Device-only guard, not part of the shared rules: keeps the UTF-8 byte
-- length of base .. "." .. ext at or under max_bytes, so that " (NN)" and
-- ".part" suffixes still fit in a 255-byte file name on ext4/f2fs.
function M.fit_bytes(base, ext, max_bytes)
    local tail = #ext + 1
    if #base + tail <= max_bytes then
        return base
    end
    local cs = M.chars(base)
    local out, used = {}, 0
    for _, ch in ipairs(cs) do
        if used + #ch + tail > max_bytes then
            break
        end
        out[#out + 1] = ch
        used = used + #ch
    end
    local r = strip_edges(table.concat(out))
    if r == "" then
        r = "Book"
    end
    return r
end

M.DEVICE_MAX_BYTES = 200

--- Name used on the device: the shared rules plus the byte guard.
-- Returns base, ext; or nil, err.
function M.for_device(title, authors, format)
    local name, base, ext = M.build(title, authors, format)
    if not name then
        return nil, base
    end
    return M.fit_bytes(base, ext, M.DEVICE_MAX_BYTES), ext
end

--- "base (n).ext"
function M.numbered(base, ext, n)
    if not n or n < 2 then
        return base .. "." .. ext
    end
    return string.format("%s (%d).%s", base, n, ext)
end

return M
