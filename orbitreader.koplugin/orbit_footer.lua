--[[--
orbit_footer: reversible BookOrbit styling for KOReader's reading footer.

Only instance-level shadows are used (ARCHITECTURE.md §5):
  * footer.progress_bar.paintTo: a rounded pill track, fill and chapter
    ticks, painted strictly inside the bar's own box
  * footer.updateFooterContainer: calls the original, then re-mutes the
    caption (footer_text) after mode taps and re-layouts
  * footer.onTocReset: drops our tick cache, then calls the original

Nothing that feeds footer:getHeight() is touched (height, bottom_padding,
bar margins, footer.settings / G_reader_settings), so the CRE bottom margin
(readertypeset.lua:546-553) and the page layout stay exactly as they were.
Repaints use footer:onUpdateFooter(true), never refreshFooter(true, true)
(which would re-apply page margins on CRE).
]]

local UIManager = require("ui/uimanager")
local logger = require("logger")

local Theme = require("orbit_theme")

local INK = Theme.INK
local px = Theme.px

local OrbitFooter = {}

-- Per-footer state, keyed weakly by the footer instance.
local states = setmetatable({}, { __mode = "k" })

local function footerOf(ui)
    return ui and ui.view and ui.view.footer or nil
end

local function classOf(obj)
    -- KOReader classes: instance metatable is the class, class.__index = class.
    return getmetatable(obj)
end

local function mirrored(bar)
    local ok, BD = pcall(require, "ui/bidi")
    local m = ok and BD and BD.mirroredUILayout and BD.mirroredUILayout() or false
    if bar.invert_direction then m = not m end
    return m
end

function OrbitFooter.isEnabled(ui)
    local footer = footerOf(ui)
    return footer ~= nil and states[footer] ~= nil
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

--- Replacement for ProgressWidget:paintTo on the footer's bar instance.
function OrbitFooter.paintBar(footer, bar, bb, x, y)
    local w, h = bar.width or 0, bar.height or 0
    local Geom = require("ui/geometry")
    if not bar.dimen then
        bar.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    else
        bar.dimen.x, bar.dimen.y, bar.dimen.w, bar.dimen.h = x, y, w, h
    end
    if w <= 0 or h <= 0 then return end
    local s = states[footer]
    if not s then return end
    local style = s.plugin and s.plugin.getSetting and s.plugin:getSetting("card_style") or nil
    local p = Theme.palette(style)
    local inset = math.max(0, (bar.margin_h or 0))
    local tw = w - 2 * inset
    if tw <= 0 then return end
    local bar_h = Theme.clamp(math.floor(h * 0.5), math.max(2, px(3)), px(8))
    bar_h = math.min(bar_h, h)
    local pct = type(bar.percentage) == "number" and bar.percentage or 0
    local chapter_mode = footer.settings and footer.settings.chapter_progress_bar
    Theme.paintTrack(bb, x + inset, y, tw, h, {
        palette = p,
        frac = pct,
        bar_h = bar_h,
        track = INK.ge,
        fill = Theme.isColor() and p.accent or INK.black,
        ticks = (not chapter_mode) and OrbitFooter.ticks(footer, s) or nil,
        tick_col = INK.g8,
        tick_h = math.min(h, bar_h + px(4)),
        mirrored = mirrored(bar),
        knob = false,
    })
end

function OrbitFooter.applyText(footer)
    local s = states[footer]
    local t = footer.footer_text
    if not (s and t) then return end
    if s.text ~= t then
        -- A new caption widget: remember its own colour before muting it.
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
        -- Defensive: the bar instance is normally never replaced (readerfooter.lua:582).
        if s.pb and rawget(s.pb, "paintTo") == s.paint then s.pb.paintTo = s.prev_pb_paint end
        s.pb = pb
        s.prev_pb_paint = rawget(pb, "paintTo")
    end
    pb.paintTo = s.paint
end

function OrbitFooter.repaint(footer)
    local ok = false
    if footer.view and footer.view.footer_visible and type(footer.pageno) == "number" then
        ok = pcall(footer.onUpdateFooter, footer, true)
    end
    if not ok then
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
        OrbitFooter.applyBar(footer)
        OrbitFooter.applyText(footer)
        OrbitFooter.repaint(footer)
        return true
    end
    local cls = classOf(footer)
    s = { ui = ui, plugin = plugin }
    states[footer] = s

    s.paint = function(bar, bb, x, y)
        local ok, err = pcall(OrbitFooter.paintBar, footer, bar, bb, x, y)
        if not ok then
            logger.warn("orbitreader: footer paint failed:", err)
            local fn = s.prev_pb_paint or (classOf(bar) and classOf(bar).paintTo)
            if fn then fn(bar, bb, x, y) end
        end
    end

    s.prev_ufc = rawget(footer, "updateFooterContainer")
    s.ufc = function(this, ...)
        local fn = s.prev_ufc or (cls and cls.updateFooterContainer)
        local a, b = nil, nil
        if fn then a, b = fn(this, ...) end
        OrbitFooter.applyBar(this)
        OrbitFooter.applyText(this)
        return a, b
    end
    footer.updateFooterContainer = s.ufc

    s.prev_toc = rawget(footer, "onTocReset")
    s.toc = function(this, ...)
        s.cache = nil
        local fn = s.prev_toc or (cls and cls.onTocReset)
        if fn then return fn(this, ...) end
    end
    footer.onTocReset = s.toc

    OrbitFooter.applyBar(footer)
    OrbitFooter.applyText(footer)
    OrbitFooter.repaint(footer)
    return true
end

--- Removes every shadow and restores the caption colour.
function OrbitFooter.disable(ui)
    local footer = footerOf(ui)
    local s = footer and states[footer]
    if not s then return false end
    states[footer] = nil
    if s.pb and rawget(s.pb, "paintTo") == s.paint then s.pb.paintTo = s.prev_pb_paint end
    if rawget(footer, "updateFooterContainer") == s.ufc then footer.updateFooterContainer = s.prev_ufc end
    if rawget(footer, "onTocReset") == s.toc then footer.onTocReset = s.prev_toc end
    if s.text then
        if s.had_fg then s.text.fgcolor = s.prev_fg else s.text.fgcolor = nil end
    end
    OrbitFooter.repaint(footer)
    return true
end

return OrbitFooter
