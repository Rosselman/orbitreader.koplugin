--[[--
orbit_updater: Native GitHub Release OTA self-updater for orbitreader.koplugin.

Checks https://api.github.com/repos/Rosselman/orbitreader.koplugin/releases/latest,
verifies optional SHA256SUMS.txt via KOReader's ffi/sha2, extracts safely with
pure-FFI Archiver.Reader (never Device:unpackArchive, removed in KOReader
v2026.07), swaps directories atomically with rollback (using non-.koplugin
staging/backup suffixes so PluginLoader never double-loads), and prompts
UIManager:askForRestart().
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local OrbitUpdater = {}

OrbitUpdater.REPO = "Rosselman/orbitreader.koplugin"
OrbitUpdater.API_LATEST_URL = "https://api.github.com/repos/Rosselman/orbitreader.koplugin/releases/latest"
OrbitUpdater.ASSET_ZIP = "orbitreader.koplugin.zip"
OrbitUpdater.ASSET_SHA = "SHA256SUMS.txt"
OrbitUpdater.PLUGIN_FOLDER = "orbitreader.koplugin"
OrbitUpdater.CHECK_INTERVAL = 24 * 60 * 60
OrbitUpdater.MAX_REDIRECTS = 5
OrbitUpdater.MAX_NOTES_LEN = 520

-- Optional injectable hooks for deterministic offline testing.
OrbitUpdater._http_get = nil
OrbitUpdater._archiver_factory = nil
OrbitUpdater._sha256_fn = nil
OrbitUpdater._rename_fn = nil
OrbitUpdater._plugin_dir_override = nil
OrbitUpdater._lfs = nil

local REDIRECT_CODES = {
    [301] = true, [302] = true, [303] = true, [307] = true, [308] = true,
}

local busy = false

local function T(template, ...)
    local args = { ... }
    return (tostring(template):gsub("%%(%d)", function(i)
        local v = args[tonumber(i)]
        return v == nil and "" or tostring(v)
    end))
end

local function showInfo(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local function getLfs()
    if OrbitUpdater._lfs then return OrbitUpdater._lfs end
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and type(lfs) == "table" then return lfs end
    return nil
end

local function mkdirp(dir)
    local lfs = getLfs()
    if not lfs or not dir or dir == "" then return false end
    local attr = lfs.attributes(dir, "mode")
    if attr == "directory" then return true end
    local parent = dir:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= dir then
        if not mkdirp(parent) then return false end
    end
    if lfs.mkdir(dir) then return true end
    return lfs.attributes(dir, "mode") == "directory"
end

-- Symlink-safe pure-Lua recursive delete (no shell `rm -rf`).
local function rmrf(path)
    local lfs = getLfs()
    if not lfs or not path or path == "" then return false end
    local mode = lfs.symlinkattributes and lfs.symlinkattributes(path, "mode") or lfs.attributes(path, "mode")
    if not mode then return true end
    if mode == "directory" then
        local ok, iter, dir_obj = pcall(lfs.dir, path)
        if ok and iter then
            local entries = {}
            for name in iter, dir_obj do
                if name ~= "." and name ~= ".." then
                    table.insert(entries, name)
                end
            end
            for _i, name in ipairs(entries) do
                rmrf(path .. "/" .. name)
            end
        end
        return lfs.rmdir(path) and true or false
    end
    return os.remove(path) and true or false
end

local function fileSize(path)
    local lfs = getLfs()
    if lfs and lfs.attributes then
        local mode = lfs.attributes(path, "mode")
        if mode ~= "file" then return nil end
        return tonumber(lfs.attributes(path, "size")) or 0
    end
    local f = io.open(path, "rb")
    if not f then return nil end
    local sz = f:seek("end") or 0
    f:close()
    return sz
end

local function copyHeaders(headers)
    local out = {}
    if type(headers) == "table" then
        for k, v in pairs(headers) do
            out[k] = v
        end
    end
    return out
end

local function dropHeaderCI(headers, target_lower)
    for k in pairs(headers) do
        if type(k) == "string" and k:lower() == target_lower then
            headers[k] = nil
        end
    end
end

local function getHeaderCI(headers, target_lower)
    if type(headers) ~= "table" then return nil end
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == target_lower then
            return v
        end
    end
    return nil
end

local function urlHost(url)
    if type(url) ~= "string" then return nil end
    local host = url:match("^%a[%w+.-]*://([^/%?#:]+)")
    return host and host:lower() or nil
end

local function resolveRedirectUrl(base_url, location)
    if type(location) ~= "string" or location == "" then return nil end
    if location:match("^%a[%w+.-]*://") then return location end
    local ok, socket_url = pcall(require, "socket.url")
    if ok and type(socket_url) == "table" and type(socket_url.absolute) == "function" then
        local abs = socket_url.absolute(base_url, location)
        if type(abs) == "string" and abs ~= "" then return abs end
    end
    local scheme, authority = base_url:match("^(%a[%w+.-]*://)([^/%?#]+)")
    if scheme and authority then
        if location:sub(1, 1) == "/" then
            return scheme .. authority .. location
        end
        local base_path = base_url:match("^%a[%w+.-]*://[^/%?#]+(/.*)") or "/"
        local base_dir = base_path:match("^(.*)/") or ""
        return scheme .. authority .. base_dir .. "/" .. location
    end
    return nil
end

-- ----------------------------------------------------------------- paths
function OrbitUpdater.getPluginDir()
    if OrbitUpdater._plugin_dir_override then
        return (OrbitUpdater._plugin_dir_override:gsub("/+$", ""))
    end
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        local path = src:sub(2):gsub("\\", "/")
        local dir = path:match("^(.*)/[^/]+$")
        if dir and dir ~= "" then
            return (dir:gsub("/+$", ""))
        end
    end
    return nil
end

function OrbitUpdater.resolveInstallPaths(plugin_dir)
    local dir = (tostring(plugin_dir or "")):gsub("\\", "/"):gsub("/+$", "")
    local parent = dir:match("^(.*)/[^/]+$")
    local base = dir:match("([^/]+)$")
    if not parent or parent == "" or base ~= OrbitUpdater.PLUGIN_FOLDER then
        return nil, T(_("Unexpected plugin directory: %1"), tostring(plugin_dir or ""))
    end
    return {
        plugin_dir = dir,
        parent_dir = parent,
        tmp_zip = parent .. "/.orbitreader_update.zip",
        stage_root = parent .. "/.orbitreader_stage",
        staged_plugin = parent .. "/.orbitreader_stage/" .. OrbitUpdater.PLUGIN_FOLDER,
        backup_dir = parent .. "/orbitreader.koplugin.bak",
    }
end

function OrbitUpdater.getInstalledVersion(plugin_dir)
    local dir = plugin_dir or OrbitUpdater.getPluginDir()
    if not dir then return "0.0.0" end
    local ok, meta = pcall(dofile, dir .. "/_meta.lua")
    if ok and type(meta) == "table" and type(meta.version) == "string" and meta.version ~= "" then
        return (meta.version:gsub("^[vV]", ""))
    end
    return "0.0.0"
end

-- ---------------------------------------------------------------- SemVer
local function parseSemver(ver)
    if type(ver) ~= "string" then return nil end
    local s = ver:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^[vV]", "")
    -- Strip optional build metadata (+...).
    s = s:gsub("%+.*$", "")
    local maj, min, pat, pre = s:match("^(%d+)%.(%d+)%.(%d+)%-(.+)$")
    if not maj then
        maj, min, pat = s:match("^(%d+)%.(%d+)%.(%d+)$")
    end
    if not maj then return nil end
    local pre_parts = nil
    if pre and pre ~= "" then
        pre_parts = {}
        for part in pre:gmatch("[^%.]+") do
            table.insert(pre_parts, part)
        end
    end
    return tonumber(maj), tonumber(min), tonumber(pat), pre_parts
end

--- Compares two SemVer strings (stripping leading v/V).
--- Returns -1 (a < b), 0 (a == b), 1 (a > b), or nil if either is invalid.
function OrbitUpdater.compareVersions(a, b)
    local a1, a2, a3, ap = parseSemver(a)
    local b1, b2, b3, bp = parseSemver(b)
    if not (a1 and b1) then return nil end
    if a1 ~= b1 then return a1 < b1 and -1 or 1 end
    if a2 ~= b2 then return a2 < b2 and -1 or 1 end
    if a3 ~= b3 then return a3 < b3 and -1 or 1 end
    if ap == nil and bp == nil then return 0 end
    if ap == nil then return 1 end  -- final > prerelease
    if bp == nil then return -1 end -- prerelease < final
    local n = math.max(#ap, #bp)
    for i = 1, n do
        local x, y = ap[i], bp[i]
        if x == nil then return -1 end
        if y == nil then return 1 end
        if x ~= y then
            local xn, yn = tonumber(x), tonumber(y)
            if xn and yn then
                return xn < yn and -1 or 1
            elseif xn then
                return -1 -- numeric identifier < non-numeric
            elseif yn then
                return 1
            end
            return x < y and -1 or 1
        end
    end
    return 0
end

-- ------------------------------------------------------------------ JSON
local function decodeJson(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil, "empty response"
    end
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and type(rapidjson) == "table" and type(rapidjson.decode) == "function" then
        local ok, data = pcall(rapidjson.decode, raw)
        if ok and type(data) == "table" then
            return data, nil, rapidjson.null
        end
        return nil, "malformed JSON"
    end
    local ok_j, json = pcall(require, "json")
    if ok_j and type(json) == "table" and type(json.decode) == "function" then
        local ok, data = pcall(json.decode, raw)
        if ok and type(data) == "table" then
            return data, nil, nil
        end
        return nil, "malformed JSON"
    end
    return nil, "no JSON decoder available"
end

local function jsonStr(v, null_sentinel)
    if v == nil or v == null_sentinel or type(v) ~= "string" then return nil end
    return v
end

-- ----------------------------------------------------------------- HTTPS
local function singleHttpGet(url, headers)
    if OrbitUpdater._http_get then
        return OrbitUpdater._http_get(url, headers)
    end
    local is_https = url:sub(1, 8):lower() == "https://"
    local ok_ltn, ltn12 = pcall(require, "ltn12")
    local ok_sock, socket = pcall(require, "socket")
    local ok_su, socketutil = pcall(require, "socketutil")
    local ok_req, requester = pcall(require, is_https and "ssl.https" or "socket.http")
    if not (ok_ltn and ok_sock and ok_req and requester and requester.request) then
        return nil, nil, nil, "networking modules unavailable"
    end

    local sink = {}
    local req = {
        url = url,
        method = "GET",
        headers = headers,
        sink = ltn12.sink.table(sink),
        redirect = false, -- handled explicitly for cross-host header stripping
    }
    if ok_su and socketutil and socketutil.set_timeout then
        pcall(socketutil.set_timeout, socketutil,
            socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    end
    local ok, res, code, resp_headers, status = pcall(requester.request, req)
    if ok_su and socketutil and socketutil.reset_timeout then
        pcall(socketutil.reset_timeout, socketutil)
    end
    if not ok then
        return nil, nil, nil, tostring(res)
    end
    if socket and socket.skip and res ~= nil then
        -- requester.request returns (1, code, headers, status) on success
        -- or (nil, err_str) on failure.
        if type(code) ~= "number" then
            return nil, nil, nil, tostring(code or status or res or "network error")
        end
    elseif type(code) ~= "number" then
        return nil, nil, nil, tostring(code or status or res or "network error")
    end
    return code, table.concat(sink), resp_headers or {}, status
end

--- Performs an HTTPS/HTTP GET following 301/302/303/307/308 redirects across
--- domains, dropping `Accept: application/vnd.github+json` on cross-host CDN
--- redirects while keeping `User-Agent`.
--- Returns code, body, headers, err.
function OrbitUpdater.httpsGet(url, headers, max_redirects)
    local limit = max_redirects or OrbitUpdater.MAX_REDIRECTS
    local cur_url = url
    local cur_headers = copyHeaders(headers)
    for hop = 0, limit do
        local code, body, resp_headers, status_or_err = singleHttpGet(cur_url, cur_headers)
        if type(code) ~= "number" then
            return nil, nil, nil, tostring(status_or_err or "network error")
        end
        if REDIRECT_CODES[code] then
            if hop >= limit then
                return nil, nil, resp_headers, "too many redirects"
            end
            local location = getHeaderCI(resp_headers, "location")
            local next_url = resolveRedirectUrl(cur_url, location)
            if not next_url then
                return nil, nil, resp_headers, "invalid redirect location"
            end
            local old_host = urlHost(cur_url)
            local new_host = urlHost(next_url)
            if old_host and new_host and old_host ~= new_host then
                dropHeaderCI(cur_headers, "accept")
            end
            cur_url = next_url
        else
            return code, body or "", resp_headers or {}, status_or_err
        end
    end
    return nil, nil, nil, "too many redirects"
end

local function formatHttpError(code, err)
    if code == 403 or code == 429 then
        return _("GitHub API rate limit reached. Please try again later.")
    elseif code == 404 then
        return _("No published release found on GitHub.")
    elseif type(code) == "number" then
        return T(_("Update request failed (HTTP %1)."), code)
    end
    return T(_("Could not reach GitHub: %1"), tostring(err or "offline"))
end

-- ---------------------------------------------------------------- SHA-256
--- Parses a `SHA256SUMS.txt` body and returns the lowercase 64-hex digest for
--- `filename`, or nil if not found.
function OrbitUpdater.parseSha256Sums(text, filename)
    if type(text) ~= "string" or type(filename) ~= "string" then return nil end
    for line in (text .. "\n"):gmatch("(.-)\r?\n") do
        local digest, name = line:match("^(%x+)%s+%*?(.+)$")
        if digest and #digest == 64 and name then
            local clean = name:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^%./", "")
            local base = clean:match("([^/]+)$") or clean
            if clean == filename or base == filename then
                return digest:lower()
            end
        end
    end
    return nil
end

--- Computes the lowercase 64-hex SHA-256 digest of `path` using KOReader's
--- `ffi/sha2` (streaming when supported, whole-file fallback otherwise).
function OrbitUpdater.computeFileSha256(path)
    if OrbitUpdater._sha256_fn then
        local ok, got = pcall(OrbitUpdater._sha256_fn, path)
        if ok and type(got) == "string" and #got == 64 then
            return got:lower()
        end
        return nil, tostring(got or "sha256 error")
    end
    local ok_s, sha2 = pcall(require, "ffi/sha2")
    if not (ok_s and type(sha2) == "table" and type(sha2.sha256) == "function") then
        return nil, "ffi/sha2 unavailable"
    end
    local fh = io.open(path, "rb")
    if not fh then return nil, "could not open downloaded file" end
    -- Prefer streaming mode (sha2.sha256() returns an appender closure).
    local ok_stream, append = pcall(sha2.sha256)
    if ok_stream and type(append) == "function" then
        while true do
            local chunk = fh:read(65536)
            if not chunk then break end
            append(chunk)
        end
        fh:close()
        local got = append()
        if type(got) == "string" and #got == 64 then
            return got:lower()
        end
        return nil, "invalid sha256 output"
    end
    local data = fh:read("*a")
    fh:close()
    local ok_hash, got = pcall(sha2.sha256, data or "")
    if ok_hash and type(got) == "string" and #got == 64 then
        return got:lower()
    end
    return nil, "sha256 calculation failed"
end

-- ---------------------------------------------------------- extraction/swap
local function isSafeEntryPath(raw_path)
    if type(raw_path) ~= "string" or raw_path == "" then return false end
    if raw_path:sub(1, 1) == "/" or raw_path:sub(1, 1) == "\\" then return false end
    if raw_path:match("^[A-Za-z]:") then return false end
    if raw_path:find("\\", 1, true) then return false end
    for seg in raw_path:gmatch("[^/]+") do
        if seg == ".." then return false end
    end
    return true
end

local function isInsidePluginRoot(entry_path)
    local root = OrbitUpdater.PLUGIN_FOLDER
    return entry_path == root or entry_path == root .. "/" or entry_path:sub(1, #root + 1) == root .. "/"
end

local function openArchiver()
    if OrbitUpdater._archiver_factory then
        return OrbitUpdater._archiver_factory()
    end
    local ok, Archiver = pcall(require, "ffi/archiver")
    if ok and type(Archiver) == "table" and Archiver.Reader then
        return Archiver
    end
    return nil
end

--- Extracts `zip_path` using pure-FFI `Archiver.Reader` into
--- `<parent>/.orbitreader_stage/`, validates `_meta.lua` + `main.lua`, and
--- swaps atomically with immediate rollback on rename failure.
function OrbitUpdater.extractAndSwap(zip_path, plugin_dir)
    local paths, path_err = OrbitUpdater.resolveInstallPaths(plugin_dir)
    if not paths then return nil, path_err end

    local Archiver = openArchiver()
    if not Archiver then
        return nil, _("Archive extraction (ffi/archiver) is unavailable in this KOReader build.")
    end

    rmrf(paths.stage_root)
    if not mkdirp(paths.stage_root) then
        return nil, _("Could not create update staging directory.")
    end

    local arc = Archiver.Reader:new()
    if not arc:open(zip_path) then
        local err = arc.err or "could not open update archive"
        if arc.close then pcall(arc.close, arc) end
        rmrf(paths.stage_root)
        return nil, tostring(err)
    end

    local extract_err = nil
    for entry in arc:iterate() do
        local ep = entry and entry.path
        if not isSafeEntryPath(ep) then
            extract_err = T(_("Unsafe archive entry rejected: %1"), tostring(ep))
            break
        end
        if isInsidePluginRoot(ep) then
            local dest = paths.stage_root .. "/" .. ep
            local is_dir = (entry.mode == "directory") or (ep:sub(-1) == "/")
            if is_dir then
                if not mkdirp((dest:gsub("/+$", ""))) then
                    extract_err = _("Could not create directory while extracting update.")
                    break
                end
            else
                local parent_dir = dest:match("^(.*)/[^/]+$")
                if parent_dir and not mkdirp(parent_dir) then
                    extract_err = _("Could not create directory while extracting update.")
                    break
                end
                if not arc:extractToPath(ep, dest) then
                    extract_err = tostring(arc.err or "archive extraction failed")
                    break
                end
            end
        end
    end
    if not extract_err and arc.err then
        extract_err = tostring(arc.err)
    end
    if arc.close then pcall(arc.close, arc) end

    if extract_err then
        rmrf(paths.stage_root)
        return nil, extract_err
    end

    local meta_sz = fileSize(paths.staged_plugin .. "/_meta.lua")
    local main_sz = fileSize(paths.staged_plugin .. "/main.lua")
    if not (meta_sz and meta_sz > 0 and main_sz and main_sz > 0) then
        rmrf(paths.stage_root)
        return nil, _("Update archive is missing _meta.lua or main.lua.")
    end

    local rename = OrbitUpdater._rename_fn or os.rename
    rmrf(paths.backup_dir)

    local ok_bak, bak_err = rename(paths.plugin_dir, paths.backup_dir)
    if not ok_bak then
        rmrf(paths.stage_root)
        return nil, T(_("Could not back up current plugin: %1"), tostring(bak_err or "rename failed"))
    end

    local ok_inst, inst_err = rename(paths.staged_plugin, paths.plugin_dir)
    if not ok_inst then
        local ok_rb = rename(paths.backup_dir, paths.plugin_dir)
        rmrf(paths.stage_root)
        if not ok_rb then
            logger.warn("orbitreader: rollback rename failed! backup remains at:", paths.backup_dir)
        end
        return nil, T(_("Could not install update (rolled back): %1"), tostring(inst_err or "rename failed"))
    end

    rmrf(paths.backup_dir)
    rmrf(paths.stage_root)
    os.remove(zip_path)
    return true
end

-- ---------------------------------------------------------- release helpers
local function writeFile(path, bytes)
    local fh, err = io.open(path, "wb")
    if not fh then return nil, tostring(err or "could not open file for writing") end
    local ok, werr = fh:write(bytes)
    fh:close()
    if not ok then return nil, tostring(werr or "write failed") end
    return true
end

local function trimReleaseNotes(body)
    if type(body) ~= "string" then return "" end
    local s = body:gsub("\r\n", "\n")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    -- Strip common markdown heading/emphasis markers for compact E Ink readability.
    s = s:gsub("^#+%s*", ""):gsub("\n#+%s*", "\n")
    s = s:gsub("%*%*(.-)%*%*", "%1")
    s = s:gsub("`(.-)`", "%1")
    if #s > OrbitUpdater.MAX_NOTES_LEN then
        s = s:sub(1, OrbitUpdater.MAX_NOTES_LEN - 1):gsub("%s+[^%s]*$", "") .. "…"
    end
    return s
end

local function findReleaseAssets(release)
    local zip_asset, sha_asset = nil, nil
    local assets = release and release.assets
    if type(assets) ~= "table" then return nil, nil end
    for _i, asset in ipairs(assets) do
        if type(asset) == "table" then
            if asset.name == OrbitUpdater.ASSET_ZIP and type(asset.browser_download_url) == "string" then
                zip_asset = asset
            elseif asset.name == OrbitUpdater.ASSET_SHA and type(asset.browser_download_url) == "string" then
                sha_asset = asset
            end
        end
    end
    return zip_asset, sha_asset
end

local function requestHeaders(local_ver, accept)
    local h = { ["User-Agent"] = "orbitreader.koplugin/" .. tostring(local_ver or "0.0.0") }
    if accept then h["Accept"] = accept end
    return h
end

-- ---------------------------------------------------------- high-level flow
function OrbitUpdater.installRelease(release, opts)
    opts = opts or {}
    local plugin_dir = opts.plugin_dir or OrbitUpdater.getPluginDir()
    local local_ver = opts.local_ver or OrbitUpdater.getInstalledVersion(plugin_dir)
    local remote_ver = (tostring(release and release.tag_name or "")):gsub("^[vV]", "")
    local paths, path_err = OrbitUpdater.resolveInstallPaths(plugin_dir)
    if not paths then
        showInfo(path_err)
        return nil, path_err
    end

    local zip_asset, sha_asset = opts.zip_asset, opts.sha_asset
    if not zip_asset then
        zip_asset, sha_asset = findReleaseAssets(release)
    end
    if not zip_asset then
        local msg = _("Release is missing orbitreader.koplugin.zip.")
        showInfo(msg)
        return nil, msg
    end

    -- Download release archive.
    local code, zip_bytes, _h, err = OrbitUpdater.httpsGet(
        zip_asset.browser_download_url,
        requestHeaders(local_ver, "application/octet-stream"))
    if type(code) ~= "number" or code < 200 or code >= 300 or not zip_bytes or #zip_bytes == 0 then
        local msg = formatHttpError(code, err or "empty download")
        showInfo(msg)
        return nil, msg
    end

    local ok_w, werr = writeFile(paths.tmp_zip, zip_bytes)
    if not ok_w then
        os.remove(paths.tmp_zip)
        local msg = T(_("Could not save update archive: %1"), werr)
        showInfo(msg)
        return nil, msg
    end

    -- Verify SHA256SUMS.txt when published with the release.
    if sha_asset then
        local scode, sha_body, _sh, serr = OrbitUpdater.httpsGet(
            sha_asset.browser_download_url,
            requestHeaders(local_ver, "text/plain"))
        if type(scode) ~= "number" or scode < 200 or scode >= 300 or not sha_body then
            os.remove(paths.tmp_zip)
            local msg = T(_("Could not download checksum file: %1"), formatHttpError(scode, serr))
            showInfo(msg)
            return nil, msg
        end
        local expected = OrbitUpdater.parseSha256Sums(sha_body, OrbitUpdater.ASSET_ZIP)
        if not expected then
            os.remove(paths.tmp_zip)
            local msg = _("SHA256SUMS.txt does not contain an entry for orbitreader.koplugin.zip.")
            showInfo(msg)
            return nil, msg
        end
        local actual, hash_err = OrbitUpdater.computeFileSha256(paths.tmp_zip)
        if not actual then
            os.remove(paths.tmp_zip)
            local msg = T(_("Could not verify update checksum: %1"), tostring(hash_err))
            showInfo(msg)
            return nil, msg
        end
        if actual ~= expected then
            os.remove(paths.tmp_zip)
            local msg = _("Update checksum mismatch — download aborted. Installed files were not modified.")
            showInfo(msg)
            return nil, msg
        end
    end

    local ok_swap, swap_err = OrbitUpdater.extractAndSwap(paths.tmp_zip, plugin_dir)
    if not ok_swap then
        os.remove(paths.tmp_zip)
        local msg = T(_("Update failed: %1"), tostring(swap_err))
        showInfo(msg)
        return nil, msg
    end

    if not opts.skip_restart_prompt and UIManager.askForRestart then
        UIManager:askForRestart(T(_("OrbitReader updated to v%1. Restart KOReader now to load the new version?"), remote_ver))
    end
    return true
end

function OrbitUpdater.checkForUpdates(opts)
    opts = opts or {}
    if busy then
        if opts.interactive then
            showInfo(_("An update check is already in progress."), 2)
        end
        return nil, "busy"
    end
    busy = true

    local function finish(...)
        busy = false
        if opts.on_done then pcall(opts.on_done, ...) end
        return ...
    end

    local plugin_dir = opts.plugin_dir or OrbitUpdater.getPluginDir()
    local local_ver = opts.local_ver or OrbitUpdater.getInstalledVersion(plugin_dir)

    local code, body, _headers, err = OrbitUpdater.httpsGet(
        OrbitUpdater.API_LATEST_URL,
        requestHeaders(local_ver, "application/vnd.github+json"))
    if type(code) ~= "number" or code < 200 or code >= 300 then
        local msg = formatHttpError(code, err)
        if opts.interactive then showInfo(msg) end
        return finish(nil, msg)
    end

    if opts.plugin and opts.plugin.setSetting then
        pcall(opts.plugin.setSetting, opts.plugin, "last_update_check_ts", os.time())
    end

    local release, json_err, null_sentinel = decodeJson(body)
    if not release then
        local msg = T(_("Could not parse release info: %1"), tostring(json_err))
        if opts.interactive then showInfo(msg) end
        return finish(nil, msg)
    end

    if release.draft == true or release.prerelease == true then
        if opts.interactive then
            showInfo(T(_("OrbitReader is up to date (v%1)."), local_ver), 3)
        end
        return finish("up_to_date")
    end

    local tag_name = jsonStr(release.tag_name, null_sentinel)
    local cmp = OrbitUpdater.compareVersions(tag_name, local_ver)
    if cmp == nil then
        local msg = _("Latest GitHub release has an invalid version tag.")
        if opts.interactive then showInfo(msg) end
        return finish(nil, msg)
    end
    if cmp <= 0 then
        if opts.interactive then
            showInfo(T(_("OrbitReader is up to date (v%1)."), local_ver), 3)
        end
        return finish("up_to_date")
    end

    local remote_ver = tag_name:gsub("^[vV]", "")
    local zip_asset, sha_asset = findReleaseAssets(release)
    if not zip_asset then
        local msg = T(_("Release v%1 is missing orbitreader.koplugin.zip."), remote_ver)
        if opts.interactive then showInfo(msg) end
        return finish(nil, msg)
    end

    local notes = trimReleaseNotes(jsonStr(release.body, null_sentinel))
    local text = T(_("Current: v%1\nAvailable: v%2"), local_ver, remote_ver)
    if notes ~= "" then
        text = text .. "\n\n" .. notes
    end

    local function proceed()
        return OrbitUpdater.installRelease(release, {
            plugin_dir = plugin_dir,
            local_ver = local_ver,
            zip_asset = zip_asset,
            sha_asset = sha_asset,
            skip_restart_prompt = opts.skip_restart_prompt,
        })
    end

    if opts.auto_confirm then
        local ok, ierr = proceed()
        return finish(ok, ierr)
    end

    local box = ConfirmBox:new{
        text = text,
        ok_text = _("Update"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            proceed()
        end,
    }
    UIManager:show(box)
    return finish("prompted", box)
end

--- Quiet passive check during onReaderReady: never prompts to turn on Wi-Fi,
--- and runs at most once every 24 hours (86400s).
function OrbitUpdater.maybeAutoCheck(plugin)
    if not (plugin and plugin.getSetting and plugin:getSetting("auto_check_updates") == true) then
        return false
    end
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if not (ok_nm and NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline() == true) then
        return false
    end
    local last_ts = tonumber(plugin:getSetting("last_update_check_ts")) or 0
    if (os.time() - last_ts) < OrbitUpdater.CHECK_INTERVAL then
        return false
    end
    OrbitUpdater.checkForUpdates({ interactive = false, plugin = plugin })
    return true
end

return OrbitUpdater
