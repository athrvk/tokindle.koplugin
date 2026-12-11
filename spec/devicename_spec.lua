local T = _G.T
local D = require("tokindle/devicename")

local function kindle(model)
    return { model = model, isKindle = function() return true end }
end

T.describe("devicename", function()
    T.it("uses the Kindle's own name, with a readable model", function()
        local r = D.identify(kindle("KindlePaperWhite5"), { kindleName = function() return "Sam's Kindle" end })
        T.eq(r.name, "Sam's Kindle")
        T.eq(r.model, "Kindle Paperwhite 5")
    end)

    T.it("falls back to the model when the Kindle has no name or reading fails", function()
        T.eq(D.identify(kindle("KindleOasis3"), { kindleName = function() return "" end }).name, "Kindle Oasis 3")
        T.eq(D.identify(kindle("KindleOasis3"), { kindleName = function() return "  \n " end }).name, "Kindle Oasis 3")
    end)

    T.it("turns Kindle codes into readable models", function()
        T.eq(D.kindleModel("KindleScribeColorSoft"), "Kindle Scribe Colorsoft")
        T.eq(D.kindleModel("KindlePaperWhite5SE"), "Kindle Paperwhite 5 SE")
        T.eq(D.kindleModel("KindleBasic2"), "Kindle Basic 2")
        T.eq(D.kindleModel("KindleDXG"), "Kindle DX")
        T.eq(D.kindleModel("Kindle"), "Kindle")
    end)

    T.it("names Kobos by model and never asks them for a Kindle name", function()
        local asked = false
        local r = D.identify({ model = "Kobo_spaBW", isKindle = function() return false end },
            { kindleName = function() asked = true; return "x" end })
        T.eq(r.name, "Kobo Clara BW")
        T.eq(r.model, "Kobo Clara BW")
        T.eq(asked, false)
    end)

    T.it("asks PocketBook for its model, and survives that failing", function()
        local pb = { model = "PB628", getDeviceModel = function() return "PB628" end }
        T.eq(D.model(pb), "PocketBook 628")
        T.eq(D.model({ model = "PB628", getDeviceModel = function() error("no inkview") end }), "PocketBook 628")
        T.eq(D.model({ model = "PocketBook", getDeviceModel = function() return "PocketBook Verse Pro" end }),
            "PocketBook Verse Pro")
    end)

    T.it("keeps unknown codes and has a last resort", function()
        T.eq(D.model({ model = "Kobo_future" }), "Kobo_future")
        T.eq(D.model({}), "KOReader")
        T.eq(D.identify(nil).name, "KOReader")
    end)

    T.it("reads the Kindle name through liblipclua, and closes the handle", function()
        local closed = false
        local fake = {
            open_no_name = function()
                return {
                    get_string_property = function(_, svc, prop)
                        T.eq(svc, "com.lab126.amazonRegistrationService")
                        T.eq(prop, "GetDeviceName")
                        return "Sam's Kindle\n"
                    end,
                    close = function() closed = true end,
                }
            end,
        }
        T.eq(D.kindleName(function(lib)
            if lib == "libopenlipclua" then return fake end
            error("not this one")
        end), "Sam's Kindle")
        T.eq(closed, true)
        T.eq(D.kindleName(function() error("no lipc") end), "")
        -- No libopenlipclua: liblipclua's init(name) is used instead.
        local inited
        T.eq(D.kindleName(function(lib)
            if lib == "liblipclua" then
                return { init = function(n) inited = n; return fake.open_no_name() end }
            end
            error("missing")
        end), "Sam's Kindle")
        T.eq(inited, "com.github.koreader.tokindle")
        T.eq(D.kindleName(function()
            return { open_no_name = function() return { get_string_property = function() error("x") end, close = function() end } end }
        end), "")
    end)
end)
