"""Runs the plugin's sync against a fake BookOrbit server, with KOReader modules stubbed."""
import hashlib, json, os, shutil, tempfile, time
os.environ["TZ"] = "UTC"; time.tzset()
from lupa import LuaRuntime

ROOT = tempfile.mkdtemp()
HOME = os.path.join(ROOT, "books")
os.makedirs(os.path.join(HOME, "Author X", "Book A"), exist_ok=True)
os.makedirs(os.path.join(HOME, "misc"), exist_ok=True)
os.makedirs(os.path.join(HOME, "thing.sdr"), exist_ok=True)

def write(p, data):
    with open(p, "wb") as f: f.write(data)

def partial_md5(path):
    h = hashlib.md5(); size = os.path.getsize(path)
    with open(path, "rb") as f:
        for i in range(-1, 11):
            pos = 0 if i == -1 else 1024 << (2 * i)
            if pos >= size: break
            f.seek(pos); h.update(f.read(1024))
    return h.hexdigest()

# Local books
write(os.path.join(HOME, "Author X", "Book A", "Book A - Author X.epub"), b"A" * 5000)   # already on server (same hash)
write(os.path.join(HOME, "misc", "New Story - Someone.epub"), b"N" * 7000)              # brand new -> upload
write(os.path.join(HOME, "misc", "Dune - Frank Herbert (2).epub"), b"D2" * 4000)        # same title on server -> skip
write(os.path.join(HOME, "misc", "notes.pdf"), b"P" * 3000)
write(os.path.join(HOME, "misc", "Twin Title - Some Author.epub"), b"T1" * 3000)            # same title as a server book, different file                              # pdf not synced
write(os.path.join(HOME, "thing.sdr", "x.epub"), b"S" * 100)                             # inside .sdr -> ignored

HASH_A = partial_md5(os.path.join(HOME, "Author X", "Book A", "Book A - Author X.epub"))
SERVER_ONLY = b"Z" * 9000
HASH_Z = hashlib.md5()
tmpz = os.path.join(ROOT, "z.bin"); write(tmpz, SERVER_ONLY); HASH_Z = partial_md5(tmpz)

requests_log = []
STATUS_BOOKS = False
FINISHED_IDS = {40}
READING_IDS = {41}
patches = []
NETDROP = False
uploads = []

def server(method, url, headers, body):
    requests_log.append((method, url))
    path = url.split("://", 1)[1].split("/", 1)[1]
    path = "/" + path
    if path.startswith("/api/v1/koreader/plugin/match-check"):
        assert headers.get("x-auth-user") == "mir" and headers.get("x-auth-key") == hashlib.md5(b"pw").hexdigest()
        data = json.loads(body)
        assert data["deviceId"] and data["deviceModel"] and data["pluginVersion"]
        matches = [{"hash": h, "bookId": 1, "bookFileId": 1} for h in data["hashes"] if h == HASH_A]
        return 200, json.dumps({"matches": matches, "libraryVersion": "v1"}).encode()
    if path.startswith("/api/v1/koreader/plugin/catalog/manifest"):
        if "q=" in path:
            q = path.split("q=")[1].split("&")[0]
            items = [{"id": 9, "title": "Dune", "authors": ["Frank Herbert"], "files": []}] if q.lower().startswith("dune") else []
            if q.lower().startswith("twin"): items = [{"id": 8, "title": "Twin Title", "authors": ["Some Author"], "seriesName": "Twins", "seriesIndex": "2", "files": []}]
            return 200, json.dumps({"items": items, "hasNext": False, "nextCursor": None}).encode()
        assert "collectionId=7" in path
        extra = [{"id": 30 + i, "title": "Lost Book %d" % i, "files": [{"id": 30 + i, "format": "epub", "fileHash": "f" * 31 + str(i), "sizeBytes": 10,
                  "downloadUrl": "/api/v1/koreader/plugin/catalog/files/3%d/download" % i, "devicePath": "Lost/Lost %d.epub" % i}]} for i in range(5)] if NETDROP else []
        items = extra + [
            {"id": 8, "title": "Twin Title", "authors": ["Some Author"], "seriesName": "Twins", "seriesIndex": "2", "files": [{"id": 88, "format": "epub", "fileHash": "e" * 32, "sizeBytes": 5,
              "downloadUrl": "/api/v1/koreader/plugin/catalog/files/88/download", "devicePath": "Some Author/Twin Title.epub"}]},
            {"id": 1, "title": "Book A", "files": [{"id": 11, "format": "epub", "fileHash": HASH_A, "sizeBytes": 5000,
              "downloadUrl": "/api/v1/koreader/plugin/catalog/files/11/download", "devicePath": "Author X/Book A.epub"}]},
            {"id": 2, "title": "Server Only", "files": [{"id": 22, "format": "epub", "fileHash": HASH_Z, "sizeBytes": len(SERVER_ONLY),
              "downloadUrl": "/api/v1/koreader/plugin/catalog/files/22/download", "devicePath": "Someone/../Server Only.epub"}]},
        ]
        if STATUS_BOOKS:
            items = items + [
                {"id": 40, "title": "Done Book", "files": [{"id": 40, "format": "epub", "fileHash": "d" * 32, "sizeBytes": 3,
                  "downloadUrl": "/api/v1/koreader/plugin/catalog/files/40/download", "devicePath": "Done Book.epub"}]},
                {"id": 41, "title": "Half Book", "files": [{"id": 41, "format": "epub", "fileHash": "h" * 32, "sizeBytes": 3,
                  "downloadUrl": "/api/v1/koreader/plugin/catalog/files/41/download", "devicePath": "Half Book.epub"}]},
            ]
        if "readStatus=" in path:
            st = path.split("readStatus=")[1].split("&")[0]
            status_of = lambda it: "finished" if it["id"] in FINISHED_IDS else ("reading" if it["id"] in READING_IDS else "unread")
            items = [it for it in items if status_of(it) == st]
        return 200, json.dumps({"items": items, "hasNext": False, "nextCursor": None}).encode()
    if path.startswith("/api/v1/koreader/plugin/catalog/files/40/download") or path.startswith("/api/v1/koreader/plugin/catalog/files/41/download"):
        return 200, b"abc"
    if path.startswith("/api/v1/koreader/plugin/catalog/files/22/download"):
        return 200, SERVER_ONLY
    if path.startswith("/api/v1/koreader/plugin/catalog/files/3"):
        return b"NETDOWN", b""
    if path.startswith("/api/v1/books/") and method == "PATCH":
        assert headers.get("x-api-key") == "bo_testkey"
        patches.append((path, json.loads(body)))
        return 200, b'{"id": 8}'
    if path.startswith("/api/v1/libraries/3/upload"):
        assert headers.get("x-api-key") == "bo_testkey"
        assert int(headers["content-length"]) == len(body), (headers["content-length"], len(body))
        ctype = headers["content-type"]; boundary = ctype.split("boundary=")[1]
        assert body.startswith(b"--" + boundary.encode()) and body.endswith(("--" + boundary + "--\r\n").encode())
        name = body.split(b'filename="')[1].split(b'"')[0].decode()
        content = body.split(b"\r\n\r\n", 1)[1].rsplit(b"\r\n--" + boundary.encode(), 1)[0]
        uploads.append((name, len(content)))
        return 201, json.dumps({"bookId": 50}).encode()
    return 404, b'{"message":"not found"}'

lua = LuaRuntime(unpack_returned_tuples=True, encoding=None)
g = lua.globals()

# Python-backed helpers exposed to Lua
def py_listdir(p):
    p = p.decode()
    try: return lua.table_from([n.encode() for n in sorted(os.listdir(p))])
    except Exception: return None
def py_attr(p):
    p = p.decode()
    if not os.path.exists(p): return None
    st = os.stat(p)
    return lua.table_from({b"mode": b"directory" if os.path.isdir(p) else b"file", b"size": st.st_size, b"modification": int(st.st_mtime)})
def py_mkdir(p):
    try: os.mkdir(p.decode()); return True
    except Exception: return None
def py_request(method, url, headers, body):
    hdrs = {k: str(v) for k, v in headers.items()}
    code, resp = server(method, url, hdrs, body if body is not None else b"")
    return code, resp
def py_json_encode(obj):
    def conv(o):
        if lupa.lua_type(o) == "table":
            keys = list(o.keys())
            if keys and all(isinstance(k, int) for k in keys): return [conv(o[k]) for k in sorted(keys)]
            return {d(k): conv(v) for k, v in o.items()}
        if isinstance(o, bytes): return o.decode()
        return o
    return json.dumps(conv(obj)).encode()
import lupa
def py_rmdir(p):
    try: os.rmdir(p.decode()); return True
    except Exception: return None
g.py_rmdir = py_rmdir
g.py_listdir = py_listdir; g.py_attr = py_attr; g.py_mkdir = py_mkdir; g.py_request = py_request
g.py_json_encode = py_json_encode
def to_lua(o):
    if isinstance(o, dict): return lua.table_from({k.encode(): to_lua(v) for k, v in o.items()})
    if isinstance(o, list): return lua.table_from([to_lua(v) for v in o])
    if isinstance(o, str): return o.encode()
    if o is None: return lua.globals()[b"NULL"]
    return o
g.py_json_decode = lambda s: to_lua(json.loads(s))
g.py_md5 = lambda s: hashlib.md5(s if isinstance(s, bytes) else s.encode()).hexdigest().encode()
g.py_partial_md5 = lambda p: partial_md5(p.decode()).encode() if os.path.exists(p.decode()) else None
g.HOME = HOME.encode()
g.SETTINGS_DIR = os.path.join(ROOT, "settings").encode(); os.makedirs(g.SETTINGS_DIR)

lua.execute(rb'''
local function conv(v)
  -- convert python json results into lua tables
  local t = python.builtins.type(v).__name__
  if t == "dict" then local r = {} for k in python.iter(v) do r[conv(k)] = conv(v[k]) end return r end
  if t == "list" then local r = {} for x in python.iter(v) do r[#r+1] = conv(x) end return r end
  if t == "NoneType" then return NULL end
  if t == "str" then return python.builtins.str.encode(v) end
  return v
end
NULL = setmetatable({}, {__name="null"})
shown = {}
local stubs = {}
stubs["datastorage"] = { getSettingsDir = function() return SETTINGS_DIR end, getDataDir = function() return HOME end }
stubs["device"] = { model = "BooxGoColor7", home_dir = HOME }
local function widget() return { new = function(self, o) o = o or {}; o.__w = true; return o end } end
stubs["ui/widget/infomessage"] = { new = function(_, o) return o end }
stubs["ui/widget/textviewer"] = { new = function(_, o) o.viewer = true; return o end }
stubs["ui/widget/inputdialog"] = widget()
stubs["ui/widget/multiinputdialog"] = widget()
stubs["ui/widget/buttondialog"] = widget()
stubs["ui/widget/datetimewidget"] = { new = function(_, o) o.datetime = true; return o end }
stubs["ui/widget/confirmbox"] = { new = function(_, o) o.confirm = true; return o end }
SAVED = {}
stubs["luasettings"] = { open = function(_, path) local s = { data = SAVED[path] or {} }; function s:flush() SAVED[path] = self.data end; return s end }
stubs["ui/network/manager"] = { runWhenOnline = function(_, cb) cb() end, isOnline = function() return true end }
stubs["ui/trapper"] = { wrap = function(_, f) f() end, info = function() return true end,
  confirm = function(_, text) confirm_text = text; return true end, reset = function() end }
scheduled = {}
stubs["ui/uimanager"] = { show = function(_, w) shown[#shown+1] = w end, close = function() end,
  scheduleIn = function(_, secs, fn) scheduled[#scheduled+1] = { secs = secs, fn = fn } end, unschedule = function() end }
stubs["ui/widget/container/widgetcontainer"] = { extend = function(_, o) return o end }
stubs["libs/libkoreader-lfs"] = {
  dir = function(p) local l = py_listdir(p); if not l then error("no dir") end
        local i = 0; local names = {".", ".."}; for k = 1, #l do names[#names+1] = l[k] end
        return function() i = i + 1; return names[i] end, nil end,
  attributes = function(p, key) local a = py_attr(p); if not a then return nil end
        if key then return a[key] end; return { mode = a.mode, size = a.size, modification = a.modification } end,
  mkdir = function(p) return py_mkdir(p) end,
  rmdir = function(p) return py_rmdir(p) end,
}
stubs["logger"] = { warn = function() end, dbg = function() end, info = function() end }
stubs["util"] = { partialMD5 = function(p) return py_partial_md5(p) end }
-- ltn12
local ltn12 = { sink = {}, source = {} }
function ltn12.sink.table(t) return function(chunk) if chunk then t[#t+1] = chunk end return 1 end end
function ltn12.sink.file(fh) return function(chunk) if chunk then fh:write(chunk) else fh:close() end return 1 end end
function ltn12.source.string(s) local done = false return function() if done then return nil end done = true return s end end
function ltn12.source.file(fh) return function() local c = fh:read(4096); if not c then fh:close() end return c end end
function ltn12.source.cat(...) local srcs = {...} local i = 1
  return function() while srcs[i] do local c = srcs[i]() if c then return c end i = i + 1 end return nil end end
stubs["ltn12"] = ltn12
stubs["socket"] = { skip = function(n, ...) return select(n + 1, ...) end }
stubs["socket.url"] = { escape = function(s) return (s:gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end)) end }
stubs["socketutil"] = { set_timeout = function() end, reset_timeout = function() end, LARGE_BLOCK_TIMEOUT = 10, LARGE_TOTAL_TIMEOUT = 30 }
stubs["socket.http"] = { request = function(req)
    local body = nil
    if req.source then local parts = {} while true do local c = req.source() if not c then break end parts[#parts+1] = c end body = table.concat(parts) end
    local code, resp = py_request(req.method, req.url, req.headers, body)
    if code == "NETDOWN" then return nil, "No address associated with hostname" end
    req.sink(resp); req.sink(nil)
    return 1, code, {}, "HTTP"
  end }
stubs["rapidjson"] = { null = NULL, encode = function(t) return py_json_encode(t) end, decode = function(s) return py_json_decode(s) end }
stubs["ffi/sha2"] = { md5 = function(s) return py_md5(s) end }
stubs["gettext"] = function(s) return s end
stubs["ffi/util"] = { template = function(s, ...) local a = {...} return (s:gsub("%%(%d)", function(n) return tostring(a[tonumber(n)]) end)) end }
stubs["dump"] = function(v)
  local function ser(x)
    local t = type(x)
    if t == "string" then return string.format("%q", x) end
    if t == "number" or t == "boolean" then return tostring(x) end
    if t ~= "table" then return "nil" end
    local parts = {}
    for k, y in pairs(x) do parts[#parts+1] = "[" .. ser(k) .. "]=" .. ser(y) end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return ser(v)
end
FINISHED_PATHS = {}
stubs["docsettings"] = {
  hasSidecarFile = function(_, p) return FINISHED_PATHS[p] ~= nil end,
  open = function(_, p) return { readSetting = function(_, k) if k == "summary" then return { status = FINISHED_PATHS[p] } end end } end,
  updateLocation = function() end,
}
stubs["apps/filemanager/filemanager"] = { instance = nil }
function require(name) local m = stubs[name]; if m == nil then error("unstubbed require " .. name) end return m end
G_reader_settings = { readSetting = function(_, k)
  if k == "home_dir" then return HOME end
  if k == "bookorbit" then return { server_url = "https://mirsbooks.site/api/v1", username = "mir", userkey = py_md5("pw") } end
  return nil end }
''')
# Lua tables passed to python need dict conversion for headers
def d(x): return x.decode() if isinstance(x, bytes) else str(x)
def py_request2(method, url, headers, body):
    hdrs = {d(k): d(v) for k, v in headers.items()}
    code, resp = server(d(method), d(url), hdrs, body if body is not None else b"")
    return code, resp
g.py_request = py_request2

plugin = lua.execute("return load(...)()", open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "main.lua"),"rb").read())
lua.globals()[b"Plugin"] = plugin
lua.execute(rb'''
local p = setmetatable({}, { __index = Plugin })
p.ui = nil
Plugin.init(p)
p.s.api_key = "bo_testkey"
p.s.upload_library_id = 3; p.s.upload_library_name = "epubs"
p.s.download_collection_id = 7; p.s.download_collection_name = "On my Boox"
local menu = {}; p:addToMainMenu(menu)
assert(#menu.orbitloop.sub_item_table == 6, "top level: loop now, what, when, folders, account, clean-up")
MENU_ROWS = 0
local function walk(list, depth)
  assert(depth < 6, "menu too deep")
  for _, item in ipairs(list) do
    MENU_ROWS = MENU_ROWS + 1
    if item.text_func then assert(type(item.text_func()) == "string", "text_func") end
    if item.checked_func then item.checked_func() end
    if item.enabled_func then item.enabled_func() end
    local sub = item.sub_item_table or (item.sub_item_table_func and item.sub_item_table_func())
    if sub then walk(sub, depth + 1) end
  end
end
walk(menu.orbitloop.sub_item_table, 0)
assert(MENU_ROWS > 40, "walked " .. MENU_ROWS)
-- 1) automatic loop with "ask before uploading" on: brings books in, holds uploads, asks nothing
p:syncNow(true)
AUTO_REPORT = shown[#shown].text
assert(confirm_text == nil, "automatic loop must not ask")
assert(p.s.last_sync, "last_sync recorded")
-- 2) manual loop: asks, then uploads
p:syncNow(false)
REPORT = shown[#shown].text
-- 3) schedule logic
p.s.schedule = { mode = "1h" }
p.s.last_sync = os.time()
SCHED_NOT_DUE = p:autoLoop("schedule")
p.s.last_sync = os.time() - 4000
local before = #shown
SCHED_DUE = p:autoLoop("schedule")
-- wake right after a loop is ignored (5 minute gap)
p.s.sync_on_wake = true
WAKE_TOO_SOON = p:autoLoop("wake")
p.s.schedule = { mode = "off" }
p2 = p
''')
print("----- automatic loop report -----")
print((lua.globals()[b"AUTO_REPORT"] or b"").decode())
assert b"1 new book is waiting to go to BookOrbit" in lua.globals()[b"AUTO_REPORT"]
assert lua.globals()[b"SCHED_NOT_DUE"] is False and lua.globals()[b"SCHED_DUE"] is True and lua.globals()[b"WAKE_TOO_SOON"] is False
print("schedule: not due -> skipped, due -> ran, wake right after -> skipped")
print("----- report shown to user -----")
print((lua.globals()[b"REPORT"] or b"").decode())
print("----- confirm dialog -----")
print((lua.globals()[b"confirm_text"] or b"").decode())
print("----- checks -----")
dl = os.path.join(HOME, "Server Only.epub")  # straight into the home folder, no subfolders
print("downloaded server-only book:", os.path.exists(dl), os.path.getsize(dl) if os.path.exists(dl) else None)
print("book A NOT downloaded again:", not os.path.exists(os.path.join(HOME, "Book A.epub")))
assert not os.path.exists(os.path.join(HOME, "Book A.epub"))
assert not os.path.exists(os.path.join(HOME, "BookOrbit")), "no BookOrbit folder"
assert not os.path.exists(os.path.join(HOME, "Someone")), "no author folder"
print("uploads:", uploads)
assert uploads == [("New Story - Someone.epub", 7000)], uploads
assert os.path.exists(dl) and os.path.getsize(dl) == len(SERVER_ONLY)
assert not any(".sdr" in u[0] for u in uploads)

# Second run: nothing should transfer again
uploads.clear()
lua.execute(b"p2:syncNow(false); REPORT2 = shown[#shown].text")
print("----- second run -----")
print((lua.globals()[b"REPORT2"] or b"").decode())
assert uploads == [], uploads
# Wi-Fi drops mid-loop: stop early, one friendly grouped message, scrollable report with Close
NETDROP = True
lua.execute(b"p2:syncNow(false); NET = shown[#shown]")
net = lua.globals()[b"NET"]
text = net[b"text"].decode(); title = net[b"title"].decode()
print("----- connection dropped -----"); print(title); print(text)
assert net[b"viewer"] is True, "long/problem reports must be scrollable"
assert title == "OrbitLoop stopped early"
assert text.count("couldn't reach your BookOrbit server") == 1
assert "No address associated" not in text
assert "Lost Book" not in text  # connection problems don't list books
NETDROP = False
# Same-title book on the device was never downloaded as a second copy
twin_copy = os.path.join(HOME, "Twin Title - Some Author.epub")
assert not os.path.exists(twin_copy), "same-title book must not be downloaded again"
assert not any("Twin" in u[0] for u in uploads)
print("same-title book: not downloaded, not uploaded")

# Duplicate cleanup: plant an extra copy of a book that already exists elsewhere
dup = os.path.join(HOME, "Dune.epub")
write(dup, b"DUNECOPY" * 100)
lua.globals()[b"DUP_PATH"] = dup.encode()
lua.execute(b"p2.s.downloaded[py_partial_md5(DUP_PATH)] = true")  # as if OrbitLoop had brought it in
server_only = os.path.join(HOME, "Server Only.epub")
assert os.path.exists(server_only)
lua.execute(b"p2:showDuplicateCleanup(); CB = shown[#shown]")
cb = lua.globals()[b"CB"]
print("----- cleanup prompt -----"); print(cb[b"text"].decode())
assert cb[b"confirm"] is True and b"Dune.epub" in cb[b"text"] and b"Server Only" not in cb[b"text"]
lua.execute(b"CB.ok_callback(); DONE = shown[#shown].text")
print(lua.globals()[b"DONE"].decode())
assert not os.path.exists(dup), "extra copy deleted"
assert os.path.exists(os.path.join(HOME, "misc", "Dune - Frank Herbert (2).epub")), "original kept"
assert os.path.exists(server_only), "books you only have in BookOrbit are kept"
lua.execute(b"p2:showDuplicateCleanup(); NONE = shown[#shown].text")
print(lua.globals()[b"NONE"].decode())
# ---- When the same book is on both sides ----
twin = os.path.join(HOME, "misc", "Twin Title - Some Author.epub")
# 1) Match BookOrbit: device file renamed to BookOrbit's title/author (already matches here), nothing sent
os.rename(twin, os.path.join(HOME, "misc", "twin_title_v2.epub")); twin = os.path.join(HOME, "misc", "twin_title_v2.epub")
patches.clear()
lua.execute(b'p2.s.match_mode = "bookorbit"; p2:syncNow(false); M1 = shown[#shown].text')
print("----- match BookOrbit -----"); print(lua.globals()[b"M1"].decode())
assert os.path.exists(os.path.join(HOME, "misc", "Twin Title - Some Author.epub")), "renamed to BookOrbit's details"
assert not os.path.exists(twin) and patches == []
twin = os.path.join(HOME, "misc", "Twin Title - Some Author.epub")
# 2) Match this device: BookOrbit gets the device's details
os.rename(twin, os.path.join(HOME, "misc", "Twin Title Deluxe - Another Writer.epub")); twin = os.path.join(HOME, "misc", "Twin Title Deluxe - Another Writer.epub")
lua.execute(b'p2.s.match_mode = "device"; p2:syncNow(false); M2 = shown[#shown].text')
print("----- match device -----"); print(lua.globals()[b"M2"].decode()); print(patches)
assert patches and patches[-1][0].startswith("/api/v1/books/8/metadata")
assert patches[-1][1]["title"] == "Twin Title Deluxe" and patches[-1][1]["authors"] == ["Another Writer"]
assert "seriesName" not in patches[-1][1], "never clears or overwrites with nothing"
assert os.path.exists(twin), "device file untouched in device mode"
# 3) Merge: BookOrbit's clean details win, device file renamed; messy server title loses to device
patches.clear()
lua.execute(b'p2.s.match_mode = "merge"; p2:syncNow(false); M3 = shown[#shown].text')
print("----- merge -----"); print(lua.globals()[b"M3"].decode()); print(patches)
assert os.path.exists(os.path.join(HOME, "misc", "Twin Title - Some Author.epub")), "merge keeps BookOrbit's clean title/author"
assert patches == [], "nothing new to send: BookOrbit already had the better details"
lua.execute(rb"""
local m = Plugin._test_merge and Plugin._test_merge() or nil
""")
lua.execute(b'p2.s.match_mode = nil')

# --- key file: drop orbitloop-key.txt instead of typing the key ---
os.makedirs(os.path.join(HOME, "Download"), exist_ok=True)
kf = os.path.join(HOME, "Download", "orbitloop-key.txt")
with open(kf, "w") as f: f.write("﻿  bo_fromfile_123  \n")
lua.execute(b'p2.s.api_key = nil; GOT = p2:importKeyFile(false); KMSG = shown[#shown].text')
assert lua.eval("p2.s.api_key") == b"bo_fromfile_123", lua.eval("p2.s.api_key")
assert not os.path.exists(kf), "key file deleted after import"
print("key file:", lua.globals()[b"KMSG"].decode())
# full login in the file, picked up automatically before a loop
with open(os.path.join(HOME, "orbitloop-key.txt"), "w") as f:
    f.write("# my bookorbit\nserver = https://mirsbooks.site\nusername: mir\npassword = pw\napi_key = bo_second\n")
lua.execute(b'p2:syncNow(false)')
assert lua.eval("p2.s.api_key") == b"bo_second"
assert lua.eval("p2.s.username") == b"mir" and lua.eval("p2.s.userkey") == lua.eval('py_md5("pw")')
assert not os.path.exists(os.path.join(HOME, "orbitloop-key.txt"))
# nothing there: menu says how to do it, no crash
lua.execute(b'assert(p2:importKeyFile(false) == nil)')

# --- automatic loops run in a background process and never block KOReader ---
lua.execute(rb"""
local fu = require("ffi/util")
BG_CALLS = 0
fu.runInSubProcess = function(fn) BG_CALLS = BG_CALLS + 1; PENDING_CHILD = fn; return 4242 end
fu.isSubProcessDone = function(pid) return CHILD_DONE end
p2.s.last_sync = 0
CHILD_DONE = false
scheduled = {}
local before = #shown
p2:syncNow(true)
assert(BG_CALLS == 1, "automatic loop should use a background process")
assert(#shown == before, "nothing shown while the background loop runs")
assert(Plugin._bg and Plugin._bg.pid == 4242)
-- a manual Loop now while it runs just says so
p2:syncNow(false)
assert(shown[#shown].text:find("background"), "manual loop while busy")
-- poll before the child finishes: reschedules itself
local poll = scheduled[#scheduled].fn
scheduled = {}
poll()
assert(#scheduled == 1, "keeps polling")
-- child does its work (in the real thing this is another process)
PENDING_CHILD()
CHILD_DONE = true
scheduled[#scheduled].fn()
assert(Plugin._bg == nil, "cleared after finishing")
assert(p2.s.last_sync > 0, "loop recorded")
BG_OK = true
-- a child that dies without writing anything: friendly message, no crash
fu.runInSubProcess = function(fn) return 4343 end
CHILD_DONE = false
scheduled = {}
p2:syncNow(true)
CHILD_DONE = true
scheduled[#scheduled].fn()
BG_FAIL = shown[#shown].text
fu.runInSubProcess = nil
""")
assert lua.globals()[b"BG_OK"]
print("background failure message:", lua.globals()[b"BG_FAIL"].decode()[:200])
assert b"stopped before it finished" in lua.globals()[b"BG_FAIL"]

# --- crash guard + remembered title checks ---
lua.execute(rb"""
-- a loop that was still running when KOReader closed: next start skips the automatic loop
p2.s.loop_running = os.time(); p2.s.sync_on_start = true; p2:save()
Plugin.started_once = nil
scheduled = {}
p3 = setmetatable({}, { __index = Plugin }); p3.ui = nil
Plugin.init(p3)
assert(p3.s.loop_running == nil, "flag cleared")
local mark = #shown
for _, sch in ipairs(scheduled) do if sch.secs == 3 then sch.fn() end end
local last = shown[#shown].text
assert(#shown == mark + 1 and last:find("didn't finish"), last)
for _, sch in ipairs(scheduled) do assert(sch.secs ~= 20, "start-up loop must be skipped") end
GUARD_OK = true
-- finished loops clear the flag
p3:syncNow(false)
assert(p3.s.loop_running == nil, "cleared after a normal loop")
-- automatic loops reuse title answers instead of asking the server again
local n = 0
local orig = Plugin.titleOnServer
Plugin.titleOnServer = function(self, name) n = n + 1; return false end
p3.s.uploaded = {}; p3.s.server_has = {}; p3.s.title_miss = {}
p3:syncNow(false)
local first = n
n = 0
p3.s.last_sync = 0
p3:syncNow(true)
assert(n == 0, "automatic loop asked the server again: " .. n)
Plugin.titleOnServer = orig
CACHE_FIRST = first
""")
assert lua.globals()[b"GUARD_OK"]
print("title checks on first loop:", lua.globals()[b"CACHE_FIRST"], "| on the automatic loop after: 0")

# --- only unfinished books ---
STATUS_BOOKS = True
fin_local = os.path.join(HOME, "misc", "Finished Local - Me.epub")
write(fin_local, b"F" * 2500)
lua.globals()[b"FIN_PATH"] = fin_local.encode()
lua.execute(rb"""
FINISHED_PATHS[FIN_PATH] = "complete"
p3.s.unfinished_in = true; p3.s.unfinished_out = true; p3.s.api_key = "bo_testkey"
p3.s.ask_before_upload = false
p3:syncNow(false)
UNF = shown[#shown].text
""")
dl = HOME
assert os.path.exists(os.path.join(dl, "Half Book.epub")), "in-progress book comes over"
assert not os.path.exists(os.path.join(dl, "Done Book.epub")), "finished book stays in BookOrbit"
assert not any("Finished Local" in u for u in [str(x) for x in uploads]), "finished local book not uploaded"
print("----- unfinished only -----"); print(lua.globals()[b"UNF"].decode())
assert b"finished here" in lua.globals()[b"UNF"]
assert b"What went wrong" not in lua.globals()[b"UNF"]
# turned off: finished books flow again
lua.execute(rb"""p3.s.unfinished_in = nil; p3:syncNow(false)""")
assert os.path.exists(os.path.join(dl, "Done Book.epub")), "with the option off, finished books come over"

# --- _meta.lua must be valid and match the version in main.lua ---
import re as _re
_meta = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "_meta.lua")).read()
_mv = _re.search(r'version = "([\d.]+)"', _meta)
_pv = _re.search(r'PLUGIN_VERSION = "orbitloop-([\d.]+)"', open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "main.lua")).read())
assert _mv and _pv and _mv.group(1) == _pv.group(1), "_meta.lua missing or version mismatch"
assert 'name = "orbitloop"' in _meta

# --- time estimates ---
lua.execute(rb"""
local sock = require("socket")
local now = 1000
sock.gettime = function() return now end
local eta = Plugin._etaText
now = 1001; assert(eta(1000, 1, 10) == "", "too early to guess")
now = 1010; assert(eta(1000, 5, 10) == "less than a minute left", eta(1000, 5, 10))
now = 1060; assert(eta(1000, 1, 4) == "about 3 min left", eta(1000, 1, 4))
now = 1600; assert(eta(1000, 1, 10) == "about 1 h 30 min left", eta(1000, 1, 10))
now = 1600; assert(eta(1000, 1, 7) == "about 1 h left", eta(1000, 1, 7))
assert(eta(1000, 10, 10) == "", "done")
-- shows up in real progress messages
local seen = {}
local trap = require("ui/trapper")
local old = trap.info
trap.info = function(_, text) seen[#seen+1] = text; now = now + 20; return true end
p3.s.uploaded = {}; p3.s.server_has = {}; p3.s.title_miss = {}
p3:syncNow(false)
trap.info = old
local found = false
for _, t in ipairs(seen) do if t:find("left") then found = true end end
assert(found, "no estimate in: " .. table.concat(seen, " || "))
sock.gettime = nil
""")

# --- schedule: set times, days, months, catch-up, migration, menus ---
lua.execute(rb"""
local find = Plugin._findSlot
local function at(y, mo, d, h, mi) return os.time{ year = y, month = mo, day = d, hour = h, min = mi or 0, sec = 0 } end
local function same(a, b, what) assert(a == b, what .. ": got " .. tostring(a and os.date("!%Y-%m-%d %H:%M", a)) .. " want " .. os.date("!%Y-%m-%d %H:%M", b)) end
-- Daily, two times (Mon Dec 1 2025)
local daily = { mode = "daily", times = { { h = 21, m = 0 }, { h = 8, m = 0 } } }
same(find(daily, at(2025,12,1,10), 1), at(2025,12,1,21), "daily later today")
same(find(daily, at(2025,12,1,22), 1), at(2025,12,2,8), "daily next morning")
same(find(daily, at(2025,12,1,21), 1), at(2025,12,2,8), "exactly on a slot -> next one")
same(find(daily, at(2025,12,1,10), -1), at(2025,12,1,8), "previous slot")
same(find(daily, at(2025,12,1,7), -1), at(2025,11,30,21), "previous slot yesterday")
-- Weekly: Sun + Wed at 9:00
local weekly = { mode = "weekly", times = { { h = 9, m = 0 } }, days = { 1, 4 } }
same(find(weekly, at(2025,12,4,12), 1), at(2025,12,7,9), "Thu -> Sun")
same(find(weekly, at(2025,12,7,10), 1), at(2025,12,10,9), "Sun after -> Wed")
same(find(weekly, at(2025,12,27,10), 1), at(2025,12,28,9), "Sat -> Sun across month")
-- Monthly
local m1 = { mode = "monthly", times = { { h = 21, m = 0 } }, mday = 1 }
same(find(m1, at(2025,12,15,12), 1), at(2026,1,1,21), "1st across year")
local mlast = { mode = "monthly", times = { { h = 21, m = 0 } }, mday = "last" }
same(find(mlast, at(2026,2,10,12), 1), at(2026,2,28,21), "last day of February")
same(find(mlast, at(2026,2,28,22), 1), at(2026,3,31,21), "then March 31")
same(find(mlast, at(2028,2,1,0), 1), at(2028,2,29,21), "leap year")
local m28 = { mode = "monthly", times = { { h = 6, m = 30 }, { h = 18, m = 0 } }, mday = 28 }
same(find(m28, at(2026,2,28,7), 1), at(2026,2,28,18), "two times on the 28th")

-- due / catch-up on a plugin instance
local q = setmetatable({}, { __index = Plugin }); q.ui = nil
q.store = { flush = function() end }
q.s = { schedule = { mode = "daily", times = { { h = 21, m = 0 } } }, last_sync = at(2025,12,1,21,5) }
assert(q:scheduleDue(at(2025,12,2,21,30)) == true, "missed 21:00 -> due")
assert(q:scheduleDue(at(2025,12,2,20,0)) == false, "before today's slot -> not due")
q.s.last_sync = at(2025,11,20,9)
q.s.schedule_changed = at(2025,12,2,21,10)
assert(q:scheduleDue(at(2025,12,2,21,30)) == false, "changing the schedule doesn't trigger a catch-up")
assert(q:scheduleDue(at(2025,12,3,21,1)) == true, "next real slot does")
q.s.schedule_changed = nil
-- hour modes
q.s.schedule = { mode = "6h" }; q.s.last_sync = at(2025,12,1,0)
assert(q:scheduleDue(at(2025,12,1,5,59)) == false and q:scheduleDue(at(2025,12,1,6)) == true, "6h")
assert(q:nextRunTime(at(2025,12,1,1)) == at(2025,12,1,6), "6h next")
q.s.schedule = { mode = "off" }
assert(q:nextRunTime() == nil and q:scheduleDue() == false, "off")

-- summaries
q.s.schedule = { mode = "weekly", times = { { h = 21, m = 0 }, { h = 8, m = 0 } }, days = { 2, 3, 4, 5, 6 } }
SUM1 = q:scheduleSummary()
q.s.schedule = { mode = "monthly", times = { { h = 21, m = 0 } }, mday = "last" }
SUM2 = q:scheduleSummary()
q.s.schedule = { mode = "weekly", times = { { h = 9, m = 0 } }, days = { 1 } }
SUM3 = q:scheduleSummary()
q.s.schedule = { mode = "12h" }
SUM4 = q:scheduleSummary()

-- migration from the old single interval
q.s = { sync_interval = 86400, last_sync = at(2025,12,3,21,15) }
q:migrateSchedule()
assert(q.s.sync_interval == nil and q.s.schedule.mode == "daily", "daily migrated")
assert(q.s.schedule.times[1].h == 21 and q.s.schedule.times[1].m == 15, "keeps last loop's time")
q.s = { sync_interval = 7 * 86400, last_sync = at(2025,12,3,21,15) }
q:migrateSchedule()
assert(q.s.schedule.mode == "weekly" and q.s.schedule.days[1] == 4, "weekly on Wednesday")
q.s = { sync_interval = 6 * 3600 }
q:migrateSchedule()
assert(q.s.schedule.mode == "6h", "6h migrated")

-- When-to-loop menu: rows appear and hide with How often, times can be added/changed/removed
q.s = { formats = { "epub" }, hash_cache = {}, uploaded = {}, server_has = {}, title_miss = {}, schedule = { mode = "off" } }
local when = q:whenMenu()
local function find_row(list, prefix)
  for _, it in ipairs(list) do
    local t = it.text_func and it.text_func() or it.text
    if t and t:sub(1, #prefix) == prefix then return it end
  end
end
assert(find_row(when, "Times") == nil, "no Times row when off")
local how = find_row(when, "How often").sub_item_table
for _, it in ipairs(how) do if it.text == "Weekly" then it.callback() end end
assert(find_row(when, "Times") and find_row(when, "Days") and not find_row(when, "Day of month"), "weekly rows")
how = find_row(when, "How often").sub_item_table
for _, it in ipairs(how) do if it.text == "Monthly" then it.callback() end end
assert(find_row(when, "Day of month") and not find_row(when, "Days:"), "monthly rows")
-- add a time through the picker
local times = find_row(when, "Times").sub_item_table_func()
local add = find_row(times, "+ Add")
local mark = #shown
add.callback({ updateItems = function() end })
local picker = shown[#shown]
assert(picker.datetime, "time picker shown")
picker.callback({ hour = 7, min = 45 })
assert(#q.s.schedule.times == 2, "time added")
assert(find_row(times, "7:45") or find_row(times, "07:45"), "times submenu refreshed")
assert(find_row(when, "Times").text_func():find("7:45"), "parent row refreshed")
-- change a time
find_row(times, "7:45").callback({ updateItems = function() end })
shown[#shown].callback({ hour = 6, min = 0 })
assert(find_row(times, "6:00"), "time changed")
-- remove it, then refuse to remove the last one
find_row(times, "6:00").hold_callback({ updateItems = function() end })
assert(#q.s.schedule.times == 1, "time removed")
times[1].hold_callback({ updateItems = function() end })
assert(#q.s.schedule.times == 1, "keeps the last time")
-- days presets and toggles (weekly)
how = find_row(when, "How often").sub_item_table
for _, it in ipairs(how) do if it.text == "Weekly" then it.callback() end end
local days = find_row(when, "Days").sub_item_table_func()
find_row(days, "Weekdays").callback({ updateItems = function() end })
assert(q:daysText() == "weekdays", q:daysText())
find_row(days, "Saturday").callback({ updateItems = function() end })
assert(#q.s.schedule.days == 6, "Saturday added")
find_row(days, "Weekends").callback({ updateItems = function() end })
find_row(days, "Sunday").callback({ updateItems = function() end })
find_row(days, "Saturday").callback({ updateItems = function() end })
assert(#q.s.schedule.days == 1, "keeps at least one day")
NEXTTXT = find_row(when, "Next loop").text_func()
""")
for k in [b"SUM1", b"SUM2", b"SUM3", b"SUM4", b"NEXTTXT"]:
    print(k.decode(), "->", lua.globals()[k].decode())
assert lua.globals()[b"SUM1"] == b"weekdays at 8:00, 21:00"
assert lua.globals()[b"SUM2"] == b"monthly on the last day at 21:00"
assert lua.globals()[b"SUM3"] == b"Sunday at 9:00"
assert lua.globals()[b"SUM4"] == b"every 12 hours"

lua.execute(rb"""
local orig = G_reader_settings.readSetting
G_reader_settings.readSetting = function(self, k) if k == "twelve_hour_clock" then return true end return orig(self, k) end
local q = setmetatable({ s = { schedule = { mode = "daily", times = { { h = 21, m = 0 }, { h = 0, m = 5 }, { h = 12, m = 30 } } } } }, { __index = Plugin })
TWELVE = q:scheduleSummary()
G_reader_settings.readSetting = orig
""")
print("12-hour ->", lua.globals()[b"TWELVE"].decode())
assert lua.globals()[b"TWELVE"] == b"daily at 12:05 AM, 12:30 PM, 9:00 PM"

# --- downloads from before 1.6.1 (BookOrbit/Author/Title) move into the home folder once ---
old_dir = os.path.join(HOME, "BookOrbit", "Old Author")
os.makedirs(old_dir, exist_ok=True)
write(os.path.join(old_dir, "Old Book.epub"), b"OLD" * 900)
uploads.clear()
lua.execute(rb"""
p3.s.old_downloads_moved = nil
local mark = #shown
p3:syncNow(false)
MOVED_MSG = nil
for i = mark + 1, #shown do if shown[i].text and shown[i].text:find("moved") then MOVED_MSG = shown[i].text end end
""")
assert os.path.exists(os.path.join(HOME, "Old Book.epub")), "moved into home"
assert not os.path.exists(os.path.join(HOME, "BookOrbit")), "empty BookOrbit folders removed"
assert not any("Old Book" in u[0] for u in uploads), "moved downloads are never uploaded"
print("old downloads:", lua.globals()[b"MOVED_MSG"].decode())
# a second loop doesn't try again
lua.execute(rb"""local mark = #shown; p3:syncNow(false); for i = mark + 1, #shown do assert(not (shown[i].text or ""):find("moved"), "moved twice") end""")
# names that are taken get a number instead of replacing a book
lua.execute(rb"""
local f = io.open(HOME .. "/Clash.epub", "wb"); f:write("x"); f:close()
local p1 = Plugin._freePath(HOME, "Clash.epub")
assert(p1 == HOME .. "/Clash (2).epub", p1)
local f2 = io.open(p1, "wb"); f2:write("y"); f2:close()
assert(Plugin._freePath(HOME, "Clash.epub") == HOME .. "/Clash (3).epub")
assert(Plugin._freePath(HOME, "Fresh.epub") == HOME .. "/Fresh.epub")
""")
print("taken names get (2), (3)...: ok")
print("ALL CHECKS PASSED")
shutil.rmtree(ROOT)
