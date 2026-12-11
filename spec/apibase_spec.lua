local T = _G.T
local apibase = require("tokindle/apibase")

T.describe("normalize", function()
    local good = {
        ["https://api.tokindle.in"] = "https://api.tokindle.in",
        ["https://api.tokindle.in/"] = "https://api.tokindle.in",
        ["HTTPS://API.Tokindle.IN"] = "https://api.tokindle.in",
        ["https://api2.tokindle.in:8443/base/"] = "https://api2.tokindle.in:8443/base",
    }
    for input, want in pairs(good) do
        T.it("accepts " .. input, function()
            T.eq(apibase.normalize(input), want)
        end)
    end
    local bad = {
        "http://api.tokindle.in",
        "ftp://x.y",
        "https://",
        "https://user:pw@api.tokindle.in",
        "https://api.tokindle.in?x=1",
        "https://api.tokindle.in/#frag",
        "https://api tokindle.in",
        "https://localhost",
        "https://api..tokindle.in",
        "https://api.tokindle.in:99999",
        "javascript:alert(1)",
        "",
    }
    for _, input in ipairs(bad) do
        T.it("rejects " .. input, function()
            T.eq(apibase.normalize(input), nil)
        end)
    end
    T.it("rejects non-strings", function()
        T.eq(apibase.normalize(nil), nil)
        T.eq(apibase.normalize(42), nil)
    end)
end)

T.describe("consider and adopt", function()
    T.it("defaults to api.tokindle.in", function()
        T.eq(apibase.current({}), "https://api.tokindle.in")
    end)
    T.it("ignores the address already in use", function()
        T.eq(apibase.consider({}, "https://api.tokindle.in/"), nil)
    end)
    T.it("returns a new valid address for testing", function()
        T.eq(apibase.consider({}, "https://new.tokindle.in"), "https://new.tokindle.in")
    end)
    T.it("never offers an http address", function()
        T.eq(apibase.consider({}, "http://new.tokindle.in"), nil)
    end)
    T.it("adopt keeps the old address as fallback", function()
        local st = {}
        apibase.adopt(st, "https://new.tokindle.in")
        T.eq(apibase.current(st), "https://new.tokindle.in")
        T.eq(st.api_base_prev, "https://api.tokindle.in")
        T.eq(st.api_base_fail, 0)
    end)
end)

T.describe("revert after three failures in a row", function()
    T.it("reverts on the third failure", function()
        local st = {}
        apibase.adopt(st, "https://new.tokindle.in")
        T.eq(apibase.record(st, "fail"), nil)
        T.eq(apibase.record(st, "fail"), nil)
        T.eq(apibase.record(st, "fail"), "reverted")
        T.eq(apibase.current(st), "https://api.tokindle.in")
        T.eq(st.api_base_prev, "https://new.tokindle.in", "the failed address stays as fallback")
    end)
    T.it("the swap works both ways (I4)", function()
        local st = {}
        apibase.adopt(st, "https://new.tokindle.in")
        for _ = 1, 3 do apibase.record(st, "fail") end
        T.eq(apibase.current(st), "https://api.tokindle.in")
        T.eq(apibase.record(st, "fail"), nil)
        T.eq(apibase.record(st, "fail"), nil)
        T.eq(apibase.record(st, "fail"), "reverted")
        T.eq(apibase.current(st), "https://new.tokindle.in")
        T.eq(st.api_base_prev, "https://api.tokindle.in")
    end)
    T.it("a success resets the count", function()
        local st = {}
        apibase.adopt(st, "https://new.tokindle.in")
        apibase.record(st, "fail")
        apibase.record(st, "fail")
        apibase.record(st, "ok")
        T.eq(apibase.record(st, "fail"), nil)
        T.eq(apibase.current(st), "https://new.tokindle.in")
    end)
    T.it("does nothing without a fallback", function()
        local st = {}
        for _ = 1, 5 do apibase.record(st, "fail") end
        T.eq(apibase.current(st), "https://api.tokindle.in")
    end)
    T.it("4xx kinds never count as address failures", function()
        for _, k in ipairs({ "revoked", "paused", "rate_limited", "not_found", "client_error", "ok", "empty" }) do
            T.eq(apibase.outcome_for(k), "ok", k)
        end
        T.eq(apibase.outcome_for("transient"), "fail")
        T.eq(apibase.outcome_for("tls"), "fail")
        T.eq(apibase.outcome_for("offline"), "ignore")
    end)
    T.it("offline is ignored", function()
        local st = {}
        apibase.adopt(st, "https://new.tokindle.in")
        for _ = 1, 5 do apibase.record(st, apibase.outcome_for("offline")) end
        T.eq(apibase.current(st), "https://new.tokindle.in")
    end)
end)
