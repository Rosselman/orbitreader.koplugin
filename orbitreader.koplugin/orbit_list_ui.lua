--[[--
orbit_list_ui: shared BookOrbit paginated bottom-sheet container.

Provides responsive live-underlay geometry (no backdrop_bb scrim copy),
two pagination modes (O(1) uniform slicing for ToC/Search and two-pass
greedy variable-height packing for Bookmarks with strict probe freeing),
reusable header/pager/empty builders, and immutable VerticalGroup /
HorizontalGroup assembly.

See ARCHITECTURE.md §9.1.
]]

local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local Theme = require("orbit_theme")

local Screen = Device.screen
local px = Theme.px

local OrbitList = {}

-- ----------------------------------------------------------------- helpers
local function inside(rect, pos)
    return rect and pos and pos.x >= rect.x and pos.x < rect.x + rect.w
        and pos.y >= rect.y and pos.y < rect.y + rect.h
end
OrbitList.inside = inside

local function hgroup(items, align)
    local t = { align = align or "center" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return HorizontalGroup:new(t)
end
OrbitList.hgroup = hgroup

local function vgroup(items, align)
    local t = { align = align or "left" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return VerticalGroup:new(t)
end
OrbitList.vgroup = vgroup

local function rectsEqual(a, b)
    if a == b then return true end
    if not a or not b then return false end
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h
end

OrbitList.SCRIM = 0.62

function OrbitList.captureBackdrop(w, h)
    local sbb = Screen and Screen.bb
    if not (sbb and type(sbb.copy) == "function") then return nil end
    local ok, copy = pcall(sbb.copy, sbb)
    if not (ok and copy) then return nil end
    if type(copy.lightenRect) == "function" then
        pcall(copy.lightenRect, copy, 0, 0, w or copy:getWidth(), h or copy:getHeight(), OrbitList.SCRIM)
    end
    return copy
end

function OrbitList.freeBackdrop(owner)
    if owner and owner.backdrop_bb then
        if type(owner.backdrop_bb.free) == "function" then
            pcall(owner.backdrop_bb.free, owner.backdrop_bb)
        end
        owner.backdrop_bb = nil
    end
end

-- Fixed-size top-left container so multi-page sheets keep a constant outer height.
local TopBox = WidgetContainer:extend{ width = 0, height = 0 }

function TopBox:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function TopBox:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    if self[1] then self[1]:paintTo(bb, x, y) end
end

-- -------------------------------------------------------------- pagination
--[[--
O(1) arithmetic pagination for uniform-height rows (ToC, Search).
Allocates zero probe widgets, so 600-chapter books and 5,000-hit searches
open instantaneously.
]]
function OrbitList.packUniform(total, body_h, row_h, gap, pager_h)
    total = math.max(0, total or 0)
    gap = gap or 0
    row_h = math.max(1, row_h or px(48))
    pager_h = pager_h or px(52)
    local stride = math.max(1, row_h + gap)
    local per_all = math.max(1, math.floor((body_h + gap) / stride))
    if total <= per_all then
        return {
            mode = "uniform", total = total, per_page = per_all,
            page_count = 1, has_pager = false, body_h = body_h,
        }
    end
    local eff_h = math.max(row_h, body_h - pager_h)
    local per = math.max(1, math.floor((eff_h + gap) / stride))
    local page_count = math.max(1, math.ceil(total / per))
    return {
        mode = "uniform", total = total, per_page = per,
        page_count = page_count, has_pager = true, body_h = eff_h,
    }
end

-- BookOrbit's TextPages.pack greedy bin-packer (BO/bookorbit_text_pages.lua:45-59).
local function packHeights(heights, avail_h, gap)
    local pages, first, used = {}, 1, 0
    for index, h in ipairs(heights) do
        local need = (index > first) and (gap + h) or h
        if index > first and used + need > avail_h then
            table.insert(pages, { first = first, last = index - 1 })
            first, used = index, h
        else
            used = used + need
        end
    end
    if #heights >= first then
        table.insert(pages, { first = first, last = #heights })
    end
    if #pages == 0 then
        pages = { { first = 1, last = 0 } }
    end
    return pages
end

--[[--
Two-pass variable-height pagination (Bookmarks).
measure_fn(i) MUST build any probe with hits = nil and free it before returning.
]]
function OrbitList.packPages(count, max_body_h, gap, pager_h, measure_fn)
    count = math.max(0, count or 0)
    gap = gap or 0
    pager_h = pager_h or px(52)
    max_body_h = math.max(px(64), max_body_h or px(200))
    if count == 0 then
        return {
            mode = "packed", pages = { { first = 1, last = 0 } },
            page_count = 1, has_pager = false, body_h = max_body_h,
        }
    end
    local heights = {}
    for i = 1, count do
        local h = tonumber(measure_fn(i)) or px(48)
        heights[i] = math.min(math.max(1, h), max_body_h)
    end
    local pages = packHeights(heights, max_body_h, gap)
    if #pages <= 1 then
        return {
            mode = "packed", pages = pages, page_count = 1,
            has_pager = false, body_h = max_body_h,
        }
    end
    local eff_h = math.max(px(64), max_body_h - pager_h)
    for i = 1, count do
        if heights[i] > eff_h then heights[i] = eff_h end
    end
    pages = packHeights(heights, eff_h, gap)
    return {
        mode = "packed", pages = pages, page_count = #pages,
        has_pager = true, body_h = eff_h,
    }
end

function OrbitList.pageRange(plan, page_idx)
    if not plan then return 1, 0 end
    if plan.mode == "uniform" then
        if plan.total <= 0 then return 1, 0 end
        local idx = Theme.clamp(page_idx or 1, 1, plan.page_count)
        local first = (idx - 1) * plan.per_page + 1
        local last = math.min(plan.total, first + plan.per_page - 1)
        return first, last
    end
    local idx = Theme.clamp(page_idx or 1, 1, math.max(1, #plan.pages))
    local r = plan.pages[idx]
    if not r then return 1, 0 end
    return r.first, r.last
end

function OrbitList.pageForIndex(plan, item_idx)
    if not plan or not item_idx or item_idx < 1 then return 1 end
    if plan.mode == "uniform" then
        return Theme.clamp(math.ceil(item_idx / math.max(1, plan.per_page)), 1, math.max(1, plan.page_count))
    end
    for p_idx, r in ipairs(plan.pages) do
        if item_idx >= r.first and item_idx <= r.last then return p_idx end
    end
    return 1
end

-- ---------------------------------------------------------------- builders
--[[--
Header row: bold 18 dp title (or custom title_widget), optional badge chip,
optional extra action chips, optional Stock… escape pill, and close ✕.
]]
function OrbitList.buildHeader(o)
    local p = o.palette or Theme.palette()
    local hits = o.hits
    local inner_w = o.inner_w
    local gap = px(6)

    local right_items = {}
    local right_w = 0
    local function pushRight(w)
        if not w then return end
        if #right_items > 0 then
            table.insert(right_items, HorizontalSpan:new{ width = gap })
            right_w = right_w + gap
        end
        table.insert(right_items, w)
        right_w = right_w + w:getSize().w
    end

    if o.extra_chips then
        for _i, chip in ipairs(o.extra_chips) do
            pushRight(chip)
        end
    end
    pushRight(Theme.pill{
        palette = p, hits = hits, h = 34, w = px(34), kind = "ghost",
        icon = "orbit.close", icon_size = 18,
        action = { kind = "close" },
    })

    local badge_w = 0
    local badge_widget
    if o.badge ~= nil and o.badge ~= "" then
        badge_widget = Theme.chip{ label = tostring(o.badge), palette = p }
        badge_w = badge_widget:getSize().w + gap
    end

    local title_w_max = inner_w - right_w - badge_w - gap
    local title_widget = o.title_widget
    if not title_widget then
        if title_w_max >= px(8) then
            title_widget = Theme.text(o.title or "", {
                s = 18, b = true, col = p.fg, max_w = title_w_max,
            })
        else
            title_widget = Theme.span(0)
        end
    end

    local left_items = { title_widget }
    if badge_widget then
        table.insert(left_items, HorizontalSpan:new{ width = gap })
        table.insert(left_items, badge_widget)
    end
    local left_grp = hgroup(left_items, "center")
    local spacer = math.max(0, inner_w - left_grp:getSize().w - right_w)
    local row = { left_grp, HorizontalSpan:new{ width = spacer } }
    for _i, w in ipairs(right_items) do
        table.insert(row, w)
    end
    return hgroup(row, "center")
end

--[[--
Footer pager bar: ‹  Page i / N  ›.
Disabled chevrons intentionally receive NO hit area (hits = nil, action = nil).
]]
function OrbitList.buildPager(page_idx, page_count, inner_w, palette, hits)
    local p = palette or Theme.palette()
    local prev_enabled = page_idx > 1
    local next_enabled = page_idx < page_count
    local prev = Theme.pill{
        palette = p, h = 36, w = px(48),
        icon = "orbit.chevron-left", icon_size = 18,
        enabled = prev_enabled,
        hits = prev_enabled and hits or nil,
        action = prev_enabled and { kind = "page", d = -1 } or nil,
    }
    local nxt = Theme.pill{
        palette = p, h = 36, w = px(48),
        icon = "orbit.chevron-right", icon_size = 18,
        enabled = next_enabled,
        hits = next_enabled and hits or nil,
        action = next_enabled and { kind = "page", d = 1 } or nil,
    }
    local label = Theme.text(string.format(_("Page %d / %d"), page_idx, page_count), {
        s = 13, b = true, col = p.muted,
    })
    local pager_gap = px(16)
    local center_w = prev:getSize().w + label:getSize().w + nxt:getSize().w + 2 * pager_gap
    if center_w > inner_w then
        pager_gap = math.max(px(4), math.floor((inner_w - prev:getSize().w - label:getSize().w - nxt:getSize().w) / 2))
        center_w = prev:getSize().w + label:getSize().w + nxt:getSize().w + 2 * pager_gap
    end
    local side = math.max(0, math.floor((inner_w - center_w) / 2))
    local grp = hgroup({
        HorizontalSpan:new{ width = side },
        prev,
        HorizontalSpan:new{ width = pager_gap },
        label,
        HorizontalSpan:new{ width = pager_gap },
        nxt,
    }, "center")
    return CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = px(44) },
        ignore_if_over = "width",
        grp,
    }
end

function OrbitList.buildEmpty(text, action_pill, inner_w, palette)
    local p = palette or Theme.palette()
    local parts = {
        Theme.text(text or _("No items"), { s = 14, col = p.muted, max_w = math.max(0, inner_w - px(24)) }),
    }
    if action_pill then
        table.insert(parts, VerticalSpan:new{ width = px(12) })
        table.insert(parts, action_pill)
    end
    return CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = px(120) },
        ignore_if_over = "width",
        vgroup(parts, "center"),
    }
end

-- ------------------------------------------------------------------- Sheet
local Sheet = InputContainer:extend{
    covers_fullscreen = false,
    ui = nil,
    plugin = nil,
    palette = nil,
    title = "",
    mode = "uniform", -- "uniform" | "packed"
    anchor = "bottom", -- "bottom" | "top"
    backdrop = false,
    backdrop_bb = nil,
    row_h = nil,
    row_gap = nil,
    page_idx = 1,
    card = nil,
    card_rect = nil,
    hits = nil,
    plan = nil,
}
OrbitList.Sheet = Sheet

function Sheet:init()
    self.palette = self.palette or Theme.palette()
    self.row_gap = self.row_gap or 0
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.hits = {}
    if self.backdrop then
        self.backdrop_bb = OrbitList.captureBackdrop(sw, sh)
    end

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back }, doc = "close" },
        }
        if Device.input.group.PgFwd then
            self.key_events.PageNext = { { Device.input.group.PgFwd }, doc = "next page" }
        end
        if Device.input.group.PgBack then
            self.key_events.PagePrev = { { Device.input.group.PgBack }, doc = "previous page" }
        end
    end

    self:build(true, true)
end

function Sheet:computeLayout()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen.w, self.dimen.h = sw, sh
    local p = self.palette
    local m = Theme.margin()
    local pad, pad_v = p.pad, px(14)
    local is_top = self.anchor == "top"
    local border = is_top and Theme.firm() or p.card_border
    local border_col = is_top and ((p.style == "soft") and Theme.INK.g8 or Theme.INK.black) or p.card_border_col
    local wide = Theme.metrics().LW >= 700
    local card_w, sx, edge_gap, top_only, bottom_only
    if wide then
        card_w = math.min(px(560), math.max(px(200), sw - 2 * m), sw)
        sx = math.max(0, math.floor((sw - card_w) / 2))
        edge_gap = px(24)
        top_only = false
        bottom_only = false
    else
        card_w, sx, edge_gap = sw, 0, 0
        top_only = not is_top
        bottom_only = is_top
    end
    local inner = math.max(px(40), card_w - 2 * (pad + border))
    local max_h = math.floor(sh * 0.85)
    return {
        sw = sw, sh = sh, card_w = card_w, sx = sx, edge_gap = edge_gap,
        is_top = is_top, top_only = top_only, bottom_only = bottom_only,
        pad = pad, pad_v = pad_v, border = border, border_col = border_col,
        inner = inner, max_h = max_h,
    }
end

function Sheet:freeCard()
    if self.card and self.card.free then self.card:free() end
    self.card = nil
end

function Sheet:build(repack, reset_page)
    local prev_rect = self.card_rect and self.card_rect:copy() or nil
    self:freeCard()
    self.hits = {}

    local p = self.palette
    local lay = self:computeLayout()
    local inner = lay.inner
    local gap = px(10)
    local pager_h = px(52) -- 8 dp gap + 44 dp pager

    -- Custom inline view (e.g., bookmark action popover).
    if self.custom_body_fn then
        local body = self.custom_body_fn(self, inner, lay.max_h - 2 * (lay.pad_v + lay.border), self.hits)
        self.plan = nil
        self:_mountCard(lay, body)
        return prev_rect, self.card_rect
    end

    local title_widget = self.title_widget_fn and self.title_widget_fn(self, inner, self.hits) or nil
    local extra_chips = self.extra_chips_fn and self.extra_chips_fn(self, self.hits) or nil
    local badge = self.badge_fn and self.badge_fn(self) or nil
    local header = OrbitList.buildHeader{
        title = self.title,
        title_widget = title_widget,
        badge = badge,
        extra_chips = extra_chips,
        palette = p,
        hits = self.hits,
        inner_w = inner,
    }

    local filter_widget = self.filter_fn and self.filter_fn(self, inner, self.hits) or nil
    local footer_extra = self.footer_extra_fn and self.footer_extra_fn(self, inner, self.hits) or nil

    local chrome_h = 2 * (lay.pad_v + lay.border) + header:getSize().h + gap + Theme.hair() + gap
    if filter_widget then
        chrome_h = chrome_h + filter_widget:getSize().h + gap
    end
    if footer_extra then
        chrome_h = chrome_h + footer_extra:getSize().h + gap
    end
    local max_body_h = math.max(px(96), lay.max_h - chrome_h)

    local total = self.count_fn and self.count_fn(self) or 0
    if repack or not self.plan or self._last_inner ~= inner or self._last_max_body ~= max_body_h then
        self._last_inner = inner
        self._last_max_body = max_body_h
        if total == 0 then
            self.plan = { mode = self.mode, total = 0, pages = { { first = 1, last = 0 } },
                per_page = 1, page_count = 1, has_pager = false, body_h = px(120) }
        elseif self.mode == "uniform" then
            self.plan = OrbitList.packUniform(total, max_body_h, self.row_h or px(48), self.row_gap, pager_h)
        else
            self.plan = OrbitList.packPages(total, max_body_h, self.row_gap, pager_h, function(i)
                return self.measure_row_fn(self, i, inner)
            end)
        end
    end

    local plan = self.plan
    if reset_page then
        local init_idx = self.initial_index_fn and self.initial_index_fn(self) or nil
        if init_idx and total > 0 then
            self.page_idx = OrbitList.pageForIndex(plan, init_idx)
        else
            self.page_idx = 1
        end
    end
    self.page_idx = Theme.clamp(self.page_idx or 1, 1, math.max(1, plan.page_count))

    local body
    if total == 0 then
        local empty_action = self.empty_action_fn and self.empty_action_fn(self, self.hits) or nil
        body = OrbitList.buildEmpty(self.empty_text, empty_action, inner, p)
    else
        local first, last = OrbitList.pageRange(plan, self.page_idx)
        local row_items = {}
        for i = first, last do
            if i > first and self.row_gap > 0 then
                table.insert(row_items, VerticalSpan:new{ width = self.row_gap })
            end
            table.insert(row_items, self.build_row_fn(self, i, inner, self.hits))
        end
        local list_grp = vgroup(row_items, "left")
        if plan.has_pager then
            body = TopBox:new{ width = inner, height = plan.body_h, list_grp }
        else
            body = list_grp
        end
    end

    local parts = { header }
    if filter_widget then
        table.insert(parts, VerticalSpan:new{ width = gap })
        table.insert(parts, filter_widget)
    end
    table.insert(parts, VerticalSpan:new{ width = gap })
    table.insert(parts, Theme.divider(inner, p.divider))
    table.insert(parts, VerticalSpan:new{ width = gap })
    table.insert(parts, body)
    if plan.has_pager then
        table.insert(parts, VerticalSpan:new{ width = px(8) })
        table.insert(parts, OrbitList.buildPager(self.page_idx, plan.page_count, inner, p, self.hits))
    end
    if footer_extra then
        table.insert(parts, VerticalSpan:new{ width = gap })
        table.insert(parts, footer_extra)
    end

    self:_mountCard(lay, vgroup(parts, "left"))
    return prev_rect, self.card_rect
end

function Sheet:_mountCard(lay, content)
    local p = self.palette
    self.card = Theme.RoundedBox:new{
        width = lay.card_w,
        radius = p.sheet_radius,
        bg = p.card_bg,
        border = lay.border,
        border_col = lay.border_col,
        padding_h = lay.pad,
        padding_v = lay.pad_v,
        align = "left",
        valign = "top",
        top_only = lay.top_only,
        bottom_only = lay.bottom_only,
        content,
    }
    local ch = self.card:getSize().h
    if ch > lay.max_h then ch = lay.max_h end
    if ch > lay.sh then ch = lay.sh end
    self.card.height = ch
    local clamped_w = math.min(lay.card_w, lay.sw)
    self.card.width = clamped_w
    local sx = math.max(0, math.min(lay.sx, lay.sw - clamped_w))
    local sy = lay.is_top and lay.edge_gap or (lay.sh - ch - lay.edge_gap)
    sy = math.max(0, math.min(sy, lay.sh - ch))
    self.card_rect = Geom:new{ x = sx, y = sy, w = clamped_w, h = ch }
end

function Sheet:paintTo(bb, x, y)
    x, y = x or 0, y or 0
    self.dimen = Geom:new{ x = x, y = y, w = Screen:getWidth(), h = Screen:getHeight() }
    if self.backdrop_bb and bb.blitFrom then
        bb:blitFrom(self.backdrop_bb, x, y, 0, 0, self.dimen.w, self.dimen.h)
    end
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

function Sheet:refresh(repack, reset_page)
    local prev_rect, new_rect = self:build(repack == true, reset_page == true)
    if rectsEqual(prev_rect, new_rect) then
        UIManager:setDirty(self, "partial", new_rect, Theme.dither())
    elseif self.backdrop_bb then
        local dirty_rect = prev_rect and prev_rect:combine(new_rect) or self.dimen
        UIManager:setDirty(self, "ui", dirty_rect, Theme.dither())
    else
        local dirty_rect = prev_rect and prev_rect:combine(new_rect) or new_rect
        Theme.dirtyUnder(self.ui, dirty_rect)
    end
end

function Sheet:onSetDimensions()
    self.dimen.w, self.dimen.h = Screen:getWidth(), Screen:getHeight()
    if self.backdrop then
        OrbitList.freeBackdrop(self)
        self.backdrop_bb = OrbitList.captureBackdrop(self.dimen.w, self.dimen.h)
    end
    self:build(true, false)
    UIManager:setDirty(self, "ui", self.dimen, Theme.dither())
    return true
end

function Sheet:turn(delta)
    if not self.plan or self.plan.page_count <= 1 then return false end
    local nxt = Theme.clamp(self.page_idx + delta, 1, self.plan.page_count)
    if nxt == self.page_idx then return true end
    self.page_idx = nxt
    self:refresh(false, false)
    return true
end

function Sheet:onTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:close()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if not hit then return true end
    local action = hit.action
    if not action then return true end
    if action.kind == "close" then
        self:close()
    elseif action.kind == "page" then
        self:turn(action.d)
    elseif self.on_action then
        self.on_action(self, action, pos)
    end
    return true
end

function Sheet:onHold(_args, ges)
    local pos = ges and ges.pos
    if not (pos and inside(self.card_rect, pos) and self.hold_action_fn) then return false end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then
        return self.hold_action_fn(self, hit.action, pos) and true or false
    end
    return false
end

function Sheet:onSwipe(_args, ges)
    local dir = ges and ges.direction
    if dir == "west" then
        self:turn(1)
        return true
    elseif dir == "east" then
        self:turn(-1)
        return true
    elseif inside(self.card_rect, ges and ges.pos) then
        if self.anchor == "top" and dir == "north" then
            self:close()
            return true
        elseif self.anchor ~= "top" and dir == "south" then
            self:close()
            return true
        end
    end
    return true
end

function Sheet:onClose()
    self:close()
    return true
end

function Sheet:onPageNext()
    self:turn(1)
    return true
end

function Sheet:onPagePrev()
    self:turn(-1)
    return true
end

function Sheet:close(silent)
    if self._closed then return end
    self._closed = true
    local had_backdrop = self.backdrop_bb ~= nil or self.backdrop == true
    local rect = (not had_backdrop) and self.card_rect and self.card_rect:copy() or nil
    UIManager:close(self)
    if not silent and self.ui then
        Theme.dirtyUnder(self.ui, rect)
    end
end

function Sheet:onCloseWidget()
    OrbitList.freeBackdrop(self)
    self:freeCard()
    if self.on_close then self.on_close(self) end
end

return OrbitList
