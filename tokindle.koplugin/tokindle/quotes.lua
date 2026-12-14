-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
What the plugin says when books arrive: a line from a famous book in which
a book arrives. Pure Lua.

Rules for a new line:
- it must say by itself that something has arrived for the reader (a book,
  a parcel, a present), because while reading it is all the notice says;
- word for word from the original, out of copyright, checked against the
  Project Gutenberg text. A start in mid-sentence is capitalised, with no
  "…": the dots read as if the screen had cut the line;
- at most MAX_CHARS characters: the notice over a page is a single line.
]]

local M = {}

M.MAX_CHARS = 52

-- one book arrived
M.ONE = {
    { "Here's a book for you", "Vanity Fair" },
    { "I have brought you a book for evening solace", "Jane Eyre" },
    { "I've brought thee a present.", "The Secret Garden" },
    { "I have only brought you a little parcel", "Jane Eyre" },
}

-- several did
M.MANY = {
    { "A man came to the door and left several parcels.", "A Little Princess" },
    { "Look at your presents.", "The Railway Children" },
    { "Papa has sent me some more books, Sara", "A Little Princess" },
    { "I got a box of books yesterday", "Anna Karenina" },
}

--- A line for `count` new books, never the one in `last` (its text).
-- random(n) returns 1..n. Returns the quoted line and the book it is from.
function M.pick(count, last, random)
    local list = count == 1 and M.ONE or M.MANY
    local fresh = {}
    for _, q in ipairs(list) do
        if q[1] ~= last then
            fresh[#fresh + 1] = q
        end
    end
    local q = fresh[random(#fresh)]
    return "“" .. q[1] .. "”", q[2], q[1]
end

return M
