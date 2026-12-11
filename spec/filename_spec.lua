local T = _G.T
local H = require("support/helpers")
local filename = require("tokindle/filename")

T.describe("shared cases (spec/filename_cases.json)", function()
    local text = assert(H.read("spec/filename_cases.json"), "cases file missing")
    local doc = assert(H.json.decode(text))
    T.it("has cases", function()
        T.ok(#doc.cases >= 20)
    end)
    for _, c in ipairs(doc.cases) do
        T.it(c.name, function()
            local title = c.title ~= H.json.null and c.title or nil
            local authors = c.authors ~= H.json.null and c.authors or nil
            local format = c.format ~= H.json.null and c.format or nil
            local got = filename.build(title, authors, format)
            local want = c.expected ~= H.json.null and c.expected or nil
            T.eq(got, want)
            if got then
                T.ok(filename.length(got) <= 120, "at most 120 characters")
            end
        end)
    end
end)

T.describe("chars", function()
    T.it("drops invalid UTF-8", function()
        T.eq(table.concat(filename.chars("a\255b\192\175c")), "abc")
    end)
    T.it("drops a truncated sequence at the end", function()
        T.eq(table.concat(filename.chars("ab\208")), "ab")
    end)
    T.it("drops surrogates encoded in UTF-8", function()
        T.eq(table.concat(filename.chars("x\237\160\128y")), "xy")
    end)
    T.it("keeps 2, 3 and 4 byte characters", function()
        local s = "\208\182\226\130\172\240\159\147\154"
        T.eq(#filename.chars(s), 3)
    end)
    T.it("invalid bytes in a title are dropped before the rules", function()
        T.eq(filename.build("Bad\255Title", {}, "epub"), "BadTitle.epub")
    end)
end)

T.describe("fit_bytes (device guard)", function()
    T.it("leaves short names alone", function()
        T.eq(filename.fit_bytes("Short", "epub", 200), "Short")
    end)
    T.it("cuts Cyrillic at a character boundary", function()
        local base = string.rep("\208\182", 115) -- 230 bytes
        local r = filename.fit_bytes(base, "epub", 200)
        T.ok(#r + 5 <= 200)
        T.eq(#r % 2, 0, "whole 2-byte characters only")
        T.eq(#filename.chars(r) * 2, #r)
    end)
    T.it("for_device keeps CJK names within 200 bytes", function()
        local base, ext = filename.for_device(string.rep("\230\188\162", 119), {}, "epub")
        T.eq(ext, "epub")
        T.ok(#base + 1 + #ext <= 200)
    end)
    T.it("for_device refuses unknown formats", function()
        local base, err = filename.for_device("x", {}, "exe")
        T.eq(base, nil)
        T.eq(err, "unsupported_format")
    end)
end)

T.describe("numbered", function()
    T.it("plain for 1", function()
        T.eq(filename.numbered("A - B", "epub", 1), "A - B.epub")
    end)
    T.it("suffix before a two-part extension", function()
        T.eq(filename.numbered("A", "fb2.zip", 2), "A (2).fb2.zip")
    end)
end)
