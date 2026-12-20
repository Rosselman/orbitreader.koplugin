--[[--
orbit_highlight: BookOrbit-styled selection & existing-highlight card.

Shadows three methods strictly on the `ui.highlight` instance:
  * onShowHighlightMenu
  * showHighlightDialog
  * showHighlightNoteOrDialog
Setting the toggle off (or closing the reader) restores the exact `rawget`
values that existed before, so stock KOReader returns untouched.

Every mutation routes through stock KOReader APIs so BookOrbit's two-way
annotation sync (BookOrbitNoteStamp + AnnotationsModified / datetime_updated,
see ARCHITECTURE.md §8.1) picks up every create, recolor, style swap, note
edit, and delete identically to stock KOReader.
]]

local Blitbuffer = require("ffi/blitbuffer")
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
local Widget = require("ui/widget/widget")
local ffiUtil = require("ffi/util")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")

local Theme = require("orbit_theme")

local Screen = Device.screen
local INK = Theme.INK
local px = Theme.px

local OrbitHighlight = {}

local HOOKED_METHODS = { "onShowHighlightMenu", "showHighlightDialog", "showHighlightNoteOrDialog" }
local BASE_SWATCHES = { "yellow", "orange", "red", "green", "blue", "purple" }
local MONOGRAMS = {
    yellow = "Ye", orange = "Or", red = "Re", green = "Gr",
    blue = "Bl", purple = "Pu", cyan = "Cy", olive = "Ol", gray = "Gy",
}
local STYLE_ORDER = { "lighten", "underscore", "strikeout" }
local STYLE_LABELS = {
    lighten = _("Fill"),
    underscore = _("Line"),
    strikeout = _("Strike"),
    invert = _("Invert"),
}
-- Stock keys handled directly by primary pills or explicitly ordered in overflow.
local PRIMARY_KEYS = {
    ["02_highlight"] = true,
    ["03_copy"] = true,
    ["04_add_note"] = true,
    ["06_dictionary"] = true,
    ["12_search"] = true,
}

-- Per-ui hook state and active popup, weakly keyed so ReaderUI can be GC'd.
local states = setmetatable({}, { __mode = "k" })
local open_popups = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
local function deepCopy(v)
    if util and util.tableDeepCopy then return util.tableDeepCopy(v) end
    if type(v) ~= "table" then return v end
    local t = {}
    for k, x in pairs(v) do t[k] = deepCopy(x) end
    return t
end

local function cleanupText(s)
    if util and util.cleanupSelectedText then return util.cleanupSelectedText(s) end
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function inside(rect, pos)
    return rect and pos and pos.x >= rect.x and pos.x < rect.x + rect.w
        and pos.y >= rect.y and pos.y < rect.y + rect.h
end

local function hgroup(items, align)
    local t = { align = align or "center" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return HorizontalGroup:new(t)
end

local function vgroup(items, align)
    local t = { align = align or "left" }
    for _i, w in ipairs(items) do
        if w then table.insert(t, w) end
    end
    return VerticalGroup:new(t)
end

local function parseHex(hex)
    hex = tostring(hex or ""):gsub("^#", "")
    if #hex ~= 6 then return nil end
    local r = tonumber(hex:sub(1, 2), 16)
    local g = tonumber(hex:sub(3, 4), 16)
    local b = tonumber(hex:sub(5, 6), 16)
    if not (r and g and b) then return nil end
    return r, g, b
end

local function swatchColor(hl, name)
    if name == "gray" or not Theme.isColor() then
        return INK.ga
    end
    local ok, hex = pcall(function()
        return hl:getHighlightColorCode(name, false, true)
    end)
    if ok and hex then
        local r, g, b = parseHex(hex)
        if r and Blitbuffer.ColorRGB32 then
            return Blitbuffer.ColorRGB32(r, g, b, 0xFF)
        end
    end
    return Theme.hex("#e9b800", INK.ga)
end

local function nextDrawer(current)
    if current == "invert" then return "lighten" end
    for i, d in ipairs(STYLE_ORDER) do
        if d == current then
            return STYLE_ORDER[(i % #STYLE_ORDER) + 1]
        end
    end
    return "lighten"
end

local function truncateLines(text, max_chars_per_line, max_lines)
    local clean = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("%s+", " ")
    clean = clean:gsub("^%s+", ""):gsub("%s+$", "")
    local lines = {}
    local pos = 1
    local len = #clean
    while pos <= len and #lines < max_lines do
        local chunk_end = math.min(len, pos + max_chars_per_line - 1)
        if chunk_end < len and #lines < max_lines then
            local sp = clean:sub(pos, chunk_end):match(".*()%s")
            if sp and sp > 1 then chunk_end = pos + sp - 1 end
        end
        local line = clean:sub(pos, chunk_end):gsub("%s+$", "")
        pos = chunk_end + 1
        while pos <= len and clean:sub(pos, pos):match("%s") do pos = pos + 1 end
        if #lines == max_lines - 1 and pos <= len then
            line = line:sub(1, math.max(1, max_chars_per_line - 1)) .. "…"
        end
        table.insert(lines, line)
    end
    return lines
end

-- ----------------------------------------------------------------- swatches
local Swatch = Widget:extend{
    diameter = 0,
    color = nil,
    active = false,
    monogram = nil,
    is_color = false,
    palette = nil,
}

function Swatch:getSize()
    return Geom:new{ w = self.diameter, h = self.diameter }
end

function Swatch:paintTo(bb, x, y)
    local d = self.diameter
    local r = math.floor(d / 2)
    self.dimen = Geom:new{ x = x, y = y, w = d, h = d }
    if self.is_color then
        if self.active then
            local ring = math.max(2, px(2))
            local gap = math.max(1, px(2))
            Theme.fillRounded(bb, x, y, d, d, INK.black, r)
            Theme.fillRounded(bb, x + ring, y + ring, d - 2 * ring, d - 2 * ring, INK.white, math.max(0, r - ring))
            local inner = ring + gap
            local id = math.max(4, d - 2 * inner)
            Theme.fillRounded(bb, x + inner, y + inner, id, id, self.color, math.floor(id / 2))
        else
            Theme.fillRounded(bb, x, y, d, d, self.color, r)
            Theme.strokeRounded(bb, x, y, d, d, math.max(1, Theme.line()), INK.g8, r)
        end
        return
    end
    -- Monochrome: shaded circle/chip with crisp 2-letter monogram.
    local p = self.palette or Theme.palette()
    local bg = self.active and INK.black or (p.style == "soft" and INK.white or INK.ge)
    local fg = self.active and INK.white or INK.black
    Theme.fillRounded(bb, x, y, d, d, bg, r)
    if not self.active then
        Theme.strokeRounded(bb, x, y, d, d, math.max(1, Theme.line()), INK.g8, r)
    end
    local lbl = Theme.text(self.monogram or "?", { s = 11, b = true, col = fg })
    local ls = lbl:getSize()
    lbl:paintTo(bb, x + math.floor((d - ls.w) / 2), y + math.floor((d - ls.h) / 2))
    if lbl.free then lbl:free() end
end

-- ---------------------------------------------------------- anchor geometry
function OrbitHighlight.selectionRect(ui, hl, index)
    local item = index and ui.annotation and ui.annotation.annotations and ui.annotation.annotations[index]
    local screen_boxes = {}

    local function collect(raw, page)
        if type(raw) ~= "table" then return end
        for _i, box in ipairs(raw) do
            if type(box) == "table" and box.x and box.y and box.w and box.h then
                if ui.paging and ui.view and ui.view.pageToScreenTransform then
                    local ok, sb = pcall(ui.view.pageToScreenTransform, ui.view, page, box)
                    if ok and sb and sb.x and sb.y and sb.w and sb.h then
                        table.insert(screen_boxes, sb)
                    end
                else
                    table.insert(screen_boxes, box)
                end
            end
        end
    end

    if index and item then
        local boxes = hl.getHighlightVisibleBoxes and hl:getHighlightVisibleBoxes(index)
        if boxes and #boxes > 0 then
            local page = type(item.pos0) == "table" and item.pos0.page or ui:getCurrentPage()
            collect(boxes, page)
        elseif ui.paging and item.ext and ui.document and ui.document.getPageBoxesFromPositions then
            local pages = (ui.view and ui.view.getCurrentPageList and ui.view:getCurrentPageList())
                or { type(item.pos0) == "table" and item.pos0.page or ui:getCurrentPage() }
            for _i, p in ipairs(pages) do
                local part = item.ext[p]
                if part and part.pos0 and part.pos1 then
                    local ok, pboxes = pcall(ui.document.getPageBoxesFromPositions, ui.document, p, part.pos0, part.pos1)
                    if ok then collect(pboxes, p) end
                end
            end
        elseif ui.rolling and item.pos0 and item.pos1 and ui.document and ui.document.getScreenBoxesFromPositions then
            local ok, sboxes = pcall(ui.document.getScreenBoxesFromPositions, ui.document, item.pos0, item.pos1, true)
            if ok then collect(sboxes, nil) end
        end
    else
        local sel = hl.selected_text
        local raw = sel and (sel.sboxes or sel.pboxes)
        local page = (sel and type(sel.pos0) == "table" and sel.pos0.page)
            or (hl.hold_pos and hl.hold_pos.page)
            or (ui.getCurrentPage and ui:getCurrentPage())
        collect(raw, page)
    end

    if #screen_boxes == 0 then return nil end
    local min_x, min_y = screen_boxes[1].x, screen_boxes[1].y
    local max_x, max_y = min_x + screen_boxes[1].w, min_y + screen_boxes[1].h
    for i = 2, #screen_boxes do
        local b = screen_boxes[i]
        if b.x < min_x then min_x = b.x end
        if b.y < min_y then min_y = b.y end
        if b.x + b.w > max_x then max_x = b.x + b.w end
        if b.y + b.h > max_y then max_y = b.y + b.h end
    end
    return Geom:new{ x = min_x, y = min_y, w = max_x - min_x, h = max_y - min_y }
end

-- ------------------------------------------------------------------- popup
local HighlightCard = InputContainer:extend{
    name = "orbitreader_highlight_card",
    covers_fullscreen = false,
    ui = nil,
    hl = nil,
    plugin = nil,
    index = nil,
    overflow = false,
    overflow_page = 1,
    pending_drawer = nil,
    pending_color = nil,
}

function HighlightCard:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.palette = (self.plugin and self.plugin.palette and self.plugin:palette()) or Theme.palette()
    local vh = self.ui.view and self.ui.view.highlight
    if self.index then
        local item = self:item()
        self.pending_drawer = (item and item.drawer) or (vh and vh.saved_drawer) or "lighten"
        self.pending_color = (item and item.color) or (vh and vh.saved_color) or "yellow"
    else
        local sel = self.hl.selected_text
        self.pending_drawer = (sel and sel.drawer) or (vh and vh.saved_drawer) or "lighten"
        self.pending_color = (sel and sel.color) or (vh and vh.saved_color) or "yellow"
    end
    if Device:isTouchDevice() then
        local function range() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end
        self.ges_events = {
            OrbitHlTap = { GestureRange:new{ ges = "tap", range = range } },
            OrbitHlDoubleTap = { GestureRange:new{ ges = "double_tap", range = range } },
            OrbitHlHold = { GestureRange:new{ ges = "hold", range = range } },
            OrbitHlHoldRelease = { GestureRange:new{ ges = "hold_release", range = range } },
            OrbitHlSwipe = { GestureRange:new{ ges = "swipe", range = range } },
            OrbitHlPan = { GestureRange:new{ ges = "pan", range = range } },
            OrbitHlPanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
        }
    end
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self:build()
end

function HighlightCard:item()
    if not self.index then return nil end
    local ann = self.ui.annotation and self.ui.annotation.annotations
    return ann and ann[self.index] or nil
end

function HighlightCard:swatchList()
    local list = {}
    for _i, c in ipairs(BASE_SWATCHES) do list[#list + 1] = c end
    local cur = self.pending_color
    if cur then
        local found = false
        for _i, c in ipairs(list) do
            if c == cur then found = true; break end
        end
        if not found then list[#list] = cur end
    end
    return list
end

function HighlightCard:freeCard()
    if self.card and self.card.free then pcall(self.card.free, self.card) end
    self.card = nil
end

function HighlightCard:buildPrimary(inner, gap)
    local p, hits, hl = self.palette, self.hits, self.hl
    local item = self:item()
    local rows = {}

    -- Inline note preview for existing highlights with a note.
    if item and type(item.note) == "string" and item.note ~= "" then
        local note_bg = p.style == "soft" and INK.white or INK.ge
        local preview_lines = truncateLines(item.note, math.max(18, math.floor(inner / math.max(1, px(8)))), 2)
        local line_widgets = {}
        for i, line in ipairs(preview_lines) do
            if i > 1 then table.insert(line_widgets, VerticalSpan:new{ width = px(2) }) end
            table.insert(line_widgets, Theme.text(line, { s = 12, col = p.secondary, max_w = inner - px(46) }))
        end
        local note_row = hgroup({
            Theme.icon("orbit.note", px(15)),
            HorizontalSpan:new{ width = px(8) },
            vgroup(line_widgets, "left"),
        }, "center")
        local note_box = Theme.RoundedBox:new{
            width = inner,
            radius = px(10),
            bg = note_bg,
            border = 0,
            padding_h = px(10),
            padding_v = px(7),
            align = "left",
            valign = "center",
            note_row,
        }
        table.insert(rows, Theme.hit(note_box, { kind = "edit_note" }, hits))
        table.insert(rows, VerticalSpan:new{ width = px(8) })
    end

    -- Row 1: 6 circular color swatches + drawer style pill.
    local is_color = Theme.isColor()
    local swatches = self:swatchList()
    local style_label = STYLE_LABELS[self.pending_drawer] or STYLE_LABELS.lighten
    local style_pill = Theme.pill{
        palette = p, hits = hits, h = 34, s = 12, pad_x = 12,
        label = style_label,
        action = { kind = "style" },
    }
    local style_w = style_pill:getSize().w
    local sw_gap = px(6)
    local avail = inner - style_w - gap - sw_gap * (#swatches - 1)
    local diam = Theme.clamp(math.floor(avail / #swatches), px(26), px(36))
    local row1 = {}
    for i, cname in ipairs(swatches) do
        if i > 1 then table.insert(row1, HorizontalSpan:new{ width = sw_gap }) end
        local active = (self.index ~= nil and item and item.color == cname)
            or (self.index == nil and self.pending_color == cname)
        local sw_widget = Swatch:new{
            diameter = diam,
            color = swatchColor(hl, cname),
            active = active == true,
            monogram = MONOGRAMS[cname] or cname:sub(1, 2),
            is_color = is_color,
            palette = p,
        }
        table.insert(row1, Theme.hit(sw_widget, { kind = "swatch", color = cname }, hits))
    end
    local used = #swatches * diam + (#swatches - 1) * sw_gap
    local spacer = math.max(gap, inner - used - style_w)
    table.insert(row1, HorizontalSpan:new{ width = spacer })
    table.insert(row1, style_pill)
    table.insert(rows, hgroup(row1, "center"))
    table.insert(rows, VerticalSpan:new{ width = px(10) })

    -- Row 2: primary action pills.
    local actions = {
        { kind = "define", icon = "orbit.book", label = _("Define") },
        { kind = "note", icon = "orbit.note", label = _("Note"), active = item ~= nil and item.note ~= nil },
        { kind = "copy", icon = "orbit.copy", label = _("Copy") },
        { kind = "search", icon = "orbit.search", label = _("Search") },
    }
    if self.index then
        table.insert(actions, { kind = "delete", icon = "orbit.trash", label = _("Delete") })
    end
    table.insert(actions, { kind = "overflow", icon = "orbit.more", label = nil, fixed = px(40) })

    local n_flex = #actions - 1
    local more_w = px(40)
    local btn_gap = px(6)
    local cell_w = math.floor((inner - more_w - btn_gap * (#actions - 1)) / math.max(1, n_flex))
    local show_labels = cell_w >= px(82)
    local row2 = {}
    for i, a in ipairs(actions) do
        if i > 1 then table.insert(row2, HorizontalSpan:new{ width = btn_gap }) end
        local w = a.fixed or cell_w
        table.insert(row2, Theme.pill{
            palette = p, hits = hits, h = 40, w = w, s = 12, pad_x = 6,
            icon = a.icon, icon_size = 17,
            label = (show_labels and a.label) or nil,
            active = a.active,
            action = { kind = a.kind },
        })
    end
    table.insert(rows, hgroup(row2, "center"))
    return vgroup(rows, "left")
end

function HighlightCard:collectOverflowActions()
    local hl, idx = self.hl, self.index
    local items = {}
    -- Temporarily expose a deep copy of the saved item while evaluating _highlight_buttons.
    local temp_sel = false
    local prev_sel = hl.selected_text
    if idx and not hl.hold_pos then
        local it = self:item()
        if it then
            hl.selected_text = deepCopy(it)
            temp_sel = true
        end
    end

    local factories = hl._highlight_buttons
    if type(factories) == "table" then
        for key, fn in ffiUtil.orderedPairs(factories) do
            if not PRIMARY_KEYS[key] and type(fn) == "function" then
                local ok, spec = pcall(fn, hl, idx)
                if ok and type(spec) == "table" then
                    local visible = true
                    if spec.show_in_highlight_dialog_func then
                        local okv, v = pcall(spec.show_in_highlight_dialog_func)
                        visible = okv and v ~= false
                    end
                    if visible then
                        local enabled = spec.enabled ~= false
                        if spec.enabled_func then
                            local oke, e = pcall(spec.enabled_func)
                            enabled = oke and e ~= false
                        end
                        local label = spec.text
                        if not label and spec.text_func then
                            local okt, t = pcall(spec.text_func)
                            if okt then label = t end
                        end
                        table.insert(items, {
                            key = key,
                            label = tostring(label or key),
                            enabled = enabled,
                            callback = spec.callback,
                        })
                    end
                end
            end
        end
    end

    if temp_sel then hl.selected_text = prev_sel end

    -- Guarantee a Stock… escape hatch at the end.
    table.insert(items, { kind = "stock", label = _("Stock…"), enabled = true })
    return items
end

function HighlightCard:buildOverflow(inner, gap)
    local p, hits = self.palette, self.hits
    local all = self:collectOverflowActions()
    local per_page = 6
    local page_count = math.max(1, math.ceil(#all / per_page))
    self.overflow_page = Theme.clamp(self.overflow_page or 1, 1, page_count)
    local start_i = (self.overflow_page - 1) * per_page + 1
    local end_i = math.min(#all, start_i + per_page - 1)

    local rows = {}
    local back = Theme.pill{
        palette = p, hits = hits, h = 34, s = 12, pad_x = 12,
        icon = "orbit.arrow-left", icon_size = 15, label = _("Back"),
        action = { kind = "overflow_back" },
    }
    local close = Theme.pill{
        palette = p, hits = hits, h = 34, w = px(34), kind = "ghost",
        icon = "orbit.close", icon_size = 18, action = { kind = "cancel" },
    }
    local title = Theme.text(_("More actions"), { s = 14, b = true, col = p.fg })
    local spacer = math.max(gap, inner - back:getSize().w - title:getSize().w - close:getSize().w)
    local left_sp = math.floor(spacer / 2)
    table.insert(rows, hgroup({
        back, HorizontalSpan:new{ width = left_sp }, title,
        HorizontalSpan:new{ width = spacer - left_sp }, close,
    }, "center"))
    table.insert(rows, VerticalSpan:new{ width = px(10) })

    local col_w = math.floor((inner - gap) / 2)
    local i = start_i
    while i <= end_i do
        if i > start_i then table.insert(rows, VerticalSpan:new{ width = px(8) }) end
        local pair = {}
        for c = 0, 1 do
            local entry = all[i + c]
            if entry then
                if c == 1 then table.insert(pair, HorizontalSpan:new{ width = gap }) end
                local action = entry.kind == "stock" and { kind = "stock" }
                    or { kind = "hl_button", key = entry.key, callback = entry.callback }
                table.insert(pair, Theme.pill{
                    palette = p, hits = hits, h = 38, w = col_w, s = 13, pad_x = 10,
                    label = entry.label, enabled = entry.enabled, action = action,
                })
            end
        end
        table.insert(rows, hgroup(pair, "center"))
        i = i + 2
    end

    if page_count > 1 then
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        local prev = Theme.pill{
            palette = p, hits = hits, h = 32, w = px(40),
            icon = "orbit.chevron-left", icon_size = 16,
            enabled = self.overflow_page > 1,
            action = { kind = "overflow_page", d = -1 },
        }
        local nxt = Theme.pill{
            palette = p, hits = hits, h = 32, w = px(40),
            icon = "orbit.chevron-right", icon_size = 16,
            enabled = self.overflow_page < page_count,
            action = { kind = "overflow_page", d = 1 },
        }
        local pl = Theme.text(string.format("%d / %d", self.overflow_page, page_count),
            { s = 12, b = true, col = p.muted })
        local pw = prev:getSize().w + pl:getSize().w + nxt:getSize().w + px(24)
        local pager = hgroup({
            prev, HorizontalSpan:new{ width = px(12) }, pl,
            HorizontalSpan:new{ width = px(12) }, nxt,
        }, "center")
        table.insert(rows, hgroup({
            HorizontalSpan:new{ width = math.max(0, math.floor((inner - pw) / 2)) },
            pager,
        }, "center"))
    end

    return vgroup(rows, "left")
end

function HighlightCard:build()
    self:freeCard()
    self.hits = {}
    local p = self.palette
    local sw, sh = self.dimen.w, self.dimen.h
    local m = Theme.margin()
    local card_w = math.min(sw - 2 * m, px(520))
    local cx = math.floor((sw - card_w) / 2)
    local inner = card_w - 2 * (p.pad + p.card_border)
    local gap = px(8)

    local body = self.overflow and self:buildOverflow(inner, gap) or self:buildPrimary(inner, gap)
    self.card = Theme.card{
        palette = p, w = card_w, radius = p.sheet_radius,
        pad_v = px(12),
        child = body,
    }
    local ch = self.card:getSize().h
    local anchor = OrbitHighlight.selectionRect(self.ui, self.hl, self.index)
    local vgap = px(12)
    local cy
    if anchor then
        local sel_top = anchor.y
        local sel_bottom = anchor.y + anchor.h
        if sel_bottom > sh * 0.5 and (sel_top - vgap - ch) >= m then
            cy = sel_top - vgap - ch
        elseif (sel_bottom + vgap + ch) <= (sh - m) then
            cy = sel_bottom + vgap
        elseif (sel_top - vgap - ch) >= m then
            cy = sel_top - vgap - ch
        else
            cy = sh - m - ch
        end
    else
        cy = sh - m - ch
    end
    cy = Theme.clamp(cy, m, math.max(m, sh - m - ch))
    self.card_rect = Geom:new{ x = cx, y = cy, w = card_w, h = ch }
end

-- ------------------------------------------------------------------ paint
function HighlightCard:getSize()
    return self.dimen
end

function HighlightCard:paintTo(bb, x, y)
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

function HighlightCard:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.card_rect, Theme.dither()
    end)
    return true
end

function HighlightCard:refresh()
    if self.closed then return end
    local old = self.card_rect
    local ok, err = pcall(self.build, self)
    if not ok then
        logger.warn("orbitreader: highlight card rebuild failed:", err)
        self:cancel()
        return
    end
    local new = self.card_rect
    if old and new and (old.x ~= new.x or old.y ~= new.y or old.w ~= new.w or old.h ~= new.h) then
        Theme.dirtyUnder(self.ui, old:combine(new))
    end
    UIManager:setDirty(self, function()
        return "ui", new, Theme.dither()
    end)
end

-- Closes the widget WITHOUT calling hl:clear() (safe for handoffs).
function HighlightCard:closeQuiet()
    if self.closed then return end
    self.closed = true
    local region = self.card_rect
    if open_popups[self.ui] == self then open_popups[self.ui] = nil end
    if self.hl.highlight_dialog == self then self.hl.highlight_dialog = nil end
    UIManager:close(self)
    Theme.dirtyUnder(self.ui, region)
end

-- Outside-tap / Back cancel: clears active selection or temp item copy.
function HighlightCard:cancel()
    if self.closed then return end
    self:closeQuiet()
    local hl = self.hl
    if hl.hold_pos then
        pcall(hl.clear, hl)
    elseif self.index then
        hl.selected_text = nil
    end
    Theme.dirtyUnder(self.ui)
end

function HighlightCard:onClose()
    if self.overflow then
        self.overflow = false
        self:refresh()
        return true
    end
    self:cancel()
    return true
end

-- Never call hl:clear() inside onCloseWidget(): handoffs (Dictionary, Copy,
-- Translate, Wikipedia, Search) close highlight_dialog while keeping selection.
function HighlightCard:onCloseWidget()
    self.closed = true
    if open_popups[self.ui] == self then open_popups[self.ui] = nil end
    if self.hl.highlight_dialog == self then self.hl.highlight_dialog = nil end
    self:freeCard()
end

-- -------------------------------------------------------------- mutations
function HighlightCard:ensureTempSelection()
    local hl = self.hl
    if self.index and not hl.hold_pos then
        local it = self:item()
        if it then
            hl.selected_text = deepCopy(it)
            return true
        end
    end
    return false
end

function HighlightCard:saveNewHighlight(color_name)
    local hl = self.hl
    local ui = self.ui
    local sel = hl.selected_text
    if not (sel and sel.pos0 and sel.pos1) then return nil end
    local drawer = self.pending_drawer or (ui.view and ui.view.highlight and ui.view.highlight.saved_drawer) or "lighten"
    local color = color_name or self.pending_color or (ui.view and ui.view.highlight and ui.view.highlight.saved_color) or "yellow"

    -- Preserve color/drawer explicitly across sentence extension on rolling/CRE.
    local extend_on_save = true
    if ui.rolling and ui.document and ui.document.extendXPointersToSentenceSegment then
        local ok, ext = pcall(ui.document.extendXPointersToSentenceSegment, ui.document, sel.pos0, sel.pos1)
        if ok and ext and ext.pos0 and ext.pos1 then
            sel.pos0 = ext.pos0
            sel.pos1 = ext.pos1
            sel.text = ext.text
        end
        extend_on_save = false
    end
    sel.color = color
    sel.drawer = drawer
    if ui.view and ui.view.highlight then
        ui.view.highlight.saved_color = color
        ui.view.highlight.saved_drawer = drawer
    end
    local idx = hl:saveHighlight(extend_on_save)
    local ann = ui.annotation and ui.annotation.annotations
    if idx and ann and ann[idx] then
        ann[idx].color = color
        ann[idx].drawer = drawer
    end
    return idx
end

function HighlightCard:onAction(action)
    local hl, ui, idx = self.hl, self.ui, self.index
    local kind = action.kind

    if kind == "cancel" then
        self:cancel()
    elseif kind == "overflow" then
        self.overflow = true
        self.overflow_page = 1
        self:refresh()
    elseif kind == "overflow_back" then
        self.overflow = false
        self:refresh()
    elseif kind == "overflow_page" then
        self.overflow_page = (self.overflow_page or 1) + action.d
        self:refresh()
    elseif kind == "swatch" then
        if idx then
            local item = self:item()
            if item then
                item.color = action.color
                if ui.view and ui.view.highlight then ui.view.highlight.saved_color = action.color end
                hl:applyHighlightChanges(item)
                self.pending_color = action.color
                self:refresh()
                Theme.dirtyUnder(ui)
            end
        else
            self:saveNewHighlight(action.color)
            self:closeQuiet()
            if hl.clear then pcall(hl.clear, hl) end
            Theme.dirtyUnder(ui)
        end
    elseif kind == "style" then
        local nd = nextDrawer(self.pending_drawer)
        self.pending_drawer = nd
        if ui.view and ui.view.highlight then ui.view.highlight.saved_drawer = nd end
        if idx then
            local item = self:item()
            if item then
                item.drawer = nd
                hl:applyHighlightChanges(item)
                self:refresh()
                Theme.dirtyUnder(ui)
            end
        else
            if hl.selected_text then hl.selected_text.drawer = nd end
            self:refresh()
        end
    elseif kind == "edit_note" then
        self:closeQuiet()
        if idx and not hl.hold_pos then hl.selected_text = nil end
        if idx and hl.editNote then hl:editNote(idx) end
    elseif kind == "note" then
        if idx then
            self:closeQuiet()
            if not hl.hold_pos then hl.selected_text = nil end
            if hl.editNote then hl:editNote(idx) end
        else
            local new_idx = self:saveNewHighlight(self.pending_color)
            self:closeQuiet()
            if hl.clear then pcall(hl.clear, hl) end
            Theme.dirtyUnder(ui)
            if new_idx and hl.editNote then hl:editNote(new_idx, true) end
        end
    elseif kind == "define" then
        self:ensureTempSelection()
        self:closeQuiet()
        if hl.lookupDict then
            local ok, err = pcall(hl.lookupDict, hl, idx)
            if not ok then logger.warn("orbitreader: lookupDict failed:", err) end
        end
        if idx and not hl.hold_pos then hl.selected_text = nil end
    elseif kind == "copy" then
        local temp = self:ensureTempSelection()
        local text = hl.selected_text and hl.selected_text.text or ""
        if Device.hasClipboard and Device:hasClipboard() and Device.input and Device.input.setClipboardText then
            pcall(Device.input.setClipboardText, cleanupText(text))
        end
        self:closeQuiet()
        if idx then
            if temp and not hl.hold_pos then hl.selected_text = nil end
        elseif hl.hold_pos then
            pcall(hl.clear, hl)
        end
        Theme.dirtyUnder(ui)
    elseif kind == "search" then
        local temp = self:ensureTempSelection()
        self:closeQuiet()
        if hl.onHighlightSearch then
            local ok, err = pcall(hl.onHighlightSearch, hl)
            if not ok then logger.warn("orbitreader: highlight search failed:", err) end
        end
        if temp and not hl.hold_pos then hl.selected_text = nil end
    elseif kind == "delete" then
        self:closeQuiet()
        if not hl.hold_pos then hl.selected_text = nil end
        if idx and hl.deleteHighlight then
            pcall(hl.deleteHighlight, hl, idx)
        end
        Theme.dirtyUnder(ui)
    elseif kind == "hl_button" then
        local temp = self:ensureTempSelection()
        -- Translate expects highlight_dialog to be nil (so Translator can clean up)
        -- while selected_text remains alive for "Add to note".
        self:closeQuiet()
        if type(action.callback) == "function" then
            local ok, err = pcall(action.callback)
            if not ok then logger.warn("orbitreader: highlight button failed:", err) end
        end
        if temp and not hl.hold_pos then hl.selected_text = nil end
    elseif kind == "stock" then
        self:ensureTempSelection()
        self:closeQuiet()
        OrbitHighlight.openStock(ui, idx)
    end
end

-- --------------------------------------------------------------- gestures
function HighlightCard:onOrbitHlTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:cancel()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then self:onAction(hit.action) end
    return true
end

function HighlightCard:onOrbitHlDoubleTap() return true end
function HighlightCard:onOrbitHlHold() return true end
function HighlightCard:onOrbitHlHoldRelease() return true end
function HighlightCard:onOrbitHlSwipe() return true end
function HighlightCard:onOrbitHlPan() return true end
function HighlightCard:onOrbitHlPanRelease() return true end

-- ------------------------------------------------------- public hook API
function OrbitHighlight.open(ui, plugin, hl, index)
    if not (ui and ui.document and hl) then return false end
    if ui.rolling and ui.rolling.rendering_state ~= nil then return false end
    if not index and not hl.selected_text then return false end
    local prev = open_popups[ui]
    if prev then prev:closeQuiet() end
    local card = HighlightCard:new{
        ui = ui,
        hl = hl,
        plugin = plugin,
        index = index,
    }
    open_popups[ui] = card
    hl.highlight_dialog = card
    UIManager:show(card)
    return true
end

function OrbitHighlight.openStock(ui, index)
    local st = ui and states[ui]
    local hl = ui and ui.highlight
    if not hl then return end
    local ok, RH = pcall(require, "apps/reader/modules/readerhighlight")
    if index then
        local fn = (st and st.prev.showHighlightDialog) or (ok and RH and RH.showHighlightDialog)
        if fn then fn(hl, index) end
    else
        local fn = (st and st.prev.onShowHighlightMenu) or (ok and RH and RH.onShowHighlightMenu)
        if fn then fn(hl, nil) end
    end
end

function OrbitHighlight.isEnabled(ui)
    return ui ~= nil and states[ui] ~= nil
end

function OrbitHighlight.close(ui)
    local card = ui and open_popups[ui]
    if card then card:closeQuiet() end
end

function OrbitHighlight.enable(ui, plugin)
    local hl = ui and ui.highlight
    if not hl then return false end
    local st = states[ui]
    if st then
        st.plugin = plugin or st.plugin
        return true
    end
    local ok, RH = pcall(require, "apps/reader/modules/readerhighlight")
    if not ok or type(RH) ~= "table" then return false end
    st = { hl = hl, plugin = plugin, prev = {}, shadow = {} }
    states[ui] = st
    for _i, method in ipairs(HOOKED_METHODS) do
        local prev = rawget(hl, method)
        st.prev[method] = prev
        local function stock(this, ...)
            local fn = prev or RH[method]
            if fn then return fn(this, ...) end
        end
        local shadow = function(this, index, ...)
            local active = states[ui]
            if active and active.plugin and active.plugin.active
                    and active.plugin:getSetting("highlight_menu") then
                local ok2, shown = pcall(OrbitHighlight.open, ui, active.plugin, this, index)
                if ok2 and shown then return true end
                if not ok2 then
                    logger.warn("orbitreader: highlight card failed, using stock:", shown)
                end
            end
            return stock(this, index, ...)
        end
        st.shadow[method] = shadow
        hl[method] = shadow
    end
    return true
end

function OrbitHighlight.disable(ui)
    local st = ui and states[ui]
    if not st then return false end
    OrbitHighlight.close(ui)
    states[ui] = nil
    local hl = st.hl
    if hl then
        for _i, method in ipairs(HOOKED_METHODS) do
            if rawget(hl, method) == st.shadow[method] then
                hl[method] = st.prev[method]
            end
        end
    end
    return true
end

return OrbitHighlight
