--[[--
orbit_footer: reversible BookOrbit styling for KOReader's reading footer,
with crisp monochrome Theme.StatusIcon glyphs and Bottom / Top / Dual modes.

Only instance-level shadows are used (ARCHITECTURE.md §5):
  * footer.progress_bar.paintTo: BookOrbit bordered pill track (thick mode)
    or crisp hairline bar (thin mode) with inverted chapter ticks, painted
    strictly inside the bar's own box (ProgressWidget globally untouched)
  * footer.updateFooterText: builds a BookOrbit widget row inside
    footer.text_container[1] honoring user item selection, order,
    Dynamic filler (0, 1, or 2), all_at_once vs tap-to-cycle, font size,
    custom non-NotoSans font faces, StatusIcon mini-icons, and exact height
  * footer.updateFooterContainer: calls the original, then re-applies our
    bar shadow and row widget / muted caption
  * footer.onTocReset: drops our tick cache, then calls the original
  * view.paintTo (instance only): routes placement for "bottom", "top", and
    "both" (dual) modes without registering any top-edge tap zone

Nothing that feeds footer:getHeight() is touched (height, bottom_padding,
bar margins, footer.settings / G_reader_settings), so the CRE bottom margin
(readertypeset.lua:546-553) and the page layout stay exactly as they were.
Repaints use footer:onUpdateFooter(true), never refreshFooter(true, true)
(which would re-apply page margins and re-paginate CRE documents).
]]

local Event = require("ui/event")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Theme = require("orbit_theme")

local Screen = Device.screen
local INK = Theme.INK
local px = Theme.px

local OrbitFooter = {}

-- Per-footer state, keyed weakly by the footer instance.
local states = setmetatable({}, { __mode = "k" })
local hud_overlays = setmetatable({}, { __mode = "k" }) -- ui -> weak set of active HUD overlays

local function isWidgetOnStack(w)
    if not w or w.closed then return false end
    if UIManager.isWidgetShown then
        local ok, shown = pcall(UIManager.isWidgetShown, UIManager, w)
        if ok then return shown == true end
    end
    if type(UIManager._window_stack) == "table" then
        for _, entry in ipairs(UIManager._window_stack) do
            if entry and entry.widget == w then return true end
        end
        return false
    end
    return false
end

local function footerOf(ui)
    return ui and ui.view and ui.view.footer or nil
end

local function classOf(obj)
    return getmetatable(obj)
end

local function safeCall(fn, default)
    local ok, res = pcall(fn)
    if ok and res ~= nil then return res end
    return default
end

local function setting(s, key, default)
    if s and s.plugin and type(s.plugin.getSetting) == "function" then
        local v = s.plugin:getSetting(key)
        if v ~= nil then return v end
    end
    return default
end

local function mirrored(bar)
    local ok, BD = pcall(require, "ui/bidi")
    local m = ok and BD and BD.mirroredUILayout and BD.mirroredUILayout() or false
    if bar and bar.invert_direction then m = not m end
    return m
end

local function hgroup(items)
    local t = { align = "center" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return HorizontalGroup:new(t)
end

local function freeWidget(w)
    if w and type(w.free) == "function" then
        pcall(w.free, w)
    end
end

-- Noisy stock symbol/emoji prefixes injected by ReaderFooter's icon/letter
-- symbol tables (readerfooter.lua:60-115). Never applied to user content
-- modes (book_title, book_author, book_chapter, custom_text).
local PREFIX_MODES = {
    time = true,
    battery = true,
    pages_left = true,
    pages_left_book = true,
    percentage = true,
    book_time_to_read = true,
    chapter_time_to_read = true,
    bookmark_count = true,
    frontlight = true,
    frontlight_warmth = true,
    mem_usage = true,
    wifi_status = true,
}

local STOCK_PREFIX_GLYPHS = {
    "⌚", "🕓", "⏳", "🔋", "", "", "", "",
    "☼", "💡", "⇒", "⇐", "↣", "↢", "⤠", "⤟",
    "⤻", "⥖", "\u{F097}", "‹", "›", "«", "»",
    "✺", "⊛", "->", "=>",
}

-- Pure-Blitbuffer mini-icon mapping for footer modes.
-- Deliberately omits `time`, `page_progress`, and `percentage`;
-- `battery` uses Theme.BatteryIcon.
local STATUS_ICON_MAP = {
    pages_left = "chapter_progress",
    pages_left_book = "pages_left",
    book_time_to_read = "time_left",
    chapter_time_to_read = "chapter_time_left",
    frontlight = "frontlight",
    frontlight_warmth = "frontlight_warmth",
    wifi_status = "wifi",
    mem_usage = "mem_usage",
    bookmark_count = "bookmark_count",
}
OrbitFooter.STATUS_ICON_MAP = STATUS_ICON_MAP

local function stripStockPrefix(text, mode_name, item_prefix)
    local s = tostring(text or "")
    s = s:gsub("^\226\129\166", ""):gsub("\226\129\169$", "")
    if mode_name == "wifi_status" then
        if s:find("", 1, true) then return "Wi-Fi off" end
        if s:find("", 1, true) then return "Wi-Fi" end
    end
    if not PREFIX_MODES[mode_name] then
        return s
    end
    local changed = true
    while changed do
        changed = false
        s = s:gsub("^%s+", "")
        for _i, g in ipairs(STOCK_PREFIX_GLYPHS) do
            if s:sub(1, #g) == g then
                s = s:sub(#g + 1)
                changed = true
                break
            end
        end
    end
    if item_prefix == "letters" then
        s = s:gsub("^[A-Z]+:%s*", "")
    end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

local function resolveSeparator(settings)
    local sep = settings and settings.items_separator
    if sep == "bar" or sep == nil then
        return " · "
    elseif sep == "bullet" then
        return " • "
    elseif sep == "dot" then
        return " · "
    elseif sep == "none" then
        return (settings and settings.item_prefix == "compact_items") and " " or "  "
    end
    return " · "
end

local function resolveFace(footer)
    local st = footer.settings or {}
    local size = tonumber(st.text_font_size) or 14
    local custom_name = st.item_font_name
    local face_path = tostring(st.text_font_face or "")
    local is_default_noto = (custom_name == nil or custom_name == "" or tostring(custom_name):lower():find("notosans", 1, true) ~= nil)
        and (face_path == "" or face_path:lower():find("notosans", 1, true) ~= nil)
    if not is_default_noto and footer.footer_text_face then
        return footer.footer_text_face, size
    end
    local face = safeCall(function()
        return Font:getFace("NotoSans-Regular.ttf", size)
    end, nil)
    return face or footer.footer_text_face or Theme.face(size, "sans"), size
end

local function readBattery(footer, ignore_threshold)
    if Device.hasBattery and not safeCall(function() return Device:hasBattery() end, true) then
        return nil, false
    end
    local powerd = safeCall(function() return Device:getPowerDevice() end, nil)
    if not powerd then return nil, false end
    local main_lvl = safeCall(function() return powerd:getCapacity() end, nil)
    if type(main_lvl) ~= "number" then return nil, false end
    local batt_lvl = main_lvl
    local is_charging = safeCall(function() return powerd:isCharging() end, false) == true
    if Device.hasAuxBattery and safeCall(function() return Device:hasAuxBattery() end, false)
        and safeCall(function() return powerd:isAuxBatteryConnected() end, false) then
        local aux_lvl = safeCall(function() return powerd:getAuxCapacity() end, 0)
        batt_lvl = main_lvl + (type(aux_lvl) == "number" and aux_lvl or 0)
        is_charging = safeCall(function() return powerd:isAuxCharging() end, false) == true
    end
    local st = footer.settings or {}
    if not ignore_threshold and st.all_at_once and batt_lvl > (st.battery_hide_threshold or 100) then
        return nil, false
    end
    return math.floor(Theme.clamp(batt_lvl, 0, 100) + 0.5), is_charging
end

local function readClock()
    local twelve = G_reader_settings ~= nil and G_reader_settings:isTrue("twelve_hour_clock") == true
    local ok_dt, dt = pcall(require, "datetime")
    if ok_dt and type(dt) == "table" and type(dt.secondsToHour) == "function" then
        local ok_c, formatted = pcall(dt.secondsToHour, os.time(), twelve)
        if ok_c and type(formatted) == "string" and formatted ~= "" then
            return formatted
        end
    end
    return os.date(twelve and "%I:%M" or "%H:%M"):gsub("^0(%d:)", "%1")
end

local function textGeneratorFor(footer, mode_name)
    if footer.textGeneratorMap and type(footer.textGeneratorMap[mode_name]) == "function" then
        return footer.textGeneratorMap[mode_name]
    end
    local cls = classOf(footer)
    if cls and cls.textGeneratorMap and type(cls.textGeneratorMap[mode_name]) == "function" then
        return cls.textGeneratorMap[mode_name]
    end
    return nil
end

local function makeTextWidget(str, face, bold, color, max_w)
    return TextWidget:new{
        text = tostring(str or ""),
        face = face,
        bold = bold == true,
        fgcolor = color,
        max_width = max_w,
        padding = 0,
    }
end

local function makeBatteryToken(footer, face, font_size, p, ignore_threshold)
    local cap, charging = readBattery(footer, ignore_threshold)
    if cap == nil then return nil end
    local st = footer.settings or {}
    local font_px = (face and face.size) or (Screen.scaleBySize and Screen:scaleBySize(font_size)) or font_size
    local max_h = (type(footer.height) == "number" and footer.height > 8) and (footer.height - 4) or 14
    local bh = Theme.clamp(math.floor(font_px * 0.72 + 0.5), 9, math.min(14, max_h))
    local pct_str = tostring(cap) .. "%"
    local icon = Theme.BatteryIcon:new{
        capacity = cap,
        charging = charging,
        height = bh,
        fg = INK.black,
        charging_col = Theme.isColor() and p.accent or INK.black,
    }
    local lbl = makeTextWidget(pct_str, face, st.text_font_bold == true, INK.g4)
    local grp = hgroup({
        icon,
        HorizontalSpan:new{ width = math.max(2, px(3)) },
        lbl,
    })
    return { kind = "battery", widget = grp, text = pct_str }
end

local function buildItemToken(footer, s, mode_name, face, font_size, p, max_w)
    local st = footer.settings or {}
    if mode_name == "battery" then
        return makeBatteryToken(footer, face, font_size, p, false)
    elseif mode_name == "time" then
        local clock = readClock()
        local tw = makeTextWidget(clock, face, true, INK.black)
        return { kind = "time", widget = tw, text = clock }
    end

    local gen = textGeneratorFor(footer, mode_name)
    if not gen then return nil end
    local ok, raw, is_merge = pcall(gen, footer)
    if not ok or raw == nil or raw == "" then return nil end

    local cleaned = stripStockPrefix(raw, mode_name, st.item_prefix)
    if mode_name == "additional_content" and (st.items_separator == "bar" or st.items_separator == nil) then
        cleaned = cleaned:gsub(" | ", " · ")
    end
    if cleaned == "" then return nil end

    local truncatable = (mode_name == "book_title" or mode_name == "book_author" or mode_name == "book_chapter")
    local item_max_w = nil
    if truncatable and max_w and max_w > 0 then
        local pct_key = mode_name .. "_max_width_pct"
        local pct = tonumber(st[pct_key]) or 30
        item_max_w = math.max(px(40), math.floor(max_w * pct / 100))
    end
    local tw = makeTextWidget(cleaned, face, st.text_font_bold == true, INK.g4, item_max_w)

    local show_icons = setting(s, "footer_item_icons", true) == true
    local icon_kind = show_icons and STATUS_ICON_MAP[mode_name] or nil
    local widget = tw
    if icon_kind then
        local font_px = (face and face.size) or (Screen.scaleBySize and Screen:scaleBySize(font_size)) or font_size
        local max_h = (type(footer.height) == "number" and footer.height > 8) and (footer.height - 4) or 13
        local ih = Theme.clamp(math.floor(font_px * 0.72 + 0.5), 9, math.min(13, max_h))
        local icon_col = (mode_name == "wifi_status" and cleaned:lower():find("off", 1, true)) and INK.g8 or INK.g3
        local icon = Theme.StatusIcon:new{ kind = icon_kind, height = ih, fg = icon_col }
        local gap = math.max(px(3), math.floor(font_px * 0.22))
        widget = hgroup({ icon, HorizontalSpan:new{ width = gap }, tw })
    end

    return {
        kind = mode_name,
        widget = widget,
        text_widget = tw,
        icon_kind = icon_kind,
        text = cleaned,
        truncatable = truncatable,
        is_merge = is_merge == true,
        max_w = item_max_w,
    }
end

local function isAdjacentCluster(prev, cur)
    return (prev.kind == "battery" and cur.kind == "time")
        or (prev.kind == "time" and cur.kind == "battery")
end

local function buildSegmentWidget(tokens, face, sep_str, cluster_gap)
    local children = {}
    local sep_widgets = {}
    for i, tok in ipairs(tokens) do
        if i > 1 then
            local prev = tokens[i - 1]
            if isAdjacentCluster(prev, tok) then
                table.insert(children, HorizontalSpan:new{ width = cluster_gap })
            elseif not prev.is_merge and not tok.is_merge then
                local sep = makeTextWidget(sep_str, face, false, INK.g6)
                table.insert(sep_widgets, sep)
                table.insert(children, sep)
            end
        end
        table.insert(children, tok.widget)
    end
    return hgroup(children), sep_widgets
end

local function measureSegment(tokens, face, sep_str, cluster_gap)
    local w = 0
    local sep_w = 0
    if sep_str ~= "" then
        local probe = makeTextWidget(sep_str, face, false, INK.g6)
        sep_w = probe:getSize().w
        freeWidget(probe)
    end
    for i, tok in ipairs(tokens) do
        if i > 1 then
            local prev = tokens[i - 1]
            if isAdjacentCluster(prev, tok) then
                w = w + cluster_gap
            elseif not prev.is_merge and not tok.is_merge then
                w = w + sep_w
            end
        end
        w = w + tok.widget:getSize().w
    end
    return w
end

function OrbitFooter.isEnabled(ui)
    local footer = footerOf(ui)
    return footer ~= nil and states[footer] ~= nil
end

function OrbitFooter.getLastTopRect(ui)
    local footer = footerOf(ui)
    local s = footer and states[footer]
    return s and s.last_top_rect or nil
end

--- Chapter ticks as fractions of the book, cached until the ToC or the page
--- count changes.
function OrbitFooter.ticks(footer, s)
    local ui = s.ui
    local total = footer.pages
    if type(total) ~= "number" or total <= 0 then
        local ok, n = pcall(function() return ui.document:getPageCount() end)
        total = ok and n or 0
    end
    local toc_ref = ui.toc and ui.toc.toc
    local c = s.cache
    if c and c.total == total and c.toc == toc_ref then return c.ticks end
    local list = {}
    if ui.toc and total > 1 then
        local ok, ticks = pcall(function() return ui.toc:getTocTicksFlattened() end)
        if ok and type(ticks) == "table" then
            for _i, t in ipairs(ticks) do
                if type(t) == "number" then table.insert(list, t / total) end
            end
        end
    end
    s.cache = { total = total, toc = toc_ref, ticks = list }
    return list
end

local function shouldDedupBottomProgress(s)
    return setting(s, "footer_position", "bottom") == "both"
        and setting(s, "top_progress_bar", "book") ~= "off"
        and setting(s, "dedup_bottom_progress", true) == true
end

local function topProgressMetrics(s)
    if setting(s, "footer_position", "bottom") ~= "both" then
        return 0, 0, 0, 0
    end
    local mode = setting(s, "top_progress_bar", "book")
    if mode == "off" or not mode then
        return 0, 0, 0, 0
    end
    local style = setting(s, "top_progress_style", "pill")
    local prog_h
    if style == "thin" then
        prog_h = math.max(2, px(2))
    elseif style == "thick" then
        prog_h = math.max(6, px(5))
    else
        prog_h = math.max(4, px(3))
    end
    -- height, top bezel inset, gap below track, bottom clearance
    return prog_h, px(2), px(2), px(2)
end

local function clamp01(v)
    if type(v) ~= "number" or v ~= v then return 0 end
    return Theme.clamp(v, 0, 1)
end

--- Computes book or chapter progress fraction in [0.0, 1.0].
--- Falls back gracefully to book progress when a document has no TOC.
function OrbitFooter.topProgressFraction(footer, s)
    local mode = setting(s, "top_progress_bar", "book")
    if mode == "off" or not mode then return nil end

    local ui = (s and s.ui) or footer.ui
    local pageno = footer.pageno or (ui and ui.getCurrentPage and safeCall(function() return ui:getCurrentPage() end, 1)) or 1
    local pages = footer.pages
    if type(pages) ~= "number" or pages <= 0 then
        pages = (ui and ui.document and safeCall(function() return ui.document:getPageCount() end, 0)) or 0
    end

    local function bookFrac()
        if type(footer.getBookProgress) == "function" then
            local ok, f = pcall(footer.getBookProgress, footer)
            if ok and type(f) == "number" then return clamp01(f) end
        end
        if ui and ui.document and type(ui.document.hasHiddenFlows) == "function"
            and safeCall(function() return ui.document:hasHiddenFlows() end, false) then
            local flow = safeCall(function() return ui.document:getPageFlow(pageno) end, 0)
            local page = safeCall(function() return ui.document:getPageNumberInFlow(pageno) end, pageno)
            local total = safeCall(function() return ui.document:getTotalPagesInFlow(flow) end, pages)
            if total and total > 0 then return clamp01(page / total) end
        end
        if type(footer.percent_finished) == "number" then
            return clamp01(footer.percent_finished)
        end
        if pages > 0 then return clamp01(pageno / pages) end
        return 0
    end

    if mode == "chapter" then
        if type(footer.getChapterProgress) == "function" then
            local ok, f = pcall(footer.getChapterProgress, footer, true, pageno)
            if ok and type(f) == "number" then return clamp01(f) end
        end
        if ui and ui.toc and type(ui.toc.getChapterPageCount) == "function" then
            local total = safeCall(function() return ui.toc:getChapterPageCount(pageno) end, nil)
            local done = type(ui.toc.getChapterPagesDone) == "function"
                and safeCall(function() return ui.toc:getChapterPagesDone(pageno) end, nil)
                or nil
            if type(total) == "number" and total > 0 and type(done) == "number" then
                return clamp01((done + 1) / total)
            end
        end
        -- No TOC / chapter bounds: fall back gracefully to book progress.
        return bookFrac()
    end

    return bookFrac()
end

--- Replacement for ProgressWidget:paintTo on the footer's bar instance ONLY.
--- ProgressWidget globally is never mutated.
function OrbitFooter.paintBar(footer, bar, bb, x, y)
    local w, h = bar.width or 0, bar.height or 0
    if not bar.dimen then
        bar.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    else
        bar.dimen.x, bar.dimen.y, bar.dimen.w, bar.dimen.h = x, y, w, h
    end
    local s = states[footer]
    if not s then return end
    -- Suppress bottom progress painting when deduplicated onto the top bar,
    -- leaving container height untouched (zero crengine re-pagination).
    if shouldDedupBottomProgress(s) then
        return
    end
    if w <= 0 or h <= 0 then return end
    local p = Theme.palette(setting(s, "card_style", nil))
    local st = footer.settings or {}
    local inset = math.max(0, (bar.margin_h or 0))
    local tw = w - 2 * inset
    if tw <= 0 then return end

    local pct = type(bar.percentage) == "number" and bar.percentage or 0
    local chapter_mode = st.chapter_progress_bar == true
    local show_ticks = (st.toc_markers ~= false) and (not chapter_mode)
    local tick_w = math.max(1, tonumber(bar.tick_width) or Theme.hair())
    local is_thin = (st.progress_style_thin == true) or (h < math.max(5, px(6)))

    if is_thin then
        local bar_h = math.max(1, math.min(h, px(3)))
        Theme.paintTrack(bb, x + inset, y, tw, h, {
            palette = p,
            frac = pct,
            bar_h = bar_h,
            flat = true,
            track = INK.ge,
            fill = Theme.isColor() and p.accent or INK.black,
            ticks = show_ticks and OrbitFooter.ticks(footer, s) or nil,
            tick_col = INK.black,
            tick_fill_col = INK.white,
            tick_w = math.max(1, tick_w),
            mirrored = mirrored(bar),
            knob = false,
        })
    else
        local bar_h = Theme.clamp(math.floor(h * 0.72 + 0.5), math.max(6, px(6)), math.min(h, px(10)))
        local border = 1
        Theme.paintTrack(bb, x + inset, y, tw, h, {
            palette = p,
            frac = pct,
            bar_h = bar_h,
            border = border,
            border_col = INK.g8,
            track = INK.white,
            fill = Theme.isColor() and p.accent or INK.black,
            ticks = show_ticks and OrbitFooter.ticks(footer, s) or nil,
            tick_col = INK.black,
            tick_fill_col = INK.white,
            tick_w = tick_w,
            mirrored = mirrored(bar),
            knob = false,
        })
    end
end

--- Resolves active user-configured modes split into segments by dynamic_filler.
--- Preserves exact user selection, order, and all_at_once vs tap-to-cycle mode.
--- In dual ("both") mode with top_bar_right_status & dedup_bottom_status on,
--- automatically omits battery & time from the bottom bar.
function OrbitFooter.collectSegments(footer, s)
    local st = footer.settings or {}
    if not (footer.mode_index and #footer.mode_index > 0) then return nil end
    if footer.has_no_mode then return nil end

    local pos = s and setting(s, "footer_position", "bottom") or "bottom"
    local dedup = (pos == "both")
        and (setting(s, "top_bar_right_status", true) == true)
        and (setting(s, "dedup_bottom_status", true) == true)

    if not st.all_at_once then
        local m = footer.mode_index[footer.mode]
        if not m or m == "off" or not st[m] then return nil end
        if m == "dynamic_filler" or m == "dynamic_filler2" then return nil end
        return { { m } }
    end

    local filler_enabled = st.disable_progress_bar or st.progress_bar_position ~= "alongside"
    local segs = { {} }
    for _i, m in ipairs(footer.mode_index) do
        if st[m] then
            if m == "dynamic_filler" or m == "dynamic_filler2" then
                if filler_enabled then
                    table.insert(segs, {})
                end
            elseif not (dedup and (m == "battery" or m == "time")) then
                table.insert(segs[#segs], m)
            end
        end
    end
    local non_empty = {}
    for _i, seg in ipairs(segs) do
        if #seg > 0 then table.insert(non_empty, seg) end
    end
    if #non_empty == 0 then return nil end
    if #non_empty > 3 then
        local tail = non_empty[3]
        for i = 4, #non_empty do
            for _j, m in ipairs(non_empty[i]) do table.insert(tail, m) end
        end
        return { non_empty[1], non_empty[2], tail }
    end
    return segs
end

--- Builds a BookOrbit HorizontalGroup row widget for ReaderFooter.text_container.
--- Returns widget, width (or nil when no custom row applies).
function OrbitFooter.buildRow(footer, s, max_w)
    if not (footer and s) then return nil end
    local st = footer.settings or {}
    local raw_segs = OrbitFooter.collectSegments(footer, s)
    if not raw_segs then return nil end

    local p = Theme.palette(setting(s, "card_style", nil))
    local face, font_size = resolveFace(footer)
    local sep_str = resolveSeparator(st)
    local cluster_gap = math.max(px(6), math.floor(font_size * 0.5))

    local tok_segs = {}
    local has_any = false
    for _i, seg in ipairs(raw_segs) do
        local toks = {}
        for _j, m in ipairs(seg) do
            local tok = buildItemToken(footer, s, m, face, font_size, p, max_w)
            if tok then
                table.insert(toks, tok)
                has_any = true
            end
        end
        table.insert(tok_segs, toks)
    end
    if not has_any then return nil end

    local active_segs = {}
    local has_filler = #raw_segs > 1
    if not has_filler then
        active_segs = { tok_segs[1] }
    else
        -- Preserve leading/trailing empty filler slots so left-only and
        -- right-only filler layouts align properly; collapse adjacent empties.
        for _i, toks in ipairs(tok_segs) do
            if #toks > 0 or #active_segs == 0 or #active_segs[#active_segs] > 0 then
                table.insert(active_segs, toks)
            end
        end
        if #active_segs > 3 then
            local tail = active_segs[3]
            for i = 4, #active_segs do
                for _j, tok in ipairs(active_segs[i]) do table.insert(tail, tok) end
            end
            active_segs = { active_segs[1], active_segs[2], tail }
        end
    end

    -- Overflow protection: shrink truncatable title/author/chapter items so
    -- right-aligned battery/clock never get pushed off-screen.
    if max_w and max_w > 0 then
        local min_gap = px(8)
        local widths = {}
        local sum_w = 0
        local trunc_toks = {}
        for i, toks in ipairs(active_segs) do
            widths[i] = measureSegment(toks, face, sep_str, cluster_gap)
            sum_w = sum_w + widths[i]
            for _j, tok in ipairs(toks) do
                if tok.truncatable then table.insert(trunc_toks, tok) end
            end
        end
        local gap_budget = math.max(0, #active_segs - 1) * min_gap
        local overflow = (sum_w + gap_budget) - max_w
        if overflow > 0 and #trunc_toks > 0 then
            for _i, tok in ipairs(trunc_toks) do
                if overflow <= 0 then break end
                local cur_w = tok.widget:getSize().w
                local target_w = math.max(px(40), cur_w - overflow)
                if target_w < cur_w then
                    freeWidget(tok.widget)
                    tok.widget = makeTextWidget(tok.text, face, st.text_font_bold == true, INK.g4, target_w)
                    overflow = overflow - (cur_w - tok.widget:getSize().w)
                end
            end
        end
    end

    local seg_widgets = {}
    local seg_widths = {}
    for i, toks in ipairs(active_segs) do
        local sw, _ = buildSegmentWidget(toks, face, sep_str, cluster_gap)
        seg_widgets[i] = sw
        seg_widths[i] = sw:getSize().w
    end

    if #seg_widgets == 1 then
        return seg_widgets[1], seg_widths[1]
    end

    local row_items = {}
    if #seg_widgets == 2 then
        local lw, rw = seg_widths[1], seg_widths[2]
        local avail = max_w or (lw + rw)
        local gap = math.max(px(6), avail - lw - rw)
        table.insert(row_items, seg_widgets[1])
        table.insert(row_items, HorizontalSpan:new{ width = gap })
        table.insert(row_items, seg_widgets[2])
    else
        local lw, cw, rw = seg_widths[1], seg_widths[2], seg_widths[3]
        local avail = max_w or (lw + cw + rw)
        local half = math.floor((avail - cw) / 2)
        local g1 = math.max(px(6), half - lw)
        local g2 = math.max(px(6), (avail - cw - lw - g1) - rw)
        table.insert(row_items, seg_widgets[1])
        table.insert(row_items, HorizontalSpan:new{ width = g1 })
        table.insert(row_items, seg_widgets[2])
        table.insert(row_items, HorizontalSpan:new{ width = g2 })
        table.insert(row_items, seg_widgets[3])
    end

    local row = hgroup(row_items)
    return row, row:getSize().w
end

-- ---------------------------------------------------------------- top bar
local function topLeftText(footer, s)
    local mode = setting(s, "top_bar_left", "author_title")
    if mode == "none" then return "" end
    local ui = s.ui
    local props = (ui and ui.doc_props) or {}
    local author = tostring(props.authors or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local title = tostring(props.display_title or props.title or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local chapter = ""
    if ui and ui.toc and type(ui.toc.getTocTitleByPage) == "function" then
        local pageno = footer.pageno or (ui.getCurrentPage and safeCall(function() return ui:getCurrentPage() end, 1)) or 1
        chapter = tostring(safeCall(function() return ui.toc:getTocTitleByPage(pageno) end, "") or "")
        chapter = chapter:gsub("^%s+", ""):gsub("%s+$", "")
    end

    local function join(a, b)
        if a ~= "" and b ~= "" then return a .. " · " .. b end
        return a ~= "" and a or b
    end

    if mode == "author_title" then
        return join(author, title)
    elseif mode == "book_title" then
        return title
    elseif mode == "chapter_title" then
        return chapter
    elseif mode == "title_chapter" then
        return join(title, chapter)
    end
    return ""
end

local function topBarHeight(footer, s)
    local bar_h = math.max(px(24), (type(footer.height) == "number" and footer.height > 0) and footer.height or px(28))
    local pos = s and setting(s, "footer_position", "bottom") or "bottom"
    if pos == "top" then
        local st = footer.settings or {}
        if not st.disable_progress_bar and footer.progress_bar and (footer.progress_bar.height or 0) > 0
            and st.progress_bar_position == "below" then
            local p_h = footer.progress_bar.height or 0
            local top_pad, gap_below, bot_pad = px(2), px(2), px(2)
            return bar_h, top_pad, top_pad + p_h + gap_below + bar_h + bot_pad
        end
        local top_pad = math.max(0, tonumber(footer.bottom_padding) or 0)
        local fc = footer.footer_content
        if fc and type(fc.getSize) == "function" then
            local ok, sz = pcall(fc.getSize, fc)
            if ok and sz and type(sz.h) == "number" and sz.h > bar_h then
                bar_h = sz.h
            end
        end
        return bar_h, top_pad, bar_h + top_pad
    end
    local prog_h, top_inset, gap_below, bot_pad = topProgressMetrics(s)
    if prog_h > 0 then
        return bar_h, top_inset, top_inset + prog_h + gap_below + bar_h + bot_pad
    end
    local top_pad = math.max(0, tonumber(footer.bottom_padding) or 0)
    return bar_h, top_pad, bar_h + top_pad
end

--- Minimum physical-pixel top margin required so crengine line 1 never clips
--- behind the opaque top status bar. Returns 0 when top bar is inactive or
--- reclaim_height is enabled.
function OrbitFooter.topMarginFloor(footer, s)
    s = s or (footer and states[footer])
    if not (footer and s) then return 0 end
    local pos = setting(s, "footer_position", "bottom")
    if pos ~= "top" and pos ~= "both" then return 0 end
    local st = footer.settings or {}
    if footer.reclaim_height or st.reclaim_height or st.disabled then return 0 end
    local view = s.view or footer.view or (s.ui and s.ui.view)
    if view and view.footer_visible == false then return 0 end
    local _bar_h, _top_pad, total_h = topBarHeight(footer, s)
    return total_h + px(3)
end

--- Re-applies document top margin via ReaderTypeset without mutating saved
--- user settings (G_reader_settings, doc_settings, or configurable).
function OrbitFooter.syncTopMargin(footer, s, force_floor)
    s = s or (footer and states[footer])
    local ui = (s and s.ui) or (footer and footer.ui)
    local ts = ui and ui.typeset
    local doc = ui and ui.document
    if not (ts and doc and type(doc.setPageMargins) == "function") then return false end
    local m = ts.unscaled_margins
    if type(m) ~= "table" or #m < 4 then
        local c = doc.configurable
        if type(c) == "table" and type(c.h_page_margins) == "table" then
            m = {
                c.h_page_margins[1] or 0,
                c.t_page_margin or 0,
                c.h_page_margins[2] or 0,
                c.b_page_margin or 0,
            }
        else
            return false
        end
    end
    local left = Screen:scaleBySize(m[1])
    local stock_top = Screen:scaleBySize(m[2])
    local right = Screen:scaleBySize(m[3])
    local bottom = Screen:scaleBySize(m[4]) + ((footer and footer.reclaim_height) and 0 or (footer and footer.getHeight and footer:getHeight() or 0))
    local floor_top = (force_floor ~= nil) and force_floor or OrbitFooter.topMarginFloor(footer, s)
    local eff_top = (floor_top > 0 and stock_top < floor_top) and floor_top or stock_top
    local key = tostring(left) .. ":" .. tostring(eff_top) .. ":" .. tostring(right) .. ":" .. tostring(bottom)
    if s and s.applied_margins_key == key then return false end
    local raw_fn = (s and s.prev_doc_margins) or doc.setPageMargins
    local ok, err = pcall(raw_fn, doc, left, eff_top, right, bottom)
    if not ok then
        logger.warn("orbitreader: setPageMargins failed:", err)
        return false
    end
    if s then
        s.applied_margins_key = key
        s.margin_raised = (eff_top > stock_top)
    end
    if ui.handleEvent then
        pcall(ui.handleEvent, ui, Event:new("UpdatePos"))
    end
    return true
end

function OrbitFooter.getTopBarHeight(ui)
    local footer = footerOf(ui)
    local s = footer and states[footer]
    if not (footer and s) then return 0 end
    local _bar_h, _top_pad, total_h = topBarHeight(footer, s)
    return total_h
end

--- True when `ReaderView:paintTo` is drawing into an off-screen thumbnail or
--- narrower sub-view buffer (e.g. readerthumbnail.lua:512).
--- Note: we intentionally do NOT check `view.render_mode`, because in KOReader
--- that field stores the DjVu/PDF color render mode (0 = color) and is non-nil
--- on every normal screen render (readerview.lua:51, 972-973).
local function isOffscreenTarget(view, bb)
    if not bb then return true end
    local bw = bb.getWidth and bb:getWidth()
    local bh = bb.getHeight and bb:getHeight()
    local vw = (view and view.dimen and view.dimen.w) or (Screen.getWidth and Screen:getWidth()) or 0
    local vh = (view and view.dimen and view.dimen.h) or (Screen.getHeight and Screen:getHeight()) or 0
    if bw and vw > 0 and bw < vw then return true end
    if bh and vh > 0 and bh < vh then return true end
    if Screen.bb and bb ~= Screen.bb and vw > 0 and Screen.getWidth and vw < Screen:getWidth() then
        return true
    end
    return false
end

--- Marks the exact top strip rectangle dirty for partial E Ink refreshes.
function OrbitFooter.markTopBarDirty(footer, s, min_h)
    s = s or (footer and states[footer])
    local view = (s and s.view) or (footer and footer.view) or (s and s.ui and s.ui.view)
    if not view then return nil end
    local d = view.dimen
    local vx = (d and type(d.x) == "number") and d.x or 0
    local vy = (d and type(d.y) == "number") and d.y or 0
    local vw = (d and type(d.w) == "number" and d.w > 0) and d.w or Screen:getWidth()
    local _bar_h, _top_pad, total_h = topBarHeight(footer, s)
    local dirty_h = math.max(total_h, min_h or 0)
    local top_rect = Geom:new{ x = vx, y = vy, w = vw, h = dirty_h }
    local target = view.dialog or view
    UIManager:setDirty(target, "ui", top_rect)
    return top_rect
end

--- Marks both active passive status bar strips (top and/or bottom) dirty in
--- the same UI tick so opening/closing the center HUD cleanly clears or
--- restores them without re-paginating.
function OrbitFooter.markBarsDirty(ui)
    local footer = footerOf(ui)
    local s = footer and states[footer]
    if not (footer and s) then return nil, nil end
    local view = s.view or footer.view or (ui and ui.view)
    if not view then return nil, nil end
    local pos = setting(s, "footer_position", "bottom")
    local top_rect, bot_rect = nil, nil
    if pos == "top" or pos == "both" then
        top_rect = OrbitFooter.markTopBarDirty(footer, s, s.last_top_h or 0)
    end
    if pos == "bottom" or pos == "both" then
        local d = view.dimen
        local vx = (d and type(d.x) == "number") and d.x or 0
        local vy = (d and type(d.y) == "number") and d.y or 0
        local vw = (d and type(d.w) == "number" and d.w > 0) and d.w or Screen:getWidth()
        local vh = (d and type(d.h) == "number" and d.h > 0) and d.h or Screen:getHeight()
        local fh = 0
        if footer.getHeight then
            local ok_h, h = pcall(footer.getHeight, footer)
            if ok_h and type(h) == "number" and h > 0 then fh = h end
        end
        if fh <= 0 and type(footer.height) == "number" and footer.height > 0 then
            fh = footer.height + (tonumber(footer.bottom_padding) or 0)
        end
        if fh > 0 then
            bot_rect = Geom:new{ x = vx, y = vy + vh - fh, w = vw, h = fh }
            UIManager:setDirty(view.dialog or view, "ui", bot_rect)
        end
    end
    return top_rect, bot_rect
end

--- True when a registered center-tap reader HUD overlay is currently live on
--- UIManager's window stack (pruning stale entries left by abrupt closes).
function OrbitFooter.isSuppressedByOverlay(ui)
    local set = ui and hud_overlays[ui]
    if not set then return false end
    local footer = footerOf(ui)
    local s = footer and states[footer]
    if s and setting(s, "hide_bars_on_hud", true) ~= true then
        return false
    end
    local live = false
    for w in pairs(set) do
        if isWidgetOnStack(w) then
            live = true
        else
            set[w] = nil
        end
    end
    return live
end

function OrbitFooter.registerHudOverlay(ui, widget)
    if not (ui and widget) then return false end
    local set = hud_overlays[ui]
    if not set then
        set = setmetatable({}, { __mode = "k" })
        hud_overlays[ui] = set
    end
    set[widget] = true
    OrbitFooter.markBarsDirty(ui)
    return true
end

function OrbitFooter.unregisterHudOverlay(ui, widget)
    local set = ui and hud_overlays[ui]
    if not set then return false end
    if widget == nil then
        if next(set) == nil then return false end
        for w in pairs(set) do set[w] = nil end
    else
        if not set[widget] then return false end
        set[widget] = nil
    end
    OrbitFooter.markBarsDirty(ui)
    return true
end

--- Paints the BookOrbit top status bar (used when footer_position == "both").
function OrbitFooter.paintTopBar(footer, s, bb, x, y)
    x, y = x or 0, y or 0
    local view = (s and s.view) or footer.view or (s and s.ui and s.ui.view)
    local sw = (view and view.dimen and view.dimen.w and view.dimen.w > 0) and view.dimen.w or Screen:getWidth()
    local st = footer.settings or {}
    local p = Theme.palette(setting(s, "card_style", nil))
    local face, font_size = resolveFace(footer)
    local bar_h, top_pad, total_h = topBarHeight(footer, s)
    local prog_h, top_inset, gap_below = topProgressMetrics(s)
    local p_margin = Screen.scaleBySize and Screen:scaleBySize(st.progress_margin_width or 10) or (st.progress_margin_width or 10)
    local mx = st.disable_progress_bar and (footer.horizontal_margin or px(10)) or p_margin
    local inner_w = math.max(px(40), sw - 2 * mx)

    -- Opaque background strip (fixed-layout/PDF safety; single-pass Night Mode safe).
    Theme.fillRect(bb, x, y, sw, total_h, INK.white)
    if setting(s, "top_bar_divider", false) == true then
        Theme.fillRect(bb, x, y + total_h - 1, sw, 1, INK.g2)
    end

    -- X4 layout: slim bordered pill progress bar sits ABOVE the status text row.
    local text_y = y + top_pad
    if prog_h > 0 then
        local prog_y = y + top_inset
        text_y = prog_y + prog_h + gap_below
        local style = setting(s, "top_progress_style", "pill")
        local mode = setting(s, "top_progress_bar", "book")
        local frac = OrbitFooter.topProgressFraction(footer, s) or 0
        local show_ticks = (setting(s, "top_progress_ticks", false) == true) and (mode == "book")
        local tick_w = math.max(1, tonumber(footer.progress_bar and footer.progress_bar.tick_width) or Theme.hair())
        if style == "thin" then
            Theme.paintTrack(bb, x + mx, prog_y, inner_w, prog_h, {
                palette = p,
                frac = frac,
                bar_h = prog_h,
                flat = true,
                track = INK.ge,
                fill = Theme.isColor() and p.accent or INK.black,
                ticks = show_ticks and OrbitFooter.ticks(footer, s) or nil,
                tick_col = INK.black,
                tick_fill_col = INK.white,
                tick_w = tick_w,
                mirrored = mirrored(footer.progress_bar),
                knob = false,
            })
        else
            Theme.paintTrack(bb, x + mx, prog_y, inner_w, prog_h, {
                palette = p,
                frac = frac,
                bar_h = prog_h,
                border = 1,
                border_col = INK.g8,
                track = INK.white,
                fill = Theme.isColor() and p.accent or INK.black,
                ticks = show_ticks and OrbitFooter.ticks(footer, s) or nil,
                tick_col = INK.black,
                tick_fill_col = INK.white,
                tick_w = tick_w,
                mirrored = mirrored(footer.progress_bar),
                knob = false,
            })
        end
    end

    local right_w = 0
    local right_grp = nil
    if setting(s, "top_bar_right_status", true) == true then
        local r_items = {}
        local bat = makeBatteryToken(footer, face, font_size, p, true)
        local cluster_gap = math.max(px(6), math.floor(font_size * 0.5))
        if bat then
            table.insert(r_items, bat.widget)
            table.insert(r_items, HorizontalSpan:new{ width = cluster_gap })
        end
        table.insert(r_items, makeTextWidget(readClock(), face, true, INK.black))
        right_grp = hgroup(r_items)
        right_w = right_grp:getSize().w
    end

    local left_str = topLeftText(footer, s)
    local left_w_max = math.max(0, inner_w - right_w - (right_w > 0 and px(12) or 0))
    local left_tw = nil
    if left_str ~= "" and left_w_max >= px(32) then
        left_tw = makeTextWidget(left_str, face, false, INK.g4, left_w_max)
        if type(left_tw.getFittedText) == "function" then
            local ok, fitted, add_ellipsis = pcall(left_tw.getFittedText, left_tw)
            if ok and type(fitted) == "string" and add_ellipsis then
                local clean_fit = fitted .. "…"
                freeWidget(left_tw)
                left_tw = makeTextWidget(clean_fit, face, false, INK.g4, left_w_max)
            end
        end
    end

    if left_tw then
        local ls = left_tw:getSize()
        local ly = text_y + math.floor((bar_h - ls.h) / 2)
        left_tw:paintTo(bb, x + mx, ly)
        freeWidget(left_tw)
    end
    if right_grp then
        local rs = right_grp:getSize()
        local ry = text_y + math.floor((bar_h - rs.h) / 2)
        right_grp:paintTo(bb, x + sw - mx - rs.w, ry)
        freeWidget(right_grp)
    end

    s.last_top_h = total_h
    s.last_top_rect = Geom:new{ x = x, y = y, w = sw, h = total_h }
end

--- Paints the styled ReaderFooter itself at the top edge ("top" mode).
local function paintFooterAtTop(footer, s, bb, x, y)
    x, y = x or 0, y or 0
    local view = (s and s.view) or footer.view or (s and s.ui and s.ui.view)
    local sw = (view and view.dimen and view.dimen.w and view.dimen.w > 0) and view.dimen.w or Screen:getWidth()
    local st = footer.settings or {}
    local bar_h, top_pad, total_h = topBarHeight(footer, s)
    Theme.fillRect(bb, x, y, sw, total_h, INK.white)
    if setting(s, "top_bar_divider", false) == true then
        Theme.fillRect(bb, x, y + total_h - 1, sw, 1, INK.g2)
    end

    -- In "top" mode with progress_bar_position == "below" (KOReader bottom default),
    -- flip the progress bar ABOVE the status text row to match the X4 top layout.
    local has_bar = not st.disable_progress_bar and footer.progress_bar and (footer.progress_bar.height or 0) > 0
    if has_bar and st.progress_bar_position == "below" and footer.text_container and footer.text_container[1] then
        local p_margin = Screen.scaleBySize and Screen:scaleBySize(st.progress_margin_width or 10) or (st.progress_margin_width or 10)
        local mx = p_margin
        local prog_y = y + top_pad
        local p_h = footer.progress_bar.height or 0
        footer.progress_bar.width = math.max(0, sw - 2 * mx)
        footer.progress_bar:paintTo(bb, x + mx, prog_y)
        local text_y = prog_y + p_h + px(2)
        local rw = footer.text_container[1]
        local rs = rw:getSize()
        local tx = x + mx
        if st.align == "center" then
            tx = x + math.floor((sw - rs.w) / 2)
        elseif st.align == "right" then
            tx = x + sw - mx - rs.w
        end
        rw:paintTo(bb, tx, text_y + math.floor((bar_h - rs.h) / 2))
    elseif footer.footer_content and type(footer.footer_content.paintTo) == "function" then
        footer.footer_content:paintTo(bb, x, y + top_pad)
    elseif footer.text_container and footer.text_container[1] and type(footer.text_container[1].paintTo) == "function" then
        local p_margin = Screen.scaleBySize and Screen:scaleBySize(st.progress_margin_width or 10) or 10
        local mx = st.disable_progress_bar and (footer.horizontal_margin or px(10)) or p_margin
        local rw = footer.text_container[1]
        local rs = rw:getSize()
        local ry = y + top_pad + math.floor((bar_h - rs.h) / 2)
        rw:paintTo(bb, x + mx, ry)
        if has_bar then
            footer.progress_bar:paintTo(bb, x + mx, y + total_h - (footer.progress_bar.height or 0))
        end
    end
    local rect = Geom:new{ x = x, y = y, w = sw, h = total_h }
    if footer.footer_content then
        footer.footer_content.dimen = rect
    end
    s.last_top_h = total_h
    s.last_top_rect = rect
end

-- ---------------------------------------------------------- lifecycle hooks
local function clearRowWidget(footer, s)
    if s.row_widget then
        if footer.text_container and footer.text_container[1] == s.row_widget then
            footer.text_container[1] = footer.footer_text
        end
        freeWidget(s.row_widget)
        s.row_widget = nil
    end
end

function OrbitFooter.applyText(footer)
    local s = states[footer]
    local t = footer.footer_text
    if not (s and t) then return end
    if s.text ~= t then
        s.text = t
        s.had_fg = rawget(t, "fgcolor") ~= nil
        s.prev_fg = rawget(t, "fgcolor")
    end
    t.fgcolor = INK.g4
end

function OrbitFooter.applyBar(footer)
    local s = states[footer]
    local pb = footer.progress_bar
    if not (s and pb) then return end
    if s.pb ~= pb then
        if s.pb and rawget(s.pb, "paintTo") == s.paint then s.pb.paintTo = s.prev_pb_paint end
        s.pb = pb
        s.prev_pb_paint = rawget(pb, "paintTo")
    end
    pb.paintTo = s.paint
end

function OrbitFooter.applyView(footer)
    local s = states[footer]
    local view = s and (footer.view or (s.ui and s.ui.view))
    if not (s and view) then return end
    if s.view ~= view then
        if s.view then
            if rawget(s.view, "paintTo") == s.view_paint then
                s.view.paintTo = s.prev_view_paint
            end
            if rawget(s.view, "onReaderFooterVisibilityChange") == s.view_vis then
                s.view.onReaderFooterVisibilityChange = s.prev_view_vis
            end
        end
        s.view = view
        s.prev_view_paint = rawget(view, "paintTo")
        s.prev_view_vis = rawget(view, "onReaderFooterVisibilityChange")
    end
    view.paintTo = s.view_paint
    view.onReaderFooterVisibilityChange = s.view_vis
end

--- Shadows ui.typeset.onSetPageMargins strictly on the instance so reflowable
--- EPUBs keep line 1 below the opaque top status bar without mutating saved
--- margin settings or triggering double crengine re-layouts.
function OrbitFooter.applyTypeset(footer)
    local s = states[footer]
    local ts = s and s.ui and s.ui.typeset
    if not (s and ts) then return end
    if s.typeset ~= ts then
        if s.typeset and rawget(s.typeset, "onSetPageMargins") == s.ts_margins then
            s.typeset.onSetPageMargins = s.prev_ts_margins
        end
        s.typeset = ts
        s.prev_ts_margins = rawget(ts, "onSetPageMargins")
        local ts_cls = classOf(ts)
        s.ts_margins = function(this, margins, when_applied_callback)
            local orig = s.prev_ts_margins or (ts_cls and ts_cls.onSetPageMargins)
            local doc = (s.ui and s.ui.document) or (this.ui and this.ui.document)
            local floor_top = OrbitFooter.topMarginFloor(footer, s)
            if floor_top <= 0 or not doc or type(doc.setPageMargins) ~= "function" then
                if orig then return orig(this, margins, when_applied_callback) end
                return
            end
            local prev_raw_doc = rawget(doc, "setPageMargins")
            local prev_doc_fn = doc.setPageMargins
            doc.setPageMargins = function(d, left, top, right, bottom, ...)
                local eff_top = (type(top) == "number" and top < floor_top) and floor_top or top
                s.applied_margins_key = tostring(left) .. ":" .. tostring(eff_top) .. ":" .. tostring(right) .. ":" .. tostring(bottom)
                s.margin_raised = (type(top) == "number" and eff_top > top)
                return prev_doc_fn(d, left, eff_top, right, bottom, ...)
            end
            local ok, res = pcall(function()
                if orig then return orig(this, margins, when_applied_callback) end
            end)
            doc.setPageMargins = prev_raw_doc
            if not ok then error(res, 0) end
            return res
        end
    end
    ts.onSetPageMargins = s.ts_margins
end

local function availableTextWidth(footer, s)
    local sw = footer._saved_screen_width or Screen:getWidth()
    local st = footer.settings or {}
    local h_margin = footer.horizontal_margin or 0
    local p_margin = Screen.scaleBySize and Screen:scaleBySize(st.progress_margin_width or 10) or (st.progress_margin_width or 10)
    if st.disable_progress_bar then
        return math.max(1, math.floor(sw - 2 * h_margin))
    elseif st.progress_bar_position ~= "alongside" then
        if st.align == "center" or st.dynamic_filler or st.dynamic_filler2 then
            return math.max(1, math.floor(sw - 2 * p_margin))
        end
        return math.max(1, math.floor(sw - 2 * h_margin))
    elseif s and shouldDedupBottomProgress(s) then
        return math.max(1, math.floor(sw - 2 * p_margin))
    else
        local min_pct = tonumber(st.progress_bar_min_width_pct) or 20
        local max_ratio = (100 - min_pct) / 100
        return math.max(1, math.floor(max_ratio * sw - 2 * p_margin - h_margin))
    end
end

function OrbitFooter.updateRow(footer, s)
    if not (s and footer.text_container) then return false end
    if footer.view and not footer.view.footer_visible then
        clearRowWidget(footer, s)
        return false
    end
    local max_w = availableTextWidth(footer, s)
    local ok, row, row_w = pcall(OrbitFooter.buildRow, footer, s, max_w)
    if not ok then
        logger.warn("orbitreader: footer row build failed:", row)
        clearRowWidget(footer, s)
        return false
    end
    if not row then
        clearRowWidget(footer, s)
        OrbitFooter.applyText(footer)
        return false
    end

    clearRowWidget(footer, s)
    s.row_widget = row
    footer.text_container[1] = row

    local st = footer.settings or {}
    local sw = footer._saved_screen_width or Screen:getWidth()
    local h_margin = footer.horizontal_margin or 0
    local p_margin = Screen.scaleBySize and Screen:scaleBySize(st.progress_margin_width or 10) or (st.progress_margin_width or 10)
    if st.disable_progress_bar then
        footer.text_width = row_w
        if footer.progress_bar then footer.progress_bar.width = 0 end
    elseif st.progress_bar_position ~= "alongside" then
        footer.text_width = (st.dynamic_filler or st.dynamic_filler2) and max_w or row_w
        if footer.progress_bar then
            footer.progress_bar.width = math.max(0, math.floor(sw - 2 * p_margin))
        end
    elseif shouldDedupBottomProgress(s) then
        footer.text_width = (st.dynamic_filler or st.dynamic_filler2) and max_w or math.min(max_w, row_w)
        if footer.progress_bar then footer.progress_bar.width = 0 end
    else
        if st.progress_bar_lock_width then
            local min_pct = tonumber(st.progress_bar_min_width_pct) or 20
            local bar_w = math.floor(min_pct / 100 * sw)
            footer.text_width = math.max(0, sw - bar_w + h_margin)
            if footer.progress_bar then footer.progress_bar.width = bar_w end
        else
            footer.text_width = math.min(max_w, row_w) + h_margin
            if footer.progress_bar then
                footer.progress_bar.width = math.max(0, math.floor(sw - 2 * p_margin - footer.text_width))
            end
        end
    end
    if footer.text_container.dimen then
        footer.text_container.dimen.w = footer.text_width
    end
    if footer.horizontal_group and footer.horizontal_group.resetLayout then
        footer.horizontal_group:resetLayout()
    end
    return true
end

function OrbitFooter.repaint(footer)
    local ok = false
    if footer.view and footer.view.footer_visible and type(footer.pageno) == "number" then
        ok = pcall(footer.onUpdateFooter, footer, true)
    end
    local s = states[footer]
    local pos = s and setting(s, "footer_position", "bottom") or "bottom"
    if pos == "top" or pos == "both" then
        OrbitFooter.markTopBarDirty(footer, s)
        if pos == "both" then
            local d = footer.footer_content and footer.footer_content.dimen
            if d and footer.view and footer.view.footer_visible then
                UIManager:setDirty(footer.view.dialog or Theme.rootWindow(footer.ui or (s and s.ui)), "ui", d)
            end
        end
    elseif not ok then
        local d = footer.footer_content and footer.footer_content.dimen
        if d and footer.view and footer.view.footer_visible then
            UIManager:setDirty(footer.view.dialog or Theme.rootWindow(footer.ui), "ui", d)
        end
    end
end

--- Installs the instance shadows. Safe to call again (re-applies).
function OrbitFooter.enable(ui, plugin)
    local footer = footerOf(ui)
    if not (footer and footer.progress_bar) then return false end
    local s = states[footer]
    if s then
        s.plugin = plugin or s.plugin
        local prev_pos = s.last_pos
        local new_pos = setting(s, "footer_position", "bottom")
        local new_prog = setting(s, "top_progress_bar", "book")
        local new_style = setting(s, "top_progress_style", "pill")
        local new_hide_hud = setting(s, "hide_bars_on_hud", true)
        local prev_h = s.last_top_h or 0
        local changed = (prev_pos ~= new_pos) or (s.last_top_prog ~= new_prog)
            or (s.last_top_style ~= new_style) or (s.last_hide_hud ~= new_hide_hud)
        s.last_pos = new_pos
        s.last_top_prog = new_prog
        s.last_top_style = new_style
        s.last_hide_hud = new_hide_hud
        OrbitFooter.applyBar(footer)
        OrbitFooter.applyText(footer)
        OrbitFooter.applyView(footer)
        OrbitFooter.applyTypeset(footer)
        OrbitFooter.syncTopMargin(footer, s)
        if changed then
            if prev_pos ~= "bottom" or new_pos ~= "bottom" or prev_h > 0 then
                OrbitFooter.markTopBarDirty(footer, s, prev_h)
            end
            OrbitFooter.markBarsDirty(footer.ui or ui)
            local d = footer.footer_content and footer.footer_content.dimen
            UIManager:setDirty((footer.view and footer.view.dialog) or Theme.rootWindow(footer.ui or ui), "ui", d)
        end
        OrbitFooter.repaint(footer)
        return true
    end
    local cls = classOf(footer)
    local view = footer.view or (ui and ui.view)
    local view_cls = view and classOf(view)
    s = {
        ui = ui,
        plugin = plugin,
        painting_depth = 0,
        last_pos = setting({ plugin = plugin }, "footer_position", "bottom"),
        last_top_prog = setting({ plugin = plugin }, "top_progress_bar", "book"),
        last_top_style = setting({ plugin = plugin }, "top_progress_style", "pill"),
        last_hide_hud = setting({ plugin = plugin }, "hide_bars_on_hud", true),
        last_top_h = 0,
    }
    states[footer] = s

    s.paint = function(bar, bb, x, y)
        local ok, err = pcall(OrbitFooter.paintBar, footer, bar, bb, x, y)
        if not ok then
            logger.warn("orbitreader: footer paint failed:", err)
            local fn = s.prev_pb_paint or (classOf(bar) and classOf(bar).paintTo)
            if fn then fn(bar, bb, x, y) end
        end
    end

    s.view_paint = function(this, bb, x, y)
        local orig = s.prev_view_paint or (view_cls and view_cls.paintTo)
        local pos = setting(s, "footer_position", "bottom")
        local offscreen = isOffscreenTarget(this, bb)
        local active = (not offscreen) and (this.footer_visible ~= false) and not (footer.settings and footer.settings.disabled)
        local suppressed = active and (setting(s, "hide_bars_on_hud", true) == true)
            and OrbitFooter.isSuppressedByOverlay(s.ui or footer.ui)
        s.painting_depth = s.painting_depth + 1
        local ok, err
        if suppressed then
            local prev_fv = this.footer_visible
            this.footer_visible = false
            ok, err = pcall(function() if orig then orig(this, bb, x, y) end end)
            this.footer_visible = prev_fv
            if ok and s.painting_depth == 1 then
                local d = this.dimen
                local vx, vy = x or 0, y or 0
                local vw = (d and type(d.w) == "number" and d.w > 0) and d.w or Screen:getWidth()
                local vh = (d and type(d.h) == "number" and d.h > 0) and d.h or Screen:getHeight()
                if pos == "top" or pos == "both" then
                    local _bar_h, _top_pad, total_h = topBarHeight(footer, s)
                    local clear_top_h = math.max(total_h, s.last_top_h or 0)
                    if clear_top_h > 0 then
                        Theme.fillRect(bb, vx, vy, vw, clear_top_h, INK.white)
                    end
                end
                if pos == "bottom" or pos == "both" then
                    local fh = 0
                    if footer.getHeight then
                        local ok_h, h = pcall(footer.getHeight, footer)
                        if ok_h and type(h) == "number" and h > 0 then fh = h end
                    end
                    if fh <= 0 and type(footer.height) == "number" and footer.height > 0 then
                        fh = footer.height + (tonumber(footer.bottom_padding) or 0)
                    end
                    if fh > 0 then
                        Theme.fillRect(bb, vx, vy + vh - fh, vw, fh, INK.white)
                    end
                end
            end
        elseif pos == "top" and active then
            local prev_fv = this.footer_visible
            this.footer_visible = false
            ok, err = pcall(function() if orig then orig(this, bb, x, y) end end)
            this.footer_visible = prev_fv
            if ok and s.painting_depth == 1 then
                local ok2, err2 = pcall(paintFooterAtTop, footer, s, bb, x, y)
                if not ok2 then logger.warn("orbitreader: top footer paint failed:", err2) end
            end
        else
            ok, err = pcall(function() if orig then orig(this, bb, x, y) end end)
            if ok and pos == "both" and active and s.painting_depth == 1 then
                local ok2, err2 = pcall(OrbitFooter.paintTopBar, footer, s, bb, x, y)
                if not ok2 then logger.warn("orbitreader: dual top bar paint failed:", err2) end
            end
        end
        s.painting_depth = s.painting_depth - 1
        if not ok then error(err, 0) end
    end

    s.view_vis = function(this, ...)
        local orig = s.prev_view_vis or (view_cls and view_cls.onReaderFooterVisibilityChange)
        local res
        if orig then res = orig(this, ...) end
        local pos = setting(s, "footer_position", "bottom")
        if pos == "top" or pos == "both" then
            OrbitFooter.syncTopMargin(footer, s)
            OrbitFooter.markTopBarDirty(footer, s)
        end
        return res
    end

    s.prev_ufc = rawget(footer, "updateFooterContainer")
    s.ufc = function(this, ...)
        local fn = s.prev_ufc or (cls and cls.updateFooterContainer)
        local a, b = nil, nil
        if fn then a, b = fn(this, ...) end
        OrbitFooter.applyBar(this)
        OrbitFooter.applyText(this)
        if s.row_widget and this.text_container then
            this.text_container[1] = s.row_widget
        end
        return a, b
    end
    footer.updateFooterContainer = s.ufc

    s.prev_uft = rawget(footer, "updateFooterText")
    s.uft = function(this, force_repaint, full_repaint)
        clearRowWidget(this, s)
        local fn = s.prev_uft or (cls and cls.updateFooterText)
        if fn then fn(this, false, false) end
        OrbitFooter.updateRow(this, s)
        if force_repaint then
            local pos = setting(s, "footer_position", "bottom")
            if pos == "top" then
                OrbitFooter.markTopBarDirty(this, s)
            elseif pos == "both" then
                OrbitFooter.markTopBarDirty(this, s)
                if this.view and this.view.footer_visible and not full_repaint then
                    if UIManager.widgetRepaint then
                        pcall(UIManager.widgetRepaint, UIManager, this, 0, 0)
                    end
                    local d = this.footer_content and this.footer_content.dimen
                    if d then
                        UIManager:setDirty(this.view.dialog or Theme.rootWindow(this.ui or ui), "ui", d)
                    end
                end
            elseif this.view and this.view.footer_visible and not full_repaint then
                if UIManager.widgetRepaint then
                    pcall(UIManager.widgetRepaint, UIManager, this, 0, 0)
                end
                local d = this.footer_content and this.footer_content.dimen
                if d then
                    UIManager:setDirty(this.view.dialog or Theme.rootWindow(this.ui), "ui", d)
                end
            else
                local d = this.footer_content and this.footer_content.dimen
                UIManager:setDirty((this.view and this.view.dialog) or Theme.rootWindow(this.ui), "ui", d)
            end
        end
    end
    footer.updateFooterText = s.uft

    s.prev_toc = rawget(footer, "onTocReset")
    s.toc = function(this, ...)
        s.cache = nil
        local fn = s.prev_toc or (cls and cls.onTocReset)
        if fn then return fn(this, ...) end
    end
    footer.onTocReset = s.toc

    OrbitFooter.applyBar(footer)
    OrbitFooter.applyText(footer)
    OrbitFooter.applyView(footer)
    OrbitFooter.applyTypeset(footer)
    OrbitFooter.syncTopMargin(footer, s)
    OrbitFooter.repaint(footer)
    return true
end

--- Removes every shadow and restores stock caption colour & widgets.
function OrbitFooter.disable(ui)
    local footer = footerOf(ui)
    local s = footer and states[footer]
    if not s then return false end
    local had_top = setting(s, "footer_position", "bottom") ~= "bottom"
    if had_top then
        OrbitFooter.markTopBarDirty(footer, s, s.last_top_h or 0)
    end
    if s.typeset and rawget(s.typeset, "onSetPageMargins") == s.ts_margins then
        s.typeset.onSetPageMargins = s.prev_ts_margins
    end
    if s.margin_raised then
        s.applied_margins_key = nil
        OrbitFooter.syncTopMargin(footer, s, 0)
    end
    states[footer] = nil
    clearRowWidget(footer, s)
    if s.pb and rawget(s.pb, "paintTo") == s.paint then s.pb.paintTo = s.prev_pb_paint end
    if s.view then
        if rawget(s.view, "paintTo") == s.view_paint then s.view.paintTo = s.prev_view_paint end
        if rawget(s.view, "onReaderFooterVisibilityChange") == s.view_vis then
            s.view.onReaderFooterVisibilityChange = s.prev_view_vis
        end
    end
    if rawget(footer, "updateFooterContainer") == s.ufc then footer.updateFooterContainer = s.prev_ufc end
    if rawget(footer, "updateFooterText") == s.uft then footer.updateFooterText = s.prev_uft end
    if rawget(footer, "onTocReset") == s.toc then footer.onTocReset = s.prev_toc end
    if s.text then
        if s.had_fg then s.text.fgcolor = s.prev_fg else s.text.fgcolor = nil end
    end
    if footer.horizontal_group and footer.horizontal_group.resetLayout then
        footer.horizontal_group:resetLayout()
    end
    OrbitFooter.repaint(footer)
    return true
end

return OrbitFooter
