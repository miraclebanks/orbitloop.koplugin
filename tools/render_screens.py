"""Draws README illustrations of OrbitLoop's menus.

The rows, labels, checkmarks and values come from the real plugin: this loads main.lua with the
test harness, builds each menu table and draws exactly what it contains, styled like KOReader
on an e-reader. Run from the repo root:  python3 tools/render_screens.py
"""
import os, sys, textwrap
from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(HERE)
OUT = os.path.join(ROOT_DIR, "docs", "screenshots")
os.makedirs(OUT, exist_ok=True)

# Reuse the test harness up to the point where the plugin is loaded.
src = open(os.path.join(ROOT_DIR, "tests", "test_sync.py")).read()
marker = 'lua.globals()[b"Plugin"] = plugin'
os.chdir(os.path.join(ROOT_DIR, "tests"))
sys.argv = [os.path.join(ROOT_DIR, "tests", "test_sync.py")]
ns = {"__file__": os.path.join(ROOT_DIR, "tests", "test_sync.py")}
exec(compile(src[: src.index(marker) + len(marker)], "harness", "exec"), ns)
lua = ns["lua"]

lua.execute(rb'''
local orig = G_reader_settings.readSetting
G_reader_settings.readSetting = function(self, k) if k == "twelve_hour_clock" then return true end return orig(self, k) end
P = setmetatable({}, { __index = Plugin }); P.ui = nil
Plugin.init(P)
local now = os.time()
P.s.server_url = "https://mirsbooks.site/api/v1"; P.s.username = "mir"; P.s.userkey = "x"
P.s.api_key = "bo_key"
P.s.upload_library_id = 3; P.s.upload_library_name = "epubs"
P.s.download_collection_id = 7; P.s.download_collection_name = "On my Boox"
P.s.match_mode = "merge"
P.s.unfinished_in = true
P.s.ask_before_upload = true
P.s.sync_on_wifi = true
P.s.last_sync = now - 12 * 60
P.s.scan_dirs = { "/storage/emulated/0/Books" }
P.s.download_dir = "/storage/emulated/0/Books/BookOrbit"
P.s.schedule = { mode = "daily", times = { { h = 21, m = 0 }, { h = 8, m = 0 } }, days = { 1 }, mday = 1 }

local function row(it)
  local text = it.text_func and it.text_func() or it.text or ""
  local kind = "plain"
  if it.checked_func then kind = it.radio and "radio" or "check" end
  return {
    text = text, kind = kind,
    checked = it.checked_func and it.checked_func() or false,
    sub = (it.sub_item_table or it.sub_item_table_func) and true or false,
    disabled = it.enabled_func and not it.enabled_func() or false,
    sep = it.separator and true or false,
  }
end
function ROWS(list) local out = {} for i, it in ipairs(list) do out[i] = row(it) end return out end
function FIND(list, prefix)
  for _, it in ipairs(list) do
    local t = it.text_func and it.text_func() or it.text
    if t and t:sub(1, #prefix) == prefix then return it end
  end
end
function SUB(it) return it.sub_item_table or it.sub_item_table_func() end
''')

def rows(lua_list):
    out = []
    t = lua.globals().ROWS(lua_list)
    for i in range(1, len(t) + 1):
        r = t[i]
        out.append({k: (r[k.encode()].decode() if isinstance(r[k.encode()], bytes) else r[k.encode()]) for k in ["text", "kind", "checked", "sub", "disabled", "sep"]})
    return out

W, H = 632, 842
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
f_row = ImageFont.truetype(FONT, 21)
f_note = ImageFont.truetype(FONT, 17)
f_title = ImageFont.truetype(BOLD, 22)
f_small = ImageFont.truetype(FONT, 16)
f_icon = ImageFont.truetype(FONT, 24)
GREY, BLACK, LIGHT = (150, 150, 150), (20, 20, 20), (215, 215, 215)

def frame(path_text):
    img = Image.new("RGB", (W, H), "white")
    d = ImageDraw.Draw(img)
    # KOReader-style top bar: tab icons row, then the menu path
    d.rectangle([0, 0, W, 58], fill="white")
    icons = ["⌂", "☰", "⚙", "⚲", "⚒", "⋯"]
    for i, ic in enumerate(icons):
        x = 30 + i * (W - 60) / (len(icons) - 1)
        d.text((x, 29), ic, font=f_icon, fill=BLACK if ic == "⚒" else GREY, anchor="mm")
    d.line([0, 58, W, 58], fill=BLACK, width=2)
    d.text((18, 78), "‹", font=f_title, fill=BLACK, anchor="lm")
    d.text((W / 2, 78), path_text, font=f_title, fill=BLACK, anchor="mm")
    d.line([0, 100, W, 100], fill=LIGHT, width=1)
    return img, d

def wrap(text, font, width, d):
    words, lines, cur = text.split(), [], ""
    for w in words:
        test = (cur + " " + w).strip()
        if d.textlength(test, font=font) <= width: cur = test
        else: lines.append(cur); cur = w
    if cur: lines.append(cur)
    return lines

def menu_screen(name, path_text, items, page="1 / 1"):
    img, d = frame(path_text)
    y = 104
    for r in items:
        font = f_note if r["disabled"] and len(r["text"]) > 60 else f_row
        left = 22
        if r["kind"] in ("check", "radio"):
            mark = ("☑" if r["checked"] else "☐") if r["kind"] == "check" else ("◉" if r["checked"] else "○")
            d.text((22, y + 30), mark, font=f_icon, fill=BLACK if not r["disabled"] else GREY, anchor="lm")
            left = 56
        maxw = W - left - (48 if r["sub"] else 22)
        lines = wrap(r["text"], font, maxw, d)
        lh = 26 if font is f_row else 22
        h = max(60, 18 + lh * len(lines))
        for i, ln in enumerate(lines):
            d.text((left, y + (h - lh * len(lines)) / 2 + i * lh), ln, font=font, fill=GREY if r["disabled"] else BLACK)
        if r["sub"]:
            d.text((W - 26, y + h / 2), "▸", font=f_icon, fill=BLACK, anchor="mm")
        y += h
        d.line([14, y, W - 14, y], fill=BLACK if r["sep"] else LIGHT, width=2 if r["sep"] else 1)
    d.line([0, H - 44, W, H - 44], fill=LIGHT, width=1)
    d.text((W / 2, H - 22), page, font=f_small, fill=GREY, anchor="mm")
    img.save(os.path.join(OUT, name), optimize=True)
    print("wrote", name)

L = lua.globals()
P = L.P
top = lua.eval("(function() local m = {} P:addToMainMenu(m) return m.orbitloop.sub_item_table end)()")
menu_screen("01-main-menu.png", "OrbitLoop", rows(top))

what = L.SUB(L.FIND(top, b"What to loop"))
menu_screen("02-what-to-loop.png", "OrbitLoop › What to loop", rows(what))
menu_screen("03-only-unfinished.png", "What to loop › Only unfinished books", rows(L.SUB(L.FIND(what, b"Only unfinished"))))
menu_screen("04-same-book.png", "What to loop › Same book on both sides", rows(L.SUB(L.FIND(what, b"Same book"))))
menu_screen("05-ask-before.png", "What to loop › Ask before uploading", rows(L.SUB(L.FIND(what, b"Ask before"))))

when = L.SUB(L.FIND(top, b"When to loop"))
menu_screen("06-when-daily.png", "OrbitLoop › When to loop", rows(when))
menu_screen("07-how-often.png", "When to loop › How often", rows(L.SUB(L.FIND(when, b"How often"))))
menu_screen("08-times.png", "When to loop › Times", rows(L.SUB(L.FIND(when, b"Times"))))

lua.execute(b'P.s.schedule.mode = "weekly"; P.s.schedule.days = { 1, 4 }; P.s.schedule.times = { { h = 21, m = 0 } }')
when_w = lua.eval('(function() local m = {} P:addToMainMenu(m) return FIND(m.orbitloop.sub_item_table, "When to loop").sub_item_table_func() end)()')
menu_screen("09-when-weekly.png", "OrbitLoop › When to loop", rows(when_w))
menu_screen("10-days.png", "When to loop › Days", rows(L.SUB(L.FIND(when_w, b"Days"))))

lua.execute(b'P.s.schedule.mode = "monthly"; P.s.schedule.mday = "last"')
when_m = lua.eval('(function() local m = {} P:addToMainMenu(m) return FIND(m.orbitloop.sub_item_table, "When to loop").sub_item_table_func() end)()')
menu_screen("11-when-monthly.png", "OrbitLoop › When to loop", rows(when_m))
mday = rows(L.SUB(L.FIND(when_m, b"Day of month")))
menu_screen("12-day-of-month.png", "When to loop › Day of month", mday[:10], page="1 / 3")

menu_screen("13-folders.png", "OrbitLoop › Folders", rows(L.SUB(L.FIND(top, b"Folders"))))
menu_screen("14-account.png", "OrbitLoop › Account", rows(L.SUB(L.FIND(top, b"Account"))))
menu_screen("15-clean-up.png", "OrbitLoop › Clean-up", rows(L.SUB(L.FIND(top, b"Clean-up"))))

# KOReader's time picker (DateTimeWidget), as shown by "+ Add a time"
img = Image.new("RGB", (W, H), (235, 235, 235))
d = ImageDraw.Draw(img)
bx0, by0, bx1, by1 = 70, 230, W - 70, 610
d.rectangle([bx0, by0, bx1, by1], fill="white", outline=BLACK, width=2)
d.text((W / 2, by0 + 34), "Add a loop time", font=f_title, fill=BLACK, anchor="mm")
d.line([bx0, by0 + 64, bx1, by0 + 64], fill=LIGHT)
for cx, val in [(W / 2 - 80, "20"), (W / 2 + 80, "45")]:
    d.text((cx, by0 + 110), "▲", font=f_icon, fill=BLACK, anchor="mm")
    d.rectangle([cx - 52, by0 + 140, cx + 52, by0 + 210], outline=BLACK, width=2)
    d.text((cx, by0 + 175), val, font=ImageFont.truetype(BOLD, 34), fill=BLACK, anchor="mm")
    d.text((cx, by0 + 240), "▼", font=f_icon, fill=BLACK, anchor="mm")
d.text((W / 2, by0 + 175), ":", font=ImageFont.truetype(BOLD, 34), fill=BLACK, anchor="mm")
d.line([bx0, by1 - 64, bx1, by1 - 64], fill=LIGHT)
d.line([W / 2, by1 - 64, W / 2, by1], fill=LIGHT)
d.text(((bx0 + W / 2) / 2, by1 - 32), "Cancel", font=f_row, fill=BLACK, anchor="mm")
d.text(((W / 2 + bx1) / 2, by1 - 32), "Set time", font=f_row, fill=BLACK, anchor="mm")
img.save(os.path.join(OUT, "16-time-picker.png"), optimize=True); print("wrote 16-time-picker.png")

# A Loop now progress message with the time estimate (text built the same way the plugin does)
eta = lua.eval('(function() local s = require("socket"); local now = 100; s.gettime = function() return now end; local e = Plugin._etaText; now = 160; return e(100, 1, 4) end)()').decode()
img = Image.new("RGB", (W, H), (235, 235, 235))
d = ImageDraw.Draw(img)
lines = ["Bringing books into KOReader… 4 / 12", "", "The Stone Sky", eta]
bx0, by0, bx1 = 60, 330, W - 60
by1 = by0 + 60 + 30 * len(lines)
d.rectangle([bx0, by0, bx1, by1], fill="white", outline=BLACK, width=2)
d.ellipse([bx0 + 20, by0 + 26, bx0 + 48, by0 + 54], outline=BLACK, width=2); d.text((bx0 + 34, by0 + 40), "i", font=f_title, fill=BLACK, anchor="mm")
for i, ln in enumerate(lines):
    d.text((bx0 + 66, by0 + 28 + i * 30), ln, font=f_row, fill=BLACK)
img.save(os.path.join(OUT, "17-progress.png"), optimize=True); print("wrote 17-progress.png")
