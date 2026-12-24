--[[--
orbit_theme: BookOrbit-matched drawing primitives for orbitreader.

Values are taken from bookorbit.koplugin so the reader chrome looks like the
Home dashboard (see ARCHITECTURE.md §2):
  * units: BoardMetrics dp = KOReader scale x density step x interface size
    (BO/bookorbit_board_metrics.lua:89-158)
  * grays: Blitbuffer Color8 levels (BO/bookorbit_board_metrics.lua:37-61)
  * card r12 / sheet r16 / pill r=h/2 / segmented / stepper
    (BO/bookorbit_menu_ui.lua:39-199, BO/bookorbit_dialog_ui.lua:45-60)
  * Outline / Soft tiles (BO/bookorbit_board_widgets.lua:1883-1890)
  * RGB-aware rounded painting (BO/bookorbit_board_ui.lua:46-87, 175-208)

This module has no reader state. Interactive parts are wrapped in hit areas
that record where they were painted. The owning widget does the hit testing
itself with Theme.findHit, as BookOrbit's MenuPage does.

Rounded corners are never masked by KOReader (framecontainer.lua:123-140,
blitbuffer.lua:2325-2510): pixels outside an arc keep whatever Screen.bb
already held. So:
  * a card that floats on the page is painted over the live page (correct);
  * a nested part repainted in isolation (a pill on a card) passes
    `mask = <parent surface>` so its corner pixels are reset first;
  * a card that changes size or position is refreshed with
    Theme.dirtyUnder(ui, region), which repaints the page beneath it;
  * tap feedback never uses square inversion on rounded shapes.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Screen = Device.screen

local Theme = {}

-- ------------------------------------------------------------------ grays
-- The sixteen panel gray levels, named as in BookOrbit.
local INK = {
    black = Blitbuffer.COLOR_BLACK,
    g1 = Blitbuffer.COLOR_GRAY_1, g2 = Blitbuffer.COLOR_GRAY_2,
    g3 = Blitbuffer.COLOR_GRAY_3, g4 = Blitbuffer.COLOR_GRAY_4,
    g5 = Blitbuffer.COLOR_GRAY_5, g6 = Blitbuffer.COLOR_GRAY_6,
    g7 = Blitbuffer.COLOR_GRAY_7, g8 = Blitbuffer.COLOR_DARK_GRAY,
    g9 = Blitbuffer.COLOR_GRAY_9, ga = Blitbuffer.COLOR_GRAY,
    gb = Blitbuffer.COLOR_GRAY_B, gc = Blitbuffer.COLOR_LIGHT_GRAY,
    gd = Blitbuffer.COLOR_GRAY_D, ge = Blitbuffer.COLOR_GRAY_E,
    white = Blitbuffer.COLOR_WHITE,
}
Theme.INK = INK

-- BookOrbit's "blue" family (BO/bookorbit_board_colour.lua:31-43).
Theme.ACCENT = { ink = "#2b61d6", deep = "#1b397d", tint = "#c8d7f6", wash = "#dde6f9" }

Theme.STYLES = { "outline", "soft" }

-- ----------------------------------------------------------------- metrics
local FACES = {
    sans = "NotoSans-Regular.ttf",
    sans_italic = "NotoSans-Italic.ttf",
    serif = "NotoSerif-Regular.ttf",
    serif_italic = "NotoSerif-Italic.ttf",
}

local UI_SCALES = { 1, 1.05, 1.1, 1.15, 1.2 }
local user_scale = 1.05
local metrics = nil

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end
Theme.clamp = clamp

--- Sets the interface size multiplier (BookOrbit's ui_scale steps).
function Theme.setUserScale(value)
    local n = tonumber(value) or 1.05
    local best = 1.05
    for _i, s in ipairs(UI_SCALES) do
        if math.abs(s - n) < math.abs(best - n) then best = s end
    end
    user_scale = best
    metrics = nil
    return best
end

--- Screen-dependent scale, recomputed after rotation or a DPI change.
function Theme.metrics()
    local w, h = Screen:getWidth(), Screen:getHeight()
    local dpi = Screen:getDPI()
    if metrics and metrics.w == w and metrics.h == h and metrics.dpi == dpi and metrics.user == user_scale then
        return metrics
    end
    local short = math.min(w, h)
    -- KOReader's own scale (short side / 600, DPI override aware).
    local base = Screen:scaleBySize(10000) / 10000
    -- BookOrbit's density step (BO/bookorbit_board_metrics.lua:91-96).
    local adj = 1
    if dpi and dpi > 0 and short > 0 then
        adj = clamp(math.sqrt(3.6 / (short / dpi)), 0.78, 1.12)
        adj = math.floor(adj * 100 + 0.5) / 100
    end
    metrics = {
        w = w, h = h, dpi = dpi, user = user_scale,
        adj = adj,
        dp = base * adj * user_scale,
        layout_dp = base * adj,
    }
    metrics.LW = w / metrics.layout_dp
    return metrics
end

--- dp to device pixels. Rounded up, so a positive size never becomes 0.
function Theme.px(n)
    if not n or n <= 0 then return 0 end
    return math.ceil(n * Theme.metrics().dp - 1e-7)
end
local px = Theme.px

--- Hairline (dividers): max(1, round(0.75 dp)).
function Theme.hair()
    return math.max(1, math.floor(Theme.metrics().dp * 0.75 + 0.5))
end

--- Outline border: max(1, 1 dp).
function Theme.line()
    return math.max(1, px(1))
end

--- Firm border (outline pill, segmented frame, Ink tiles): max(1, 1.5 dp).
function Theme.firm()
    return math.max(1, px(1.5))
end

--- Side margin for cards, stepping with layout width (BO/bookorbit_menu_ui.lua:25-28).
function Theme.margin()
    local W = Theme.metrics().LW
    return px(W >= 900 and 28 or W >= 700 and 24 or W >= 560 and 20 or 16)
end

--- A face at nominal size n. Font:getFace applies scaleBySize itself, so it
--- only receives the density step and the interface size.
function Theme.face(n, kind)
    local m = Theme.metrics()
    return Font:getFace(FACES[kind or "sans"] or FACES.sans, (n or 14) * m.adj * m.user)
end

-- ------------------------------------------------------------------ colour
--- True when RGB colour should be painted: the panel is colour, the user has
--- colour rendering on, and this Blitbuffer build supports RGB colour values.
function Theme.isColor()
    if not (Blitbuffer.ColorRGB32 and Blitbuffer.isColor8) then return false end
    local has
    if Screen.isColorScreen then
        has = Screen:isColorScreen()
    elseif Device.hasColorScreen then
        has = Device:hasColorScreen()
    end
    if not has then return false end
    if Screen.isColorEnabled then return Screen:isColorEnabled() and true or false end
    return true
end

--- Refresh dither hint for regions that may hold colour.
function Theme.dither()
    return Theme.isColor()
end

--- A truthiness test, never == nil: LuaJIT routes a cdata comparison with nil
--- through __eq (BO/bookorbit_board_ui.lua:51-57).
local function isRGB(c)
    if not c or not Blitbuffer.isColor8 then return false end
    return not Blitbuffer.isColor8(c)
end
Theme.isRGB = isRGB

local colour_cache = {}

local function parseHex(hex)
    hex = tostring(hex or ""):gsub("^#", "")
    if #hex ~= 6 then return nil end
    local r, g, b = tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16)
    if not (r and g and b) then return nil end
    return r, g, b
end

--- Push a colour away from its own luma: E Ink colour filters wash out
--- saturation, and BookOrbit boosts its families by ×1.4 there
--- (BO/bookorbit_board_colour.lua:248-256).
local function boost(r, g, b, k)
    local l = 0.299 * r + 0.587 * g + 0.114 * b
    local function ch(c) return math.floor(clamp(l + (c - l) * k, 0, 255) + 0.5) end
    return ch(r), ch(g), ch(b)
end

--- An RGB colour when colour is on, otherwise `gray` (the grayscale fallback
--- contract of BO/bookorbit_board_colour.lua:298-431).
function Theme.hex(hex, gray)
    if not Theme.isColor() then return gray end
    local eink = Device.hasEinkScreen and Device:hasEinkScreen()
    local key = tostring(hex) .. (eink and ":e" or "")
    local c = colour_cache[key]
    if c then return c end
    local r, g, b = parseHex(hex)
    if not r then return gray end
    if eink then r, g, b = boost(r, g, b, 1.4) end
    c = Blitbuffer.ColorRGB32(r, g, b, 0xFF)
    colour_cache[key] = c
    return c
end

-- ----------------------------------------------------------------- palette
--- Resolves a card style into concrete colours and sizes.
--- style: "outline" (default) | "soft"
function Theme.palette(style)
    local soft = style == "soft"
    local p = {
        style = soft and "soft" or "outline",
        -- text
        fg = INK.black,
        secondary = INK.g3,
        muted = INK.g4,
        disabled = INK.ga,
        -- surfaces
        card_bg = soft and INK.ge or INK.white,
        card_border = soft and 0 or Theme.line(),
        card_border_col = INK.g8,
        card_radius = px(12),
        sheet_radius = px(16),
        pad = px(16),
        gap = px(10),
        divider = INK.gb,
        -- pills
        pill_bg = INK.white,
        pill_border = soft and 0 or Theme.line(),
        pill_border_col = INK.g8,
        pill_fg = INK.black,
        active_bg = INK.black,
        active_fg = INK.white,
        chip_bg = soft and INK.white or INK.ge,
        -- tracks (progress, scrubber)
        track = soft and INK.gc or INK.gd,
        fill = INK.black,
        tick = INK.g6,
    }
    -- Colour panels: BookOrbit's accent on progress fill and chips; text
    -- and active pills stay black, which reads best through a colour filter.
    p.accent = Theme.hex(Theme.ACCENT.ink, INK.black)
    p.accent_wash = Theme.hex(Theme.ACCENT.wash, p.chip_bg)
    p.fill = p.accent
    return p
end

-- ----------------------------------------------------------------- painting
-- Android defers night-mode inversion to the window copy, but the Lua RGB
-- painters honour the inverse flag at paint time (BO/bookorbit_board_ui.lua:59-71).
local function rgbCanvas(bb)
    if not (Device.isAndroid and Device:isAndroid()) then return bb end
    if not (bb.getInverse and bb:getInverse() == 1 and bb.viewport) then return bb end
    local view = bb:viewport(0, 0, bb:getWidth(), bb:getHeight())
    view:setInverse(0)
    return view
end

local function antiAlias()
    return G_reader_settings == nil or G_reader_settings:nilOrTrue("anti_alias_ui")
end

function Theme.fillRect(bb, x, y, w, h, c)
    if w <= 0 or h <= 0 or not c then return end
    if isRGB(c) and bb.paintRectRGB32 then
        rgbCanvas(bb):paintRectRGB32(x, y, w, h, c)
    else
        bb:paintRect(x, y, w, h, c)
    end
end

function Theme.fillRounded(bb, x, y, w, h, c, r)
    if w <= 0 or h <= 0 or not c then return end
    r = math.min(r or 0, math.floor(w / 2), math.floor(h / 2))
    if isRGB(c) and bb.paintRoundedRectRGB32 then
        rgbCanvas(bb):paintRoundedRectRGB32(x, y, w, h, c, r)
    else
        bb:paintRoundedRect(x, y, w, h, c, r)
    end
end

function Theme.strokeRounded(bb, x, y, w, h, bw, c, r)
    if w <= 0 or h <= 0 or not c or not bw or bw <= 0 then return end
    r = math.min(r or 0, math.floor(w / 2), math.floor(h / 2))
    if isRGB(c) and bb.paintBorderRGB32 then
        rgbCanvas(bb):paintBorderRGB32(x, y, w, h, bw, c, r, antiAlias())
    else
        bb:paintBorder(x, y, w, h, bw, c, r, antiAlias())
    end
end

--- Fills a shape whose top corners are rounded and bottom corners square.
function Theme.fillTopRounded(bb, x, y, w, h, c, r)
    if w <= 0 or h <= 0 or not c then return end
    r = math.min(r or 0, math.floor(w / 2), math.floor(h / 2))
    if r <= 0 then return Theme.fillRect(bb, x, y, w, h, c) end
    Theme.fillRounded(bb, x, y, w, 2 * r, c, r)
    Theme.fillRect(bb, x, y + r, w, h - r, c)
end

--- Fills a shape whose bottom corners are rounded and top corners square.
function Theme.fillBottomRounded(bb, x, y, w, h, c, r)
    if w <= 0 or h <= 0 or not c then return end
    r = math.min(r or 0, math.floor(w / 2), math.floor(h / 2))
    if r <= 0 then return Theme.fillRect(bb, x, y, w, h, c) end
    Theme.fillRect(bb, x, y, w, h - r, c)
    Theme.fillRounded(bb, x, y + h - 2 * r, w, 2 * r, c, r)
end

--- Repaints the reader page under `region`, then whatever sits above it. Use
--- this when a card shrinks, moves or closes, so the corners and the vacated
--- area show the page again instead of stale pixels (uimanager.lua:1350-1395).
--- ReaderUI is itself the root window in UIManager's stack: its child modules
--- carry `dialog = ui`, but ui.dialog is usually nil on ReaderUI itself.
function Theme.rootWindow(ui)
    if not ui then return "all" end
    local d = rawget(ui, "dialog")
    return d or ui
end

function Theme.dirtyUnder(ui, region, refresh)
    UIManager:setDirty(Theme.rootWindow(ui), refresh or "ui", region, Theme.dither())
end

-- ---------------------------------------------------------------- widgets
--- A solid (optionally rounded) rectangle of any colour.
local Rect = Widget:extend{ width = 0, height = 0, color = nil, radius = 0 }

function Rect:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function Rect:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    if (self.radius or 0) > 0 then
        Theme.fillRounded(bb, x, y, self.width, self.height, self.color, self.radius)
    else
        Theme.fillRect(bb, x, y, self.width, self.height, self.color)
    end
end

function Theme.rect(w, h, color, radius)
    return Rect:new{ width = math.max(0, w), height = math.max(0, h), color = color, radius = radius or 0 }
end

function Theme.span(w, h)
    if (h or 0) > 0 then
        return Rect:new{ width = math.max(0, w or 0), height = h }
    end
    return HorizontalSpan:new{ width = math.max(0, w or 0) }
end

--- A horizontal hairline divider.
function Theme.divider(w, color)
    return Theme.rect(w, Theme.hair(), color or INK.gb)
end

--[[--
Rounded container. Paints fill and border with RGB-aware painters (unlike
FrameContainer, whose border is always gray) and places one child.

Fields: width/height (fixed, optional), radius, bg, border, border_col,
padding / padding_h / padding_v, align ("center" | "left" | "right"),
valign ("center" | "top"), mask (parent surface colour: the whole bounding box
is filled with it first, so the corner pixels outside the arc are reset when
this box is repainted on its own).
]]
local RoundedBox = WidgetContainer:extend{
    width = nil, height = nil,
    radius = 0, bg = nil, border = 0, border_col = nil,
    padding = 0, padding_h = nil, padding_v = nil,
    align = "center", valign = "center",
    mask = nil,
    top_only = false,
    bottom_only = false,
}
Theme.RoundedBox = RoundedBox

function RoundedBox:_pads()
    local ph = self.padding_h or self.padding or 0
    local pv = self.padding_v or self.padding or 0
    return ph, pv, self.border or 0
end

function RoundedBox:getSize()
    local ph, pv, b = self:_pads()
    local top_b = self.bottom_only and 0 or b
    local bot_b = self.top_only and 0 or b
    local cs = self[1] and self[1]:getSize() or Geom:new{ w = 0, h = 0 }
    return Geom:new{
        w = self.width or (cs.w + 2 * (ph + b)),
        h = self.height or (cs.h + 2 * pv + top_b + bot_b),
    }
end

function RoundedBox:paintTo(bb, x, y)
    local s = self:getSize()
    self.dimen = Geom:new{ x = x, y = y, w = s.w, h = s.h }
    local r = self.radius or 0
    local ph, pv, b = self:_pads()
    local top_b = self.bottom_only and 0 or b
    local bot_b = self.top_only and 0 or b
    if self.mask then Theme.fillRect(bb, x, y, s.w, s.h, self.mask) end
    if self.top_only then
        -- A sheet docked to the bottom edge: only the top corners are
        -- rounded. Painted as a border-coloured shape with the surface inset
        -- over it (no arc ever leaves the buffer).
        if b > 0 and self.border_col then
            Theme.fillTopRounded(bb, x, y, s.w, s.h, self.border_col, r)
            Theme.fillTopRounded(bb, x + b, y + b, s.w - 2 * b, s.h - b, self.bg, math.max(0, r - b))
        else
            Theme.fillTopRounded(bb, x, y, s.w, s.h, self.bg, r)
        end
    elseif self.bottom_only then
        -- Sheet docked to y = 0: square top corners, rounded bottom corners,
        -- left + right + bottom border, and no top border line across y = 0.
        if b > 0 and self.border_col then
            Theme.fillBottomRounded(bb, x, y, s.w, s.h, self.border_col, r)
            Theme.fillBottomRounded(bb, x + b, y, s.w - 2 * b, s.h - b, self.bg, math.max(0, r - b))
        else
            Theme.fillBottomRounded(bb, x, y, s.w, s.h, self.bg, r)
        end
    else
        if self.bg then Theme.fillRounded(bb, x, y, s.w, s.h, self.bg, r) end
        if b > 0 and self.border_col then
            Theme.strokeRounded(bb, x, y, s.w, s.h, b, self.border_col, r)
        end
    end
    local child = self[1]
    if not child then return end
    local cs = child:getSize()
    local ix, iy = x + b + ph, y + top_b + pv
    local iw, ih = s.w - 2 * (b + ph), s.h - top_b - bot_b - 2 * pv
    local cx, cy = ix, iy
    if self.align == "center" then
        cx = ix + math.floor((iw - cs.w) / 2)
    elseif self.align == "right" then
        cx = ix + iw - cs.w
    end
    if self.valign == "center" then
        cy = iy + math.floor((ih - cs.h) / 2)
    end
    child:paintTo(bb, cx, cy)
end

--- A card: o = { palette, child, w, h, radius, pad, pad_v, bg, border, border_col, align, mask }.
function Theme.card(o)
    local p = o.palette or Theme.palette()
    return RoundedBox:new{
        width = o.w, height = o.h,
        radius = o.radius or p.card_radius,
        bg = o.bg or p.card_bg,
        border = o.border or p.card_border,
        border_col = o.border_col or p.card_border_col,
        padding_h = o.pad or p.pad,
        padding_v = o.pad_v or px(12),
        align = o.align or "left",
        valign = o.valign or "top",
        mask = o.mask,
        o.child or Theme.span(0),
    }
end

-- --------------------------------------------------------------------- text
--- One line of text in an RGB colour. TextWidget paints gray only, so the line
--- is set white-on-black once as a coverage mask and colour-blitted
--- (BO/bookorbit_board_ui.lua:175-208).
local ColourText = Widget:extend{ line = nil, color = nil }

function ColourText:getSize()
    return self.line:getSize()
end

function ColourText:getBaseline()
    return self.line:getBaseline()
end

function ColourText:paintTo(bb, x, y)
    local s = self.line:getSize()
    self.dimen = Geom:new{ x = x, y = y, w = s.w, h = s.h }
    if not self.mask then
        local canvas = Blitbuffer.new(s.w, s.h, Blitbuffer.TYPE_BB8)
        canvas:fill(Blitbuffer.COLOR_BLACK)
        self.line:paintTo(canvas, 0, 0)
        self.mask = canvas
    end
    if bb.colorblitFromRGB32 then
        rgbCanvas(bb):colorblitFromRGB32(self.mask, x, y, 0, 0, s.w, s.h, self.color)
    else
        bb:colorblitFrom(self.mask, x, y, 0, 0, s.w, s.h, self.color)
    end
end

function ColourText:free()
    if self.mask then self.mask:free(); self.mask = nil end
    if self.line and self.line.free then self.line:free() end
end

--- A single line. o: s (nominal size, default 14), b (bold), kind ("sans",
--- "serif", ...), col, max_w.
function Theme.text(str, o)
    o = o or {}
    local max_w = o.max_w
    if max_w ~= nil then
        max_w = math.floor(tonumber(max_w) or 0)
        if max_w <= 0 then
            -- Never pass max_width <= 0 to real KOReader TextWidget (_xtext:makeLine crashes on 0).
            return Theme.span(0)
        end
    end
    local rgb = isRGB(o.col)
    local tw = TextWidget:new{
        text = tostring(str or ""),
        face = Theme.face(o.s or 14, o.kind),
        bold = o.b == true,
        fgcolor = rgb and INK.white or (o.col or INK.black),
        max_width = max_w,
        padding = 0,
    }
    if rgb then return ColourText:new{ line = tw, color = o.col } end
    return tw
end

-- Our own stroke icons ship in <plugin>/icons/<name>.svg.
local PLUGIN_DIR = (function()
    local src = debug.getinfo(1, "S").source or ""
    src = src:gsub("^@", "")
    return src:match("^(.*)/[^/]*$") or "."
end)()
Theme.PLUGIN_DIR = PLUGIN_DIR

local icon_files = {}
--- Resolves "orbit.<name>" to <plugin>/icons/<name>.svg when it exists.
function Theme.iconFile(name)
    local short = type(name) == "string" and name:match("^orbit%.(.+)$")
    if not short then return nil end
    local cached = icon_files[short]
    if cached ~= nil then return cached or nil end
    local path = PLUGIN_DIR .. "/icons/" .. short .. ".svg"
    local f = io.open(path, "r")
    if f then f:close() else path = false end
    icon_files[short] = path
    return path or nil
end

--- An icon: "orbit.<name>" (plugin icon) or a KOReader icon name.
--- o: invert (white glyph on a dark surface), dim.
function Theme.icon(name, size, o)
    o = o or {}
    local file = Theme.iconFile(name)
    return IconWidget:new{
        icon = (not file) and name or nil,
        file = file,
        dim = o.dim or nil,
        width = size,
        height = size,
        -- Inverted icons paint their own (white) square and then invert it,
        -- which is seamless on a black pill. Everything else keeps the alpha
        -- channel so it sits cleanly on gray or colour surfaces.
        alpha = not o.invert,
        invert = o.invert or nil,
    }
end

-- ----------------------------------------------------------------- hit areas
--- A transparent wrapper that remembers where it was painted.
local HitArea = WidgetContainer:extend{ action = nil, enabled = true }
Theme.HitArea = HitArea

function HitArea:getSize()
    return self[1]:getSize()
end

function HitArea:paintTo(bb, x, y)
    local s = self[1]:getSize()
    self.dimen = Geom:new{ x = x, y = y, w = s.w, h = s.h }
    self[1]:paintTo(bb, x, y)
end

--- Marks `child` as tappable. `sink` (optional) is the owner's list of hits.
function Theme.hit(child, action, sink, enabled)
    local area = HitArea:new{ action = action, enabled = enabled ~= false, child }
    if sink then table.insert(sink, area) end
    return area
end

--- The painted hit area under pos: the smallest one containing it, else the
--- nearest one within `slop` (default 14 dp), as in aleph's MenuPage.
function Theme.findHit(sink, pos, slop)
    if not (sink and pos) then return nil end
    slop = slop or px(14)
    local best, best_area, near, near_d
    for _i, area in ipairs(sink) do
        local d = area.dimen
        if d and d.w and area.enabled then
            local inside = pos.x >= d.x and pos.x < d.x + d.w and pos.y >= d.y and pos.y < d.y + d.h
            if inside then
                local a = d.w * d.h
                if not best or a < best_area then best, best_area = area, a end
            elseif not best then
                local dx = math.max(d.x - pos.x, 0, pos.x - (d.x + d.w - 1))
                local dy = math.max(d.y - pos.y, 0, pos.y - (d.y + d.h - 1))
                local dist = math.max(dx, dy)
                if dist <= slop and (not near or dist < near_d) then near, near_d = area, dist end
            end
        end
    end
    return best or near
end

-- -------------------------------------------------------------------- pills
--[[--
Pill button (icon + label). Geometry from MenuUI.pill
(BO/bookorbit_menu_ui.lua:169-186): radius = floor(h/2), pad_x 18 dp,
icon gap 8 dp, label 15 bold.

o = {
  label, icon, icon_size (dp), active, enabled (default true),
  kind = "outline" | "soft" | "ghost",   -- inactive surface
  h (dp, default 44), s (font), pad_x (dp), w (px, fixed width),
  palette, mask, action, hits,
}
]]
function Theme.pill(o)
    o = o or {}
    local p = o.palette or Theme.palette()
    local h = px(o.h or 44)
    local enabled = o.enabled ~= false
    local active = o.active and enabled
    local fg = active and p.active_fg or (enabled and p.pill_fg or p.disabled)
    local kind = o.kind or (p.style == "soft" and "soft" or "outline")

    local bg, border, border_col
    if active then
        bg, border = p.active_bg, 0
    elseif kind == "ghost" then
        bg, border = nil, 0
    elseif kind == "soft" then
        bg, border = (p.style == "soft") and INK.white or INK.ge, 0
    else
        bg, border, border_col = p.pill_bg, math.max(p.pill_border, Theme.line()), p.pill_border_col
    end

    local has_label = o.label ~= nil and o.label ~= ""
    local pad = px(o.pad_x or (has_label and 18 or 10))
    local items = HorizontalGroup:new{ align = "center" }
    if o.icon then
        table.insert(items, Theme.icon(o.icon, px(o.icon_size or 18), { invert = active }))
    end
    if has_label then
        local max_w = nil
        if o.w then
            local avail = o.w - 2 * pad - (o.icon and (px(o.icon_size or 18) + px(8)) or 0)
            if avail >= px(8) then
                max_w = avail
            else
                has_label = false
            end
        end
        if has_label then
            if #items > 0 then table.insert(items, HorizontalSpan:new{ width = px(8) }) end
            table.insert(items, Theme.text(o.label, { s = o.s or 15, b = true, col = fg, max_w = max_w }))
        end
    end
    local w = o.w or math.max(h, items:getSize().w + 2 * pad)
    local pill = RoundedBox:new{
        width = w, height = h,
        radius = math.floor(h / 2),
        bg = bg, border = border, border_col = border_col,
        mask = o.mask,
        items,
    }
    if o.action or o.hits then
        return Theme.hit(pill, o.action, o.hits, enabled)
    end
    return pill
end

--- Small status chip (BO/bookorbit_menu_ui.lua:189-199): h 26, label 12 bold.
--- o = { label, icon, ink (inverted), h, palette, mask }
function Theme.chip(o)
    o = o or {}
    local p = o.palette or Theme.palette()
    local h = px(o.h or 26)
    local items = HorizontalGroup:new{ align = "center" }
    if o.icon then
        table.insert(items, Theme.icon(o.icon, px(14), { invert = o.ink }))
        table.insert(items, HorizontalSpan:new{ width = px(5) })
    end
    table.insert(items, Theme.text(o.label or "", { s = 12, b = true, col = o.ink and INK.white or p.fg }))
    local w = items:getSize().w + px(o.icon and 7 or 10) + px(10)
    return RoundedBox:new{
        width = w, height = h, radius = math.floor(h / 2),
        bg = o.ink and INK.black or p.accent_wash,
        mask = o.mask,
        items,
    }
end

-- --------------------------------------------------------------- segmented
--[[--
Rounded segmented pill control. Geometry from MenuUI.segmented
(BO/bookorbit_menu_ui.lua:126-152), pill-shaped: the track is a rounded
outline (radius h/2) and the selected segment an inked pill inside it, with
hairlines between unselected neighbours.

o = {
  w (px), h (dp, default 40),
  items = { { label = , icon = , enabled = }, ... },   -- or plain strings
  selected (index or nil), palette, mask, hits,
  action_for = function(index, item) return action end,
  s (font, default 14),
}
]]
local Segmented = WidgetContainer:extend{
    width = 0, height = 0, border = 0, border_col = nil, track_bg = nil,
    sel_bg = nil, sep_col = nil, selected = nil, inset = 0, mask = nil,
    segs = nil, -- { { x = offset, w = width, widget = hit or content } }
}

function Segmented:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function Segmented:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    local h, b = self.height, self.border
    local r = math.floor(h / 2)
    if self.mask then Theme.fillRect(bb, x, y, self.width, h, self.mask) end
    if self.track_bg then Theme.fillRounded(bb, x, y, self.width, h, self.track_bg, r) end
    if b > 0 and self.border_col then
        Theme.strokeRounded(bb, x, y, self.width, h, b, self.border_col, r)
    end
    local ih = h - 2 * b
    local hair = Theme.hair()
    local sep_pad = math.floor(ih / 4)
    for i, seg in ipairs(self.segs) do
        local sx = x + b + seg.x
        if i == self.selected then
            local inset = self.inset
            local sh = ih - 2 * inset
            Theme.fillRounded(bb, sx + inset, y + b + inset, seg.w - 2 * inset, sh, self.sel_bg, math.floor(sh / 2))
        elseif i > 1 and self.selected ~= i - 1 then
            Theme.fillRect(bb, sx, y + b + sep_pad, hair, ih - 2 * sep_pad, self.sep_col)
        end
        seg.widget:paintTo(bb, sx, y + b)
    end
end

function Theme.segmented(o)
    local p = o.palette or Theme.palette()
    local h = px(o.h or 40)
    local b = (p.style == "soft") and 0 or Theme.line()
    local n = math.max(1, #o.items)
    local inner = o.w - 2 * b
    local seg_w = math.floor(inner / n)
    local inset = math.max(1, px(3))
    local segs = {}
    local offset = 0
    for i, item in ipairs(o.items) do
        if type(item) ~= "table" then item = { label = tostring(item) } end
        local sw = (i == n) and (inner - seg_w * (n - 1)) or seg_w
        local on = i == o.selected
        local enabled = item.enabled ~= false
        local col = on and p.active_fg or (enabled and p.fg or p.disabled)
        local content
        if item.icon then
            content = Theme.icon(item.icon, math.min(px(o.icon_size or 24), h - 2 * b - 2 * inset), { invert = on })
        else
            content = Theme.text(item.label or "", {
                s = o.s or 14, b = on, col = col, max_w = math.max(px(8), sw - px(12)),
            })
        end
        local cell = CenterContainer:new{ dimen = Geom:new{ w = sw, h = h - 2 * b }, content }
        local action = o.action_for and o.action_for(i, item) or nil
        local widget = (action or o.hits) and Theme.hit(cell, action, o.hits, enabled) or cell
        table.insert(segs, { x = offset, w = sw, widget = widget })
        offset = offset + sw
    end
    return Segmented:new{
        width = o.w, height = h, border = b,
        border_col = p.pill_border_col,
        track_bg = (p.style == "soft") and INK.white or p.pill_bg,
        sel_bg = p.active_bg, sep_col = INK.g8,
        selected = o.selected, inset = inset, mask = o.mask,
        segs = segs,
    }
end

-- ------------------------------------------------------------------ stepper
--[[--
`[−] value [+]` pill stepper: one rounded pill with − and + cells and the
value (18 bold) plus an optional muted unit (12, g4) between them
(BO/bookorbit_menu_ui.lua:154-165, set in a single pill).

o = {
  value (string|number), unit, palette, mask, hits,
  on_minus, on_plus (actions), minus_enabled, plus_enabled (default true),
  h (dp, default 40), value_w (px, minimum value width), s (value font size),
}
]]
function Theme.stepper(o)
    local p = o.palette or Theme.palette()
    local h = px(o.h or 40)
    local b = (p.style == "soft") and 0 or Theme.line()
    local ih = h - 2 * b
    local btn_w = math.max(ih, px(44))

    local function button(glyph, action, enabled)
        enabled = enabled ~= false and action ~= nil
        local t = Theme.text(glyph, { s = 20, b = true, col = enabled and p.fg or p.disabled })
        local cell = CenterContainer:new{ dimen = Geom:new{ w = btn_w, h = ih }, t }
        return Theme.hit(cell, action, o.hits, enabled)
    end

    -- Group children are collected in a plain table and measured on the
    -- leaf widgets: a VerticalGroup caches its size and offsets on the first
    -- getSize(), so nothing may be added to it afterwards.
    local label = Theme.text(tostring(o.value == nil and "–" or o.value), { s = o.s or 16, b = true, col = p.fg })
    local value_w = label:getSize().w
    local parts = { label }
    if o.progress then
        local track_w = math.max(px(48), value_w)
        value_w = track_w
        table.insert(parts, Theme.span(0, px(3)))
        table.insert(parts, Theme.track{
            w = track_w, h = px(6), frac = o.progress, palette = p, knob = false,
        })
    elseif o.unit and o.unit ~= "" then
        local unit = Theme.text(o.unit, { s = 11, col = p.muted })
        value_w = math.max(value_w, unit:getSize().w)
        table.insert(parts, unit)
    end
    parts.align = "center"
    local value = VerticalGroup:new(parts)
    local vw = math.max(o.value_w or px(56), value_w + px(12))
    local hair = Theme.hair()
    local sep_h = math.floor(ih / 2)
    local row = HorizontalGroup:new{ align = "center",
        button("−", o.on_minus, o.minus_enabled), -- U+2212 MINUS SIGN
        Theme.rect(hair, sep_h, INK.gb),
        CenterContainer:new{ dimen = Geom:new{ w = vw, h = ih }, value },
        Theme.rect(hair, sep_h, INK.gb),
        button("+", o.on_plus, o.plus_enabled),
    }
    return RoundedBox:new{
        width = row:getSize().w + 2 * b, height = h,
        radius = math.floor(h / 2),
        bg = (p.style == "soft") and INK.white or p.pill_bg,
        border = b, border_col = p.pill_border_col,
        mask = o.mask,
        row,
    }
end

-- -------------------------------------------------------------------- track
--[[--
Paints a rounded progress track in the box (x, y, w, h). The visual bar is
vertically centred and `bar_h` tall (default h).

o = {
  frac (0..1), bar_h, track, fill, ticks (list of 0..1 fractions),
  tick_col, tick_fill_col, tick_h, knob (bool), knob_d, marker (0..1),
  mirrored (bool), clear (background colour painted over the box first),
}
]]
function Theme.paintTrack(bb, x, y, w, h, o)
    if w <= 0 or h <= 0 then return end
    local p = o.palette or Theme.palette()
    if o.clear then Theme.fillRect(bb, x, y, w, h, o.clear) end
    local bar_h = math.max(1, math.min(o.bar_h or h, h))
    local by = y + math.floor((h - bar_h) / 2)
    local r = o.flat and 0 or math.floor(bar_h / 2)
    local frac = clamp(tonumber(o.frac) or 0, 0, 1)
    local raw_bw = (type(o.border) == "number" and o.border > 0) and o.border or (o.border == true and 1 or 0)
    local bw = (not o.flat and raw_bw > 0 and o.border_col) and raw_bw or 0
    if bw > 1 and bar_h >= 4 then
        -- Guarantee at least a 2 px inner lane on compact high-DPI pills.
        bw = math.min(bw, math.max(1, math.floor((bar_h - 2) / 2)))
    end
    local function xAt(f)
        f = clamp(f, 0, 1)
        if o.mirrored then f = 1 - f end
        return x + math.floor(f * w + 0.5)
    end
    local inner_x, inner_y, inner_w, inner_h, inner_r = x, by, w, bar_h, r
    if bw > 0 and bar_h > 2 * bw and w > 2 * bw then
        Theme.fillRounded(bb, x, by, w, bar_h, o.border_col, r)
        inner_x = x + bw
        inner_y = by + bw
        inner_w = w - 2 * bw
        inner_h = bar_h - 2 * bw
        inner_r = math.floor(inner_h / 2)
        Theme.fillRounded(bb, inner_x, inner_y, inner_w, inner_h, o.track or p.track, inner_r)
        xAt = function(f)
            f = clamp(f, 0, 1)
            if o.mirrored then f = 1 - f end
            return inner_x + math.floor(f * inner_w + 0.5)
        end
    elseif o.flat then
        Theme.fillRect(bb, inner_x, inner_y, inner_w, inner_h, o.track or p.track)
    else
        Theme.fillRounded(bb, inner_x, inner_y, inner_w, inner_h, o.track or p.track, inner_r)
    end
    if o.clamp_knob and o.knob then
        -- Clean clamped slider geometry: thumb outer ring stays strictly inside [x, x+w],
        -- fill ends seamlessly at the thumb center with zero overlapping rounded seams.
        local d = math.min(h, o.knob_d or px(18))
        local ring = math.max(1, px(2))
        local outer_r = math.ceil(d / 2) + ring
        local usable_w = math.max(1, w - 2 * outer_r)
        local cx = x + outer_r + math.floor(frac * usable_w + 0.5)
        -- Re-paint rail cleanly inside border, then fill straight to thumb center.
        local fill_col = o.fill or p.fill
        if frac > 0 then
            local fill_end = clamp(cx, inner_x, inner_x + inner_w)
            local fw = fill_end - inner_x
            if fw > 0 then
                Theme.fillRounded(bb, inner_x, inner_y, fw, inner_h, fill_col, math.min(inner_r, math.floor(fw / 2)))
            end
        end
        local kx = cx - math.floor(d / 2)
        local ky = y + math.floor((h - d) / 2)
        Theme.fillRounded(bb, kx - ring, ky - ring, d + 2 * ring, d + 2 * ring, o.knob_ring or INK.white, math.floor(d / 2) + ring)
        Theme.fillRounded(bb, kx, ky, d, d, o.knob_col or INK.black, math.floor(d / 2))
        return
    end
    local fw = math.floor(frac * inner_w + 0.5)
    if fw > 0 then
        if not o.flat then
            fw = math.max(fw, math.min(inner_w, inner_h))
        end
        local fx = o.mirrored and (inner_x + inner_w - fw) or inner_x
        if o.flat then
            Theme.fillRect(bb, fx, inner_y, fw, inner_h, o.fill or p.fill)
        else
            Theme.fillRounded(bb, fx, inner_y, fw, inner_h, o.fill or p.fill, inner_r)
        end
    end
    if o.ticks then
        local tw = math.max(1, o.tick_w or Theme.hair())
        local th = math.min(h, o.tick_h or (bar_h + px(4)))
        local ty = y + math.floor((h - th) / 2)
        for _i, t in ipairs(o.ticks) do
            if t > 0 and t < 1 then
                local tx = xAt(t)
                local filled = t <= frac
                local col = filled and (o.tick_fill_col or INK.white) or (o.tick_col or p.tick)
                -- Inside the filled part (or a flat/bordered bar) the tick cuts the bar.
                if filled or bw > 0 or o.flat then
                    Theme.fillRect(bb, tx, inner_y, tw, inner_h, col)
                else
                    Theme.fillRect(bb, tx, ty, tw, th, col)
                end
            end
        end
    end
    if o.marker then
        local d = math.max(3, math.floor(bar_h * 0.9))
        local mx = xAt(o.marker) - math.floor(d / 2)
        Theme.fillRounded(bb, mx, by + bar_h + px(3), d, d, o.marker_col or INK.g4, math.floor(d / 2))
    end
    if o.knob then
        local d = math.min(h, o.knob_d or px(18))
        local kx = xAt(frac) - math.floor(d / 2)
        kx = clamp(kx, x - math.floor(d / 2), x + w - math.ceil(d / 2))
        local ky = y + math.floor((h - d) / 2)
        local ring = math.max(1, px(2))
        Theme.fillRounded(bb, kx - ring, ky - ring, d + 2 * ring, d + 2 * ring, o.knob_ring or INK.white, math.floor(d / 2) + ring)
        Theme.fillRounded(bb, kx, ky, d, d, o.knob_col or INK.black, math.floor(d / 2))
    end
end

local Track = Widget:extend{ width = 0, height = 0, opts = nil }
Theme.Track = Track

function Track:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function Track:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    Theme.paintTrack(bb, x, y, self.width, self.height, self.opts or {})
end

--- A track widget. o: w, h (px), frac, palette, ticks, knob, marker, bar_h, mask.
function Theme.track(o)
    return Track:new{ width = o.w, height = o.h, opts = o }
end

--- E-Ink-friendly interactive slider row matching X4 Pro FrontlightPanelActivity:
---   Label                                 XX%
---   [−]  ══════●══════════  [+]
--- Tapping the track jumps directly to the tapped 0..100% proportion; dragging
--- previews locally and commits on pan_release. `-`/`+` step ±5%; long-press
--- jumps to 0%/100%.
--- o = { w, label, value_text, frac (0..1), palette, hits, kind, tracks,
---       minus_enabled, plus_enabled, on_minus, on_plus, on_track }
function Theme.sliderRow(o)
    local p = o.palette or Theme.palette()
    local w = o.w or px(320)
    local gap = px(8)
    local btn_h = 34
    local btn_w = px(38)
    local hit_h = math.max(px(btn_h), px(42))
    local knob_d = px(18)
    local knob_ring = math.max(1, px(2))
    local knob_outer_r = math.ceil(knob_d / 2) + knob_ring

    local frac = tonumber(o.frac) or 0
    if o.steps and o.steps >= 1 and o.step ~= nil then
        frac = tonumber(o.step) / o.steps
    end

    local lbl = Theme.text(o.label or "", { s = 14, b = true, col = p.fg })
    local val = Theme.text(o.value_text or "0%", { s = 13, b = true, col = p.muted })
    local header = HorizontalGroup:new{ align = "center",
        lbl,
        HorizontalSpan:new{ width = math.max(px(6), w - lbl:getSize().w - val:getSize().w) },
        val,
    }

    local minus_btn = Theme.pill{
        palette = p, hits = o.hits, h = btn_h, w = btn_w, s = 18, pad_x = 0,
        label = "−",
        enabled = o.minus_enabled ~= false,
        action = o.on_minus,
    }
    local plus_btn = Theme.pill{
        palette = p, hits = o.hits, h = btn_h, w = btn_w, s = 18, pad_x = 0,
        label = "+",
        enabled = o.plus_enabled ~= false,
        action = o.on_plus,
    }

    local track_w = math.max(px(60), w - 2 * btn_w - 2 * gap)
    local track_wgt = Theme.track{
        w = track_w,
        h = hit_h,
        bar_h = px(8),
        border = 1,
        border_col = INK.g8,
        track = INK.white,
        fill = Theme.isColor() and p.accent or INK.black,
        frac = clamp(frac, 0, 1),
        palette = p,
        knob = true,
        clamp_knob = true,
        knob_d = knob_d,
        knob_col = Theme.isColor() and p.accent or INK.black,
        knob_ring = INK.white,
    }
    track_wgt.knob_outer_r = knob_outer_r
    track_wgt.steps = o.steps
    track_wgt.btn_h = px(btn_h)
    if o.tracks and o.kind then
        o.tracks[o.kind] = track_wgt
    end
    local track_hit = Theme.hit(track_wgt, o.on_track, o.hits, true)

    local controls = HorizontalGroup:new{ align = "center",
        minus_btn,
        HorizontalSpan:new{ width = gap },
        track_hit,
        HorizontalSpan:new{ width = gap },
        plus_btn,
    }
    return VerticalGroup:new{ align = "left",
        header,
        Theme.span(0, px(4)),
        controls,
    }
end

-- ---------------------------------------------------------- status cluster
local function safeCall(fn, default)
    local ok, res = pcall(fn)
    if ok and res ~= nil then return res end
    return default
end

--- Horizontal BookOrbit battery icon: rounded body, right terminal nub,
--- proportional inner fill bar, and crisp charging tick.
--- Optional width/height scale it cleanly to match compact surfaces (footer).
local BatteryIcon = Widget:extend{
    capacity = 0,
    charging = false,
    fg = nil,
    charging_col = nil,
    width = nil,
    height = nil,
}
Theme.BatteryIcon = BatteryIcon

function BatteryIcon:_dims()
    if self.height or self.width then
        local bh = math.max(6, self.height or px(11))
        local bw = math.max(10, self.width or math.floor(bh * 1.9 + 0.5))
        local nw = math.max(1, math.floor(bh * 0.18 + 0.5))
        local nh = math.max(2, math.floor(bh * 0.42 + 0.5))
        local b = bh <= px(11) and 1 or math.max(1, px(1.25))
        local r = math.max(1, math.floor(bh * 0.22 + 0.5))
        local inner_pad = math.max(1, math.floor(bh * 0.12 + 0.5))
        return bw, bh, nw, nh, b, r, inner_pad
    end
    return px(21), px(11), px(2), px(4.5), math.max(1, px(1.5)), px(2.5), math.max(1, px(1.5))
end

function BatteryIcon:getSize()
    local bw, bh, nw = self:_dims()
    return Geom:new{ w = bw + nw, h = bh }
end

--- Pure scanline filled rounded rectangle using horizontal bb:paintRect spans
--- only (zero paintCircle / paintRoundedRect calls, zero overlapping rects).
local function paintFilledRoundedRect(bb, x, y, w, h, r, color)
    w, h = math.floor(w or 0), math.floor(h or 0)
    x, y = math.floor(x or 0), math.floor(y or 0)
    if w <= 0 or h <= 0 or not color then return end
    r = math.max(0, math.min(math.floor(r or 0), math.floor(w / 2), math.floor(h / 2)))
    if r == 0 then
        Theme.fillRect(bb, x, y, w, h, color)
        return
    end
    -- Center solid band (excludes the r top rows and r bottom rows).
    local mid_h = h - 2 * r
    if mid_h > 0 then
        Theme.fillRect(bb, x, y + r, w, mid_h, color)
    end
    -- Symmetric 1 px horizontal scanlines for rounded top and bottom corners.
    for row = 0, r - 1 do
        local dy = r - row - 0.5
        local dx = math.floor(math.sqrt(math.max(0, r * r - dy * dy)) + 0.5)
        local inset = r - dx
        local sw = w - 2 * inset
        if sw > 0 then
            Theme.fillRect(bb, x + inset, y + row, sw, 1, color)
            Theme.fillRect(bb, x + inset, y + h - 1 - row, sw, 1, color)
        end
    end
end
Theme.paintFilledRoundedRect = paintFilledRoundedRect

function BatteryIcon:paintTo(bb, x, y)
    local bw, bh, nw, nh, b, r, inner_pad = self:_dims()
    bw, bh = math.max(8, math.floor(bw + 0.5)), math.max(6, math.floor(bh + 0.5))
    nw, nh = math.max(1, math.floor(nw + 0.5)), math.max(2, math.floor(nh + 0.5))
    b = math.max(1, math.floor(b + 0.5))
    inner_pad = math.max(1, math.floor(inner_pad + 0.5))
    x, y = math.floor(x + 0.5), math.floor(y + 0.5)
    self.dimen = Geom:new{ x = x, y = y, w = bw + nw, h = bh }

    local outline_col = self.fg or INK.black
    local bg_col = INK.white
    local outer_r = math.max(1, math.min(math.floor(r + 0.5), math.floor(bh / 2)))
    -- 1. Outer rounded shell.
    paintFilledRoundedRect(bb, x, y, bw, bh, outer_r, outline_col)
    -- 2. Clean solid white interior cavity.
    local cav_x, cav_y = x + b, y + b
    local cav_w, cav_h = math.max(1, bw - 2 * b), math.max(1, bh - 2 * b)
    paintFilledRoundedRect(bb, cav_x, cav_y, cav_w, cav_h, math.max(0, outer_r - b), bg_col)
    -- 3. Right '+' terminal nub.
    Theme.fillRect(bb, x + bw, y + math.floor((bh - nh) / 2), nw, nh, outline_col)
    -- 4. Pure solid charge bar (never Theme.paintTrack, no rail/thumb/halo cutout).
    local cap = clamp(tonumber(self.capacity) or 0, 0, 100)
    local fill_x = cav_x + inner_pad
    local fill_y = cav_y + inner_pad
    local max_fw = math.max(1, cav_w - 2 * inner_pad)
    local fh = math.max(1, cav_h - 2 * inner_pad)
    local fill_w = cap > 0 and math.max(1, math.floor(max_fw * cap / 100 + 0.5)) or 0
    if fill_w > 0 then
        local fill_col = self.charging and (self.charging_col or outline_col) or outline_col
        paintFilledRoundedRect(bb, fill_x, fill_y, fill_w, fh, math.min(1, math.floor(fh / 2)), fill_col)
    end
end

--- Pure-Blitbuffer geometric monochrome mini-icons for compact status bars.
--- Single-pass Night Mode safe (uses INK.g3..INK.black / INK.white only).
--- Kinds: "chapter_progress", "pages_left", "time_left", "chapter_time_left",
---        "frontlight", "frontlight_warmth", "wifi", "mem_usage", "bookmark_count".
local StatusIcon = Widget:extend{
    kind = nil,
    height = nil,
    width = nil,
    fg = nil,
}
Theme.StatusIcon = StatusIcon

function StatusIcon:_dims()
    local h = math.max(9, math.floor((self.height or px(11)) + 0.5))
    local w = self.width
    if not w then
        if self.kind == "chapter_progress" then
            w = math.floor(h * 1.18 + 0.5)
        elseif self.kind == "wifi" then
            w = math.floor(h * 1.15 + 0.5)
        elseif self.kind == "bookmark_count" then
            w = math.max(7, math.floor(h * 0.78 + 0.5))
        else
            w = h
        end
    end
    local s = math.max(1, math.floor(h / 10 + 0.5))
    return w, h, s
end

function StatusIcon:getSize()
    local w, h = self:_dims()
    return Geom:new{ w = w, h = h }
end

function StatusIcon:paintTo(bb, x, y)
    local w, h, s = self:_dims()
    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    local c = self.fg or INK.g3
    local k = self.kind
    local mid_x = x + math.floor(w / 2)
    local mid_y = y + math.floor(h / 2)

    if k == "chapter_progress" then
        -- Right arrow leading into vertical chapter-end bar (→|).
        local bar_x = x + w - s
        Theme.fillRect(bb, bar_x, y + s, s, math.max(1, h - 2 * s), c)
        local arrow_end = bar_x - math.max(1, s)
        Theme.fillRect(bb, x, mid_y - math.floor(s / 2), math.max(1, arrow_end - x), s, c)
        -- Arrowhead chevrons
        local wing = math.max(2, math.floor(h * 0.25))
        for i = 1, wing do
            Theme.fillRect(bb, arrow_end - i, mid_y - i, s, s, c)
            Theme.fillRect(bb, arrow_end - i, mid_y + i - math.max(0, s - 1), s, s, c)
        end
    elseif k == "pages_left" then
        -- Minimal stacked page corner outline.
        local pw = math.max(5, w - 2 * s)
        local ph = math.max(6, h - 2 * s)
        Theme.fillRect(bb, x, y, pw, s, c)
        Theme.fillRect(bb, x, y, s, ph, c)
        Theme.fillRect(bb, x + pw - s, y, s, ph, c)
        Theme.fillRect(bb, x, y + ph - s, pw, s, c)
        -- Back stacked sheet edge (bottom-right offset).
        Theme.fillRect(bb, x + 2 * s, y + ph + s - 1, pw, s, c)
        Theme.fillRect(bb, x + pw + s - 1, y + 2 * s, s, ph, c)
        -- Short inner text line hint.
        Theme.fillRect(bb, x + 2 * s, y + math.floor(ph * 0.42), math.max(2, pw - 4 * s), s, c)
    elseif k == "time_left" then
        -- Geometric hourglass.
        local pad = 1
        local iw = math.max(5, w - 2 * pad)
        Theme.fillRect(bb, x + pad, y, iw, s, c)
        Theme.fillRect(bb, x + pad, y + h - s, iw, s, c)
        local steps = math.max(2, math.floor((h - 2 * s) / 2))
        for i = 0, steps - 1 do
            local inset = math.floor(i * (iw - s) / (2 * math.max(1, steps)))
            local row_w = math.max(s, iw - 2 * inset)
            Theme.fillRect(bb, x + pad + inset, y + s + i, row_w, 1, c)
            Theme.fillRect(bb, x + pad + inset, y + h - s - 1 - i, row_w, 1, c)
        end
    elseif k == "chapter_time_left" then
        -- Minimal stopwatch (crown + round dial + L-hand).
        local crown_w = math.max(3, math.floor(w * 0.36))
        Theme.fillRect(bb, mid_x - math.floor(crown_w / 2), y, crown_w, s, c)
        local dy = y + s + 1
        local dh = math.max(5, h - s - 1)
        local dr = math.floor(math.min(w, dh) / 2)
        Theme.strokeRounded(bb, mid_x - dr, dy, 2 * dr, dh, s, c, dr)
        -- Hands: vertical up + short horizontal right.
        Theme.fillRect(bb, mid_x, dy + math.floor(dh * 0.25), s, math.max(2, math.floor(dh * 0.28)), c)
        Theme.fillRect(bb, mid_x, dy + math.floor(dh * 0.5), math.max(2, math.floor(dr * 0.52)), s, c)
    elseif k == "frontlight" then
        -- Minimal sun: center dot + 4 cardinal + 4 tiny diagonal rays.
        local d = math.max(3, math.floor(math.min(w, h) * 0.38))
        local r = math.floor(d / 2)
        Theme.fillRounded(bb, mid_x - r, mid_y - r, d, d, c, r)
        local ray = math.max(1, s)
        Theme.fillRect(bb, mid_x, y, ray, math.max(1, r), c)
        Theme.fillRect(bb, mid_x, y + h - math.max(1, r), ray, math.max(1, r), c)
        Theme.fillRect(bb, x, mid_y, math.max(1, r), ray, c)
        Theme.fillRect(bb, x + w - math.max(1, r), mid_y, math.max(1, r), ray, c)
        local off = r + 1
        Theme.fillRect(bb, mid_x - off, mid_y - off, s, s, c)
        Theme.fillRect(bb, mid_x + off, mid_y - off, s, s, c)
        Theme.fillRect(bb, mid_x - off, mid_y + off, s, s, c)
        Theme.fillRect(bb, mid_x + off, mid_y + off, s, s, c)
    elseif k == "frontlight_warmth" then
        -- Minimal warm bulb/crescent silhouette: rounded disk carved on top-right.
        local d = math.max(5, math.min(w, h) - s)
        local r = math.floor(d / 2)
        Theme.fillRounded(bb, x + s, y + s, d, d, c, r)
        local cut = math.max(3, math.floor(d * 0.65))
        Theme.fillRounded(bb, x + w - cut + 1, y, cut, cut, INK.white, math.floor(cut / 2))
    elseif k == "wifi" then
        -- Clean 2-arc signal + bottom dot.
        local dot = math.max(2, s + 1)
        Theme.fillRounded(bb, mid_x - math.floor(dot / 2), y + h - dot, dot, dot, c, math.floor(dot / 2))
        -- Inner bar-arc
        local iw1 = math.max(4, math.floor(w * 0.52))
        local iy1 = y + h - dot - 2 * s - 1
        Theme.fillRect(bb, mid_x - math.floor(iw1 / 2), iy1, iw1, s, c)
        Theme.fillRect(bb, mid_x - math.floor(iw1 / 2) - s, iy1 + s, s, s, c)
        Theme.fillRect(bb, mid_x + math.floor(iw1 / 2), iy1 + s, s, s, c)
        -- Outer bar-arc
        local iw2 = math.max(6, w - 2 * s)
        local iy2 = y + s
        Theme.fillRect(bb, mid_x - math.floor(iw2 / 2), iy2, iw2, s, c)
        Theme.fillRect(bb, mid_x - math.floor(iw2 / 2) - s, iy2 + s, s, s, c)
        Theme.fillRect(bb, mid_x + math.floor(iw2 / 2), iy2 + s, s, s, c)
    elseif k == "mem_usage" then
        -- Minimal IC chip body + side pins.
        local pad = math.max(1, s + 1)
        local cw = math.max(4, w - 2 * pad)
        local ch = math.max(4, h - 2 * pad)
        Theme.strokeRounded(bb, x + pad, y + pad, cw, ch, s, c, 1)
        local p1 = y + pad + math.max(1, math.floor(ch * 0.25))
        local p2 = y + pad + math.max(2, math.floor(ch * 0.65))
        Theme.fillRect(bb, x, p1, pad, s, c)
        Theme.fillRect(bb, x, p2, pad, s, c)
        Theme.fillRect(bb, x + w - pad, p1, pad, s, c)
        Theme.fillRect(bb, x + w - pad, p2, pad, s, c)
        local px1 = x + pad + math.max(1, math.floor(cw * 0.25))
        local px2 = x + pad + math.max(2, math.floor(cw * 0.65))
        Theme.fillRect(bb, px1, y, s, pad, c)
        Theme.fillRect(bb, px2, y, s, pad, c)
        Theme.fillRect(bb, px1, y + h - pad, s, pad, c)
        Theme.fillRect(bb, px2, y + h - pad, s, pad, c)
    elseif k == "bookmark_count" then
        -- Minimal ribbon bookmark outline with V-notch bottom.
        Theme.fillRect(bb, x, y, w, s, c)
        Theme.fillRect(bb, x, y, s, h, c)
        Theme.fillRect(bb, x + w - s, y, s, h, c)
        local notch = math.max(2, math.floor(w / 2))
        for i = 0, notch - 1 do
            local ny = y + h - 1 - i
            Theme.fillRect(bb, x + i, ny, s, s, c)
            Theme.fillRect(bb, x + w - s - i, ny, s, s, c)
        end
    end
end

--- BookOrbit-matched header status cluster: horizontal battery bar + regular
--- muted %, and bold primary-ink clock (no middle dots). The passive Wi-Fi
--- icon is omitted by default so it does not duplicate the HUD's Wi-Fi toggle;
--- pass opts.show_wifi = true to opt back in.
--- opts: palette, style, show_wifi, show_battery, clock, max_w.
function Theme.statusCluster(_ui, opts)
    opts = opts or {}
    local p = opts.palette or Theme.palette(opts.style)

    local has_wifi = opts.show_wifi == true and safeCall(function() return Device:hasWifiToggle() end, false)
    local wifi_on = false
    if has_wifi then
        wifi_on = safeCall(function()
            local nm = require("ui/network/manager")
            return nm:isWifiOn() == true and (type(nm.isConnected) ~= "function" or nm:isConnected() == true)
        end, false)
    end

    local has_bat = opts.show_battery ~= false
        and ((type(Device.hasBattery) ~= "function") or safeCall(function() return Device:hasBattery() end, true))
    local bat_cap, charging = nil, false
    if has_bat then
        local powerd = safeCall(function() return Device:getPowerDevice() end, nil)
        if powerd then
            local raw_cap = safeCall(function() return powerd:getCapacity() end, nil)
            if type(raw_cap) == "number" then
                bat_cap = math.floor(clamp(raw_cap, 0, 100) + 0.5)
            end
            charging = safeCall(function() return powerd:isCharging() end, false) == true
        end
    end

    local clock_str = opts.clock
    if not clock_str then
        local twelve = G_reader_settings ~= nil and G_reader_settings:isTrue("twelve_hour_clock") == true
        local ok_dt, dt = pcall(require, "datetime")
        if ok_dt and type(dt) == "table" and type(dt.secondsToHour) == "function" then
            local ok_c, formatted = pcall(dt.secondsToHour, os.time(), twelve)
            if ok_c and type(formatted) == "string" and formatted ~= "" then
                clock_str = formatted
            end
        end
        if not clock_str then
            clock_str = os.date(twelve and "%I:%M" or "%H:%M"):gsub("^0(%d:)", "%1")
        end
    end

    local function buildCluster(include_wifi, include_bat)
        local t = { align = "center" }
        local function push(w)
            if #t > 0 then table.insert(t, HorizontalSpan:new{ width = px(7) }) end
            table.insert(t, w)
        end
        if include_wifi and has_wifi then
            push(Theme.icon(wifi_on and "orbit.wifi" or "orbit.wifi-off", px(15), { dim = not wifi_on }))
        end
        if include_bat and bat_cap ~= nil then
            push(HorizontalGroup:new{
                align = "center",
                BatteryIcon:new{ capacity = bat_cap, charging = charging, fg = p.fg, charging_col = p.accent },
                HorizontalSpan:new{ width = px(4) },
                Theme.text(tostring(bat_cap) .. "%", { s = 12, col = p.muted }),
            })
        end
        push(Theme.text(clock_str, { s = 12, b = true, col = p.fg }))
        return HorizontalGroup:new(t)
    end

    local grp = buildCluster(true, true)
    if opts.max_w and grp:getSize().w > opts.max_w and has_wifi then
        if grp.free then grp:free() end
        grp = buildCluster(false, true)
    end
    if opts.max_w and grp:getSize().w > opts.max_w and bat_cap ~= nil then
        if grp.free then grp:free() end
        grp = buildCluster(false, false)
    end
    return grp
end

return Theme
