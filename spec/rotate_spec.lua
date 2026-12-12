local T = _G.T
local rotate = require("tokindle/rotate")

T.describe("rotate", function()
    T.it("token: the new one first; tokens lists what to revoke, in that order", function()
        T.eq(rotate.token({}), nil)
        T.eq(rotate.token({ token = "a" }), "a")
        T.eq(rotate.token({ token = "a", token_next = "b" }), "b")
        T.eq(table.concat(rotate.tokens({ token = "a" }), ","), "a")
        T.eq(table.concat(rotate.tokens({ token = "a", token_next = "b" }), ","), "b,a")
    end)

    T.it("due: once a day; a clock that jumped back does not block it", function()
        T.ok(rotate.due({}, 1000))
        T.no(rotate.due({ rotate_asked = 1000 }, 1000))
        T.no(rotate.due({ rotate_asked = 1000 }, 1000 + 86399))
        T.ok(rotate.due({ rotate_asked = 1000 }, 1000 + 86400))
        T.ok(rotate.due({ rotate_asked = 5000000 }, 1000))
    end)

    T.it("store: only an answer for the token still in use", function()
        local ok = { kind = "ok", token = "b" }
        local st = { token = "a" }
        T.ok(rotate.store(st, ok, "a"))
        T.eq(st.token, "a")
        T.eq(st.token_next, "b")
        T.no(rotate.store(st, { kind = "ok", token = "c" }, "a"), "a filled slot is not overwritten")
        T.eq(st.token_next, "b")
        for i, case in ipairs({
            { {}, ok }, -- unpaired meanwhile
            { { token = "z" }, ok }, -- paired again meanwhile
            { { token = "a" }, { kind = "ok" } }, -- not due
            { { token = "a" }, { kind = "not_found" } },
            { { token = "a" }, { status = "aborted" } },
        }) do
            T.no(rotate.store(case[1], case[2], "a"), i)
            T.eq(case[1].token_next, nil, i)
        end
    end)

    local function settle(res, used)
        local st = { token = "a", token_next = "b" }
        rotate.settle(st, res, used)
        return st.token .. " " .. tostring(st.token_next)
    end

    T.it("settle: a 2xx makes the new token the token", function()
        T.eq(settle({ status = "ok", list_kind = "ok" }, "b"), "b nil")
        T.eq(settle({ status = "ok", list_kind = "empty" }, "b"), "b nil")
        T.eq(settle({ status = "transient", list_kind = "ok" }, "b"), "b nil", "the list answered")
        T.eq(settle({ status = "aborted", delivered = { { id = "1" } } }, "b"), "b nil", "journal")
    end)

    T.it("settle: invalid_token drops the new token", function()
        local res = { status = "unauthorized", list_kind = "unauthorized", token_refused = true }
        T.eq(settle(res, "b"), "a nil")
        T.eq(res.status, "next_refused")
    end)

    T.it("settle: token_revoked drops the new token too; the old one decides whether this is unpaired", function()
        -- a token_next left over from an older pairing must not unpair this one
        local res = { status = "revoked", list_kind = "revoked" }
        T.eq(settle(res, "b"), "a nil")
        T.eq(res.status, "next_refused")
    end)

    T.it("settle: a refusal counts more than books left in the journal", function()
        local res = { status = "unauthorized", list_kind = "unauthorized", token_refused = true,
            delivered = { { id = "1" } } }
        T.eq(settle(res, "b"), "a nil")
    end)

    T.it("settle: any other answer, or none, changes nothing", function()
        for _, res in ipairs({ {}, { status = "aborted", delivered = {} }, { status = "offline" },
            { status = "unauthorized", list_kind = "unauthorized" },
            { status = "rate_limited", list_kind = "rate_limited" },
            { status = "transient", list_kind = "transient" }, { status = "tls", list_kind = "tls" },
            { status = "paused", list_kind = "paused" } }) do
            local before = res.status
            T.eq(settle(res, "b"), "a b", before)
            T.eq(res.status, before)
        end
    end)

    T.it("settle: a check that used the old token says nothing about the new one", function()
        T.eq(settle({ status = "ok", list_kind = "ok" }, "a"), "a b")
        local res = { status = "unauthorized", token_refused = true }
        T.eq(settle(res, "a"), "a b")
        T.eq(res.status, "unauthorized", "the usual failure")
    end)
end)
