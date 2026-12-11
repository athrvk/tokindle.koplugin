-- Tiny test harness for plain luajit (no busted).
-- Run from the repository root:  luajit spec/run.lua [file_spec.lua ...]

package.path = "./tokindle.koplugin/?.lua;./spec/?.lua;" .. package.path

local results = { passed = 0, failed = 0, failures = {} }
local current = {}

local function fmt(v)
    if type(v) == "string" then
        return string.format("%q", v)
    end
    return tostring(v)
end

local T = {}

function T.describe(name, fn)
    current[#current + 1] = name
    fn()
    current[#current] = nil
end

function T.it(name, fn)
    local full = table.concat(current, " > ") .. " > " .. name
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        results.passed = results.passed + 1
    else
        results.failed = results.failed + 1
        results.failures[#results.failures + 1] = full .. "\n    " .. tostring(err)
    end
end

function T.eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "",
            fmt(expected), fmt(actual)), 2)
    end
end

function T.ok(v, msg)
    if not v then
        error("expected truthy" .. (msg and (": " .. msg) or ""), 2)
    end
end

function T.no(v, msg)
    if v then
        error("expected falsy, got " .. fmt(v) .. (msg and (": " .. msg) or ""), 2)
    end
end

function T.near(actual, expected, tol, msg)
    if type(actual) ~= "number" or math.abs(actual - expected) > tol then
        error(string.format("%sexpected %s +/- %s, got %s", msg and (msg .. ": ") or "",
            fmt(expected), fmt(tol), fmt(actual)), 2)
    end
end

function T.errors(fn, pattern)
    local ok, err = pcall(fn)
    if ok then
        error("expected an error", 2)
    end
    if pattern and not tostring(err):find(pattern) then
        error("error " .. fmt(tostring(err)) .. " does not match " .. fmt(pattern), 2)
    end
end

-- Exposed as a global so spec files stay short.
_G.T = T

local files = { ... }
if #files == 0 then
    local p = io.popen("ls spec/*_spec.lua 2>/dev/null")
    for line in p:lines() do
        files[#files + 1] = line
    end
    p:close()
end

for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    if not chunk then
        results.failed = results.failed + 1
        results.failures[#results.failures + 1] = f .. ": load error: " .. tostring(err)
    else
        current = { f:match("([^/]+)%.lua$") or f }
        local ok, rerr = xpcall(chunk, debug.traceback)
        if not ok then
            results.failed = results.failed + 1
            results.failures[#results.failures + 1] = f .. ": " .. tostring(rerr)
        end
    end
end

for _, msg in ipairs(results.failures) do
    io.write("FAIL ", msg, "\n\n")
end
io.write(string.format("%d passed, %d failed, %d files\n",
    results.passed, results.failed, #files))
os.exit(results.failed == 0 and 0 or 1)
