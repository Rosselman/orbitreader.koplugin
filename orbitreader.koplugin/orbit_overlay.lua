--[[--
orbit_overlay: BookOrbit-style top and bottom reading cards.

A full-screen modal InputContainer that is *not* covers_fullscreen: the page
stays visible and only two rounded cards are painted over it (see
ARCHITECTURE.md §3.5). Gesture rules follow kobotoolbar_widget.lua:977-1080:

  * tap outside both cards: close
  * swipe south from the top 1/8: close, then ReaderMenu:onSwipeShowMenu
  * other swipes outside the cards: close and re-dispatch to ReaderUI, so
    a swipe page turn still works in one go
  * Back: close
  * every gesture is consumed while the overlay is up

The scrubber never jumps on pan. A tap commits at once; a drag only updates
the card's preview fill and labels and commits once, on pan_release.
]]

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local Theme = require("orbit_theme")

local function footerMod()
    local ok, mod = pcall(require, "orbit_footer")
    if ok and type(mod) == "table" then return mod end
    return nil
end

local function frontlightMod()
    local ok, mod = pcall(require, "orbit_frontlight")
    if ok and type(mod) == "table" then return mod end
    return nil
end

local Screen = Device.screen
local px = Theme.px

local function T(template, ...)
    local args = { ... }
    return (tostring(template):gsub("%%(%d)", function(i)
        local v = args[tonumber(i)]
        return v == nil and "" or tostring(v)
    end))
end

local function safe(fn, default)
    local ok, res = pcall(fn)
    if ok and res ~= nil then return res end
    return default
end

local function inside(rect, pos)
    return rect and pos and pos.x >= rect.x and pos.x < rect.x + rect.w
        and pos.y >= rect.y and pos.y < rect.y + rect.h
end

local OrbitOverlay = InputContainer:extend{
    name = "orbitreader_overlay",
    covers_fullscreen = false,
    ui = nil,
    plugin = nil,
    palette = nil,
    bridge = nil,
    on_close = nil,
}

function OrbitOverlay:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.palette = self.palette or Theme.palette()
    if Device:isTouchDevice() then
        local function range() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end
        self.ges_events = {
            OrbitTap = { GestureRange:new{ ges = "tap", range = range } },
            OrbitDoubleTap = { GestureRange:new{ ges = "double_tap", range = range } },
            OrbitHold = { GestureRange:new{ ges = "hold", range = range } },
            OrbitHoldRelease = { GestureRange:new{ ges = "hold_release", range = range } },
            OrbitSwipe = { GestureRange:new{ ges = "swipe", range = range } },
            OrbitPan = { GestureRange:new{ ges = "pan", range = range } },
            OrbitPanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
        }
    end
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self:build()
end

-- ------------------------------------------------------------------- state
function OrbitOverlay:readState()
    local ui = self.ui
    local doc = ui.document
    local st = {}
    st.current = safe(function() return ui:getCurrentPage() end, 1)
    st.total = math.max(1, safe(function() return doc:getPageCount() end, 1))
    st.page = self.preview_page or st.current
    st.frac = st.total > 1 and (st.page - 1) / (st.total - 1) or 0
    st.chapter = ui.toc and safe(function() return ui.toc:getTocTitleByPage(st.page) end, "") or ""
    if st.chapter == "" then
        local props = ui.doc_props or {}
        st.chapter = props.display_title or props.title
            or (doc.file and doc.file:gsub(".*/", ""):gsub("%.[^%.]+$", "")) or ""
    end
    st.ticks = {}
    if ui.toc and st.total > 1 then
        local ticks = safe(function() return ui.toc:getTocTicksFlattened() end, {})
        for _i, t in ipairs(ticks) do
            if type(t) == "number" and t > 1 then
                table.insert(st.ticks, (t - 1) / (st.total - 1))
            end
        end
    end
    st.pages_left = ui.toc and safe(function() return ui.toc:getChapterPagesLeft(st.page) end, nil) or nil
    st.origin_page = self.plugin and self.plugin.getOriginPage and self.plugin:getOriginPage() or nil

    -- status cluster
    local powerd = safe(function() return Device:getPowerDevice() end, nil)
    if powerd then
        st.battery = safe(function() return powerd:getCapacity() end, nil)
        st.charging = safe(function() return powerd:isCharging() end, false)
        st.light_on = safe(function() return powerd:isFrontlightOn() end, false)
    end
    st.has_wifi = safe(function() return Device:hasWifiToggle() end, false)
    if st.has_wifi then
        st.wifi_on = safe(function() return require("ui/network/manager"):isWifiOn() end, false)
    end
    st.has_light = false
    st.light_on = false
    local Fl = frontlightMod()
    if Fl and Fl.getState then
        local fl_st = safe(function() return Fl.getState(ui, self.plugin) end, nil)
        if fl_st and fl_st.available then
            st.has_light = true
            st.light_on = fl_st.is_on == true
        end
    else
        st.has_light = safe(function() return Device:hasFrontlight() end, false)
        st.light_on = powerd and safe(function() return powerd:isFrontlightOn() end, false) or false
    end
    st.night = G_reader_settings and G_reader_settings:isTrue("night_mode") or false
    st.bookmarked = ui.bookmark and safe(function() return ui.bookmark:isPageBookmarked() end, false) or false
    local twelve = G_reader_settings and G_reader_settings:isTrue("twelve_hour_clock")
    st.clock = os.date(twelve and "%I:%M" or "%H:%M"):gsub("^0(%d:)", "%1")
    st.bookorbit = self.bridge and self.bridge.available and self.bridge.available(ui) or false
    return st
end

-- ------------------------------------------------------------------- build
function OrbitOverlay:freeCards()
    for _i, key in ipairs({ "top_card", "bottom_card" }) do
        local w = self[key]
        if w and w.free then pcall(w.free, w) end
        self[key] = nil
    end
end

function OrbitOverlay:build()
    self:freeCards()
    self.hits = {}
    local p = self.palette
    local st = self:readState()
    self.state = st
    local sw, sh = self.dimen.w, self.dimen.h
    local m = Theme.margin()
    local card_w = math.min(sw - 2 * m, px(720))
    local cx = math.floor((sw - card_w) / 2)
    local inner = card_w - 2 * (p.pad + p.card_border)
    local gap = px(8)

    self.top_card = Theme.card{
        palette = p, w = card_w, radius = p.sheet_radius,
        child = self:buildTop(st, inner, gap),
    }
    self.bottom_card = Theme.card{
        palette = p, w = card_w, radius = p.sheet_radius,
        child = self:buildBottom(st, inner, gap),
    }
    local th = self.top_card:getSize().h
    local bh = self.bottom_card:getSize().h
    local top_y = math.max(m, px(12))
    self.top_rect = Geom:new{ x = cx, y = top_y, w = card_w, h = th }
    self.bottom_rect = Geom:new{ x = cx, y = sh - math.max(m, px(12)) - bh, w = card_w, h = bh }
end

local function row(items)
    local t = { align = "center" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return HorizontalGroup:new(t)
end

function OrbitOverlay:buildTop(st, inner, gap)
    local p, hits = self.palette, self.hits
    -- Primary row: BookOrbit actions (+ compact Sync pill) + status cluster
    local left = {}
    if st.bookorbit then
        local compact_sync = inner < px(540)
        table.insert(left, Theme.pill{ palette = p, hits = hits, h = 36, s = 14, pad_x = 12,
            icon = "orbit.arrow-left", icon_size = 16, label = _("BookOrbit"),
            action = { kind = "bookorbit" } })
        table.insert(left, HorizontalSpan:new{ width = px(6) })
        table.insert(left, Theme.pill{ palette = p, hits = hits, h = 36, s = 14, pad_x = 12,
            icon = "orbit.book", icon_size = 16, label = _("This book"),
            action = { kind = "thisbook" } })
        if self.bridge and self.bridge.syncBook then
            table.insert(left, HorizontalSpan:new{ width = px(6) })
            table.insert(left, Theme.pill{ palette = p, hits = hits, h = 36,
                w = compact_sync and px(36) or nil,
                s = 13, pad_x = compact_sync and 0 or 10,
                icon = "orbit.sync", icon_size = 15,
                label = (not compact_sync) and _("Sync") or nil,
                action = { kind = "sync" } })
        end
    end
    local left_group = row(left)
    local left_w = left_group:getSize().w

    local avail_status_w = st.bookorbit and math.max(px(40), inner - left_w - gap) or nil
    local status_w = Theme.statusCluster(self.ui, {
        palette = p,
        max_w = avail_status_w,
    })
    local primary
    if st.bookorbit then
        local spacer = math.max(0, inner - left_w - status_w:getSize().w)
        primary = row({ left_group, HorizontalSpan:new{ width = spacer }, status_w })
    else
        -- Without BookOrbit, the book's title leads the card.
        local title_w = math.max(px(40), inner - status_w:getSize().w - gap)
        local props = self.ui.doc_props or {}
        local title = Theme.text(props.display_title or props.title or st.chapter,
            { s = 15, b = true, col = p.fg, max_w = title_w })
        local spacer = math.max(0, inner - title:getSize().w - status_w:getSize().w)
        primary = row({ title, HorizontalSpan:new{ width = spacer }, status_w })
    end

    -- Quick controls
    local controls = {}
    if st.has_light then
        table.insert(controls, { kind = "light", icon = "orbit.light", label = _("Light"), active = st.light_on })
    else
        table.insert(controls, { kind = "display", icon = "orbit.refresh", label = _("Display") })
    end
    if st.has_wifi then
        table.insert(controls, { kind = "wifi", icon = st.wifi_on and "orbit.wifi" or "orbit.wifi-off",
            label = _("Wi-Fi"), active = st.wifi_on })
    end
    table.insert(controls, { kind = "night", icon = "orbit.moon", label = _("Night"), active = st.night })
    if self.ui.bookmark then
        table.insert(controls, { kind = "bookmark", icon = st.bookmarked and "orbit.bookmark-filled" or "orbit.bookmark",
            label = _("Bookmark"), active = st.bookmarked })
    end
    if self.ui.search then
        table.insert(controls, { kind = "search", icon = "orbit.search", label = _("Search") })
    end
    local n = #controls
    local cell = math.floor((inner - gap * (n - 1)) / math.max(1, n))
    local show_labels = cell >= px(104)
    local quick = HorizontalGroup:new{ align = "center" }
    for i, c in ipairs(controls) do
        if i > 1 then table.insert(quick, HorizontalSpan:new{ width = gap }) end
        table.insert(quick, Theme.pill{ palette = p, hits = hits, h = 40, w = cell, s = 13, pad_x = 8,
            icon = c.icon, icon_size = 20, label = show_labels and c.label or nil,
            active = c.active, action = { kind = c.kind } })
    end

    return VerticalGroup:new{ align = "left",
        primary,
        VerticalSpan:new{ width = px(10) },
        quick,
    }
end

function OrbitOverlay:summaryText(st)
    local mode = self.plugin and self.plugin.summary_mode or 1
    if mode == 2 and st.pages_left then
        if st.pages_left <= 0 then return _("Last page of chapter") end
        return T(_("%1 pages left in chapter"), st.pages_left)
    end
    local pct = math.floor(st.page / st.total * 100 + 0.5)
    return T(_("p. %1 / %2  ·  %3%"), st.page, st.total, pct)
end

function OrbitOverlay:buildBottom(st, inner, gap)
    local p, hits = self.palette, self.hits

    local title = Theme.text(st.chapter, { s = 15, b = true, col = p.fg, max_w = inner })

    -- Summary + optional jump-back chip
    local chip
    if st.origin_page and not self.preview_page then
        chip = Theme.pill{ palette = p, hits = hits, h = 30, s = 12, pad_x = 12,
            icon = "orbit.return", icon_size = 14,
            label = T(_("Return to p. %1"), st.origin_page),
            action = { kind = "return" } }
    end
    local chip_w = chip and chip:getSize().w or 0
    local summary = Theme.text(self:summaryText(st), { s = 12, col = p.muted,
        max_w = math.max(px(40), inner - chip_w - gap) })
    local summary_hit = Theme.hit(summary, { kind = "summary" }, hits)
    local info_items = { summary_hit }
    if chip then
        table.insert(info_items, HorizontalSpan:new{ width = math.max(0, inner - summary:getSize().w - chip_w) })
        table.insert(info_items, chip)
    end
    local info = row(info_items)

    -- Scrubber
    local bh = px(40)
    local prev_btn = Theme.pill{ palette = p, hits = hits, h = 40, w = bh, icon = "orbit.chevron-left",
        icon_size = 20, action = { kind = "prev_chapter" } }
    local next_btn = Theme.pill{ palette = p, hits = hits, h = 40, w = bh, icon = "orbit.chevron-right",
        icon_size = 20, action = { kind = "next_chapter" } }
    local track_w = math.max(px(40), inner - 2 * bh - 2 * gap)
    local knob_d = px(18)
    self.track = Theme.track{
        w = track_w, h = px(40), palette = p,
        frac = st.frac, bar_h = px(8), ticks = st.ticks,
        knob = true, knob_d = knob_d,
        marker = st.origin_page and st.total > 1 and (st.origin_page - 1) / (st.total - 1) or nil,
    }
    local track_hit = Theme.hit(self.track, { kind = "track" }, hits)
    local scrubber = row({ prev_btn, HorizontalSpan:new{ width = gap }, track_hit,
        HorizontalSpan:new{ width = gap }, next_btn })

    -- Actions
    local actions = {
        { kind = "toc", icon = "orbit.list", label = _("Contents"), enabled = self.ui.toc ~= nil },
        { kind = "bookmarks", icon = "orbit.bookmarks", label = _("Bookmarks"), enabled = self.ui.bookmark ~= nil },
        { kind = "style", icon = "orbit.style", label = _("Style"), enabled = self.ui.config ~= nil },
        { kind = "menu", icon = "orbit.menu", label = _("Menu"), enabled = self.ui.menu ~= nil },
    }
    local cell = math.floor((inner - gap * 3) / 4)
    local show_labels = cell >= px(100)
    local action_row = HorizontalGroup:new{ align = "center" }
    for i, a in ipairs(actions) do
        if i > 1 then table.insert(action_row, HorizontalSpan:new{ width = gap }) end
        table.insert(action_row, Theme.pill{ palette = p, hits = hits, h = 40, w = cell, s = 13, pad_x = 8,
            icon = a.icon, icon_size = 18, label = show_labels and a.label or nil,
            enabled = a.enabled, action = { kind = a.kind } })
    end

    return VerticalGroup:new{ align = "left",
        title,
        VerticalSpan:new{ width = px(4) },
        info,
        VerticalSpan:new{ width = px(8) },
        scrubber,
        VerticalSpan:new{ width = px(10) },
        action_row,
    }
end

-- ------------------------------------------------------------------- paint
function OrbitOverlay:getSize()
    return self.dimen
end

function OrbitOverlay:paintTo(bb, x, y)
    if self.top_card then
        self.top_card:paintTo(bb, x + self.top_rect.x, y + self.top_rect.y)
    end
    if self.bottom_card then
        self.bottom_card:paintTo(bb, x + self.bottom_rect.x, y + self.bottom_rect.y)
    end
    local d = self.track and self.track.dimen
    if d and d.w and d.w > 0 then
        self.last_track_rect = Geom:new{ x = d.x, y = d.y, w = d.w, h = d.h }
    end
end

function OrbitOverlay:region()
    if self.top_rect and self.bottom_rect then
        return self.top_rect:combine(self.bottom_rect)
    end
    return self.dimen
end

function OrbitOverlay:onShow()
    local Footer = footerMod()
    if Footer and Footer.registerHudOverlay then
        pcall(Footer.registerHudOverlay, self.ui, self)
    end
    UIManager:setDirty(self, function()
        return "ui", self:region(), Theme.dither()
    end)
    return true
end

--- Rebuilds both cards and repaints them in place. The cards keep their
--- size, so their corners never leave stale pixels.
function OrbitOverlay:refresh(mode)
    if self.closed then return end
    local old = self:region()
    local ok, err = pcall(self.build, self)
    if not ok then
        logger.warn("orbitreader: overlay rebuild failed:", err)
        self:close()
        return
    end
    local new = self:region()
    if old.h ~= new.h or old.y ~= new.y then
        -- Geometry changed: repaint the page beneath as well.
        Theme.dirtyUnder(self.ui, old:combine(new), mode)
    end
    UIManager:setDirty(self, function()
        return mode or "ui", new, Theme.dither()
    end)
end

function OrbitOverlay:close()
    if self.closed then return end
    self.closed = true
    local region = self:region()
    UIManager:close(self)
    local Footer = footerMod()
    if Footer and Footer.unregisterHudOverlay then
        pcall(Footer.unregisterHudOverlay, self.ui, self)
    end
    Theme.dirtyUnder(self.ui, region)
    if self.on_close then pcall(self.on_close, self) end
end

function OrbitOverlay:onClose()
    self:close()
    return true
end

function OrbitOverlay:onCloseWidget()
    local Footer = footerMod()
    if Footer and Footer.unregisterHudOverlay then
        pcall(Footer.unregisterHudOverlay, self.ui, self)
    end
    -- Closed by someone else (document close, plugin teardown).
    if not self.closed then
        self.closed = true
        Theme.dirtyUnder(self.ui, self:region())
        if self.on_close then pcall(self.on_close, self) end
    end
    self:freeCards()
end

--- Close, then run fn on the next tick (so the reader repaints first).
function OrbitOverlay:closeAnd(fn)
    self:close()
    UIManager:nextTick(function()
        local ok, err = pcall(fn)
        if not ok then logger.warn("orbitreader: overlay action failed:", err) end
    end)
end

-- --------------------------------------------------------------- scrubber
function OrbitOverlay:trackRect()
    local d = self.track and self.track.dimen
    if d and d.w and d.w > 0 then return d end
    -- Rebuilt but not repainted yet (pan events outrun the refresh): the
    -- layout is fixed, so the last painted geometry still holds.
    return self.last_track_rect
end

function OrbitOverlay:inTrack(pos)
    local r = self:trackRect()
    if not r or not pos then return false end
    -- A little vertical slop makes the thin bar easy to grab.
    local slop = px(8)
    return pos.x >= r.x - slop and pos.x < r.x + r.w + slop
        and pos.y >= r.y - slop and pos.y < r.y + r.h + slop
end

function OrbitOverlay:pageAtX(x)
    local r = self:trackRect()
    local total = self.state and self.state.total or 1
    if not r or total <= 1 then return 1 end
    local f = Theme.clamp((x - r.x) / math.max(1, r.w), 0, 1)
    return math.max(1, math.min(total, 1 + math.floor(f * (total - 1) + 0.5)))
end

function OrbitOverlay:goToPage(page)
    if not page then return end
    local current = self.state and self.state.current
    if page == current then
        self:refresh()
        return
    end
    local plugin = self.plugin
    if plugin and plugin.setOriginIfNeeded then plugin:setOriginIfNeeded() end
    if plugin then plugin._navigating = true end
    local ok, err = pcall(function() self.ui:handleEvent(Event:new("GotoPage", page)) end)
    if plugin then plugin._navigating = false end
    if not ok then logger.warn("orbitreader: GotoPage failed:", err) end
    self:refresh()
end

function OrbitOverlay:goToOrigin()
    local plugin = self.plugin
    if plugin and plugin.goToOrigin then plugin:goToOrigin() end
    self:refresh()
end

function OrbitOverlay:chapterJump(dir)
    local st = self.state
    local toc = self.ui.toc
    if not (st and toc) then return end
    local target
    if dir < 0 then
        target = safe(function() return toc:getPreviousChapter(st.current) end, nil) or 1
    else
        target = safe(function() return toc:getNextChapter(st.current) end, nil)
    end
    if target then self:goToPage(target) end
end

--- Called by the plugin on PageUpdate / PosUpdate while the overlay is up.
function OrbitOverlay:onReaderPageUpdate()
    if self.closed or self.scrubbing then return end
    self:refresh()
end

-- ---------------------------------------------------------------- actions
function OrbitOverlay:onAction(action, pos)
    local ui = self.ui
    local kind = action.kind
    if kind == "bookorbit" then
        self:close()
        self.bridge.openDashboard(ui)
    elseif kind == "thisbook" then
        self:close()
        self.bridge.openThisBook(ui)
    elseif kind == "sync" then
        self:close()
        if self.bridge and self.bridge.syncBook then self.bridge.syncBook(ui) end
    elseif kind == "light" then
        self:closeAnd(function()
            local Fl = frontlightMod()
            if Fl and Fl.open and Fl.isAvailable and Fl.isAvailable(ui, self.plugin) then
                Fl.open(ui, self.plugin)
            elseif ui.devicelistener then
                ui:handleEvent(Event:new("ShowFlDialog"))
            end
        end)
    elseif kind == "display" then
        self:closeAnd(function()
            local Fl = frontlightMod()
            if Fl and Fl.open then Fl.open(ui, self.plugin, { display_only = true }) end
        end)
    elseif kind == "wifi" then
        self:closeAnd(function()
            if ui.networklistener then
                ui:handleEvent(Event:new("ToggleWifi"))
                return
            end
            local NetworkMgr = require("ui/network/manager")
            if NetworkMgr:isWifiOn() then
                NetworkMgr:toggleWifiOff(nil, true)
            else
                NetworkMgr:toggleWifiOn(nil, nil, true)
            end
        end)
    elseif kind == "night" then
        self:closeAnd(function() ui:handleEvent(Event:new("ToggleNightMode")) end)
    elseif kind == "bookmark" then
        local ok, err = pcall(function() ui.bookmark:onToggleBookmark() end)
        if not ok then logger.warn("orbitreader: bookmark toggle failed:", err) end
        self:refresh()
    elseif kind == "search" then
        self:closeAnd(function() ui.search:onShowFulltextSearchInput() end)
    elseif kind == "summary" then
        if self.plugin then self.plugin.summary_mode = (self.plugin.summary_mode or 1) % 2 + 1 end
        self:refresh()
    elseif kind == "return" then
        self:goToOrigin()
    elseif kind == "prev_chapter" then
        self:chapterJump(-1)
    elseif kind == "next_chapter" then
        self:chapterJump(1)
    elseif kind == "track" then
        self:goToPage(self:pageAtX(pos.x))
    elseif kind == "toc" then
        self:closeAnd(function() ui.toc:onShowToc() end)
    elseif kind == "bookmarks" then
        self:closeAnd(function() ui.bookmark:onShowBookmark() end)
    elseif kind == "style" then
        self:closeAnd(function()
            if ui.config then ui.config:onShowConfigMenu() end
        end)
    elseif kind == "menu" then
        self:closeAnd(function()
            if ui.menu then ui.menu:onShowMenu() end
            UIManager:setDirty("all", "flashui")
        end)
    end
end

-- --------------------------------------------------------------- gestures
function OrbitOverlay:inCards(pos)
    return inside(self.top_rect, pos) or inside(self.bottom_rect, pos)
end

function OrbitOverlay:onOrbitTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not self:inCards(pos) then
        self:close()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then self:onAction(hit.action, pos) end
    return true
end

function OrbitOverlay:onOrbitDoubleTap() return true end
function OrbitOverlay:onOrbitHold(_args, ges)
    local pos = ges and ges.pos
    if pos and self:inCards(pos) then
        local hit = Theme.findHit(self.hits, pos)
        if hit and hit.action and hit.action.kind == "light" then
            local Fl = frontlightMod()
            if Fl and Fl.toggle then
                pcall(Fl.toggle, self.ui, self.plugin)
                self:refresh()
            end
        end
    end
    return true
end
function OrbitOverlay:onOrbitHoldRelease() return true end

function OrbitOverlay:onOrbitSwipe(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    local ui = self.ui
    -- Swipe down from the top edge: KOReader's menu, as when reading.
    if ges.direction == "south" and pos.y < self.dimen.h / 8 then
        self:close()
        if ui.menu then
            if not ui.menu:onSwipeShowMenu(ges) then ui.menu:onShowMenu() end
        end
        return true
    end
    -- A fast drag on the scrubber arrives as a swipe: commit at its end.
    if self:inTrack(pos) and (ges.direction == "east" or ges.direction == "west") then
        local end_x = ges.end_pos and ges.end_pos.x
            or (pos.x + (ges.direction == "east" and 1 or -1) * (ges.distance or 0))
        self.scrubbing = false
        self.preview_page = nil
        self:goToPage(self:pageAtX(end_x))
        return true
    end
    if self:inCards(pos) then return true end
    -- Outside the cards: close and let the reader turn the page.
    self:close()
    local ok, err = pcall(function() ui:handleEvent(Event:new("Gesture", ges)) end)
    if not ok then logger.warn("orbitreader: swipe passthrough failed:", err) end
    return true
end

function OrbitOverlay:onOrbitPan(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not self.scrubbing then
        local start = ges.start_pos or pos
        if self:inTrack(start) then
            self.scrubbing = true
        else
            return true
        end
    end
    local page = self:pageAtX(pos.x)
    if page ~= self.preview_page then
        self.preview_page = page
        -- Local preview only: no document jump while dragging.
        self:refresh("fast")
    end
    return true
end

function OrbitOverlay:onOrbitPanRelease(_args, ges)
    if self.scrubbing then
        self.scrubbing = false
        local page = self.preview_page or (ges and ges.pos and self:pageAtX(ges.pos.x))
        self.preview_page = nil
        self:goToPage(page)
    end
    return true
end

return OrbitOverlay
