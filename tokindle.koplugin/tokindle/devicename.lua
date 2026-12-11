-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
The name and model the plugin sends when it pairs (shown on the website's
Devices page and in the "a new e-reader was connected" email).

name:  the name the user gave the device, when the device has one (Kindle:
       "Sam's Kindle"); otherwise the readable model.
model: a readable model ("Kindle Paperwhite 5", "Kobo Clara BW"), never the
       internal code when we know better.

Pure Lua: the KOReader Device object and the Kindle name reader are passed
in, so the specs need no device.
]]

local M = {}

-- KOReader's Kobo codenames (frontend/device/kobo/device.lua). Kobo has no
-- name the user sets, so the model is all we can show.
M.KOBO = {
    Kobo_trilogy_A = "Kobo Touch",
    Kobo_trilogy_B = "Kobo Touch",
    Kobo_trilogy_C = "Kobo Touch",
    Kobo_pixie = "Kobo Mini",
    Kobo_daylight = "Kobo Aura One",
    Kobo_dahlia = "Kobo Aura H2O",
    Kobo_dragon = "Kobo Aura HD",
    Kobo_kraken = "Kobo Glo",
    Kobo_phoenix = "Kobo Aura",
    Kobo_snow = "Kobo Aura H2O Edition 2",
    Kobo_snow_r2 = "Kobo Aura H2O Edition 2",
    Kobo_star = "Kobo Aura Edition 2",
    Kobo_star_r2 = "Kobo Aura Edition 2",
    Kobo_alyssum = "Kobo Glo HD",
    Kobo_pika = "Kobo Touch 2.0",
    Kobo_nova = "Kobo Clara HD",
    Kobo_frost = "Kobo Forma",
    Kobo_storm = "Kobo Libra H2O",
    Kobo_luna = "Kobo Nia",
    Kobo_europa = "Kobo Elipsa",
    Kobo_cadmus = "Kobo Sage",
    Kobo_io = "Kobo Libra 2",
    Kobo_goldfinch = "Kobo Clara 2E",
    Kobo_condor = "Kobo Elipsa 2E",
    Kobo_monza = "Kobo Libra Colour",
    Kobo_spaBW = "Kobo Clara BW",
    Kobo_spaColour = "Kobo Clara Colour",
}

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("[%c]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

--- "KindlePaperWhite5" -> "Kindle Paperwhite 5"; "KindleScribeColorSoft" ->
--- "Kindle Scribe Colorsoft". Spaces go before each capital or number run.
function M.kindleModel(code)
    local s = code:gsub("PaperWhite", "Paperwhite"):gsub("ColorSoft", "Colorsoft")
        :gsub("DXG$", "DX")
    s = s:gsub("(%l)(%u)", "%1 %2"):gsub("(%a)(%d)", "%1 %2"):gsub("(%d)(%u)", "%1 %2")
    return s
end

--- A readable model for KOReader's Device.
function M.model(Device)
    local code = trim(tostring(Device and Device.model or ""))
    if M.KOBO[code] then
        return M.KOBO[code]
    end
    if code:match("^Kindle") then
        return M.kindleModel(code)
    end
    if Device and type(Device.getDeviceModel) == "function" then
        -- PocketBook asks its own system ("PB628" or a full name).
        local ok, m = pcall(Device.getDeviceModel, Device)
        m = ok and trim(m) or ""
        if m ~= "" then
            return (m:gsub("^PB(%d)", "PocketBook %1"))
        end
    end
    if code:match("^PB%d") then
        return (code:gsub("^PB", "PocketBook "))
    end
    if code == "" then
        return "KOReader"
    end
    return code
end

--- The Kindle's own name, or "" when it has none or it cannot be read.
--- Reads com.lab126.amazonRegistrationService GetDeviceName (read-only),
--- opening lipc the way KOReader does: libopenlipclua's open_no_name()
--- first, else liblipclua's init(name).
local function openLipc(require_fn)
    local ok, lipc = pcall(require_fn, "libopenlipclua")
    if ok and type(lipc) == "table" and type(lipc.open_no_name) == "function" then
        local okh, handle = pcall(lipc.open_no_name)
        if okh and handle then
            return handle
        end
    end
    ok, lipc = pcall(require_fn, "liblipclua")
    if ok and type(lipc) == "table" and type(lipc.init) == "function" then
        local okh, handle = pcall(lipc.init, "com.github.koreader.tokindle")
        if okh and handle then
            return handle
        end
    end
    return nil
end

function M.kindleName(require_fn)
    local handle = openLipc(require_fn or require)
    if not handle then
        return ""
    end
    local okv, name = pcall(function()
        return handle:get_string_property("com.lab126.amazonRegistrationService", "GetDeviceName")
    end)
    pcall(function() handle:close() end)
    return okv and trim(name) or ""
end

--- { name = ..., model = ... } for pairing. opts.kindleName overrides the
--- Kindle name reader (for the specs).
function M.identify(Device, opts)
    opts = opts or {}
    local model = M.model(Device)
    local name = ""
    local isKindle = false
    if Device and type(Device.isKindle) == "function" then
        local ok, k = pcall(Device.isKindle, Device)
        isKindle = ok and k == true
    end
    if isKindle then
        name = trim((opts.kindleName or M.kindleName)())
    end
    if name == "" then
        name = model
    end
    return { name = name, model = model }
end

return M
