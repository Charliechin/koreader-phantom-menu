--[[
Phantom menu sleep screen: an Atlus-style (Persona-like) menu screen built from the current book.

Enable it in: Settings > Screen > Sleep screen > Wallpaper > "Show phantom menu on sleep screen".
Everything is drawn into an offscreen 8-bit buffer (shapes, rotated letters, the tilted cover),
then copied to the screen in one go. Layout coordinates are in a 1236 x 1648 design space,
scaled to the actual screen.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local ReaderUI = require("apps/reader/readerui")
local ScreenSaverWidget = require("ui/widget/screensaverwidget")
local Screensaver = require("ui/screensaver")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local bit = require("bit")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")

local Screen = Device.screen
local C8 = Blitbuffer.Color8

local SCREENSAVER_TYPE = "phantom_menu"

local BLACK, WHITE = 0x00, 0xFF
local RAY = 0x22 -- speed rays on the black background
local TEX_DARK, TEX_LIGHT = 0x46, 0xE6 -- the art texture inside the splash, kept dim behind the cover
local DIM_TEXT = 0xB4 -- values on unselected menu rows

local FONT = {
    sans_bi = "noto/NotoSans-BoldItalic.ttf",
}
-- mixed faces for the ransom-note letters
local RANSOM_FACES = {
    "noto/NotoSerif-Bold.ttf",
    "noto/NotoSans-Bold.ttf",
    "noto/NotoSans-BoldItalic.ttf",
    "droid/DroidSansMono.ttf",
}
-- letter sizes relative to the line size; few distinct sizes keep KOReader's font cache small
local RANSOM_SCALES = { 0.82, 0.96, 1.1 }

--------------------------------------------------------------------------------
-- Drawing helpers (all on 8-bit grayscale buffers)
--------------------------------------------------------------------------------

-- deterministic random numbers, so a book always gets the same scraps and splash
local function newRandom(seed)
    local state = seed % 2147483646 + 1
    return function(a, b)
        state = state * 16807 % 2147483647
        local r = (state - 1) / 2147483646
        if a then return a + r * (b - a) end
        return r
    end
end

local function stringSeed(s)
    local h = 7
    for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483647 end
    return h
end

-- even-odd scanline fill; pts is a flat {x1, y1, x2, y2, ...} list,
-- fill is a gray value or a function(y, x0, x1) painting that span itself
local function fillPoly(bb, pts, fill)
    local n = #pts / 2
    local w, h = bb:getWidth(), bb:getHeight()
    local ymin, ymax = math.huge, -math.huge
    for i = 2, #pts, 2 do
        if pts[i] < ymin then ymin = pts[i] end
        if pts[i] > ymax then ymax = pts[i] end
    end
    ymin, ymax = math.max(0, math.floor(ymin)), math.min(h - 1, math.ceil(ymax))
    local color = type(fill) == "number" and C8(fill)
    local xs = {}
    for y = ymin, ymax do
        local yc = y + 0.5
        local count = 0
        for i = 1, n do
            local j = i % n + 1
            local x1, y1, x2, y2 = pts[2 * i - 1], pts[2 * i], pts[2 * j - 1], pts[2 * j]
            if (y1 <= yc and y2 > yc) or (y2 <= yc and y1 > yc) then
                count = count + 1
                xs[count] = x1 + (yc - y1) * (x2 - x1) / (y2 - y1)
            end
        end
        for k = #xs, count + 1, -1 do xs[k] = nil end
        table.sort(xs)
        for k = 1, count - 1, 2 do
            local x0 = math.max(0, math.ceil(xs[k] - 0.5))
            local x1 = math.min(w - 1, math.floor(xs[k + 1] - 0.5))
            if x1 >= x0 then
                if color then
                    bb:paintRect(x0, y, x1 - x0 + 1, 1, color)
                else
                    fill(y, x0, x1)
                end
            end
        end
    end
end

-- moves every point d pixels away from (cx, cy): a cheap outline for convex-ish shapes
local function grow(pts, cx, cy, d)
    local out = {}
    for i = 1, #pts, 2 do
        local dx, dy = pts[i] - cx, pts[i + 1] - cy
        local len = math.sqrt(dx * dx + dy * dy)
        if len == 0 then len = 1 end
        out[i] = pts[i] + dx / len * d
        out[i + 1] = pts[i + 1] + dy / len * d
    end
    return out
end

local function centroid(pts)
    local sx, sy, n = 0, 0, #pts / 2
    for i = 1, #pts, 2 do sx, sy = sx + pts[i], sy + pts[i + 1] end
    return sx / n, sy / n
end

local function thickLine(bb, x0, y0, x1, y1, width, value)
    local dx, dy = x1 - x0, y1 - y0
    local len = math.sqrt(dx * dx + dy * dy)
    local nx, ny = -dy / len * width / 2, dx / len * width / 2
    fillPoly(bb, { x0 + nx, y0 + ny, x1 + nx, y1 + ny, x1 - nx, y1 - ny, x0 - nx, y0 - ny }, value)
end

local function star(bb, x, y, r, value)
    local pts = {}
    for k = 0, 9 do
        local rr = k % 2 == 0 and r or r * 0.42
        local a = math.rad(-90 + k * 36)
        pts[#pts + 1] = x + rr * math.cos(a)
        pts[#pts + 1] = y + rr * math.sin(a)
    end
    fillPoly(bb, pts, value)
end

-- half extents of a w x h box rotated by deg
local function rotatedExtents(w, h, deg)
    local c, s = math.abs(math.cos(math.rad(deg))), math.abs(math.sin(math.rad(deg)))
    return (w * c + h * s) / 2, (w * s + h * c) / 2
end

-- Draws src rotated counter-clockwise by deg around its center, centered on (cx, cy).
-- With a mask (same size as src), only pixels where the mask is set are drawn.
-- With a value, that gray is painted instead of src's pixels (src may then be nil).
local function rotBlit(dst, src, mask, cx, cy, deg, value)
    local ref = src or mask
    local sw, sh = ref:getWidth(), ref:getHeight()
    local dw, dh = dst:getWidth(), dst:getHeight()
    local c, s = math.cos(math.rad(deg)), math.sin(math.rad(deg))
    local hw, hh = sw / 2, sh / 2
    local ex, ey = rotatedExtents(sw, sh, deg)
    local x0, x1 = math.max(0, math.floor(cx - ex)), math.min(dw - 1, math.ceil(cx + ex))
    local y0, y1 = math.max(0, math.floor(cy - ey)), math.min(dh - 1, math.ceil(cy + ey))
    for y = y0, y1 do
        local v = y + 0.5 - cy
        local row = dst:getPixelP(0, y)
        for x = x0, x1 do
            local u = x + 0.5 - cx
            local sx = math.floor(u * c - v * s + hw)
            local sy = math.floor(u * s + v * c + hh)
            if sx >= 0 and sx < sw and sy >= 0 and sy < sh then
                if not mask or mask:getPixelP(sx, sy)[0].a > 127 then
                    row[x].a = value or src:getPixelP(sx, sy)[0].a
                end
            end
        end
    end
end

local function newBB(w, h, value)
    local bb = Blitbuffer.new(math.max(1, math.floor(w)), math.max(1, math.floor(h)), Blitbuffer.TYPE_BB8)
    bb:fill(C8(value or BLACK))
    return bb
end

--------------------------------------------------------------------------------
-- Text
--------------------------------------------------------------------------------

-- Font:getFace scales sizes by screen dpi; the layout works in real pixels
local function face(name, px)
    return Font:getFace(name, px * 1000 / Screen:scaleBySize(1000))
end

-- anchor: "l", "m" or "r" on x, "t" or "m" on y; returns the text size
local function drawText(bb, text, font_name, px, value, x, y, ax, ay, max_width)
    local tw = TextWidget:new {
        text = text,
        face = face(font_name, px),
        fgcolor = C8(value),
        max_width = max_width,
    }
    local size = tw:getSize()
    local dx = (ax == "r" and size.w) or (ax == "m" and size.w / 2) or 0
    local dy = (ay == "m" and size.h / 2) or 0
    tw:paintTo(bb, math.floor(x - dx), math.floor(y - dy))
    tw:free()
    return size
end

-- ransom note: every letter on its own scrap, mixed faces and sizes, some inverted, all tilted.
-- slope tilts the whole line (pixels down per pixel right). Returns the x after the last letter.
local function ransom(dst, mask, x, y, text, size, rand, opts)
    opts = opts or {}
    local inv_ratio = opts.inv_ratio or 0.5
    local start_x = x
    for _, ch in ipairs(util.splitToChars(text)) do
        if ch == " " then
            x = x + size * 0.35
        else
            local inv = rand() < inv_ratio
            local tw = TextWidget:new {
                text = ch,
                face = face(RANSOM_FACES[math.min(#RANSOM_FACES, math.floor(rand(1, #RANSOM_FACES + 1)))],
                    math.floor(size * RANSOM_SCALES[math.min(3, math.floor(rand(1, 4)))])),
                fgcolor = C8(inv and WHITE or BLACK),
            }
            local sz = tw:getSize()
            local pad = math.floor(size * 0.1)
            local rim = (inv and opts.outline ~= false) and math.max(2, math.floor(size * 0.04)) or 0
            local w, h = sz.w + 2 * (pad + rim), sz.h + 2 * rim
            local tile = newBB(w, h, WHITE)
            if inv then tile:paintRect(rim, rim, w - 2 * rim, h - 2 * rim, C8(BLACK)) end
            tw:paintTo(tile, rim + pad, rim)
            tw:free()
            local deg = rand(-14, 14)
            local cx = x + w / 2
            local cy = y + h / 2 + rand(-0.1, 0.1) * size + (cx - start_x) * (opts.slope or 0)
            rotBlit(dst, tile, nil, cx, cy, deg)
            if mask then rotBlit(mask, tile, nil, cx, cy, deg, WHITE) end
            tile:free()
            x = x + w * 0.92 - 4
        end
    end
    return x
end

--------------------------------------------------------------------------------
-- Book data
--------------------------------------------------------------------------------

local function compactDuration(secs)
    local h, m = math.floor(secs / 3600), math.floor((secs % 3600) / 60)
    if h == 0 then return string.format("%iM", m) end
    return string.format("%iH %iM", h, m)
end

local function timeOfDay(hour)
    if hour < 5 then return "LATE NIGHT"
    elseif hour < 9 then return "EARLY MORNING"
    elseif hour < 12 then return "MORNING"
    elseif hour < 14 then return "LUNCHTIME"
    elseif hour < 18 then return "AFTERNOON"
    elseif hour < 21 then return "EVENING"
    end
    return "LATE NIGHT"
end

local function getBookData(ui, state)
    local props = ui.doc_props or {}
    local title = (props.display_title or ""):gsub("%s*%b()", ""):gsub("%s*%b[]", "")
    local author = (props.authors or ""):match("^[^\n]*") or ""
    local settings = ui.doc_settings and ui.doc_settings.data or {}
    local total = math.max(settings.doc_pages or 1, 1)
    local page = math.min(math.max((state and state.page) or 1, 1), total)
    local avg = ui.statistics and ui.statistics.avg_time or 0.5
    local now = os.date("*t")
    return {
        title = util.trim(title) ~= "" and util.trim(title) or "Untitled",
        author = author,
        series = (props.series and props.series ~= "") and props.series or nil,
        series_index = props.series_index,
        page = page,
        total = total,
        pct = math.floor(page / total * 100 + 0.5),
        time_left = compactDuration(avg * (total - page)),
        date = string.format("%i/%i", now.month, now.day),
        weekday = os.date("%a"):upper(),
        time_of_day = timeOfDay(now.hour),
    }
end

-- the cover as an 8-bit buffer we own, or nil
local function getCover8(ui)
    if not (ui.bookinfo and ui.document) then return end
    local ok, bb = pcall(ui.bookinfo.getCoverImage, ui.bookinfo, ui.document)
    if not ok or not bb then return end
    local c8 = newBB(bb:getWidth(), bb:getHeight())
    c8:blitFrom(bb, 0, 0, 0, 0, bb:getWidth(), bb:getHeight())
    bb:free()
    return c8
end

-- splits the title into up to 3 lines of similar length
local function titleLines(title)
    local words = util.splitToArray(title:upper(), " ")
    local n = #title <= 9 and 1 or (#title <= 20 and 2 or 3)
    local target = #title / n
    local lines, cur = {}, ""
    for _, word in ipairs(words) do
        if cur ~= "" and #cur + 1 + #word > target + 3 and #lines < n - 1 then
            table.insert(lines, cur)
            cur = word
        else
            cur = cur == "" and word or cur .. " " .. word
        end
    end
    table.insert(lines, cur)
    return lines
end

--------------------------------------------------------------------------------
-- The screen
--------------------------------------------------------------------------------

local function drawPhantom(canvas, book, cover)
    local W, H = canvas:getWidth(), canvas:getHeight()
    local kx, ky = W / 1236, H / 1648
    local k = math.min(kx, ky)
    local function X(v) return v * kx end
    local function Y(v) return v * ky end
    local rand = newRandom(stringSeed(book.title))

    canvas:fill(C8(BLACK))

    -- speed rays
    local ox, oy = X(820), Y(640)
    for deg = 0, 354, 6 do
        local a0, a1 = math.rad(deg), math.rad(deg + 2.2)
        local R = 3000 * k
        fillPoly(canvas, { ox, oy, ox + R * math.cos(a0), oy + R * math.sin(a0), ox + R * math.cos(a1), oy + R * math.sin(a1) }, RAY)
    end

    -- splash: white rim, black rim, then the art texture split by a diagonal
    local scx, scy = X(800), Y(640)
    local splash = {}
    local spikes = 17
    for i = 0, spikes * 2 - 1 do
        local a = 2 * math.pi * i / (spikes * 2) + rand(-0.05, 0.05)
        local r = (i % 2 == 0) and rand(640 * 0.85, 640 * 1.1) or rand(430 * 0.8, 430)
        splash[#splash + 1] = scx + r * k * math.cos(a)
        splash[#splash + 1] = scy + r * k * math.sin(a)
    end
    fillPoly(canvas, grow(splash, scx, scy, 10 * k), WHITE)
    fillPoly(canvas, grow(splash, scx, scy, 4 * k), BLACK)

    local split_y0, split_y1 = Y(1250), Y(380) -- the slash, from the left edge to the right edge
    if cover then
        -- the cover's illustration (below its own lettering), scaled to fill the screen
        local cw, ch = cover:getWidth(), cover:getHeight()
        local art_top = math.floor(ch * 0.58)
        local aw, ah = cw, ch - art_top
        local f = math.max(W / aw, H / ah)
        local off_x, off_y = (aw - W / f) * 0.66, (ah - H / f) * 0.45
        fillPoly(canvas, splash, function(y, x0, x1)
            local row = canvas:getPixelP(0, y)
            -- bilinear sampling, so the upscaled art thresholds into smooth shapes
            local fy = math.min(ch - 1.001, math.max(0, art_top + off_y + y / f - 0.5))
            local sy = math.floor(fy)
            local ty = fy - sy
            local r0, r1 = cover:getPixelP(0, sy), cover:getPixelP(0, sy + 1)
            for x = x0, x1 do
                local fx = math.min(cw - 1.001, math.max(0, off_x + x / f - 0.5))
                local sx = math.floor(fx)
                local tx = fx - sx
                local top = r0[sx].a + (r0[sx + 1].a - r0[sx].a) * tx
                local bottom = r1[sx].a + (r1[sx + 1].a - r1[sx].a) * tx
                local v = top + (bottom - top) * ty
                local line_y = split_y0 + (split_y1 - split_y0) * x / W
                if y > line_y then -- negative below the slash
                    row[x].a = v > 92 and TEX_DARK or TEX_LIGHT
                else
                    row[x].a = v > 150 and TEX_LIGHT or TEX_DARK
                end
            end
        end)
    else
        fillPoly(canvas, splash, TEX_LIGHT)
    end
    thickLine(canvas, 0, split_y0, W, split_y1, 14 * k, WHITE)
    thickLine(canvas, 0, split_y0 + 22 * k, W, split_y1 + 22 * k, 10 * k, BLACK)

    -- the cover, tilted, on a jagged white scrap with a hard black shadow
    if cover then
        local cw = math.floor(560 * k)
        local ch = math.floor(cw * cover:getHeight() / cover:getWidth())
        local scaled = cover:scale(cw, ch)
        local pad = math.floor(30 * k)
        local card_w, card_h = cw + 2 * pad, ch + 2 * pad
        local jag = {}
        local function edge(x, y) jag[#jag + 1] = x; jag[#jag + 1] = y end
        local cut = function() return rand(0, pad - 6 * k) end
        for i = 0, 11 do edge(card_w * i / 12, cut()) end
        for i = 0, 11 do edge(card_w - cut(), card_h * i / 12) end
        for i = 0, 11 do edge(card_w - card_w * i / 12, card_h - cut()) end
        for i = 0, 11 do edge(cut(), card_h - card_h * i / 12) end

        local card = newBB(card_w, card_h, WHITE)
        card:blitFrom(scaled, pad, pad, 0, 0, cw, ch)
        scaled:free()
        local card_mask = newBB(card_w, card_h, BLACK)
        fillPoly(card_mask, jag, WHITE)
        card_mask:paintRect(pad, pad, cw, ch, C8(WHITE))

        local rim_d = math.floor(7 * k)
        local rim = newBB(card_w + 2 * rim_d, card_h + 2 * rim_d, BLACK)
        local jag_rim = {}
        for i = 1, #jag, 2 do jag_rim[i], jag_rim[i + 1] = jag[i] + rim_d, jag[i + 1] + rim_d end
        local jcx, jcy = centroid(jag_rim)
        fillPoly(rim, grow(jag_rim, jcx, jcy, rim_d), WHITE)

        local cx, cy, deg = X(820), Y(600), 7
        rotBlit(canvas, nil, rim, cx + 22 * k, cy + 26 * k, deg, BLACK) -- shadow
        rotBlit(canvas, nil, rim, cx, cy, deg, BLACK)
        rotBlit(canvas, card, card_mask, cx, cy, deg)
        card:free()
        card_mask:free()
        rim:free()
    end

    -- calendar card, top right
    do
        local s = 0.85 * k
        local lw, lh = 520 * s, 260 * s
        local layer, mask = newBB(lw, lh, BLACK), newBB(lw, lh, BLACK)
        local shape = { 30 * s, 30 * s, 500 * s, 0, 480 * s, 200 * s, 0, 230 * s }
        fillPoly(layer, shape, WHITE)
        fillPoly(mask, shape, WHITE)
        drawText(layer, book.date, FONT.sans_bi, (#book.date <= 4 and 124 or 100) * s, BLACK, 40 * s, 34 * s)
        fillPoly(layer, { 330 * s, 40 * s, 480 * s, 30 * s, 470 * s, 110 * s, 320 * s, 120 * s }, BLACK)
        drawText(layer, book.weekday, FONT.sans_bi, 50 * s, WHITE, 400 * s, 75 * s, "m", "m")
        local words = util.splitToArray(book.time_of_day, " ")
        for i, word in ipairs(words) do
            drawText(layer, word, FONT.sans_bi, (#word > 6 and 26 or 34) * s, BLACK, 330 * s, (130 + (i - 1) * 35) * s)
        end
        local ex, ey = rotatedExtents(lw, lh, 8)
        rotBlit(canvas, layer, mask, W - X(480) + ex, Y(24) + ey, 8)
        layer:free()
        mask:free()
    end

    -- ransom title, top left, each line sloping down to the right
    do
        local lines = titleLines(book.title)
        local size = (#lines == 3 and 84 or 98) * k
        local longest = 0
        for _, line in ipairs(lines) do longest = math.max(longest, #line) end
        size = math.min(size, 760 * k / (longest * 0.78))
        for i, line in ipairs(lines) do
            ransom(canvas, nil, X(20 + 30 * (i - 1)), Y(40) + (i - 1) * size * 1.52, line, size, rand,
                { slope = math.tan(math.rad(8)) })
        end
    end

    -- menu: a stack of slanted rows, the selected one inverted and blown up
    do
        local lw, lh = 1000 * k, 760 * k
        local layer, mask = newBB(lw, lh, BLACK), newBB(lw, lh, BLACK)
        local last_label, last_value
        if book.series then
            last_label, last_value = "SERIES", book.series_index and ("BOOK " .. book.series_index) or book.series:upper()
        else
            last_label, last_value = "AUTHOR", (book.author:match("(%S+)$") or book.author):upper()
        end
        local rows = {
            { "RESUME", "P." .. book.page },
            { "PROGRESS", book.pct .. "%" },
            { "TIME", book.time_left },
            { last_label, last_value },
        }
        local y = 20 * k
        for i, row in ipairs(rows) do
            local x = (40 + (i - 1) * 44) * k
            if i == 2 then
                local shape = { x - 30 * k, y + 10 * k, x + 900 * k, y - 20 * k, x + 870 * k, y + 190 * k, x - 10 * k, y + 170 * k }
                fillPoly(layer, shape, WHITE)
                fillPoly(mask, shape, WHITE)
                ransom(layer, mask, x + 10 * k, y + 22 * k, row[1], 70 * k, rand, { inv_ratio = 0.35, outline = false })
                drawText(layer, row[2], FONT.sans_bi, 110 * k, BLACK, x + 860 * k, y + 90 * k, "r", "m")
                y = y + 220 * k
            else
                local shape = { x, y + 6 * k, x + 560 * k, y, x + 545 * k, y + 86 * k, x + 8 * k, y + 92 * k }
                local scx2, scy2 = centroid(shape)
                fillPoly(layer, shape, WHITE)
                fillPoly(mask, shape, WHITE)
                fillPoly(layer, grow(shape, scx2, scy2, -5 * k), BLACK)
                drawText(layer, row[1], FONT.sans_bi, 50 * k, WHITE, x + 26 * k, y + 46 * k, "l", "m")
                drawText(layer, row[2], FONT.sans_bi, 40 * k, DIM_TEXT, x + 530 * k, y + 46 * k, "r", "m")
                y = y + 118 * k
            end
        end
        local ex, ey = rotatedExtents(lw, lh, 7)
        rotBlit(canvas, layer, mask, X(40) + ex, Y(900) + ey, 7)
        layer:free()
        mask:free()
    end

    -- pointer at the selected row, stars
    fillPoly(canvas, { X(6), Y(1150), X(140), Y(1110), X(52), Y(1200) }, WHITE)
    for _, st in ipairs({ { 1130, 360, 40 }, { 110, 900, 30 }, { 1160, 1500, 50 }, { 700, 150, 22 } }) do
        star(canvas, X(st[1]), Y(st[2]), (st[3] + 10) * k, BLACK)
        star(canvas, X(st[1]), Y(st[2]), st[3] * k, WHITE)
    end

    -- ticker along the bottom
    local bar_h = math.floor(64 * k)
    canvas:paintRect(0, H - bar_h, W, bar_h, C8(WHITE))
    -- built with inserts: a nil in a table constructor leaves a hole that table.concat rejects
    local parts = {}
    if book.author ~= "" then table.insert(parts, book.author:upper()) end
    if book.series and book.series ~= "" then table.insert(parts, book.series:upper()) end
    table.insert(parts, "KEEP READING")
    local ticker = "•  " .. table.concat(parts, "  •  ") .. "  "
    drawText(canvas, ticker:rep(3), FONT.sans_bi, 30 * k, BLACK, 24 * k, H - bar_h / 2, "l", "m", W - 24 * k)
end

--------------------------------------------------------------------------------
-- Widget and screensaver hook
--------------------------------------------------------------------------------

local PhantomMenu = Widget:extend {
    ui = nil,
    state = nil,
}

function PhantomMenu:init()
    local size = Screen:getSize()
    self.dimen = Geom:new { x = 0, y = 0, w = size.w, h = size.h }
    self.canvas = newBB(size.w, size.h)
    local cover = getCover8(self.ui)
    local ok, err = pcall(drawPhantom, self.canvas, getBookData(self.ui, self.state), cover)
    if cover then cover:free() end
    if not ok then
        logger.warn("Phantom menu: failed to draw", err)
        self.failed = true
    end
end

function PhantomMenu:getSize() return self.dimen end

function PhantomMenu:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    bb:blitFrom(self.canvas, x, y, 0, 0, self.dimen.w, self.dimen.h)
    -- night mode inverts the whole screen: pre-invert, like ImageWidget does,
    -- so the sleep screen looks the same with night mode on or off
    if Screen.night_mode then
        bb:invertRect(x, y, self.dimen.w, self.dimen.h)
    end
end

function PhantomMenu:free()
    if self.canvas then
        self.canvas:free()
        self.canvas = nil
    end
end

local orig_screensaver_show = Screensaver.show

Screensaver.show = function(self)
    if self.screensaver_type ~= SCREENSAVER_TYPE then return orig_screensaver_show(self) end

    local ui = self.ui or ReaderUI.instance
    if not (ui and ui.document) then
        logger.dbg("Phantom menu: no book open, using the default sleep screen")
        return orig_screensaver_show(self)
    end

    if self.screensaver_widget then
        UIManager:close(self.screensaver_widget)
        self.screensaver_widget = nil
    end

    Device.screen_saver_mode = true
    local rotation_mode = Screen:getRotationMode()
    Device.orig_rotation_mode = rotation_mode
    if bit.band(rotation_mode, 1) == 1 then
        Screen:setRotationMode(Screen.DEVICE_ROTATED_UPRIGHT)
    else
        Device.orig_rotation_mode = nil
    end

    local widget = PhantomMenu:new { ui = ui, state = ui.view and ui.view.state }
    if widget.failed then
        widget:free()
        return orig_screensaver_show(self)
    end

    self.screensaver_widget = ScreenSaverWidget:new {
        widget = widget,
        background = Blitbuffer.COLOR_BLACK,
        covers_fullscreen = true,
    }
    self.screensaver_widget.modal = true
    self.screensaver_widget.dithered = true
    UIManager:show(self.screensaver_widget, "full")
end

--------------------------------------------------------------------------------
-- Sleep screen menu entry
--------------------------------------------------------------------------------

local orig_dofile = dofile

_G.dofile = function(filepath)
    local result = orig_dofile(filepath)
    if not (filepath and filepath:match("screensaver_menu%.lua$")) then return result end

    local wallpaper_submenu = result and result[1] and result[1].sub_item_table
    if not wallpaper_submenu then return result end

    table.insert(wallpaper_submenu, math.min(8, #wallpaper_submenu + 1), {
        text = _("Show phantom menu on sleep screen"),
        checked_func = function() return G_reader_settings:readSetting("screensaver_type") == SCREENSAVER_TYPE end,
        callback = function() G_reader_settings:saveSetting("screensaver_type", SCREENSAVER_TYPE) end,
        radio = true,
    })
    return result
end

-- exposed for testing outside KOReader
return { draw = drawPhantom }
