-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
What the plugin says when books arrive: a line from a famous book in which
a book arrives. Pure Lua.

Rules for a new line:
- it must mean "a book (or several) is here" by itself, because while
  reading it is all the notice says;
- word for word from the original, out of copyright, checked against the
  Project Gutenberg text ("…" marks a start in mid-sentence);
- at most MAX_CHARS characters: the notice over a page is a single line.
]]

local M = {}

M.MAX_CHARS = 52

-- one book arrived
M.ONE = {
    { "I have brought you a book for evening solace", "Jane Eyre" },
    { "Look, Lucius, here's the book I sought for so", "Julius Caesar" },
    { "I won't allow myself to open that new book", "Anne of Green Gables" },
    { "I thought you might like a bit more print", "The Mill on the Floss" },
    { "Then she opened her new book and began to read.", "Little Women" },
    { "…the yellow book that Lord Henry had sent him", "The Picture of Dorian Gray" },
    { "…here's a book for you", "Vanity Fair" },
}

-- several did
M.MANY = {
    { "Papa has sent me some more books, Sara", "A Little Princess" },
    { "I got a box of books yesterday", "Anna Karenina" },
    { "Come and take choice of all my library", "Titus Andronicus" },
    { "Knowing I loved my books, he furnish'd me", "The Tempest" },
    { "I should be quarrelling with all my new books", "Middlemarch" },
    { "Each vacation he brought home a new book or two", "The Mill on the Floss" },
    { "…came out, a glorious host, to keep me company", "David Copperfield" },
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
