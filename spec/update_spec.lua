local T = _G.T
local H = require("support/helpers")
local update = require("tokindle/update")

local SHA = string.rep("ab", 32)

--- A release answer shaped like GitHub's releases/latest.
local function release(over)
    local r = {
        tag_name = "v0.2.0",
        draft = false,
        prerelease = false,
        assets = {
            {
                name = "tokindle.koplugin-0.2.0.zip",
                size = 1000,
                digest = "sha256:" .. SHA,
                browser_download_url = "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip",
            },
        },
    }
    for k, v in pairs(over or {}) do
        r[k] = v
    end
    return r
end

---------------------------------------------------------------- fake filesystem

--- In-memory tree. Paths are plain strings; "/" separates components.
local function fake_fs()
    local fs = { nodes = { ["/p"] = { kind = "directory" } }, fail_rename = {}, fail_write = {}, renames = {} }
    local function parent(p) return p:match("^(.*)/[^/]*$") end
    function fs.kind(p)
        local n = fs.nodes[p]
        return n and n.kind or nil
    end
    function fs.is_dir(p) return fs.kind(p) == "directory" end
    function fs.exists(p) return fs.nodes[p] ~= nil end
    function fs.list(dir)
        local out = {}
        for p in pairs(fs.nodes) do
            if parent(p) == dir then out[#out + 1] = p:sub(#dir + 2) end
        end
        table.sort(out)
        return out
    end
    function fs.mkdir(p)
        if fs.nodes[p] or not fs.is_dir(parent(p)) then return nil, "mkdir failed" end
        fs.nodes[p] = { kind = "directory" }
        return true
    end
    function fs.write(p, data)
        if fs.fail_write[p] or not fs.is_dir(parent(p)) then return nil, "write failed" end
        fs.nodes[p] = { kind = "file", data = data }
        return true
    end
    function fs.remove(p)
        if not fs.nodes[p] then return nil, "no such file" end
        if fs.is_dir(p) and #fs.list(p) > 0 then return nil, "not empty" end
        fs.nodes[p] = nil
        return true
    end
    function fs.rename(a, b)
        fs.renames[#fs.renames + 1] = a .. " -> " .. b
        if fs.fail_rename[a] then return nil, "rename failed" end
        if not fs.nodes[a] or fs.nodes[b] then return nil, "rename failed" end
        local moved = {}
        for p, n in pairs(fs.nodes) do
            if p == a or p:sub(1, #a + 1) == a .. "/" then moved[p] = n end
        end
        for p, n in pairs(moved) do
            fs.nodes[p] = nil
            fs.nodes[b .. p:sub(#a + 1)] = n
        end
        return true
    end
    function fs.read(p)
        local n = fs.nodes[p]
        return n and n.data
    end
    return fs
end

local function plugin_tree(fs, dir, version)
    fs.nodes[dir] = { kind = "directory" }
    fs.nodes[dir .. "/main.lua"] = { kind = "file", data = "main " .. version }
    fs.nodes[dir .. "/_meta.lua"] = { kind = "file", data = 'return {\n    version = "' .. version .. '",\n}' }
    fs.nodes[dir .. "/tokindle"] = { kind = "directory" }
    fs.nodes[dir .. "/tokindle/api.lua"] = { kind = "file", data = "api " .. version }
end

---------------------------------------------------------------- fake archive

--- entries: list of { path, mode, size, data }.
local function fake_archive(entries, opts)
    opts = opts or {}
    local a = { reads = {} }
    function a.open(path)
        if opts.open_fails then return nil, "not an archive" end
        a.opened = path
        return {
            entries = function()
                if opts.list_fails then return nil, "truncated" end
                local out = {}
                for _, e in ipairs(entries) do
                    out[#out + 1] = { path = e.path, mode = e.mode or "file", size = e.size or #(e.data or "") }
                end
                return out
            end,
            read = function(p)
                a.reads[#a.reads + 1] = p
                if opts.read_fails == p then return nil, "crc error" end
                for _, e in ipairs(entries) do
                    if e.path == p then return e.data end
                end
                return nil, "no such entry"
            end,
            close = function() a.closed = true end,
        }
    end
    return a
end

local function good_entries(version)
    version = version or "0.2.0"
    return {
        { path = "tokindle.koplugin/LICENSE", data = "agpl" },
        { path = "tokindle.koplugin/_meta.lua", data = 'local _ = require("gettext")\nreturn {\n    version = "' .. version .. '",\n}\n' },
        { path = "tokindle.koplugin/main.lua", data = "main new" },
        { path = "tokindle.koplugin/tokindle/api.lua", data = "api new" },
        { path = "tokindle.koplugin/cacert.pem", data = "pem" },
    }
end

---------------------------------------------------------------- versions

T.describe("versions", function()
    T.it("parses vX.Y.Z and X.Y.Z only", function()
        T.eq(update.parse_version("v1.2.3")[3], 3)
        T.eq(update.parse_version("0.1.10")[3], 10)
        T.eq(update.parse_version("v0.2.0-beta"), nil)
        T.eq(update.parse_version("0.2"), nil)
        T.eq(update.parse_version("v 0.2.0"), nil)
        T.eq(update.parse_version(""), nil)
        T.eq(update.parse_version(nil), nil)
        T.eq(update.parse_version(12), nil)
        T.eq(update.parse_version("1.2.3.4"), nil)
    end)
    T.it("compares numerically, not as text", function()
        T.ok(update.is_newer("0.1.10", "0.1.9"))
        T.ok(update.is_newer("v1.0.0", "0.9.9"))
        T.ok(update.is_newer("v0.2.0", "0.1.1"))
        T.no(update.is_newer("0.1.1", "0.1.1"), "same")
        T.no(update.is_newer("v0.1.0", "0.1.1"), "older")
        T.no(update.is_newer("v0.2.0-rc1", "0.1.1"), "pre-release tag")
        T.no(update.is_newer("junk", "0.1.1"))
        T.no(update.is_newer("0.2.0", "junk"))
    end)
end)

---------------------------------------------------------------- release answer

T.describe("parse_release", function()
    T.it("takes the pinned asset, url and digest", function()
        local rel = assert(update.parse_release(release()))
        T.eq(rel.version, "0.2.0")
        T.eq(rel.tag, "v0.2.0")
        T.eq(rel.url, "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip")
        T.eq(rel.size, 1000)
        T.eq(rel.sha256, SHA)
    end)
    T.it("lower-cases the digest", function()
        local r = release()
        r.assets[1].digest = "sha256:" .. SHA:upper()
        T.eq(update.parse_release(r).sha256, SHA)
    end)
    T.it("never offers drafts or pre-releases", function()
        T.eq(update.parse_release(release({ draft = true })), nil)
        T.eq(update.parse_release(release({ prerelease = true })), nil)
    end)
    T.it("refuses tags that are not vX.Y.Z", function()
        T.eq(update.parse_release(release({ tag_name = "0.2.0" })), nil)
        T.eq(update.parse_release(release({ tag_name = "v0.2.0-beta" })), nil)
        T.eq(update.parse_release(release({ tag_name = 5 })), nil)
    end)
    T.it("needs the asset named for the tag", function()
        local r = release()
        r.assets[1].name = "tokindle.koplugin-0.1.9.zip"
        T.eq(update.parse_release(r), nil)
        T.eq(update.parse_release(release({ assets = {} })), nil)
        T.eq(update.parse_release(release({ assets = "x" })), nil)
    end)
    T.it("picks the right asset among others", function()
        local r = release()
        table.insert(r.assets, 1, { name = "notes.txt", size = 5, digest = "sha256:" .. SHA,
            browser_download_url = "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/notes.txt" })
        T.eq(update.parse_release(r).size, 1000)
    end)
    T.it("fails closed without a usable digest", function()
        for _, d in ipairs({ false, "", "sha256:abc", "md5:" .. SHA, SHA, "sha256:" .. string.rep("z", 64) }) do
            local r = release()
            r.assets[1].digest = d or nil
            T.eq(update.parse_release(r), nil, tostring(d))
        end
    end)
    T.it("treats the codec's null as missing", function()
        local null = {}
        local r = release()
        r.assets[1].digest = null
        T.eq(update.parse_release(r, null), nil)
        T.ok(update.parse_release(release({ draft = null, prerelease = null }), null))
    end)
    T.it("refuses a size that is missing, zero or too big", function()
        for _, s in ipairs({ 0, -1, "1000", update.MAX_ZIP + 1, 10.5 }) do
            local r = release()
            r.assets[1].size = s
            T.eq(update.parse_release(r), nil, tostring(s))
        end
    end)
end)

T.describe("url allowlist", function()
    T.it("the asset url must be the pinned GitHub download address", function()
        for _, u in ipairs({
            "http://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip",
            "https://github.com/evil/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip",
            "https://github.com.evil.io/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip",
            "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/../x/tokindle.koplugin-0.2.0.zip",
            "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.1.0/tokindle.koplugin-0.2.0.zip",
        }) do
            local r = release()
            r.assets[1].browser_download_url = u
            T.eq(update.parse_release(r), nil, u)
        end
    end)
    T.it("starts with the documented prefix", function()
        T.ok(update.url_allowed("https://github.com/athrvk/tokindle.koplugin/releases/download/v1.0.0/a.zip"))
        T.no(update.url_allowed("https://github.com/athrvk/tokindle.koplugin/releases/tag/v1.0.0"))
        T.no(update.url_allowed("https://github.com/athrvk/tokindle.koplugin/releases/download/v1.0.0/a b.zip"))
        T.no(update.url_allowed(nil))
    end)
    T.it("redirects go only to GitHub hosts over https", function()
        T.ok(update.redirect_allowed("https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sp=r&sig=a%2Bb"))
        T.ok(update.redirect_allowed("https://objects.githubusercontent.com/x"))
        T.ok(update.redirect_allowed("https://github.com/athrvk/tokindle.koplugin/releases/download/v1.0.0/a.zip"))
        T.no(update.redirect_allowed("http://objects.githubusercontent.com/x"), "http")
        T.no(update.redirect_allowed("https://githubusercontent.com.evil.io/x"))
        T.no(update.redirect_allowed("https://evilgithubusercontent.com/x"))
        T.no(update.redirect_allowed("https://user:pw@objects.githubusercontent.com/x"))
        T.no(update.redirect_allowed("https://objects.githubusercontent.com:8443/x"))
        T.no(update.redirect_allowed("/relative/path"))
        T.no(update.redirect_allowed(nil))
    end)
end)

---------------------------------------------------------------- state

T.describe("check and offer state", function()
    local DAY = 24 * 3600
    T.it("an automatic check is due once a day", function()
        local st = {}
        T.ok(update.due(st, 1000))
        update.record_check(st, nil, "0.1.1", 1000)
        T.no(update.due(st, 1000 + DAY - 1))
        T.ok(update.due(st, 1000 + DAY))
        T.ok(update.due(st, 500), "the clock went back")
    end)
    T.it("records a newer release and drops one that is not newer", function()
        local st = {}
        local rel = update.parse_release(release())
        update.record_check(st, rel, "0.1.1", 1)
        T.eq(update.available(st, "0.1.1").version, "0.2.0")
        T.eq(update.available(st, "0.2.0"), nil, "installed meanwhile")
        update.record_check(st, nil, "0.1.1", 2)
        T.eq(st.update_available, nil)
        T.eq(st.update_checked, 2)
    end)
    T.it("available() re-checks what the settings file holds", function()
        local st = { update_available = { version = "0.2.0", tag = "v0.2.0", size = 10, sha256 = SHA,
            url = "https://evil.example/tokindle.koplugin-0.2.0.zip" } }
        T.eq(update.available(st, "0.1.1"), nil)
        st.update_available = "x"
        T.eq(update.available(st, "0.1.1"), nil)
    end)
    T.it("Not now stays quiet for 7 days for that version only", function()
        local st = {}
        T.ok(update.should_offer(st, "0.2.0", 100))
        update.snooze(st, "0.2.0", 100)
        T.no(update.should_offer(st, "0.2.0", 100 + 7 * DAY - 1))
        T.ok(update.should_offer(st, "0.2.0", 100 + 7 * DAY))
        T.ok(update.should_offer(st, "0.2.1", 101), "a newer version is offered at once")
        T.ok(update.should_offer({ update_snooze = "junk" }, "0.2.0", 1))
    end)
end)

---------------------------------------------------------------- zip checks

T.describe("check_entries", function()
    local function entries(paths)
        local out = {}
        for _, p in ipairs(paths) do
            if type(p) == "table" then out[#out + 1] = p
            else out[#out + 1] = { path = p, mode = "file", size = 1 } end
        end
        return out
    end
    local base = { "tokindle.koplugin/_meta.lua", "tokindle.koplugin/main.lua" }
    local function with(extra)
        local l = { base[1], base[2] }
        for _, e in ipairs(extra) do l[#l + 1] = e end
        return entries(l)
    end

    T.it("accepts the release layout, with or without folder entries", function()
        local files = assert(update.check_entries(with({ "tokindle.koplugin/tokindle/api.lua" })))
        T.eq(#files, 3)
        T.eq(files[3].rel, "tokindle/api.lua")
        T.ok(update.check_entries(with({ { path = "tokindle.koplugin/", mode = "directory", size = 0 },
            { path = "tokindle.koplugin/tokindle/", mode = "directory", size = 0 } })))
    end)
    T.it("needs _meta.lua and main.lua", function()
        T.eq(update.check_entries(entries({ "tokindle.koplugin/main.lua" })), nil)
        T.eq(update.check_entries(entries({ "tokindle.koplugin/_meta.lua" })), nil)
        T.eq(update.check_entries({}), nil)
    end)
    T.it("every entry sits under tokindle.koplugin/", function()
        for _, bad in ipairs({
            "other.koplugin/main.lua", "main.lua", "tokindle.koplugin.new/x.lua", "Tokindle.koplugin/x.lua",
        }) do
            T.eq(update.check_entries(with({ bad })), nil, bad)
        end
    end)
    T.it("refuses .., absolute paths and odd names", function()
        for _, bad in ipairs({
            "tokindle.koplugin/../evil.lua", "tokindle.koplugin/tokindle/../../evil.lua",
            "/tokindle.koplugin/x.lua", "tokindle.koplugin//x.lua", "tokindle.koplugin/./x.lua",
            "tokindle.koplugin\\..\\x.lua", "tokindle.koplugin/C:x.lua", "tokindle.koplugin/a\0b",
            "tokindle.koplugin/a\nb",
        }) do
            T.eq(update.check_entries(with({ bad })), nil, bad)
        end
    end)
    T.it("refuses links and other special entries", function()
        for _, mode in ipairs({ "link", "socket", "char device", "other" }) do
            T.eq(update.check_entries(with({ { path = "tokindle.koplugin/x", mode = mode, size = 0 } })), nil, mode)
        end
    end)
    T.it("refuses duplicates, also by case", function()
        T.eq(update.check_entries(with({ "tokindle.koplugin/main.lua" })), nil)
        T.eq(update.check_entries(with({ "tokindle.koplugin/MAIN.lua" })), nil)
    end)
    T.it("caps the entry count and the unpacked size", function()
        local many = {}
        for i = 1, update.MAX_ENTRIES do many[#many + 1] = "tokindle.koplugin/f" .. i .. ".lua" end
        T.eq(update.check_entries(with(many)), nil)
        T.eq(update.check_entries(with({ { path = "tokindle.koplugin/big", mode = "file",
            size = update.MAX_UNPACKED } })), nil)
        T.eq(update.check_entries(with({ { path = "tokindle.koplugin/neg", mode = "file", size = -1 } })), nil)
    end)
end)

T.describe("meta_version", function()
    T.it("reads the version line without running the file", function()
        T.eq(update.meta_version('local _ = 1\nreturn {\n    fullname = "x",\n    version = "0.2.0",\n}'), "0.2.0")
        T.eq(update.meta_version('return { fullname = "x" }'), nil)
        T.eq(update.meta_version(nil), nil)
    end)
end)

---------------------------------------------------------------- unpack

T.describe("unpack", function()
    T.it("writes the files under the new folder, without the root name", function()
        local fs = fake_fs()
        local arc = fake_archive(good_entries())
        local ok, err = update.unpack({ fs = fs, archive = arc }, "/s/u.zip", "/p/tokindle.koplugin.new", "0.2.0")
        T.ok(ok, err)
        T.eq(fs.read("/p/tokindle.koplugin.new/main.lua"), "main new")
        T.eq(fs.read("/p/tokindle.koplugin.new/tokindle/api.lua"), "api new")
        T.eq(fs.read("/p/tokindle.koplugin.new/LICENSE"), "agpl")
        T.eq(arc.reads[1], "tokindle.koplugin/_meta.lua", "the version is checked first")
        T.ok(arc.closed)
    end)
    T.it("refuses a zip whose _meta.lua version is not the tag, before writing", function()
        local fs = fake_fs()
        local ok, err = update.unpack({ fs = fs, archive = fake_archive(good_entries("0.1.9")) },
            "/s/u.zip", "/p/tokindle.koplugin.new", "0.2.0")
        T.no(ok)
        T.ok(err:find("version"), err)
        T.no(fs.exists("/p/tokindle.koplugin.new"))
    end)
    T.it("refuses a bad layout before writing anything", function()
        local fs = fake_fs()
        local e = good_entries()
        e[#e + 1] = { path = "tokindle.koplugin/../../evil.lua", data = "x" }
        local ok = update.unpack({ fs = fs, archive = fake_archive(e) }, "/s/u.zip", "/p/n", "0.2.0")
        T.no(ok)
        T.no(fs.exists("/p/n"))
    end)
    T.it("reports archive errors", function()
        local fs = fake_fs()
        T.no(update.unpack({ fs = fs, archive = fake_archive(good_entries(), { open_fails = true }) }, "/z", "/p/n", "0.2.0"))
        T.no(update.unpack({ fs = fs, archive = fake_archive(good_entries(), { list_fails = true }) }, "/z", "/p/n", "0.2.0"))
        local ok = update.unpack({ fs = fs, archive = fake_archive(good_entries(),
            { read_fails = "tokindle.koplugin/tokindle/api.lua" }) }, "/z", "/p/n", "0.2.0")
        T.no(ok)
    end)
    T.it("checks each extracted size", function()
        local e = good_entries()
        e[3].size = 99 -- main.lua claims 99 bytes, gives 8
        T.no(update.unpack({ fs = fake_fs(), archive = fake_archive(e) }, "/z", "/p/n", "0.2.0"))
    end)
    T.it("refuses a destination that already exists", function()
        local fs = fake_fs()
        fs.nodes["/p/n"] = { kind = "directory" }
        T.no(update.unpack({ fs = fs, archive = fake_archive(good_entries()) }, "/z", "/p/n", "0.2.0"))
    end)
end)

---------------------------------------------------------------- swap

T.describe("paths", function()
    T.it("builds .new and .old next to the live folder", function()
        local p = update.paths("plugins/tokindle.koplugin")
        T.eq(p.live, "plugins/tokindle.koplugin")
        T.eq(p.new, "plugins/tokindle.koplugin.new")
        T.eq(p.old, "plugins/tokindle.koplugin.old")
        T.eq(update.paths("/mnt/us/koreader/plugins//tokindle.koplugin/").live, "/mnt/us/koreader/plugins/tokindle.koplugin")
        T.eq(update.paths(nil), nil)
        T.eq(update.paths("/"), nil)
    end)
end)

T.describe("swap", function()
    local LIVE = "/p/tokindle.koplugin"
    T.it("puts the new folder live and deletes the old one", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        T.ok(update.swap(fs, LIVE))
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.2.0")
        T.no(fs.exists(LIVE .. ".new"))
        T.no(fs.exists(LIVE .. ".old"))
    end)
    T.it("leaves everything alone if the first rename fails", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        fs.fail_rename[LIVE] = true
        local ok = update.swap(fs, LIVE)
        T.no(ok)
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
    end)
    T.it("moves .old back if the second rename fails", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        fs.fail_rename[LIVE .. ".new"] = true
        local ok, err, broken = update.swap(fs, LIVE)
        T.no(ok)
        T.no(broken)
        T.ok(err)
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
        T.no(fs.exists(LIVE .. ".old"))
    end)
    T.it("says so when even the rollback fails", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        fs.fail_rename[LIVE .. ".new"] = true
        local real = fs.rename
        fs.rename = function(a, b)
            if a == LIVE .. ".old" then return nil, "io error" end
            return real(a, b)
        end
        local ok, _, broken = update.swap(fs, LIVE)
        T.no(ok)
        T.ok(broken)
    end)
    T.it("clears a stale .old first", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        plugin_tree(fs, LIVE .. ".old", "0.0.9")
        T.ok(update.swap(fs, LIVE))
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.2.0")
        T.no(fs.exists(LIVE .. ".old"))
    end)
    T.it("needs a .new folder", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        T.no(update.swap(fs, LIVE))
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
    end)
end)

T.describe("recover", function()
    local LIVE = "/p/tokindle.koplugin"
    T.it("deletes leftover .new and .old next to a live folder", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.2.0")
        plugin_tree(fs, LIVE .. ".new", "0.2.1")
        plugin_tree(fs, LIVE .. ".old", "0.1.1")
        local r = update.recover(fs, LIVE)
        T.ok(r.removed_new)
        T.ok(r.removed_old)
        T.no(fs.exists(LIVE .. ".new"))
        T.no(fs.exists(LIVE .. ".old"))
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.2.0")
    end)
    T.it("restores .old when the live folder is missing", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE .. ".new", "0.2.0")
        plugin_tree(fs, LIVE .. ".old", "0.1.1")
        local r = update.recover(fs, LIVE)
        T.ok(r.restored)
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
        T.no(fs.exists(LIVE .. ".new"))
    end)
    T.it("does nothing when all is in order", function()
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.2.0")
        local r = update.recover(fs, LIVE)
        T.no(r.restored or r.removed_new or r.removed_old)
    end)
end)

T.describe("remove_tree", function()
    T.it("removes files and folders, and a link without following it", function()
        local fs = fake_fs()
        plugin_tree(fs, "/p/x", "1")
        fs.nodes["/p/x/link"] = { kind = "link" }
        T.ok(update.remove_tree(fs, "/p/x"))
        T.no(fs.exists("/p/x"))
        T.ok(update.remove_tree(fs, "/p/missing"))
    end)
end)

---------------------------------------------------------------- network

--- transport(req) fake. routes: url -> { code, headers, body } or { err }.
local function fake_transport(routes)
    local calls = {}
    local function t(req)
        calls[#calls + 1] = req
        local r = routes[req.url]
        if not r then return 404, {} end
        if r.err then return nil, r.err end
        local sink = req.sink_for(r.code, r.headers or {})
        local body = r.body or ""
        for i = 1, #body, 7 do
            local ok, err = sink(body:sub(i, i + 6))
            if not ok then return nil, err end
        end
        sink(nil)
        return r.code, r.headers or {}
    end
    return t, calls
end

local URL = "https://github.com/athrvk/tokindle.koplugin/releases/download/v0.2.0/tokindle.koplugin-0.2.0.zip"
local CDN = "https://release-assets.githubusercontent.com/asset/1?sig=x"

local function rel_for(body)
    return { version = "0.2.0", tag = "v0.2.0", url = URL, size = #body, sha256 = H.fakehash(body) }
end

T.describe("fetch_release", function()
    T.it("asks GitHub's latest release without a token, and returns a newer one", function()
        local transport, calls = fake_transport({ [update.API_URL] = { code = 200, body = H.json.encode(release()) } })
        local r = update.fetch_release({ transport = transport, json = H.json, current = "0.1.1" })
        T.eq(r.status, "ok")
        T.eq(r.release.version, "0.2.0")
        T.eq(calls[1].method, "GET")
        T.eq(calls[1].headers.authorization, nil)
        T.eq(calls[1].headers["x-plugin-version"], nil)
    end)
    T.it("no release, or not newer: ok without a release", function()
        local transport = fake_transport({ [update.API_URL] = { code = 404, body = "{}" } })
        T.eq(update.fetch_release({ transport = transport, json = H.json, current = "0.1.1" }).release, nil)
        transport = fake_transport({ [update.API_URL] = { code = 200, body = H.json.encode(release()) } })
        local r = update.fetch_release({ transport = transport, json = H.json, current = "0.2.0" })
        T.eq(r.status, "ok")
        T.eq(r.release, nil)
    end)
    T.it("classifies failures", function()
        local transport = fake_transport({ [update.API_URL] = { err = "certificate verify failed" } })
        T.eq(update.fetch_release({ transport = transport, json = H.json, current = "0.1.1" }).status, "tls")
        transport = fake_transport({ [update.API_URL] = { code = 403, body = "{}" } })
        T.eq(update.fetch_release({ transport = transport, json = H.json, current = "0.1.1" }).status, "rate_limited")
        transport = fake_transport({ [update.API_URL] = { code = 200, body = "<html>" } })
        T.eq(update.fetch_release({ transport = transport, json = H.json, current = "0.1.1" }).status, "transient")
    end)
end)

T.describe("download", function()
    local function ctx(transport, path)
        return {
            transport = transport,
            new_hasher = H.fake_hasher,
            alive = function() return true end,
            heartbeat = function() end,
            open = function() return io.open(path, "wb") end,
            remove = function() os.remove(path) end,
        }
    end
    T.it("follows GitHub's redirect and checks the sha256", function()
        local dir = H.tmpdir()
        local path = dir .. "/u.zip"
        local body = string.rep("zipdata", 50)
        local transport, calls = fake_transport({
            [URL] = { code = 302, headers = { location = CDN }, body = "moved" },
            [CDN] = { code = 200, body = body },
        })
        local ok, err = update.download(ctx(transport, path), rel_for(body))
        T.ok(ok, err)
        T.eq(H.read(path), body)
        T.eq(#calls, 2)
        T.eq(calls[2].headers.authorization, nil)
        H.rmdir(dir)
    end)
    T.it("a digest mismatch deletes the file", function()
        local dir = H.tmpdir()
        local path = dir .. "/u.zip"
        local body = "zipdata"
        local rel = rel_for(body)
        rel.sha256 = string.rep("0", 64)
        local transport = fake_transport({ [URL] = { code = 200, body = body } })
        local ok, kind = update.download(ctx(transport, path), rel)
        T.no(ok)
        T.eq(kind, "digest")
        T.no(H.exists(path))
        H.rmdir(dir)
    end)
    T.it("refuses a redirect off GitHub", function()
        local dir = H.tmpdir()
        local transport, calls = fake_transport({
            [URL] = { code = 302, headers = { location = "https://evil.example/x.zip" } },
        })
        local ok, kind = update.download(ctx(transport, dir .. "/u.zip"), rel_for("x"))
        T.no(ok)
        T.eq(kind, "redirect")
        T.eq(#calls, 1)
        H.rmdir(dir)
    end)
    T.it("stops after three redirects", function()
        local dir = H.tmpdir()
        local routes = {}
        local u = URL
        for i = 1, 5 do
            local nxt = "https://objects.githubusercontent.com/hop" .. i
            routes[u] = { code = 302, headers = { location = nxt } }
            u = nxt
        end
        local transport, calls = fake_transport(routes)
        local ok, kind = update.download(ctx(transport, dir .. "/u.zip"), rel_for("x"))
        T.no(ok)
        T.eq(kind, "redirect")
        T.eq(#calls, 4)
        H.rmdir(dir)
    end)
    T.it("refuses a body larger or smaller than the asset size", function()
        local dir = H.tmpdir()
        local path = dir .. "/u.zip"
        local rel = rel_for("short")
        local transport = fake_transport({ [URL] = { code = 200, body = "much longer body" } })
        T.no(update.download(ctx(transport, path), rel))
        T.no(H.exists(path))
        transport = fake_transport({ [URL] = { code = 200, body = "sh" } })
        T.no(update.download(ctx(transport, path), rel))
        T.no(H.exists(path))
        H.rmdir(dir)
    end)
    T.it("re-checks the url allowlist before downloading", function()
        local transport, calls = fake_transport({})
        local rel = rel_for("x")
        rel.url = "https://evil.example/tokindle.koplugin-0.2.0.zip"
        local ok, kind = update.download(ctx(transport, "/nonexistent/u.zip"), rel)
        T.no(ok)
        T.eq(kind, "url")
        T.eq(#calls, 0)
    end)
    T.it("passes network errors on", function()
        local transport = fake_transport({ [URL] = { err = "timeout" } })
        local ok, kind = update.download(ctx(transport, "/nonexistent/u.zip"), rel_for("x"))
        T.no(ok)
        T.eq(kind, "transient")
        transport = fake_transport({ [URL] = { code = 404, body = "no" } })
        ok, kind = update.download(ctx(transport, "/nonexistent/u.zip"), rel_for("x"))
        T.no(ok)
        T.eq(kind, "http")
    end)
end)

---------------------------------------------------------------- install

T.describe("install", function()
    local LIVE = "/p/tokindle.koplugin"
    local function setup(opts)
        opts = opts or {}
        local fs = fake_fs()
        plugin_tree(fs, LIVE, "0.1.1")
        local body = "zipbytes"
        local c = {
            fs = fs,
            live = LIVE,
            zip_path = "/s/u.zip",
            archive = fake_archive(opts.entries or good_entries()),
            download = opts.download or function(_, rel, path)
                T.eq(rel.version, "0.2.0")
                T.eq(path, "/s/u.zip")
                return true
            end,
            remove_zip = function() end,
            heartbeat = function() end,
        }
        return c, fs, rel_for(body)
    end
    T.it("downloads, unpacks and swaps", function()
        local c, fs, rel = setup()
        local r = update.install(c, rel)
        T.eq(r.status, "ok", r.error)
        T.eq(r.version, "0.2.0")
        T.eq(fs.read(LIVE .. "/main.lua"), "main new")
        T.no(fs.exists(LIVE .. ".new"))
        T.no(fs.exists(LIVE .. ".old"))
    end)
    T.it("a failed download keeps the old version", function()
        local c, fs, rel = setup({ download = function() return nil, "digest", "file check failed" end })
        local r = update.install(c, rel)
        T.eq(r.status, "failed")
        T.eq(r.kind, "digest")
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
    end)
    T.it("a bad zip keeps the old version and leaves no .new", function()
        local e = good_entries("0.1.9")
        local c, fs, rel = setup({ entries = e })
        local r = update.install(c, rel)
        T.eq(r.status, "failed")
        T.eq(r.kind, "zip")
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
        T.no(fs.exists(LIVE .. ".new"))
    end)
    T.it("a write failure while unpacking keeps the old version and leaves no .new", function()
        local c, fs, rel = setup()
        fs.fail_write[LIVE .. ".new/tokindle/api.lua"] = true
        local r = update.install(c, rel)
        T.eq(r.status, "failed")
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
        T.no(fs.exists(LIVE .. ".new"))
    end)
    T.it("a failed swap rolls back", function()
        local c, fs, rel = setup()
        fs.fail_rename[LIVE .. ".new"] = true
        local r = update.install(c, rel)
        T.eq(r.status, "failed")
        T.eq(r.kind, "swap")
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
        T.no(fs.exists(LIVE .. ".new"))
        T.no(fs.exists(LIVE .. ".old"))
    end)
    T.it("clears leftovers from an earlier crash first", function()
        local c, fs, rel = setup()
        plugin_tree(fs, LIVE .. ".new", "junk")
        local r = update.install(c, rel)
        T.eq(r.status, "ok", r.error)
        T.eq(fs.read(LIVE .. "/main.lua"), "main new")
    end)
    T.it("refuses a release that does not pass the checks", function()
        local c, fs = setup()
        local r = update.install(c, { version = "0.2.0", tag = "v0.2.0", url = "https://evil.example/x.zip",
            size = 1, sha256 = SHA })
        T.eq(r.status, "failed")
        T.eq(fs.read(LIVE .. "/main.lua"), "main 0.1.1")
    end)
end)
