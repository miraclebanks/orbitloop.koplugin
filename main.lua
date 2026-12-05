--[[
OrbitLoop: loops books between your KOReader library and BookOrbit, both ways.

  BookOrbit -> KOReader: downloads every book in a chosen BookOrbit collection (or the whole
                         library) that isn't already in your KOReader library.
  KOReader -> BookOrbit: uploads books in your KOReader library folders that BookOrbit doesn't have.

Books are matched by KOReader's partial-MD5 fingerprint, the same one BookOrbit and its
official plugin use, so a book that exists on both sides is never transferred again.
Before uploading, a title search on the server catches the same book saved as a different
file (another edition or download), and those are skipped and listed instead.

Reading progress, highlights and ratings are left to the official BookOrbit plugin.
]]

local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local TextViewer = require("ui/widget/textviewer")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socket_url = require("socket.url")
local socketutil = require("socketutil")
local rapidjson = require("rapidjson")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")
local T = require("ffi/util").template

local BG_POLL = 2          -- seconds between checks on a background loop
local BG_TIMEOUT = 30 * 60 -- give up on a background loop after this long
local TITLE_RECHECK = 7 * 24 * 3600 -- automatic loops re-ask BookOrbit about a title weekly
local PLUGIN_VERSION = "orbitloop-1.6.1" -- keep in step with _meta.lua
local SETTINGS_FILE = "orbitloop.lua"
local MATCH_BATCH = 500
local MANIFEST_PAGE = 100
local MAX_SCAN_DEPTH = 12
local EVENT_GAP = 300 -- wake / Wi-Fi triggers loop at most once per 5 minutes
local OFFLINE_RETRY = 900 -- a scheduled loop that found no Wi-Fi tries again in 15 minutes
-- "How often" choices. Hour modes repeat after the last loop; the rest run at set times.
local SCHEDULE_MODES = {
    { "off", _("Off") },
    { "1h", _("Every hour"), 3600 },
    { "6h", _("Every 6 hours"), 6 * 3600 },
    { "12h", _("Every 12 hours"), 12 * 3600 },
    { "daily", _("Daily") },
    { "weekly", _("Weekly") },
    { "monthly", _("Monthly") },
}
local WEEKDAYS = { _("Sun"), _("Mon"), _("Tue"), _("Wed"), _("Thu"), _("Fri"), _("Sat") } -- os.date wday order
local WEEKDAYS_LONG = { _("Sunday"), _("Monday"), _("Tuesday"), _("Wednesday"), _("Thursday"), _("Friday"), _("Saturday") }
local SLOT_SEARCH_DAYS = 400 -- far enough to find any monthly slot

local OrbitLoop = WidgetContainer:extend{
    name = "orbitloop",
    is_doc_only = false,
}

----------------------------------------------------------------------------------------------
-- Small helpers
----------------------------------------------------------------------------------------------

local function isNull(v)
    return v == nil or v == rapidjson.null
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- "https://mirsbooks.site/" -> "https://mirsbooks.site/api/v1"
local function normalizeApiBase(input)
    local url = trim(input)
    if url == "" then return nil end
    if not url:match("^https?://") then url = "https://" .. url end
    url = url:gsub("/+$", "")
    url = url:gsub("/api/v1/koreader$", "/api/v1")
    if not url:match("/api/v1$") then url = url .. "/api/v1" end
    return url
end

local function originOf(api_base)
    return (api_base:gsub("/api/v1$", ""))
end

local function escape(s)
    return socket_url.escape(tostring(s))
end

-- Lowercase letters and digits only, so "The Name of the Wind" == "the-name-of-the-wind".
local function normTitle(s)
    return (tostring(s or ""):lower():gsub("[^%w]", ""))
end

-- Best guess at a book title from its file name.
-- "The Gathering Storm - Robert Jordan (2).epub" -> "The Gathering Storm"
local function titleFromFilename(name)
    local stem = name:gsub("%.[^%.]+$", "")
    stem = stem:gsub("%s*%(%d+%)$", "")
    stem = stem:gsub("_", " ")
    local before = stem:match("^(.-)%s+%-%s+[^%-]+$")
    if before and #before >= 2 then stem = before end
    return trim(stem)
end

-- Title keys for matching the same book saved as different files.
local MIN_PREFIX = 8

local function newTitleIndex()
    return { set = {}, list = {} }
end

local function indexAdd(index, title, path)
    local key = normTitle(title)
    if #key < 3 or index.set[key] then return end
    index.set[key] = path or true
    table.insert(index.list, key)
end

-- Same title, or one title is the start of the other ("Dune" / "Dune: Deluxe Edition").
-- Returns true plus the path that was indexed under the matching title.
local function indexHas(index, title)
    local key = normTitle(title)
    if #key < 3 then return false end
    if index.set[key] then return true, index.set[key] end
    if #key < MIN_PREFIX then return false end
    for _i, other in ipairs(index.list) do
        if #other >= MIN_PREFIX then
            if key:sub(1, #other) == other or other:sub(1, #key) == key then return true, index.set[other] end
        end
    end
    return false
end

-- KOReader's cover browser keeps each book's real title; use it when it's available.
local BookInfoManager
do
    local ok, mod = pcall(require, "bookinfomanager")
    if ok and type(mod) == "table" and mod.getBookInfo then BookInfoManager = mod end
end

local function titlesForFile(path, name)
    local titles = { titleFromFilename(name), (name:gsub("%.[^%.]+$", "")) }
    if BookInfoManager then
        local ok, info = pcall(BookInfoManager.getBookInfo, BookInfoManager, path)
        if ok and type(info) == "table" and type(info.title) == "string" and info.title ~= "" then
            table.insert(titles, info.title)
        end
    end
    return titles
end

-- What this device knows about a book: KOReader's book info when available, else the file name.
local function deviceMeta(path, name)
    local m = { authors = {} }
    if BookInfoManager then
        local ok, info = pcall(BookInfoManager.getBookInfo, BookInfoManager, path)
        if ok and type(info) == "table" then
            if type(info.title) == "string" and info.title ~= "" then m.title = info.title end
            if type(info.authors) == "string" then
                for a in info.authors:gmatch("[^\n]+") do table.insert(m.authors, trim(a)) end
            end
            if type(info.series) == "string" and info.series ~= "" then m.seriesName = info.series end
            if tonumber(info.series_index) then m.seriesIndex = tonumber(info.series_index) end
        end
    end
    if not m.title then m.title = titleFromFilename(name) end
    if #m.authors == 0 then
        local stem = name:gsub("%.[^%.]+$", ""):gsub("%s*%(%d+%)$", "")
        local author = stem:match("^.-%s+%-%s+([^%-]+)$")
        if author and trim(author) ~= "" then table.insert(m.authors, trim(author)) end
    end
    return m
end

local function serverMeta(item)
    local m = { title = not isNull(item.title) and item.title or nil, authors = {} }
    for _i, a in ipairs(type(item.authors) == "table" and item.authors or {}) do
        if not isNull(a) and a ~= "" then table.insert(m.authors, a) end
    end
    if not isNull(item.seriesName) and item.seriesName ~= "" then m.seriesName = item.seriesName end
    if not isNull(item.seriesIndex) then m.seriesIndex = tonumber(item.seriesIndex) end
    return m
end

-- A title that came from a file name rather than real metadata.
local function looksMessy(t)
    if not t or t == "" then return true end
    return t:find("_") ~= nil or t:lower():find("%.epub") ~= nil or t:lower():find("%.pdf") ~= nil
        or (t == t:lower() and t:find("%a") ~= nil) or (not t:find(" ") and #t > 15)
end

local function isUnknownAuthor(list)
    return #list == 0 or (#list == 1 and (list[1]:lower() == "unknown" or list[1]:lower() == "unknown author"))
end

-- Best of both: BookOrbit's details usually come from a metadata lookup, so they win when
-- both sides have a value, unless BookOrbit's looks like a file name. Gaps on either side
-- are filled from the other.
local function mergeMeta(dev, srv)
    local m = {}
    if looksMessy(srv.title) and not looksMessy(dev.title) then m.title = dev.title
    else m.title = srv.title or dev.title end
    m.authors = isUnknownAuthor(srv.authors) and dev.authors or srv.authors
    m.seriesName = srv.seriesName or dev.seriesName
    if srv.seriesName then m.seriesIndex = srv.seriesIndex or dev.seriesIndex
    else m.seriesIndex = dev.seriesIndex end
    return m
end

local function sameList(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local function seriesIndexText(n)
    if not n then return nil end
    if n == math.floor(n) then return tostring(math.floor(n)) end
    return tostring(n)
end

-- "Title - Author.epub", safe for any file system.
local function fileNameFor(meta, ext)
    local base = meta.title or "Untitled"
    if meta.authors and meta.authors[1] then base = base .. " - " .. meta.authors[1] end
    base = base:gsub("[/\\:%*%?\"<>|%c]", " "):gsub("%s+", " ")
    base = trim(base):sub(1, 150)
    return base .. "." .. ext
end

-- Keep a server-supplied relative path inside the download folder.
local function safeRelativePath(p)
    p = tostring(p or ""):gsub("\\", "/")
    local parts = {}
    for raw in p:gmatch("[^/]+") do
        if raw ~= "." and raw ~= ".." then
            local clean = raw:gsub("[%c<>:\"|%?%*]", "_")
            if clean ~= "" then table.insert(parts, clean) end
        end
    end
    return table.concat(parts, "/")
end

local function dirname(path)
    return path:match("^(.*)/[^/]*$") or "."
end

local function basename(path)
    return path:match("([^/]+)$") or path
end

local function makeDirs(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    local built = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do
        built = built .. "/" .. part
        if lfs.attributes(built, "mode") ~= "directory" then
            local ok = lfs.mkdir(built)
            if not ok and lfs.attributes(built, "mode") ~= "directory" then return false end
        end
    end
    return true
end

local function errorText(code, body)
    local msg = type(body) == "table" and not isNull(body.message) and body.message or nil
    if type(msg) == "table" then msg = table.concat(msg, ", ") end
    if type(code) == "number" then
        if code == 401 then return _("login was rejected (check username, password or API key)") end
        if code == 403 then return "not allowed" .. (msg and (": " .. tostring(msg)) or "") end
        return T(_("server error %1%2"), code, msg and (": " .. tostring(msg)) or "")
    end
    return tostring(code or _("network error"))
end

-- Turns a technical error into a plain-language explanation. Returns a grouping key, the
-- sentence to show, and whether the problem means the connection is gone (stop the loop).
local NETWORK_PATTERNS = {
    "no address associated", "host not found", "name or service not known", "nodename nor servname",
    "name resolution", "network is unreachable", "no route to host", "connection refused",
    "connection reset", "connection abort", "broken pipe", "timeout", "timed out", "closed",
    "network error", "ssl", "handshake",
}

local function friendlyError(raw)
    local low = tostring(raw or ""):lower()
    for _i, pat in ipairs(NETWORK_PATTERNS) do
        if low:find(pat, 1, true) then
            return "network", _("I couldn't reach your BookOrbit server. Usually that means Wi-Fi dropped or the device went to sleep partway through. Make sure Wi-Fi is on, then tap Loop now and I'll pick up where I left off."), true
        end
    end
    if low:find("login was rejected", 1, true) or low:find("not signed in", 1, true) then
        return "login", _("BookOrbit didn't accept the login. Check your username and password under Server & login."), true
    end
    if low:find("no api key", 1, true) then
        return "apikey", _("To send books to BookOrbit, add an API key under API key for uploads."), false
    end
    if low:find("not allowed", 1, true) and low:find("metadata", 1, true) then
        return "forbidden-meta", _("BookOrbit wouldn't let me change a book's details. Give your API key permission to edit metadata, or switch \"When the same book is on both sides\" to Match BookOrbit."), false
    end
    if low:find("not allowed", 1, true) then
        return "forbidden", _("BookOrbit wouldn't take the upload. Make sure your API key has write access and is allowed to upload to this library."), false
    end
    local code = low:match("server error (%d+)")
    if code == "404" then
        return "notfound", _("Your BookOrbit server didn't recognize the request. Double-check the server address under Server & login."), true
    end
    if code and tonumber(code) >= 500 then
        return "server", T(_("Your BookOrbit server ran into a problem (error %1). It might still be starting up, so give it a few minutes and try again."), code), true
    end
    if code == "413" then
        return "toobig", _("A book was too big for your server to accept."), false
    end
    if low:find("incomplete", 1, true) then
        return "incomplete", _("A download got cut off before it finished. It'll try again next time."), false
    end
    if low:find("can't create folder", 1, true) or low:find("can't write", 1, true) or low:find("can't save", 1, true) then
        return "disk", _("I couldn't save a book on this device. Check there's free space."), false
    end
    if low:find("can't read", 1, true) then
        return "read", _("I couldn't open a book file on this device to send it."), false
    end
    return "other:" .. low, T(_("Something unexpected happened: %1"), tostring(raw)), false
end

-- Group problems so the same issue shows once, with the books it affected.
local function addProblem(report, raw, book)
    local key, sentence, fatal = friendlyError(raw)
    local entry = report.problem_index[key]
    if not entry then
        entry = { sentence = sentence, books = {}, hide_books = (key == "network" or key == "login" or key == "apikey") }
        report.problem_index[key] = entry
        table.insert(report.problems, entry)
    end
    if book and book ~= "" then table.insert(entry.books, book) end
    return fatal
end

-- "about 3 min left" style estimate. done/total can be counts or bytes.
local function clock()
    if socket.gettime then return socket.gettime() end
    return os.time()
end

local function etaText(started, done, total)
    if not started or not done or not total or done <= 0 or total <= done then return "" end
    local elapsed = clock() - started
    if elapsed < 3 then return "" end
    local left = (total - done) * elapsed / done
    if left < 45 then return _("less than a minute left") end
    if left < 90 then return _("about a minute left") end
    local mins = math.floor(left / 60 + 0.5)
    if mins < 60 then return T(_("about %1 min left"), mins) end
    local h, m = math.floor(mins / 60), mins % 60
    if m == 0 then return T(_("about %1 h left"), h) end
    return T(_("about %1 h %2 min left"), h, m)
end

-- Progress line with an estimate on its own line when there is one.
local function withEta(text, started, done, total)
    local eta = etaText(started, done, total)
    if eta == "" then return text end
    return text .. "\n" .. eta
end

OrbitLoop._etaText = etaText -- for tests

-- dir/name, or dir/stem (2).ext etc. when that's taken.
local function freePath(dir, name)
    local dest = dir .. "/" .. name
    if not lfs.attributes(dest, "mode") then return dest end
    local stem, ext = name:match("^(.*)%.([^%.]+)$")
    if not stem then stem, ext = name, "" end
    for n = 2, 99 do
        dest = dir .. "/" .. T("%1 (%2)", stem, n) .. (ext ~= "" and ("." .. ext) or "")
        if not lfs.attributes(dest, "mode") then return dest end
    end
    return nil
end

local function removeEmptyDirs(dir, stop_at)
    while dir and dir ~= stop_at and dir:sub(1, #stop_at) == stop_at do
        local empty = true
        local ok, iter, obj = pcall(lfs.dir, dir)
        if not ok then return end
        for name in iter, obj do
            if name ~= "." and name ~= ".." then empty = false; break end
        end
        if not empty or not lfs.rmdir(dir) then return end
        dir = dirname(dir)
    end
end

OrbitLoop._freePath = freePath -- for tests

local function plural(n, one, many)
    return n == 1 and T(one, n) or T(many, n)
end

----------------------------------------------------------------------------------------------
-- Settings
----------------------------------------------------------------------------------------------

function OrbitLoop:init()
    self.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/" .. SETTINGS_FILE)
    self.s = self.store.data
    self.s.formats = self.s.formats or { "epub" }
    self.s.hash_cache = self.s.hash_cache or {}
    self.s.uploaded = self.s.uploaded or {}
    self.s.server_has = self.s.server_has or {}
    self.s.title_miss = self.s.title_miss or {}
    self.s.downloaded = self.s.downloaded or {}
    self:migrateSchedule()
    if self.s.ask_before_upload == nil then self.s.ask_before_upload = true end
    if self.ui and self.ui.menu then self.ui.menu:registerToMainMenu(self) end
    pcall(self.importKeyFile, self, true)

    OrbitLoop._instance = self
    if not OrbitLoop.started_once then
        OrbitLoop.started_once = true
        local unfinished = self.s.loop_running
        if unfinished then
            -- Last time a loop was still running when KOReader closed (or was force-closed).
            -- Don't start another one automatically; let the user open KOReader in peace.
            self.s.loop_running = nil
            self.s.skipped_start = (self.s.skipped_start or 0) + 1
            self:save()
            UIManager:scheduleIn(3, function()
                UIManager:show(InfoMessage:new{
                    text = _("OrbitLoop's last loop didn't finish, so I skipped the start-up loop this time. Tap Tools → OrbitLoop → Loop now when you're ready."),
                    timeout = 8,
                })
            end)
        elseif self.s.sync_on_start then
            UIManager:scheduleIn(20, function() (OrbitLoop._instance or self):autoLoop("start") end)
        end
    end
    self:scheduleNext()
end

function OrbitLoop:onCloseWidget()
    if OrbitLoop._instance == self then OrbitLoop._instance = nil end
end

----------------------------------------------------------------------------------------------
-- Schedule
----------------------------------------------------------------------------------------------

local function scheduleMode(key)
    for _i, m in ipairs(SCHEDULE_MODES) do
        if m[1] == key then return m end
    end
    return SCHEDULE_MODES[1]
end

local function isTimedMode(mode)
    return mode == "daily" or mode == "weekly" or mode == "monthly"
end

local function lastDayOfMonth(year, month)
    return os.date("*t", os.time{ year = year, month = month + 1, day = 0, hour = 12 }).day
end

local function ordinal(n)
    local suffix = "th"
    if n % 100 < 11 or n % 100 > 13 then
        suffix = ({ "st", "nd", "rd" })[n % 10] or "th"
    end
    return tostring(n) .. suffix
end

local function fmtTime(h, m)
    if G_reader_settings and G_reader_settings.readSetting and G_reader_settings:readSetting("twelve_hour_clock") then
        local hh = h % 12
        if hh == 0 then hh = 12 end
        return string.format("%d:%02d %s", hh, m, h < 12 and "AM" or "PM")
    end
    return string.format("%d:%02d", h, m)
end

local function sortedTimes(times)
    local list = {}
    for _i, t in ipairs(times or {}) do table.insert(list, { h = t.h, m = t.m }) end
    table.sort(list, function(a, b) return a.h * 60 + a.m < b.h * 60 + b.m end)
    return list
end

local function dayMatches(sch, t)
    if sch.mode == "daily" then return true end
    if sch.mode == "weekly" then
        for _i, d in ipairs(sch.days or {}) do
            if d == t.wday then return true end
        end
        return false
    end
    if sch.mode == "monthly" then
        if sch.mday == "last" then return t.day == lastDayOfMonth(t.year, t.month) end
        return t.day == (tonumber(sch.mday) or 1)
    end
    return false
end

-- The first set time strictly after `from` (direction 1), or the latest at or before it (-1).
local function findSlot(sch, from, direction)
    local times = sortedTimes(sch.times)
    if #times == 0 then return nil end
    if direction < 0 then
        local rev = {}
        for i = #times, 1, -1 do table.insert(rev, times[i]) end
        times = rev
    end
    local d0 = os.date("*t", from)
    for offset = 0, SLOT_SEARCH_DAYS do
        local day = os.date("*t", os.time{ year = d0.year, month = d0.month, day = d0.day + offset * direction, hour = 12 })
        if dayMatches(sch, day) then
            for _i, t in ipairs(times) do
                local ts = os.time{ year = day.year, month = day.month, day = day.day, hour = t.h, min = t.m, sec = 0 }
                if (direction > 0 and ts > from) or (direction < 0 and ts <= from) then return ts end
            end
        end
    end
    return nil
end
OrbitLoop._findSlot = findSlot -- for tests

function OrbitLoop:schedule()
    local sch = self.s.schedule
    if type(sch) ~= "table" then
        sch = { mode = "off" }
        self.s.schedule = sch
    end
    sch.mode = scheduleMode(sch.mode)[1]
    if type(sch.times) ~= "table" or #sch.times == 0 then sch.times = { { h = 21, m = 0 } } end
    if type(sch.days) ~= "table" or #sch.days == 0 then sch.days = { 1 } end
    if sch.mday ~= "last" then sch.mday = math.max(1, math.min(28, tonumber(sch.mday) or 1)) end
    return sch
end

-- Settings from before 1.6 used one interval in seconds.
function OrbitLoop:migrateSchedule()
    local old = self.s.sync_interval
    if not old or self.s.schedule then return end
    local ref = os.date("*t", self.s.last_sync or os.time())
    local sch = { mode = "off", times = { { h = ref.hour, m = ref.min } }, days = { ref.wday }, mday = 1 }
    if old <= 3600 then sch.mode = "1h"
    elseif old <= 6 * 3600 then sch.mode = "6h"
    elseif old <= 12 * 3600 then sch.mode = "12h"
    elseif old <= 24 * 3600 then sch.mode = "daily"
    else sch.mode = "weekly" end
    self.s.schedule = sch
    self.s.schedule_changed = os.time()
    self.s.sync_interval = nil
    self:save()
end

function OrbitLoop:scheduleOn()
    return self:schedule().mode ~= "off"
end

-- When the next scheduled loop should run, or nil when scheduled loops are off.
function OrbitLoop:nextRunTime(now)
    now = now or os.time()
    local sch = self:schedule()
    local mode = scheduleMode(sch.mode)
    if mode[3] then
        return math.max(now, (self.s.last_sync or 0) + mode[3])
    end
    if isTimedMode(sch.mode) then return findSlot(sch, now, 1) end
    return nil
end

-- Is a scheduled loop due (including one missed while asleep or offline)?
function OrbitLoop:scheduleDue(now)
    now = now or os.time()
    local sch = self:schedule()
    local mode = scheduleMode(sch.mode)
    local last = self.s.last_sync or 0
    if mode[3] then return now - last >= mode[3] end
    if not isTimedMode(sch.mode) then return false end
    local prev = findSlot(sch, now, -1)
    if not prev then return false end
    return prev > last and prev > (self.s.schedule_changed or 0)
end

function OrbitLoop:scheduleChanged()
    self.s.schedule_changed = os.time()
    self:save()
    self:scheduleNext()
end

function OrbitLoop:timesText()
    local parts = {}
    for _i, t in ipairs(sortedTimes(self:schedule().times)) do table.insert(parts, fmtTime(t.h, t.m)) end
    return table.concat(parts, ", ")
end

function OrbitLoop:daysText()
    local set = {}
    for _i, d in ipairs(self:schedule().days) do set[d] = true end
    local n = 0
    for _d in pairs(set) do n = n + 1 end
    if n == 7 then return _("every day") end
    if n == 5 and not set[1] and not set[7] then return _("weekdays") end
    if n == 2 and set[1] and set[7] then return _("weekends") end
    local names = {}
    for d = 1, 7 do if set[d] then table.insert(names, n == 1 and WEEKDAYS_LONG[d] or WEEKDAYS[d]) end end
    return table.concat(names, ", ")
end

function OrbitLoop:mdayText()
    local sch = self:schedule()
    if sch.mday == "last" then return _("last day") end
    return ordinal(sch.mday)
end

-- One line, e.g. "daily at 9:00 PM" or "Sun, Wed at 8:00, 21:00".
function OrbitLoop:scheduleSummary()
    local sch = self:schedule()
    local mode = scheduleMode(sch.mode)
    if sch.mode == "off" then return _("off") end
    if mode[3] then return mode[2]:lower() end
    if sch.mode == "daily" then return T(_("daily at %1"), self:timesText()) end
    if sch.mode == "weekly" then return T(_("%1 at %2"), self:daysText(), self:timesText()) end
    return T(_("monthly on the %1 at %2"), self:mdayText(), self:timesText())
end

function OrbitLoop:nextRunText()
    local next_at = self:nextRunTime()
    if not next_at then return _("Scheduled loops are off.") end
    local now = os.time()
    local when
    if next_at <= now + 60 then
        when = _("as soon as Wi-Fi is on")
    else
        local t = os.date("*t", next_at)
        local today = os.date("*t", now)
        local tomorrow = os.date("*t", now + 86400)
        local day
        if t.year == today.year and t.yday == today.yday then day = _("today")
        elseif t.year == tomorrow.year and t.yday == tomorrow.yday then day = _("tomorrow")
        else day = WEEKDAYS[t.wday] .. " " .. os.date("%b", next_at) .. " " .. t.day end
        when = day .. ", " .. fmtTime(t.hour, t.min)
    end
    return T(_("Next loop: %1"), when)
end

----------------------------------------------------------------------------------------------
-- Automatic loops
----------------------------------------------------------------------------------------------

-- reason: "start", "wake", "wifi" or "schedule". Runs only when Wi-Fi is already on.
function OrbitLoop:autoLoop(reason)
    pcall(self.importKeyFile, self, true)
    if self.syncing or not self:credentials() then return false end
    local now = os.time()
    local last = self.s.last_sync or 0
    if reason == "schedule" then
        if not self:scheduleDue(now) then return false end
    elseif reason ~= "start" and now - last < EVENT_GAP then
        return false
    end
    if not NetworkMgr:isOnline() then return false end
    self:syncNow(true)
    return true
end

-- One timer for the whole app, even though KOReader makes a new plugin instance whenever it
-- switches between the file browser and a book.
function OrbitLoop:scheduleNext()
    if OrbitLoop._timer then
        UIManager:unschedule(OrbitLoop._timer)
        OrbitLoop._timer = nil
    end
    local next_at = self:nextRunTime()
    if not next_at then return end
    local wait = next_at - os.time()
    if wait < 60 then wait = 60 end
    OrbitLoop._timer = function()
        OrbitLoop._timer = nil
        local inst = OrbitLoop._instance or self
        if not inst:autoLoop("schedule") and not inst.syncing then
            -- due but offline (or busy): look again soon instead of waiting for the next slot
            if inst:scheduleDue() then
                OrbitLoop._timer = function() OrbitLoop._timer = nil; inst:scheduleNext() end
                UIManager:scheduleIn(OFFLINE_RETRY, OrbitLoop._timer)
                return
            end
            inst:scheduleNext()
        end
    end
    UIManager:scheduleIn(wait, OrbitLoop._timer)
end

function OrbitLoop:onResume()
    -- Timers don't run while the device sleeps, so catch up on a missed scheduled loop too.
    UIManager:scheduleIn(10, function()
        if self.s.sync_on_wake and self:autoLoop("wake") then return end
        if self:scheduleOn() then self:autoLoop("schedule") end
    end)
end

function OrbitLoop:onNetworkConnected()
    UIManager:scheduleIn(5, function()
        if self.s.sync_on_wifi and self:autoLoop("wifi") then return end
        if self:scheduleOn() then self:autoLoop("schedule") end
    end)
end

function OrbitLoop:progress(text)
    if self.quiet then return true end
    return Trapper:info(text)
end

function OrbitLoop:lastLoopText()
    local last = self.s.last_sync
    if not last then return _("never") end
    local ago = os.time() - last
    if ago < 90 then return _("just now") end
    if ago < 3600 then return T(_("%1 min ago"), math.floor(ago / 60)) end
    if ago < 48 * 3600 then return T(_("%1 h ago"), math.floor(ago / 3600)) end
    return T(_("%1 days ago"), math.floor(ago / 86400))
end

function OrbitLoop:save()
    self.store:flush()
end

function OrbitLoop:homeDir()
    local home = G_reader_settings:readSetting("home_dir")
    if not home or lfs.attributes(home, "mode") ~= "directory" then
        home = Device.home_dir or DataStorage:getDataDir()
    end
    return home
end

function OrbitLoop:scanDirs()
    if type(self.s.scan_dirs) == "table" and #self.s.scan_dirs > 0 then return self.s.scan_dirs end
    return { self:homeDir() }
end

-- True when downloads land in their own folder (outside the library folders' roots), so the
-- folder itself tells OrbitLoop which books it brought in.
function OrbitLoop:downloadsSeparate()
    local dl = self:downloadDir()
    for _i, d in ipairs(self:scanDirs()) do
        if (d:gsub("/+$", "")) == dl then return false end
    end
    return true
end

-- Did OrbitLoop bring this file in? (Those are never sent back up.)
function OrbitLoop:isDownloaded(f)
    if f.hash and self.s.downloaded[f.hash] then return true end
    if self:downloadsSeparate() then
        local prefix = self:downloadDir() .. "/"
        return f.path:sub(1, #prefix) == prefix
    end
    return false
end

function OrbitLoop:downloadDir()
    return self.s.download_dir or self:homeDir()
end

-- Login for the KOReader catalog: this plugin's own, else the official BookOrbit plugin's.
----------------------------------------------------------------------------------------------
-- Setup file: drop orbitloop-key.txt on the device instead of typing the key
----------------------------------------------------------------------------------------------

local KEY_FILE_NAMES = { "orbitloop-key.txt", "orbitloop.txt", "bookorbit-key.txt" }

-- A bare line is the API key. Lines like "server = ...", "username = ...", "password = ..."
-- and "api_key = ..." fill in the login too.
local function parseKeyFile(text)
    local out = {}
    text = (text or ""):gsub("^\239\187\191", "") -- strip a UTF-8 BOM some editors add
    for raw in text:gmatch("[^\r\n]+") do
        local line = trim(raw)
        if line ~= "" and not line:match("^#") then
            local k, v = line:match("^([%w_ ]-)%s*[=:]%s*(.+)$")
            if k and not line:match("^https?://") then
                k = trim(k):lower():gsub("[%s_-]", "")
                v = trim(v)
                if k == "apikey" or k == "key" then out.api_key = v
                elseif k == "server" or k == "url" or k == "serverurl" then out.server_url = v
                elseif k == "username" or k == "user" then out.username = v
                elseif k == "password" or k == "pass" then out.password = v
                end
            elseif line:match("^https?://") then
                out.server_url = out.server_url or line
            elseif not out.api_key and not line:match("%s") then
                out.api_key = line
            end
        end
    end
    return out
end

function OrbitLoop:keyFileDirs()
    local dirs, seen = {}, {}
    local function add(d)
        if d and d ~= "" and not seen[d] and lfs.attributes(d, "mode") == "directory" then
            seen[d] = true
            table.insert(dirs, d)
        end
    end
    add(DataStorage:getDataDir())
    local home = self:homeDir()
    add(home)
    add(Device.home_dir)
    for _i, root in ipairs({ home, Device.home_dir, "/sdcard", "/storage/emulated/0", "/mnt/onboard", "/mnt/us" }) do
        if root then
            add(root)
            add(root .. "/Download")
            add(root .. "/Downloads")
        end
    end
    return dirs
end

function OrbitLoop:findKeyFile()
    for _i, dir in ipairs(self:keyFileDirs()) do
        for _j, name in ipairs(KEY_FILE_NAMES) do
            local path = dir .. "/" .. name
            if lfs.attributes(path, "mode") == "file" then return path end
        end
    end
end

-- Returns a short summary of what was loaded, or nil when there was no usable file.
function OrbitLoop:importKeyFile(quiet)
    local path = self:findKeyFile()
    if not path then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = parseKeyFile(f:read("*a"))
    f:close()

    local got = {}
    if data.api_key and data.api_key ~= "" then
        self.s.api_key = data.api_key
        table.insert(got, _("API key"))
    end
    if data.server_url and data.username and data.password then
        self.s.server_url = data.server_url
        self.s.username = data.username
        self.s.userkey = md5(data.password)
        table.insert(got, _("login"))
    elseif data.server_url then
        self.s.server_url = data.server_url
        table.insert(got, _("server address"))
    end
    if #got == 0 then
        if not quiet then
            UIManager:show(InfoMessage:new{ text = T(_("Found %1, but couldn't find an API key in it. Put just the key on the first line and try again."), path) })
        end
        return nil
    end
    self:save()

    -- The file holds a secret, so don't leave it lying around.
    local removed = os.remove(path)
    if not removed then
        local f2 = io.open(path, "wb")
        if f2 then f2:write(""); f2:close() end
    end

    local summary = table.concat(got, _(" and "))
    UIManager:show(InfoMessage:new{
        text = T(_("Got your %1 from %2. I deleted the file so the key isn't left on the device."), summary, path:match("[^/]+$")),
        timeout = quiet and 6 or nil,
    })
    return summary
end

function OrbitLoop:credentials()
    if self.s.server_url and self.s.username and self.s.userkey then
        return normalizeApiBase(self.s.server_url), self.s.username, self.s.userkey, "own"
    end
    local official = G_reader_settings:readSetting("bookorbit")
    if type(official) == "table" and official.server_url and official.username and official.userkey then
        return normalizeApiBase(official.server_url), official.username, official.userkey, "official"
    end
    return nil
end

function OrbitLoop:deviceId()
    local id = G_reader_settings:readSetting("device_id")
    if type(id) == "string" and id:match("^[A-Za-z0-9_-]+$") and #id <= 100 then return id end
    if not self.s.device_id then
        local hex = {}
        for _i = 1, 16 do hex[#hex + 1] = string.format("%02x", math.random(0, 255)) end
        self.s.device_id = table.concat(hex)
        self:save()
    end
    return self.s.device_id
end

function OrbitLoop:deviceInfo()
    return {
        deviceId = self:deviceId(),
        deviceModel = tostring(Device.model or "KOReader"):sub(1, 100),
        pluginVersion = PLUGIN_VERSION,
    }
end

----------------------------------------------------------------------------------------------
-- HTTP
----------------------------------------------------------------------------------------------

-- opts.auth: "koreader" (default) or "apikey"; opts.json: table body; opts.source/length:
-- streamed body; opts.sink: stream the response (for downloads); opts.file: long timeouts.
function OrbitLoop:request(method, path_or_url, opts)
    opts = opts or {}
    local api_base, username, userkey = self:credentials()
    if not api_base then return nil, _("not signed in") end
    local url = path_or_url:match("^https?://") and path_or_url
        or (path_or_url:match("^/api/") and (originOf(api_base) .. path_or_url))
        or (api_base .. path_or_url)

    local headers = { ["accept"] = "application/json" }
    if opts.auth == "apikey" then
        if not self.s.api_key or self.s.api_key == "" then return nil, _("no API key set") end
        headers["x-api-key"] = self.s.api_key
    else
        headers["x-auth-user"] = username
        headers["x-auth-key"] = userkey
    end
    for k, v in pairs(opts.headers or {}) do headers[k] = v end

    local source = opts.source
    if opts.json then
        local body = rapidjson.encode(opts.json)
        source = ltn12.source.string(body)
        headers["content-type"] = "application/json"
        headers["content-length"] = tostring(#body)
    elseif opts.length then
        headers["content-length"] = tostring(opts.length)
    end

    local chunks = {}
    local sink = opts.sink or ltn12.sink.table(chunks)
    if opts.file then
        -- Books can take a while on a slow server or Wi-Fi: generous per-block wait, 10 min cap.
        socketutil:set_timeout(30, 600)
    else
        socketutil:set_timeout(15, 60)
    end
    local code, _headers, status = socket.skip(1, http.request{
        url = url, method = method, headers = headers, source = source, sink = sink, redirect = false,
    })
    socketutil:reset_timeout()

    if type(code) ~= "number" then
        logger.warn("OrbitLoop: network error", status or code)
        return nil, tostring(status or code or "network error")
    end
    if opts.sink then
        if code >= 200 and code < 300 then return true, code end
        return nil, code
    end
    local raw = table.concat(chunks)
    local decoded
    if raw ~= "" then
        local ok, d = pcall(rapidjson.decode, raw)
        if ok then decoded = d end
    end
    if code < 200 or code >= 300 then return nil, code, decoded end
    return decoded or {}, code
end

----------------------------------------------------------------------------------------------
-- Local files
----------------------------------------------------------------------------------------------

function OrbitLoop:formatSet()
    local set = {}
    for _i, f in ipairs(self.s.formats) do set[f:lower()] = true end
    return set
end

function OrbitLoop:scanLocal()
    local exts = self:formatSet()
    local files, seen = {}, {}
    local function walk(dir, depth)
        if depth > MAX_SCAN_DEPTH then return end
        local ok, iter, obj = pcall(lfs.dir, dir)
        if not ok then return end
        for name in iter, obj do
            if name ~= "." and name ~= ".." and not name:match("^%.") then
                local path = dir .. "/" .. name
                local attr = lfs.attributes(path)
                if attr and attr.mode == "directory" then
                    if not name:match("%.sdr$") then walk(path, depth + 1) end
                elseif attr and attr.mode == "file" and not name:match("%.part$") then
                    local ext = name:match("%.([^%.]+)$")
                    if ext and exts[ext:lower()] and not seen[path] then
                        seen[path] = true
                        table.insert(files, { path = path, name = name, size = attr.size, mtime = attr.modification })
                    end
                end
            end
        end
    end
    for _i, dir in ipairs(self:scanDirs()) do
        walk((dir:gsub("/+$", "")), 0)
    end
    return files
end

-- Partial MD5, cached by path + size + modification time.
function OrbitLoop:hashOf(file)
    local c = self.s.hash_cache[file.path]
    if c and c.size == file.size and c.mtime == file.mtime then return c.hash end
    local ok, h = pcall(util.partialMD5, file.path)
    if not ok or not h then return nil end
    self.s.hash_cache[file.path] = { size = file.size, mtime = file.mtime, hash = h }
    return h
end

----------------------------------------------------------------------------------------------
-- Server -> device
----------------------------------------------------------------------------------------------

function OrbitLoop:pickFile(item)
    if type(item.files) ~= "table" then return nil end
    for _i, fmt in ipairs(self.s.formats) do
        for _j, f in ipairs(item.files) do
            if tostring(f.format):lower() == fmt:lower() then return f end
        end
    end
    return nil
end

function OrbitLoop:downloadOne(file, target)
    local dir = dirname(target)
    if not makeDirs(dir) then return nil, T(_("can't create folder %1"), dir) end
    local part = target .. ".part"
    local fh = io.open(part, "wb")
    if not fh then return nil, T(_("can't write %1"), part) end
    local url = not isNull(file.downloadUrl) and file.downloadUrl
        or ("/koreader/plugin/catalog/files/" .. tostring(file.id) .. "/download")
    local ok, err = self:request("GET", url, { sink = ltn12.sink.file(fh), file = true })
    if not ok then
        os.remove(part)
        return nil, errorText(err)
    end
    local size = lfs.attributes(part, "size")
    if not isNull(file.sizeBytes) and size ~= file.sizeBytes then
        os.remove(part)
        return nil, _("download was incomplete")
    end
    os.remove(target)
    local renamed = os.rename(part, target)
    if not renamed then return nil, T(_("can't save %1"), target) end
    return true
end

function OrbitLoop:pull(local_hashes, report, local_titles)
    if not self.s.download_collection_id and not self.s.download_whole_library then
        report.pull_skipped = true
        return true
    end
    local dl_root = self:downloadDir()
    -- "Only unfinished books": ask BookOrbit for unread and in-progress books only.
    local statuses = self.s.unfinished_in and { "unread", "reading" } or { false }
    local todo, queued = {}, {}
    if self:progress(_("Checking what's in BookOrbit…")) == false then return nil, "cancelled" end
    for _s, status in ipairs(statuses) do
    local cursor
    repeat
        local q = "?size=" .. MANIFEST_PAGE .. "&deviceId=" .. escape(self:deviceId())
        if self.s.download_collection_id then q = q .. "&collectionId=" .. tostring(self.s.download_collection_id) end
        if status then q = q .. "&readStatus=" .. status end
        if cursor then q = q .. "&cursor=" .. escape(cursor) end
        local page, code, body = self:request("GET", "/koreader/plugin/catalog/manifest" .. q)
        if not page then return nil, errorText(code, body) end
        for _i, item in ipairs(page.items or {}) do
            local file = self:pickFile(item)
            if file then
                local hash = not isNull(file.fileHash) and tostring(file.fileHash):lower() or nil
                if hash and (local_hashes[hash] or queued[hash]) then
                    if local_hashes[hash] then report.already_here = report.already_here + 1 end
                elseif local_titles and indexHas(local_titles, item.title) then
                    -- Same book, different file (another edition or download): don't make a copy.
                    report.same_title_here = report.same_title_here + 1
                    local _found, path = indexHas(local_titles, item.title)
                    if type(path) == "string" then table.insert(report.pairs, { path = path, item = item }) end
                else
                    if hash then queued[hash] = true end
                    table.insert(todo, { item = item, file = file, hash = hash })
                end
            end
        end
        cursor = page.hasNext == true and not isNull(page.nextCursor) and page.nextCursor or nil
    until not cursor
    end

    local dl_total, dl_done, t_dl = 0, 0, clock()
    for _i, t in ipairs(todo) do dl_total = dl_total + (tonumber(t.file.sizeBytes) or 0) end
    for i, t in ipairs(todo) do
        local item, file, hash = t.item, t.file, t.hash
        if self:progress(withEta(T(_("Bringing books into KOReader… %1 / %2\n\n%3"), i, #todo, item.title or ""),
                t_dl, dl_done, dl_total)) == false then
            return nil, "cancelled"
        end
        local ext = tostring(file.format or "epub"):lower()
        local target
        if self.s.download_folders == "author" then
            local rel = safeRelativePath(not isNull(file.devicePath) and file.devicePath or
                ((item.title or ("book-" .. tostring(item.id))) .. "." .. ext))
            if rel == "" then rel = "book-" .. tostring(item.id) .. "." .. ext end
            target = freePath(dirname(dl_root .. "/" .. rel), basename(rel))
        else
            -- Everything straight into one folder, named "Title - Author.ext".
            local name = item.title and fileNameFor(serverMeta(item), ext)
                or (not isNull(file.devicePath) and basename(tostring(file.devicePath)))
                or ("book-" .. tostring(item.id) .. "." .. ext)
            target = freePath(dl_root, name)
        end
        local ok, err
        if target then
            ok, err = self:downloadOne(file, target)
        else
            ok, err = nil, T(_("can't save %1"), item.title or "")
        end
        dl_done = dl_done + (tonumber(file.sizeBytes) or 0)
        if ok then
            report.downloaded = report.downloaded + 1
            if hash then
                local_hashes[hash] = target
                self.s.downloaded[hash] = true
            end
            local attr = lfs.attributes(target)
            if attr then
                local h = self:hashOf({ path = target, size = attr.size, mtime = attr.modification })
                if h then
                    local_hashes[h] = target
                    self.s.downloaded[h] = true
                end
            end
        else
            if addProblem(report, err, item.title) then
                report.stopped_early = true
                return nil, "handled"
            end
        end
    end
    return true
end

----------------------------------------------------------------------------------------------
-- Device -> server
----------------------------------------------------------------------------------------------

-- Returns the set of hashes BookOrbit already has.
function OrbitLoop:serverMatches(hashes)
    local matched = {}
    for i = 1, #hashes, MATCH_BATCH do
        local batch = {}
        for j = i, math.min(i + MATCH_BATCH - 1, #hashes) do table.insert(batch, hashes[j]) end
        local body = self:deviceInfo()
        body.hashes = batch
        local res, code, err_body = self:request("POST", "/koreader/plugin/match-check", { json = body })
        if not res then return nil, errorText(code, err_body) end
        for _k, m in ipairs(res.matches or {}) do
            if not isNull(m.hash) then matched[tostring(m.hash):lower()] = true end
        end
    end
    return matched
end

-- True when the server already has a book with this title (same book, different file).
function OrbitLoop:titleOnServer(name)
    local guess = titleFromFilename(name)
    local want = normTitle(guess)
    if #want < 3 then return false end
    local q = "?size=10&q=" .. escape(guess) .. "&deviceId=" .. escape(self:deviceId())
    local page = self:request("GET", "/koreader/plugin/catalog/manifest" .. q)
    if not page then return false end
    for _i, item in ipairs(page.items or {}) do
        local have = normTitle(item.title)
        if have ~= "" and (have == want or normTitle(name:gsub("%.[^%.]+$", "")):sub(1, #have) == have) then
            return true, item
        end
    end
    return false
end

function OrbitLoop:uploadOne(file)
    local fh = io.open(file.path, "rb")
    if not fh then return nil, _("can't read file") end
    local boundary = "----OrbitLoop" .. tostring(os.time()) .. tostring(math.random(100000, 999999))
    local filename = file.name:gsub("[\"\r\n]", "_")
    local head = "--" .. boundary .. "\r\n"
        .. "Content-Disposition: form-data; name=\"file\"; filename=\"" .. filename .. "\"\r\n"
        .. "Content-Type: application/octet-stream\r\n\r\n"
    local tail = "\r\n--" .. boundary .. "--\r\n"
    local size = lfs.attributes(file.path, "size") or file.size
    local source = ltn12.source.cat(ltn12.source.string(head), ltn12.source.file(fh), ltn12.source.string(tail))
    local res, code, body = self:request("POST", "/libraries/" .. tostring(self.s.upload_library_id) .. "/upload", {
        auth = "apikey",
        source = source,
        length = #head + size + #tail,
        headers = { ["content-type"] = "multipart/form-data; boundary=" .. boundary },
        file = true,
    })
    if res then return true end
    if code == 409 then return "exists" end
    return nil, errorText(code, body)
end

-- True when KOReader has this book marked finished (or read to the end).
local function finishedOnDevice(path)
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or not DocSettings then return false end
    if DocSettings.hasSidecarFile and not DocSettings:hasSidecarFile(path) then return false end
    local ok2, ds = pcall(DocSettings.open, DocSettings, path)
    if not ok2 or not ds then return false end
    local summary = ds:readSetting("summary")
    if type(summary) == "table" and summary.status == "complete" then return true end
    local pct = ds:readSetting("percent_finished")
    return type(pct) == "number" and pct >= 0.995
end

function OrbitLoop:push(local_files, report)
    if not self.s.upload_library_id or not self.s.api_key or self.s.api_key == "" then
        report.push_skipped = true
        return true
    end
    local dl_root = self:downloadDir()

    local hashes, by_hash = {}, {}
    for _i, f in ipairs(local_files) do
        if f.hash and not by_hash[f.hash] then
            by_hash[f.hash] = f
            table.insert(hashes, f.hash)
        end
    end
    if #hashes == 0 then return true end

    if self:progress(_("Checking which books BookOrbit already has…")) == false then return nil, "cancelled" end
    local matched, err = self:serverMatches(hashes)
    if not matched then return nil, err end

    local candidates = {}
    for _i, h in ipairs(hashes) do
        local f = by_hash[h]
        local in_dl = self:isDownloaded(f)
        if not matched[h] and not self.s.uploaded[h] and not in_dl then
            if self.s.unfinished_out and finishedOnDevice(f.path) then
                report.finished_kept = (report.finished_kept or 0) + 1
            else
                table.insert(candidates, f)
            end
        end
    end
    if #candidates == 0 then return true end

    local to_upload = {}
    local t_dupes = clock()
    for i, f in ipairs(candidates) do
        if self:progress(withEta(T(_("Looking for duplicates… %1 / %2"), i, #candidates), t_dupes, i - 1, #candidates)) == false then return nil, "cancelled" end
        local dup, server_item
        local miss = self.s.title_miss[f.hash]
        if self.s.server_has[f.hash] then
            dup = true
        elseif report.automatic and miss and os.time() - miss < TITLE_RECHECK then
            dup = false -- checked recently; "Loop now" checks again before anything is uploaded
        else
            dup, server_item = self:titleOnServer(f.name)
            if dup then
                self.s.server_has[f.hash] = true
                self.s.title_miss[f.hash] = nil
            else
                self.s.title_miss[f.hash] = os.time()
            end
            if i % 10 == 0 then self:save() end
        end
        if dup then
            report.same_title_there = report.same_title_there + 1
            if type(server_item) == "table" then table.insert(report.pairs, { path = f.path, item = server_item }) end
        else
            table.insert(to_upload, f)
        end
    end
    if #to_upload == 0 then return true end

    if self.s.ask_before_upload and report.automatic then
        -- Never pop a question on its own; the books wait for the next "Loop now".
        report.upload_declined = #to_upload
        return true
    end
    if self.s.ask_before_upload then
        local lines = {}
        for i = 1, math.min(#to_upload, 12) do table.insert(lines, "• " .. to_upload[i].name) end
        if #to_upload > 12 then table.insert(lines, T(_("…and %1 more"), #to_upload - 12)) end
        local go = Trapper:confirm(T(_("Upload to BookOrbit (%2)?\nNew books: %1\n\n%3"),
            #to_upload, self.s.upload_library_name or "?", table.concat(lines, "\n")), _("Not now"), _("Upload"))
        if not go then
            report.upload_declined = #to_upload
            return true
        end
    end

    local up_total, up_done, t_up = 0, 0, clock()
    for _i, f in ipairs(to_upload) do up_total = up_total + (f.size or 0) end
    for i, f in ipairs(to_upload) do
        if self:progress(withEta(T(_("Uploading to BookOrbit… %1 / %2\n\n%3"), i, #to_upload, f.name), t_up, up_done, up_total)) == false then
            return nil, "cancelled"
        end
        up_done = up_done + (f.size or 0)
        local ok, uerr = self:uploadOne(f)
        if ok == "exists" then
            report.already_there = report.already_there + 1
            self.s.uploaded[f.hash] = true
        elseif ok then
            report.uploaded = report.uploaded + 1
            self.s.uploaded[f.hash] = true
        else
            if addProblem(report, uerr, f.name) then
                report.stopped_early = true
                self:save()
                return nil, "handled"
            end
        end
        self:save()
    end
    return true
end

----------------------------------------------------------------------------------------------
-- Sync
----------------------------------------------------------------------------------------------

local function newReport(automatic)
    return {
        automatic = automatic, downloaded = 0, already_here = 0, same_title_here = 0, same_title_there = 0, uploaded = 0, already_there = 0,
        possible_dupes = {}, problems = {}, problem_index = {}, pairs = {},
        renamed = 0, updated_there = 0,
    }
end

-- Copy a table keeping only plain values, so it can be written to a file and read back.
local function plainCopy(v, depth)
    depth = depth or 0
    local t = type(v)
    if t == "string" or t == "number" or t == "boolean" then return v end
    if t ~= "table" or depth > 12 then return nil end
    local out = {}
    for k, x in pairs(v) do
        local kt = type(k)
        if kt == "string" or kt == "number" then out[k] = plainCopy(x, depth + 1) end
    end
    return out
end

-- The slow part of a loop: fingerprint local books, bring books in, send books out.
-- No pop-ups in here, so it can run in a background process.
function OrbitLoop:loopWork(report)
    if self:progress(_("Scanning your KOReader library…")) == false then error("cancelled") end
    local files = self:scanLocal()
    local local_hashes = {}
    local t0 = clock()
    for i, f in ipairs(files) do
        if i % 25 == 0 and self:progress(withEta(T(_("Fingerprinting books… %1 / %2"), i, #files), t0, i, #files)) == false then
            error("cancelled")
        end
        f.hash = self:hashOf(f)
        if f.hash then local_hashes[f.hash] = f.path end
        if i % 50 == 0 then self:save() end
    end
    self:save()

    local local_titles = newTitleIndex()
    for _i, f in ipairs(files) do
        if not self:isDownloaded(f) then
            for _j, t in ipairs(titlesForFile(f.path, f.name)) do indexAdd(local_titles, t, f.path) end
        end
    end

    local pulled, perr = self:pull(local_hashes, report, local_titles)
    if not pulled then error(perr) end

    local pushed, uerr = self:push(files, report)
    if not pushed then error(uerr) end
end

-- Wrap up a loop in the main process: rename/match books, save, refresh, tell the user.
function OrbitLoop:finishLoop(report, ok, err)
    self.s.loop_running = nil
    self.s.skipped_start = nil
    if ok then
        local rok, rerr = pcall(self.reconcilePairs, self, report)
        if not rok then ok, err = false, rerr end
    end
    if ok then self.s.last_sync = os.time() end
    self:save()
    self:scheduleNext()

    local FileManager = require("apps/filemanager/filemanager")
    if (report.downloaded > 0 or report.renamed > 0) and FileManager.instance then FileManager.instance:onRefresh() end

    if not ok then
        local msg = tostring(err):gsub("^.-:%d+: ", "")
        if msg == "cancelled" then return end
        if msg ~= "handled" then
            if addProblem(report, msg) then report.stopped_early = true end
        end
    end
    if report.automatic and #report.problems == 0 and report.downloaded == 0 and report.uploaded == 0
            and report.renamed == 0 and report.updated_there == 0 and not report.upload_declined then
        return
    end
    self:showReport(report)
end

function OrbitLoop:bgResultPath()
    return DataStorage:getSettingsDir() .. "/orbitloop-background.lua"
end

-- Automatic loops run in a separate process so KOReader keeps drawing and responding.
-- Returns false when a background process can't be started (the caller falls back).
function OrbitLoop:startBackgroundLoop()
    local ok_ffi, ffiutil = pcall(require, "ffi/util")
    local ok_dump, dump = pcall(require, "dump")
    if not ok_ffi or not ok_dump or type(ffiutil.runInSubProcess) ~= "function" then return false end

    local result_path = self:bgResultPath()
    os.remove(result_path)
    self:deviceId() -- make sure it's saved here, not only in the child
    local report = newReport(true)

    local worker = setmetatable({ quiet = true, save = function() end }, { __index = self })
    local pid = ffiutil.runInSubProcess(function()
        local wok, werr = pcall(worker.loopWork, worker, report)
        local result = {
            ok = wok, err = (not wok) and tostring(werr) or nil,
            report = plainCopy(report),
            hash_cache = plainCopy(worker.s.hash_cache),
            uploaded = plainCopy(worker.s.uploaded),
            server_has = plainCopy(worker.s.server_has),
            title_miss = plainCopy(worker.s.title_miss),
            downloaded = plainCopy(worker.s.downloaded),
        }
        local tmp = result_path .. ".part"
        local f = io.open(tmp, "wb")
        if f then
            f:write("return ", dump(result))
            f:close()
            os.rename(tmp, result_path)
        end
    end)
    if not pid then return false end

    OrbitLoop._bg = { pid = pid, started = os.time() }
    self.syncing = true
    self.s.loop_running = os.time()
    self:save()
    local function poll()
        local inst = OrbitLoop._instance or self
        local done = ffiutil.isSubProcessDone and ffiutil.isSubProcessDone(pid)
        if not done then
            if os.time() - OrbitLoop._bg.started > BG_TIMEOUT then
                if ffiutil.terminateSubProcess then pcall(ffiutil.terminateSubProcess, pid) end
            else
                UIManager:scheduleIn(BG_POLL, poll)
                return
            end
        end
        OrbitLoop._bg = nil
        self.syncing = false
        inst.syncing = false
        local loader = loadfile(result_path)
        os.remove(result_path)
        local rok, result = false, nil
        if loader then rok, result = pcall(loader) end
        if not rok or type(result) ~= "table" or type(result.report) ~= "table" then
            inst.s.loop_running = nil
            inst:save()
            inst:scheduleNext()
            UIManager:show(InfoMessage:new{
                text = _("The automatic loop stopped before it finished. Nothing was lost; tap Loop now to try again."),
                timeout = 6,
            })
            return
        end
        -- merge what the background process learned
        for k, v in pairs(result.hash_cache or {}) do inst.s.hash_cache[k] = v end
        for k, v in pairs(result.uploaded or {}) do inst.s.uploaded[k] = v end
        for k, v in pairs(result.server_has or {}) do inst.s.server_has[k] = v end
        for k, v in pairs(result.title_miss or {}) do inst.s.title_miss[k] = v end
        for k, v in pairs(result.downloaded or {}) do inst.s.downloaded[k] = v end
        local rep = result.report
        for k, v in pairs(newReport(true)) do if rep[k] == nil then rep[k] = v end end
        inst:finishLoop(rep, result.ok, result.err)
    end
    UIManager:scheduleIn(BG_POLL, poll)
    return true
end

-- Before 1.6.1, downloads went into BookOrbit/Author/Title folders inside the home folder.
-- Move those books into the home folder itself (once), keeping their reading progress.
function OrbitLoop:moveOldDownloads()
    if self.s.old_downloads_moved or self.s.download_dir or self.s.download_folders == "author" then return 0 end
    local home = self:homeDir()
    local old = home .. "/BookOrbit"
    if lfs.attributes(old, "mode") ~= "directory" then
        self.s.old_downloads_moved = true
        self:save()
        return 0
    end
    local saved = self.s.scan_dirs
    self.s.scan_dirs = { old }
    local ok_scan, files = pcall(self.scanLocal, self)
    self.s.scan_dirs = saved
    if not ok_scan then return 0 end
    local moved, left = 0, 0
    for _i, f in ipairs(files) do
        local h = self:hashOf(f)
        local dest = freePath(home, f.name)
        local ok = dest and self:moveBook(f.path, dest)
        if ok then
            moved = moved + 1
            if h then self.s.downloaded[h] = true end
            removeEmptyDirs(dirname(f.path), home)
        else
            left = left + 1
        end
    end
    if left == 0 then
        removeEmptyDirs(old, home)
        self.s.old_downloads_moved = true
    end
    self:save()
    if moved > 0 then
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then FileManager.instance:onRefresh() end
        UIManager:show(InfoMessage:new{
            text = plural(moved,
                _("I moved %1 book from the BookOrbit folder into your home folder. New books from BookOrbit go straight there now."),
                _("I moved %1 books from the BookOrbit folder into your home folder. New books from BookOrbit go straight there now.")),
            timeout = 6,
        })
    end
    return moved
end

function OrbitLoop:syncNow(automatic)
    pcall(self.importKeyFile, self, true)
    if not self:credentials() then
        if not automatic then
            UIManager:show(InfoMessage:new{ text = _("Sign in first: open Tools → OrbitLoop → Server & login, or sign in with the official BookOrbit plugin.") })
        end
        return
    end
    if OrbitLoop._bg then
        if not automatic then
            UIManager:show(InfoMessage:new{ text = _("A loop is already running in the background. I'll let you know when it's done."), timeout = 4 })
        end
        return
    end
    if self.syncing then return end
    pcall(self.moveOldDownloads, self)
    NetworkMgr:runWhenOnline(function()
        if automatic and self:startBackgroundLoop() then return end
        self.syncing = true
        self.s.loop_running = os.time()
        self:save()
        self.quiet = automatic and true or false
        Trapper:wrap(function()
            local report = newReport(automatic)
            local ok, err = pcall(self.loopWork, self, report)
            Trapper:reset()
            self.syncing = false
            self.quiet = false
            self:finishLoop(report, ok, err)
        end)
    end)
end

----------------------------------------------------------------------------------------------
-- Matching details when the same book is on both sides
----------------------------------------------------------------------------------------------

local MATCH_MODES = {
    { "keep", _("Leave both as they are") },
    { "bookorbit", _("Match BookOrbit (rename books on this device)") },
    { "device", _("Match this device (update BookOrbit)") },
    { "merge", _("Merge the best of both") },
}

function OrbitLoop:matchModeText()
    for _i, m in ipairs(MATCH_MODES) do
        if m[1] == (self.s.match_mode or "keep") then return m[2] end
    end
    return MATCH_MODES[1][2]
end

-- Rename a book the way KOReader's own file browser does, so reading progress, history
-- and collections follow it. Skips the book that's open right now.
-- Move a book the way KOReader's file browser does, so reading progress, history and
-- collections follow it. Skips the book that's open right now.
function OrbitLoop:moveBook(path, dest)
    if path == dest then return true, dest end
    if self.ui and self.ui.document and self.ui.document.file == path then return false end
    if not os.rename(path, dest) then return false end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and DocSettings.updateLocation then pcall(DocSettings.updateLocation, path, dest) end
    local ok_rh, ReadHistory = pcall(require, "readhistory")
    if ok_rh and ReadHistory and ReadHistory.updateItem then pcall(ReadHistory.updateItem, ReadHistory, path, dest) end
    local ok_rc, ReadCollection = pcall(require, "readcollection")
    if ok_rc and ReadCollection and ReadCollection.updateItem then pcall(ReadCollection.updateItem, ReadCollection, path, dest) end
    self.s.hash_cache[dest] = self.s.hash_cache[path]
    self.s.hash_cache[path] = nil
    return true, dest
end

function OrbitLoop:renameBook(path, new_name)
    if basename(path) == new_name then return true end
    local dest = freePath(dirname(path), new_name)
    if not dest then return false end
    return self:moveBook(path, dest)
end

function OrbitLoop:updateServerBook(book_id, srv, target)
    local body, changed = {}, false
    if target.title and target.title ~= srv.title then body.title = target.title; changed = true end
    if target.authors and #target.authors > 0 and not sameList(target.authors, srv.authors) then
        body.authors = target.authors; changed = true
    end
    if target.seriesName and target.seriesName ~= srv.seriesName then body.seriesName = target.seriesName; changed = true end
    if target.seriesIndex and target.seriesIndex ~= srv.seriesIndex then
        body.seriesIndex = seriesIndexText(target.seriesIndex); changed = true
    end
    if not changed then return true, false end
    local res, code, err_body = self:request("PATCH", "/books/" .. tostring(book_id) .. "/metadata",
        { auth = "apikey", json = body })
    if not res then return nil, errorText(code, err_body) end
    return true, true
end

function OrbitLoop:reconcilePairs(report)
    local mode = self.s.match_mode or "keep"
    if mode == "keep" or #report.pairs == 0 then return end
    local can_update_server = self.s.api_key and self.s.api_key ~= ""
    local seen = {}
    for _i, pair in ipairs(report.pairs) do
        local item = pair.item
        if not seen[pair.path] and lfs.attributes(pair.path, "mode") == "file" and item and not isNull(item.id) then
            seen[pair.path] = true
            local name = basename(pair.path)
            local dev, srv = deviceMeta(pair.path, name), serverMeta(item)
            local target = mode == "bookorbit" and srv or mode == "device" and dev or mergeMeta(dev, srv)

            if mode ~= "device" and target.title then
                local ext = name:match("%.([^%.]+)$") or "epub"
                local wanted = fileNameFor(target, ext)
                if wanted ~= name then
                    local ok = self:renameBook(pair.path, wanted)
                    if ok then report.renamed = report.renamed + 1 end
                end
            end
            if mode ~= "bookorbit" and can_update_server then
                local ok, updated_or_err = self:updateServerBook(item.id, srv, target)
                if ok and updated_or_err then
                    report.updated_there = report.updated_there + 1
                elseif not ok then
                    if addProblem(report, updated_or_err, item.title) then return end
                end
            end
        end
    end
    if mode ~= "bookorbit" and not can_update_server then report.match_needs_key = true end
end

----------------------------------------------------------------------------------------------
-- Duplicate cleanup
----------------------------------------------------------------------------------------------

-- Books OrbitLoop downloaded that are also in your library under the same title.
function OrbitLoop:findDuplicateDownloads()
    local dl_root = self:downloadDir()
    local files = self:scanLocal()
    local originals, downloaded = newTitleIndex(), {}
    for _i, f in ipairs(files) do
        f.hash = self:hashOf(f)
        if self:isDownloaded(f) then
            table.insert(downloaded, f)
        else
            for _j, t in ipairs(titlesForFile(f.path, f.name)) do indexAdd(originals, t) end
        end
    end
    -- the download folder may also sit outside the scanned folders
    if self:downloadsSeparate() and lfs.attributes(dl_root, "mode") == "directory" and #downloaded == 0 then
        local saved = self.s.scan_dirs
        self.s.scan_dirs = { dl_root }
        for _i, f in ipairs(self:scanLocal()) do table.insert(downloaded, f) end
        self.s.scan_dirs = saved
    end
    local dupes = {}
    for _i, f in ipairs(downloaded) do
        for _j, t in ipairs(titlesForFile(f.path, f.name)) do
            if indexHas(originals, t) then
                table.insert(dupes, f)
                break
            end
        end
    end
    table.sort(dupes, function(a, b) return a.name:lower() < b.name:lower() end)
    return dupes, dl_root
end


function OrbitLoop:deleteBookFile(path)
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and DocSettings.open then
        pcall(function() DocSettings:open(path):purge() end)
    end
    local removed = os.remove(path)
    self.s.hash_cache[path] = nil
    return removed and true or false
end

function OrbitLoop:showDuplicateCleanup()
    local dupes, dl_root = self:findDuplicateDownloads()
    if #dupes == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No duplicates found. Every book OrbitLoop brought in is one you didn't already have."),
        })
        return
    end
    local lines = {}
    for i = 1, math.min(#dupes, 15) do table.insert(lines, "• " .. dupes[i].name) end
    if #dupes > 15 then table.insert(lines, T(_("…and %1 more"), #dupes - 15)) end
    UIManager:show(ConfirmBox:new{
        text = plural(#dupes,
            _("I found %1 book OrbitLoop brought in that you already have under the same title."),
            _("I found %1 books OrbitLoop brought in that you already have under the same title."))
            .. "\n\n" .. _("Delete these extra copies? Your original copies stay, and OrbitLoop won't download them again. Reading progress saved on the extra copies is deleted with them.")
            .. "\n\n" .. table.concat(lines, "\n"),
        ok_text = _("Delete copies"),
        cancel_text = _("Keep them"),
        ok_callback = function()
            local removed, failed = 0, 0
            for _i, f in ipairs(dupes) do
                if self:deleteBookFile(f.path) then
                    removed = removed + 1
                    removeEmptyDirs(dirname(f.path), dl_root)
                else
                    failed = failed + 1
                end
            end
            self:save()
            local FileManager = require("apps/filemanager/filemanager")
            if FileManager.instance then FileManager.instance:onRefresh() end
            local msg = plural(removed, _("Deleted %1 extra copy."), _("Deleted %1 extra copies."))
            if failed > 0 then
                msg = msg .. "\n" .. plural(failed, _("I couldn't delete %1 file."), _("I couldn't delete %1 files."))
            end
            UIManager:show(InfoMessage:new{ text = msg })
        end,
    })
end

function OrbitLoop:reportTitle(r)
    if #r.problems == 0 then return _("OrbitLoop: all done!") end
    if r.stopped_early then return _("OrbitLoop stopped early") end
    return _("OrbitLoop: done, with a hiccup")
end

function OrbitLoop:reportText(r)
    local lines = {}
    -- BookOrbit -> KOReader
    if r.pull_skipped then
        table.insert(lines, _("Bringing books into KOReader is off. Pick a collection under \"Into KOReader from\" to turn it on."))
    elseif r.downloaded > 0 then
        table.insert(lines, plural(r.downloaded, _("%1 book came into KOReader."), _("%1 books came into KOReader."))
            .. (r.already_here > 0 and (" " .. plural(r.already_here, _("(%1 was already here.)"), _("(%1 were already here.)"))) or ""))
    elseif not r.stopped_early then
        table.insert(lines, self.s.unfinished_in and _("KOReader already has every unfinished book from your collection.")
            or _("KOReader already has everything from your collection."))
    end
    if r.same_title_here > 0 then
        table.insert(lines, plural(r.same_title_here,
            _("I skipped %1 book you already have here under the same title, so you don't get a second copy."),
            _("I skipped %1 books you already have here under the same title, so you don't get second copies.")))
    end
    -- KOReader -> BookOrbit
    if r.push_skipped then
        table.insert(lines, _("Sending books to BookOrbit is off. Add an API key and pick a library to turn it on."))
    elseif r.uploaded > 0 then
        table.insert(lines, plural(r.uploaded, _("%1 book went up to BookOrbit."), _("%1 books went up to BookOrbit.")))
    elseif r.upload_declined then
        -- covered below
    elseif r.stopped_early then
        table.insert(lines, _("I didn't get to sending books to BookOrbit this time."))
    elseif (r.finished_kept or 0) > 0 then
        table.insert(lines, _("BookOrbit already has every unfinished book from this device."))
    else
        table.insert(lines, _("BookOrbit already has every book from this device."))
    end
    if r.already_there > 0 then
        table.insert(lines, plural(r.already_there, _("%1 book was already in BookOrbit."), _("%1 books were already in BookOrbit.")))
    end
    if (r.finished_kept or 0) > 0 then
        table.insert(lines, plural(r.finished_kept,
            _("I left out %1 book you've finished here, since you only send unfinished books."),
            _("I left out %1 books you've finished here, since you only send unfinished books.")))
    end
    if r.upload_declined then
        table.insert(lines, plural(r.upload_declined,
            _("%1 new book is waiting to go to BookOrbit. Tap Loop now to look it over."),
            _("%1 new books are waiting to go to BookOrbit. Tap Loop now to look them over.")))
    end

    if r.renamed > 0 or r.updated_there > 0 then
        local parts = {}
        if r.renamed > 0 then table.insert(parts, plural(r.renamed, _("renamed %1 book here"), _("renamed %1 books here"))) end
        if r.updated_there > 0 then table.insert(parts, plural(r.updated_there, _("updated %1 in BookOrbit"), _("updated %1 in BookOrbit"))) end
        table.insert(lines, T(_("To keep matching books in step, I %1."), table.concat(parts, _(" and "))))
    end
    if r.match_needs_key then
        table.insert(lines, _("To update book details in BookOrbit, add an API key first."))
    end
    if r.same_title_there > 0 then
        table.insert(lines, plural(r.same_title_there,
            _("%1 book here is already in BookOrbit under the same title, so I didn't send a second copy."),
            _("%1 books here are already in BookOrbit under the same title, so I didn't send second copies.")))
    end

    if #r.problems > 0 then
        table.insert(lines, "")
        table.insert(lines, #r.problems == 1 and _("What went wrong:") or _("What went wrong:"))
        for _i, p in ipairs(r.problems) do
            local line = "• " .. p.sentence
            local n = #p.books
            if n > 0 and not p.hide_books then
                local shown = {}
                for j = 1, math.min(n, 3) do shown[j] = p.books[j] end
                local who = table.concat(shown, ", ")
                if n > 3 then who = T(_("%1 and %2 more"), who, n - 3) end
                line = line .. "\n   " .. T(_("Affected: %1"), who)
            end
            table.insert(lines, line)
        end
    end
    return table.concat(lines, "\n")
end

function OrbitLoop:showReport(r)
    local text = self:reportText(r)
    local _n, line_count = text:gsub("\n", "")
    if #r.problems == 0 and line_count < 6 then
        UIManager:show(InfoMessage:new{
            text = self:reportTitle(r) .. "\n\n" .. text,
            timeout = r.automatic and 6 or nil,
        })
    else
        -- Long or problem reports scroll and always have a Close button.
        UIManager:show(TextViewer:new{ title = self:reportTitle(r), text = text })
    end
end

----------------------------------------------------------------------------------------------
-- Menus
----------------------------------------------------------------------------------------------

function OrbitLoop:showLoginDialog()
    local api_base, username = self:credentials()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("BookOrbit server & KOReader login"),
        fields = {
            { text = self.s.server_url or (api_base and originOf(api_base)) or "", hint = _("Server address, e.g. https://mirsbooks.site") },
            { text = self.s.username or username or "", hint = _("KOReader username (BookOrbit → Settings → KOReader)") },
            { text = "", hint = _("KOReader password"), text_type = "password" },
        },
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local f = dialog:getFields()
                local base = normalizeApiBase(f[1])
                if not base or trim(f[2]) == "" or f[3] == "" then
                    UIManager:show(InfoMessage:new{ text = _("Fill in all three fields.") })
                    return
                end
                self.s.server_url = originOf(base)
                self.s.username = trim(f[2])
                self.s.userkey = md5(f[3])
                self:save()
                UIManager:close(dialog)
                NetworkMgr:runWhenOnline(function()
                    local ok, code, body = self:request("GET", "/koreader/users/auth")
                    UIManager:show(InfoMessage:new{
                        text = ok and _("Signed in to BookOrbit.") or T(_("Couldn't sign in: %1"), errorText(code, body)),
                    })
                end)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function OrbitLoop:showTextSetting(title, hint, current, on_save, description)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = current or "",
        input_hint = hint,
        description = description,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                on_save(dialog:getInputText())
                UIManager:close(dialog)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- section: "libraries" or "collections"
function OrbitLoop:chooseFromServer(section, title, extra_buttons, on_pick)
    NetworkMgr:runWhenOnline(function()
        local res, code, body = self:request("GET", "/koreader/plugin/catalog/sections/" .. section)
        if not res then
            UIManager:show(InfoMessage:new{ text = T(_("Couldn't load the list: %1"), errorText(code, body)) })
            return
        end
        local dialog
        local buttons = {}
        for _i, b in ipairs(extra_buttons or {}) do
            table.insert(buttons, {{ text = b.text, callback = function() UIManager:close(dialog); b.callback() end }})
        end
        for _i, entry in ipairs(res.items or {}) do
            local id = tonumber(entry.id)
            local name = not isNull(entry.title) and entry.title or (not isNull(entry.name) and entry.name) or tostring(entry.id)
            if id then
                table.insert(buttons, {{ text = name, callback = function() UIManager:close(dialog); on_pick(id, name) end }})
            end
        end
        if #buttons == 0 then
            UIManager:show(InfoMessage:new{ text = _("Nothing to choose from yet. Create one in BookOrbit first.") })
            return
        end
        dialog = ButtonDialog:new{ title = title, buttons = buttons }
        UIManager:show(dialog)
    end)
end

local function note(text)
    return { text = text, enabled_func = function() return false end }
end

function OrbitLoop:pickTime(h, m, title, on_set)
    local ok, DateTimeWidget = pcall(require, "ui/widget/datetimewidget")
    if not ok then return end
    UIManager:show(DateTimeWidget:new{
        hour = h, min = m,
        ok_text = _("Set time"),
        title_text = title,
        callback = function(t) on_set(t.hour, t.min) end,
    })
end

function OrbitLoop:timesMenu(parent, items)
    items = items or {}
    for i = #items, 1, -1 do items[i] = nil end
    local function redraw(tm)
        self:timesMenu(parent, items)
        if tm and tm.updateItems then tm:updateItems() end
        if parent then self:whenMenu(parent) end
    end
    local sch = self:schedule()
    for _i, t in ipairs(sortedTimes(sch.times)) do
        local h, m = t.h, t.m
        table.insert(items, {
            text = fmtTime(h, m),
            keep_menu_open = true,
            callback = function(tm)
                self:pickTime(h, m, _("Change loop time"), function(nh, nm)
                    for _j, x in ipairs(sch.times) do
                        if x.h == h and x.m == m then x.h, x.m = nh, nm; break end
                    end
                    self:scheduleChanged()
                    redraw(tm)
                end)
            end,
            hold_callback = function(tm)
                if #sch.times <= 1 then
                    UIManager:show(InfoMessage:new{ text = _("Keep at least one time. Set How often to Off to stop scheduled loops."), timeout = 4 })
                    return
                end
                for j, x in ipairs(sch.times) do
                    if x.h == h and x.m == m then table.remove(sch.times, j); break end
                end
                self:scheduleChanged()
                redraw(tm)
            end,
        })
    end
    items[#items].separator = true
    table.insert(items, {
        text = _("+ Add a time"),
        keep_menu_open = true,
        callback = function(tm)
            self:pickTime(12, 0, _("Add a loop time"), function(nh, nm)
                for _j, x in ipairs(sch.times) do
                    if x.h == nh and x.m == nm then return end
                end
                table.insert(sch.times, { h = nh, m = nm })
                self:scheduleChanged()
                redraw(tm)
            end)
        end,
    })
    table.insert(items, note(_("Tap a time to change it. Hold a time to remove it.")))
    return items
end

function OrbitLoop:daysMenu(parent)
    local sch = self:schedule()
    local items = {}
    local function setDays(list, tm)
        sch.days = list
        self:scheduleChanged()
        if tm and tm.updateItems then tm:updateItems() end
        if parent then self:whenMenu(parent) end
    end
    local function has(d)
        for _i, x in ipairs(sch.days) do if x == d then return true end end
        return false
    end
    for _i, preset in ipairs({
        { _("Every day"), { 1, 2, 3, 4, 5, 6, 7 } },
        { _("Weekdays"), { 2, 3, 4, 5, 6 } },
        { _("Weekends"), { 1, 7 } },
    }) do
        table.insert(items, {
            text = preset[1],
            keep_menu_open = true,
            callback = function(tm)
                local copy = {}
                for _j, d in ipairs(preset[2]) do table.insert(copy, d) end
                setDays(copy, tm)
            end,
        })
    end
    items[#items].separator = true
    for d = 1, 7 do
        table.insert(items, {
            text = WEEKDAYS_LONG[d],
            keep_menu_open = true,
            checked_func = function() return has(d) end,
            callback = function(tm)
                local list = {}
                for _j, x in ipairs(sch.days) do if x ~= d then table.insert(list, x) end end
                if not has(d) then table.insert(list, d) end
                if #list == 0 then return end -- keep at least one day
                table.sort(list)
                setDays(list, tm)
            end,
        })
    end
    return items
end

function OrbitLoop:mdayMenu(parent)
    local sch = self:schedule()
    local items = {}
    local function choose(v)
        return function()
            sch.mday = v
            self:scheduleChanged()
            if parent then self:whenMenu(parent) end
        end
    end
    for n = 1, 28 do
        table.insert(items, {
            text = ordinal(n),
            radio = true,
            checked_func = function() return sch.mday == n end,
            callback = choose(n),
        })
    end
    table.insert(items, {
        text = _("Last day of the month"),
        radio = true,
        checked_func = function() return sch.mday == "last" end,
        callback = choose("last"),
    })
    return items
end

function OrbitLoop:whenMenu(items)
    items = items or {}
    for i = #items, 1, -1 do items[i] = nil end
    local sch = self:schedule()
    local function event(key, label)
        return {
            text = label,
            checked_func = function() return self.s[key] == true end,
            callback = function() self.s[key] = not self.s[key] or nil; self:save() end,
        }
    end
    table.insert(items, note(_("Also loop when:")))
    table.insert(items, event("sync_on_start", _("KOReader starts")))
    table.insert(items, event("sync_on_wake", _("The device wakes up")))
    local wifi = event("sync_on_wifi", _("Wi-Fi connects"))
    wifi.separator = true
    table.insert(items, wifi)

    local how = {}
    for _i, m in ipairs(SCHEDULE_MODES) do
        local key = m[1]
        table.insert(how, {
            text = m[2],
            radio = true,
            checked_func = function() return sch.mode == key end,
            callback = function()
                sch.mode = key
                self:scheduleChanged()
                self:whenMenu(items)
            end,
        })
    end
    table.insert(items, {
        text_func = function() return T(_("How often: %1"), scheduleMode(sch.mode)[2]) end,
        sub_item_table = how,
    })
    if isTimedMode(sch.mode) then
        table.insert(items, {
            text_func = function() return T(_("Times: %1"), self:timesText()) end,
            sub_item_table_func = function() return self:timesMenu(items) end,
        })
    end
    if sch.mode == "weekly" then
        table.insert(items, {
            text_func = function() return T(_("Days: %1"), self:daysText()) end,
            sub_item_table_func = function() return self:daysMenu(items) end,
        })
    end
    if sch.mode == "monthly" then
        table.insert(items, {
            text_func = function() return T(_("Day of month: %1"), self:mdayText()) end,
            sub_item_table_func = function() return self:mdayMenu(items) end,
        })
    end
    items[#items].separator = true
    table.insert(items, {
        text_func = function() return self:nextRunText() end,
        enabled_func = function() return false end,
    })
    table.insert(items, {
        text_func = function() return T(_("Last loop: %1"), self:lastLoopText()) end,
        enabled_func = function() return false end,
        separator = true,
    })
    table.insert(items, note(_("Automatic loops run in the background and only when Wi-Fi is on. A sleeping device can't wake itself, so a missed loop runs once when it wakes or Wi-Fi comes back.")))
    return items
end

local UNFINISHED = {
    { "off", _("Off") },
    { "in", _("Into KOReader") },
    { "out", _("Into BookOrbit") },
    { "both", _("Both") },
}

function OrbitLoop:unfinishedKey()
    if self.s.unfinished_in and self.s.unfinished_out then return "both" end
    if self.s.unfinished_in then return "in" end
    if self.s.unfinished_out then return "out" end
    return "off"
end

function OrbitLoop:unfinishedMenu()
    local items = {}
    for _i, u in ipairs(UNFINISHED) do
        local key = u[1]
        table.insert(items, {
            text = u[2],
            radio = true,
            checked_func = function() return self:unfinishedKey() == key end,
            callback = function()
                self.s.unfinished_in = (key == "in" or key == "both") or nil
                self.s.unfinished_out = (key == "out" or key == "both") or nil
                self:save()
            end,
        })
    end
    items[#items].separator = true
    table.insert(items, note(_("Into KOReader: only books marked unread or reading in BookOrbit come over. Into BookOrbit: books you've finished in KOReader stay here. Books already on both sides aren't touched.")))
    return items
end

function OrbitLoop:matchMenu()
    local items = {}
    for _i, m in ipairs(MATCH_MODES) do
        local key = m[1]
        table.insert(items, {
            text = m[2],
            radio = true,
            checked_func = function() return (self.s.match_mode or "keep") == key end,
            callback = function() self.s.match_mode = key ~= "keep" and key or nil; self:save() end,
        })
    end
    items[#items].separator = true
    table.insert(items, {
        text = _("Applies when OrbitLoop finds the same book on both sides as different files. Match BookOrbit renames the book here to BookOrbit's title and author. Match this device sends this device's title, author and series to BookOrbit. Merge keeps BookOrbit's details unless they look like a file name, and fills in anything missing on either side. Updating BookOrbit needs an API key that can edit metadata."),
        enabled_func = function() return false end,
    })
    return items
end

function OrbitLoop:whatMenu()
    return {
        {
            text_func = function()
                if self.s.download_whole_library then return _("Into KOReader from: whole library") end
                return T(_("Into KOReader from: %1"), self.s.download_collection_name or _("off"))
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:chooseFromServer("collections", _("Which BookOrbit collection should loop into KOReader?"), {
                    { text = _("Off (don't download)"), callback = function()
                        self.s.download_collection_id, self.s.download_collection_name = nil, nil
                        self.s.download_whole_library = nil; self:save()
                        if tm then tm:updateItems() end
                    end },
                    { text = _("Whole library (uses a lot of data)"), callback = function()
                        self.s.download_collection_id, self.s.download_collection_name = nil, nil
                        self.s.download_whole_library = true; self:save()
                        if tm then tm:updateItems() end
                    end },
                }, function(id, name)
                    self.s.download_collection_id, self.s.download_collection_name = id, name
                    self.s.download_whole_library = nil
                    self:save()
                    if tm then tm:updateItems() end
                end)
            end,
        },
        {
            text_func = function()
                return T(_("Into BookOrbit library: %1"), self.s.upload_library_name or _("not chosen"))
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:chooseFromServer("libraries", _("Which BookOrbit library should new KOReader books go into?"), {
                    { text = _("Don't upload"), callback = function()
                        self.s.upload_library_id, self.s.upload_library_name = nil, nil; self:save()
                        if tm then tm:updateItems() end
                    end },
                }, function(id, name)
                    self.s.upload_library_id, self.s.upload_library_name = id, name
                    self:save()
                    if tm then tm:updateItems() end
                end)
            end,
            separator = true,
        },
        {
            text_func = function()
                local key = self:unfinishedKey()
                for _i, u in ipairs(UNFINISHED) do if u[1] == key then return T(_("Only unfinished books: %1"), u[2]) end end
            end,
            sub_item_table_func = function() return self:unfinishedMenu() end,
        },
        {
            text_func = function() return T(_("Same book on both sides: %1"), self:matchModeText()) end,
            sub_item_table_func = function() return self:matchMenu() end,
        },
        {
            text_func = function() return T(_("File types: %1"), table.concat(self.s.formats, ", ")) end,
            keep_menu_open = true,
            callback = function(tm)
                self:showTextSetting(_("File types to sync"), _("e.g. epub, pdf"), table.concat(self.s.formats, ", "), function(v)
                    local list = {}
                    for f in tostring(v):gmatch("[%w]+") do table.insert(list, f:lower()) end
                    if #list > 0 then self.s.formats = list; self:save() end
                    if tm then tm:updateItems() end
                end)
            end,
        },
        {
            text_func = function() return T(_("Ask before uploading: %1"), self.s.ask_before_upload and _("Yes") or _("No")) end,
            sub_item_table = {
                {
                    text = _("Yes"),
                    radio = true,
                    checked_func = function() return self.s.ask_before_upload == true end,
                    callback = function() self.s.ask_before_upload = true; self:save() end,
                },
                {
                    text = _("No"),
                    radio = true,
                    checked_func = function() return not self.s.ask_before_upload end,
                    callback = function() self.s.ask_before_upload = false; self:save() end,
                },
                note(_("With Yes, Loop now shows the list before anything goes up, and automatic loops leave new books waiting for you.")),
            },
        },
    }
end

function OrbitLoop:foldersMenu()
    return {
        {
            text_func = function()
                return T(_("KOReader library folders: %1"), table.concat(self:scanDirs(), ", "))
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:showTextSetting(_("KOReader library folders"), _("One folder per line"),
                    table.concat(self:scanDirs(), "\n"), function(v)
                        local dirs = {}
                        for raw in tostring(v):gmatch("[^\r\n,]+") do
                            local line = trim(raw)
                            if line ~= "" then table.insert(dirs, (line:gsub("/+$", ""))) end
                        end
                        self.s.scan_dirs = #dirs > 0 and dirs or nil
                        self:save()
                        if tm then tm:updateItems() end
                    end, _("Your KOReader library: books in these folders (and subfolders) go to BookOrbit if it doesn't have them."))
            end,
        },
        {
            text_func = function()
                return T(_("Save downloads in: %1"), self.s.download_dir or _("home folder"))
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:showTextSetting(_("Download folder"), _("Folder path (leave empty for the home folder)"),
                    self.s.download_dir or "", function(v)
                        v = trim(v):gsub("/+$", "")
                        self.s.download_dir = v ~= "" and v or nil
                        self:save()
                        if tm then tm:updateItems() end
                    end, T(_("Books from BookOrbit are saved here. Leave it empty to use KOReader's home folder (%1)."), self:homeDir()))
            end,
        },
        {
            text_func = function()
                return T(_("Download folders: %1"), self.s.download_folders == "author" and _("Author folders") or _("None"))
            end,
            sub_item_table = {
                {
                    text = _("None (all books in one folder)"),
                    radio = true,
                    checked_func = function() return self.s.download_folders ~= "author" end,
                    callback = function() self.s.download_folders = nil; self:save() end,
                },
                {
                    text = _("Author folders (Author/Title.epub)"),
                    radio = true,
                    checked_func = function() return self.s.download_folders == "author" end,
                    callback = function() self.s.download_folders = "author"; self:save() end,
                },
                note(_("Books are named \"Title - Author.epub\". If a name is taken, OrbitLoop adds a number instead of replacing anything. Changing this only affects new downloads.")),
            },
        },
    }
end

function OrbitLoop:accountMenu()
    return {
        {
            text_func = function()
                local api_base, _u, _k, which = self:credentials()
                if not api_base then return _("Server & login: not set") end
                return which == "official" and T(_("Server & login: using BookOrbit plugin (%1)"), originOf(api_base))
                    or T(_("Server & login: %1"), originOf(api_base))
            end,
            keep_menu_open = true,
            callback = function() self:showLoginDialog() end,
        },
        {
            text_func = function()
                return (self.s.api_key and self.s.api_key ~= "") and _("API key for uploads: set") or _("API key for uploads: not set")
            end,
            keep_menu_open = true,
            callback = function(tm)
                self:showTextSetting(_("BookOrbit API key"), _("Paste your API key"), self.s.api_key, function(v)
                    self.s.api_key = trim(v)
                    self:save()
                    if tm then tm:updateItems() end
                end, _("Create one in BookOrbit: Settings → Account → API keys. Give it write access."))
            end,
        },
        {
            text = _("Load key from a file"),
            keep_menu_open = true,
            callback = function(tm)
                if self:importKeyFile(false) then
                    if tm then tm:updateItems() end
                else
                    UIManager:show(InfoMessage:new{
                        text = _("No key file found yet.\n\nMake a text file called orbitloop-key.txt with your API key on the first line and put it in the koreader folder or the Download folder on this device. You can copy it over USB, BooxDrop, or download it in the browser.\n\nOrbitLoop picks it up here, when KOReader starts, and before each loop, then deletes it.\n\nYou can add your login too, one per line:\nserver = https://your-server\nusername = you\npassword = your password"),
                    })
                end
            end,
        },
    }
end

function OrbitLoop:cleanupMenu()
    return {
        {
            text = _("Remove duplicate copies"),
            keep_menu_open = true,
            callback = function() self:showDuplicateCleanup() end,
        },
        {
            text = _("Forget upload history"),
            keep_menu_open = true,
            callback = function()
                self.s.uploaded = {}
                self.s.server_has = {}
                self.s.title_miss = {}
                self:save()
                UIManager:show(InfoMessage:new{ text = _("Done. Books you delete from BookOrbit can go back up on the next loop."), timeout = 3 })
            end,
        },
    }
end

function OrbitLoop:addToMainMenu(menu_items)
    menu_items.orbitloop = {
        text = _("OrbitLoop"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function() return T(_("Loop now (last: %1)"), self:lastLoopText()) end,
                callback = function() self:syncNow(false) end,
                separator = true,
            },
            {
                text = _("What to loop"),
                sub_item_table_func = function() return self:whatMenu() end,
            },
            {
                text_func = function()
                    local on = {}
                    if self:scheduleOn() then table.insert(on, self:scheduleSummary()) end
                    if self.s.sync_on_start then table.insert(on, _("on start")) end
                    if self.s.sync_on_wake then table.insert(on, _("on wake")) end
                    if self.s.sync_on_wifi then table.insert(on, _("on Wi-Fi")) end
                    return T(_("When to loop: %1"), #on > 0 and table.concat(on, "; ") or _("only when you tap Loop now"))
                end,
                sub_item_table_func = function() return self:whenMenu() end,
                separator = true,
            },
            {
                text = _("Folders"),
                sub_item_table_func = function() return self:foldersMenu() end,
            },
            {
                text = _("Account"),
                sub_item_table_func = function() return self:accountMenu() end,
            },
            {
                text = _("Clean-up"),
                sub_item_table_func = function() return self:cleanupMenu() end,
            },
        },
    }
end

return OrbitLoop
