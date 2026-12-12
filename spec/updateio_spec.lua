-- updateio.lua (the KOReader adapters of the self-update) on the real disk,
-- with stand-ins for LuaFileSystem (shell), ffi/archiver and ffi/sha2.
local T = _G.T
local H = require("support/helpers")
local update = require("tokindle/update")
local updateio = require("tokindle/updateio")

local function mkdirs(...)
    for _, p in ipairs({ ... }) do
        assert(H.sh("mkdir -p " .. H.q(p)))
    end
end

local function plugin_tree(dir, version)
    mkdirs(dir .. "/tokindle")
    H.write(dir .. "/main.lua", "-- main " .. version .. "\nreturn {}\n")
    H.write(dir .. "/_meta.lua", 'return {\n    version = "' .. version .. '",\n}\n')
    H.write(dir .. "/tokindle/api.lua", "return {}\n")
end

local function zip_entries(version, over)
    local e = {
        { path = "tokindle.koplugin/_meta.lua", data = 'local _ = 1\nreturn {\n    version = "' .. version .. '",\n}\n' },
        { path = "tokindle.koplugin/main.lua", data = "-- main " .. version .. "\nreturn {}\n" },
        { path = "tokindle.koplugin/tokindle/api.lua", data = "return { v = '" .. version .. "' }\n" },
        { path = "tokindle.koplugin/cacert.pem", data = "pem" },
        { path = "tokindle.koplugin/LICENSE", data = "agpl" },
    }
    for k, v in pairs(over or {}) do e[k] = v end
    return e
end

T.describe("updateio.fs", function()
    T.it("writes, reads, lists and tells kinds on the real disk", function()
        local dir = H.tmpdir()
        local fs = updateio.fs(H.shell_lfs())
        T.ok(fs.mkdir(dir .. "/a"))
        T.no(fs.mkdir(dir .. "/a"), "exists")
        T.ok(fs.write(dir .. "/a/f.txt", "hello"))
        T.eq(fs.read(dir .. "/a/f.txt"), "hello")
        T.eq(fs.kind(dir .. "/a"), "directory")
        T.eq(fs.kind(dir .. "/a/f.txt"), "file")
        T.eq(fs.kind(dir .. "/nope"), nil)
        T.ok(fs.is_dir(dir .. "/a"))
        T.no(fs.is_dir(dir .. "/a/f.txt"))
        T.eq(table.concat(fs.list(dir .. "/a"), ","), "f.txt")
        T.eq(#fs.list(dir .. "/missing"), 0)
        T.no(fs.write(dir .. "/missing/f", "x"), "no folder")
        H.rmdir(dir)
    end)
    T.it("fsyncs each file it writes", function()
        local dir = H.tmpdir()
        local n = 0
        local fs = updateio.fs(H.shell_lfs(), { fsync = function() n = n + 1 end })
        fs.write(dir .. "/x", "1")
        T.eq(n, 1)
        H.rmdir(dir)
    end)
    T.it("remove_tree removes a link to a folder without following it", function()
        local dir = H.tmpdir()
        local fs = updateio.fs(H.shell_lfs())
        mkdirs(dir .. "/keep", dir .. "/gone/sub")
        H.write(dir .. "/keep/precious", "x")
        H.write(dir .. "/gone/sub/f", "x")
        assert(H.sh("ln -s " .. H.q(dir .. "/keep") .. " " .. H.q(dir .. "/gone/link")))
        T.eq(fs.kind(dir .. "/gone/link"), "link")
        T.ok(update.remove_tree(fs, dir .. "/gone"))
        T.no(fs.exists(dir .. "/gone"))
        T.eq(H.read(dir .. "/keep/precious"), "x")
        H.rmdir(dir)
    end)
    T.it("sync through the FFI", function()
        local sync = updateio.sync_fn(require("ffi"))
        T.eq(type(sync), "function")
        sync()
        T.eq(updateio.sync_fn(nil), nil)
    end)
end)

T.describe("updateio.archive", function()
    T.it("lists entries with numeric sizes and reads files", function()
        local dir = H.tmpdir()
        H.write(dir .. "/z.zip", H.fake_zip(zip_entries("0.2.0")))
        local a = updateio.archive(H.fake_archiver())
        local r = assert(a.open(dir .. "/z.zip"))
        local list = assert(r.entries())
        T.eq(#list, 5)
        T.eq(type(list[1].size), "number")
        T.eq(r.read("tokindle.koplugin/cacert.pem"), "pem")
        local none, err = r.read("tokindle.koplugin/missing")
        T.eq(none, nil)
        T.ok(err)
        r.close()
        H.rmdir(dir)
    end)
    T.it("reports a file it cannot open", function()
        local dir = H.tmpdir()
        H.write(dir .. "/z.zip", "not a zip")
        local r, err = updateio.archive(H.fake_archiver()).open(dir .. "/z.zip")
        T.eq(r, nil)
        T.ok(err:find("archive"), err)
        H.rmdir(dir)
    end)
end)

T.describe("updateio.compile", function()
    T.it("compiles without running", function()
        local dir = H.tmpdir()
        H.write(dir .. "/ok.lua", "error('must not run')")
        H.write(dir .. "/bad.lua", "return {")
        T.ok(updateio.compile(dir .. "/ok.lua"))
        T.no(updateio.compile(dir .. "/bad.lua"))
        H.rmdir(dir)
    end)
end)

--- The install child end to end on the real disk: child_deps + run_child.
T.describe("install child (updateio + update.run_child)", function()
    local URL = "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip"
    local function release_json(zip)
        return H.json.encode({
            tag_name = "v0.2.0", draft = false, prerelease = false,
            assets = { { name = "tokindle.koplugin-0.2.0.zip", size = #zip, browser_download_url = URL,
                digest = "sha256:" .. H.fakehash(zip) } },
        })
    end
    local function transport_for(routes, calls)
        return function(req)
            calls[#calls + 1] = req.url
            local r = routes[req.url]
            if not r then return 404, {} end
            local sink = req.sink_for(r.code, r.headers or {})
            local body = r.body or ""
            for i = 1, #body, 100 do
                local ok, err = sink(body:sub(i, i + 99))
                if not ok then return nil, err end
            end
            sink(nil)
            return r.code, r.headers or {}
        end
    end
    local function setup(entries, opts)
        opts = opts or {}
        local dir = H.tmpdir()
        local plugins, settings = dir .. "/plugins", dir .. "/settings"
        mkdirs(plugins, settings)
        plugin_tree(plugins .. "/tokindle.koplugin", "0.1.1")
        local zip = H.fake_zip(entries)
        local calls = {}
        local deps = updateio.child_deps({
            transport = transport_for({
                [update.API_URL] = { code = 200, body = release_json(zip) },
                [URL] = { code = 302, headers = { location = "https://release-assets.githubusercontent.com/a?sig=1" } },
                ["https://release-assets.githubusercontent.com/a?sig=1"] = { code = 200, body = zip },
            }, calls),
            json = H.json,
            current = "0.1.1",
            sha2 = H.fake_sha2,
            require_archiver = opts.require_archiver or function() return H.fake_archiver() end,
            lfs = H.shell_lfs(),
            ffi = require("ffi"),
            alive = function() return true end,
            heartbeat = function() end,
        })
        local snap = {
            what = "install",
            release = { version = "0.2.0", tag = "v0.2.0", url = URL, size = #zip, sha256 = H.fakehash(zip) },
            live = plugins .. "//tokindle.koplugin/", -- as KOReader's loader may spell it
            zip_path = settings .. "/tokindle_update.zip",
            lock_path = settings .. "/tokindle_update.lock",
        }
        return deps, snap, dir, calls
    end

    T.it("installs through GitHub's redirect and leaves nothing behind", function()
        local deps, snap, dir, calls = setup(zip_entries("0.2.0"))
        local r = update.run_child(snap, deps)
        T.eq(r.status, "ok", r.error)
        local live = dir .. "/plugins/tokindle.koplugin"
        T.eq(H.read(live .. "/tokindle/api.lua"), "return { v = '0.2.0' }\n")
        T.eq(H.read(live .. "/LICENSE"), "agpl")
        T.no(H.exists(dir .. "/plugins/tokindle.koplugin.update-new/main.lua"))
        T.no(H.sh("test -e " .. H.q(dir .. "/plugins/tokindle.koplugin.update-new")))
        T.no(H.sh("test -e " .. H.q(dir .. "/plugins/tokindle.koplugin.update-old")))
        T.no(H.exists(snap.zip_path), "zip deleted")
        T.no(H.exists(snap.lock_path), "lock released")
        T.eq(#calls, 3, "re-check, download, redirect")
        H.rmdir(dir)
    end)
    T.it("a .lua that does not compile keeps the old version", function()
        local e = zip_entries("0.2.0")
        e[3] = { path = "tokindle.koplugin/tokindle/api.lua", data = "return {" }
        local deps, snap, dir = setup(e)
        local r = update.run_child(snap, deps)
        T.eq(r.kind, "verify")
        T.eq(H.read(dir .. "/plugins/tokindle.koplugin/main.lua"), "-- main 0.1.1\nreturn {}\n")
        T.no(H.sh("test -e " .. H.q(dir .. "/plugins/tokindle.koplugin.update-new")))
        H.rmdir(dir)
    end)
    T.it("without ffi/archiver: a clean failure, nothing downloaded", function()
        local deps, snap, dir, calls = setup(zip_entries("0.2.0"),
            { require_archiver = function() error("module 'ffi/archiver' not found") end })
        local r = update.run_child(snap, deps)
        T.eq(r.kind, "unzip")
        T.eq(#calls, 0)
        H.rmdir(dir)
    end)
    T.it("after a child killed between the renames, after_failure puts the old version back", function()
        local dir = H.tmpdir()
        local plugins = dir .. "/plugins"
        plugin_tree(plugins .. "/tokindle.koplugin.update-old", "0.1.1")
        plugin_tree(plugins .. "/tokindle.koplugin.update-new", "0.2.0")
        local fs = updateio.fs(H.shell_lfs())
        T.eq(update.after_failure(fs, plugins .. "/tokindle.koplugin", "0.2.0", "0.1.1"), "kept")
        T.eq(H.read(plugins .. "/tokindle.koplugin/main.lua"), "-- main 0.1.1\nreturn {}\n")
        T.no(H.sh("test -e " .. H.q(plugins .. "/tokindle.koplugin.update-new")))
        H.rmdir(dir)
    end)
end)
