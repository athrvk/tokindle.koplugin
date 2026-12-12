local T = _G.T
local quotes = require("tokindle/quotes")

local function chars(s)
    return #s:gsub("[\128-\191]", "")
end

T.describe("quotes: a line from a book when books arrive", function()
    T.it("every line fits one row over a page, names its book, and appears once", function()
        local seen = {}
        for _, list in ipairs({ quotes.ONE, quotes.MANY }) do
            T.ok(#list >= 5)
            for _, q in ipairs(list) do
                T.ok(chars(q[1]) <= quotes.MAX_CHARS, q[1])
                T.ok(q[2] and q[2] ~= "", q[1])
                T.no(q[1]:find("\n", 1, true))
                T.no(seen[q[1]], q[1])
                seen[q[1]] = true
            end
        end
    end)

    T.it("one book or several, and never the same line twice in a row", function()
        for _, case in ipairs({ { 1, quotes.ONE }, { 2, quotes.MANY }, { 9, quotes.MANY } }) do
            local known, last = {}, nil
            for _, q in ipairs(case[2]) do known[q[1]] = q[2] end
            for i = 1, 60 do
                local line, source, text = quotes.pick(case[1], last, function(n) return i % n + 1 end)
                T.eq(source, known[text])
                T.eq(line, "“" .. text .. "”")
                T.ok(text ~= last)
                last = text
            end
        end
    end)
end)
