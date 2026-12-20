--[[--
orbit_bookmarks: BookOrbit-styled Bookmarks & Annotations bottom sheet.

Shadows `ui.bookmark.onShowBookmark` strictly at the instance level:
  * classifies strictly on `item.drawer` (noted dogears remain "bookmark"
    with their note rendered inline, matching BookmarkBrowser)
  * falls back read-only to `ui.toc:getTocTitleByPage` for sidecar-synced
    web dogears where `chapter == nil, text == nil`
  * variable-height pagination with strict probe freeing (hits = nil)
  * pointer-identity index re-resolution before every mutation
  * BookOrbit-safe note edits, recolors, and plain-dogear deletions

See ARCHITECTURE.md §9.3.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputDialog = require("ui/widget/inputdialog")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local logger = require("logger")
local _ = require("gettext")

local OrbitList = require("orbit_list_ui")
local Theme = require("orbit_theme")

local INK = Theme.INK
local px = Theme.px
local hgroup = OrbitList.hgroup
local vgroup = OrbitList.vgroup

local OrbitBookmarks = {}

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
local FILTER_KEYS = { "all", "highlight", "note", "bookmark" }

local states = setmetatable({}, { __mode = "k" })
local open_sheets = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
function OrbitBookmarks.classify(item)
    if type(item) ~= "table" or item.drawer == nil then
        return "bookmark"
    end
    if item.note ~= nil and item.note ~= "" then
        return "note"
    end
    return "highlight"
end

local function trimToNil(s)
    if type(s) ~= "string" then return nil end
    local t = s:gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

-- Truncates to at most `max_bytes` without cutting a UTF-8 codepoint.
local function utf8Truncate(s, max_bytes)
    if s == nil or #s <= max_bytes then return s end
    local i = max_bytes
    while i > 0 do
        local b = s:byte(i + 1)
        if not b or b < 0x80 or b >= 0xC0 then break end
        i = i - 1
    end
    return s:sub(1, i)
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

local function highlightColor(ui, name)
    if not name or name == "gray" or not Theme.isColor() then
        return INK.g6
    end
    if ui.highlight and ui.highlight.getHighlightColorCode then
        local ok, hex = pcall(ui.highlight.getHighlightColorCode, ui.highlight, name, false, true)
        if ok and hex then
            local r, g, b = parseHex(hex)
            if r and Blitbuffer.ColorRGB32 then
                return Blitbuffer.ColorRGB32(r, g, b, 0xFF)
            end
        end
    end
    return Theme.hex("#e9b800", INK.g6)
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

local function swatchList(current_color)
    local list = {}
    local found = false
    for _i, c in ipairs(BASE_SWATCHES) do
        table.insert(list, c)
        if c == current_color then found = true end
    end
    if current_color and not found then
        list[#list] = current_color
    end
    return list
end

local function resolveLiveIndex(ui, anno)
    local list = ui.annotation and ui.annotation.annotations
    if type(list) ~= "table" then return nil end
    for i, a in ipairs(list) do
        if a == anno then return i end
    end
    return nil
end

local function isXPointerValid(ui, xp)
    if not (ui.rolling and type(xp) == "string") then return true end
    if ui.document and ui.document.isXPointerInDocument then
        local ok, v = pcall(ui.document.isXPointerInDocument, ui.document, xp)
        if ok then return v ~= false end
    end
    return true
end

local function resolvePageLabel(ui, item)
    if ui.rolling and type(item.page) == "string" then
        if isXPointerValid(ui, item.page) and ui.bookmark and ui.bookmark.getBookmarkPageString then
            local ok, lbl = pcall(ui.bookmark.getBookmarkPageString, ui.bookmark, item.page)
            if ok and lbl ~= nil and lbl ~= "" then return tostring(lbl) end
        end
        return tostring(item.pageref or item.pageno or "?")
    end
    if ui.bookmark and ui.bookmark.getBookmarkPageString then
        local ok, lbl = pcall(ui.bookmark.getBookmarkPageString, ui.bookmark, item.page)
        if ok and lbl ~= nil and lbl ~= "" then return tostring(lbl) end
    end
    return tostring(item.pageref or item.pageno or item.page or "?")
end

local function resolvePageNumber(ui, item)
    if ui.bookmark and ui.bookmark.getBookmarkPageNumber then
        local ok, pn = pcall(ui.bookmark.getBookmarkPageNumber, ui.bookmark, item)
        if ok and type(pn) == "number" then return pn end
    end
    if type(item.pageno) == "number" then return item.pageno end
    if type(item.page) == "number" then return item.page end
    return 0
end

local function resolveChapter(ui, item)
    if type(item.chapter) == "string" and item.chapter ~= "" then
        return item.chapter
    end
    if ui.toc and ui.toc.getTocTitleByPage and item.page ~= nil then
        local ok, ch = pcall(ui.toc.getTocTitleByPage, ui.toc, item.page)
        if ok and type(ch) == "string" and ch ~= "" then return ch end
    end
    return ""
end

local function makeWrappedText(text, face, nominal_size, width, fg, bg, max_lines, probe)
    local tb = TextBoxWidget:new{
        text = tostring(text or ""),
        face = face,
        width = math.max(px(40), width),
        fgcolor = fg,
        bgcolor = bg,
        for_measurement_only = probe and true or nil,
    }
    local cap = math.ceil(px(nominal_size) * 1.45 * max_lines)
    if tb:getSize().h > cap then
        tb:free()
        tb = TextBoxWidget:new{
            text = tostring(text or ""),
            face = face,
            width = math.max(px(40), width),
            height = cap,
            height_overflow_show_ellipsis = true,
            fgcolor = fg,
            bgcolor = bg,
            for_measurement_only = probe and true or nil,
        }
    end
    return tb
end

local Swatch = Widget:extend{
    diameter = 32,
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
    if self.active then
        Theme.strokeRounded(bb, x, y, d, d, math.max(2, px(2)), INK.black, r)
        local inset = math.max(3, px(3))
        Theme.fillRounded(bb, x + inset, y + inset, d - 2 * inset, d - 2 * inset, self.color, math.floor((d - 2 * inset) / 2))
    else
        Theme.fillRounded(bb, x, y, d, d, self.color, r)
        Theme.strokeRounded(bb, x, y, d, d, Theme.line(), INK.g8, r)
    end
    if not self.is_color and self.monogram then
        local txt = Theme.text(self.monogram, { s = 10, b = true, col = INK.white })
        local ts = txt:getSize()
        txt:paintTo(bb, x + math.floor((d - ts.w) / 2), y + math.floor((d - ts.h) / 2))
        if txt.free then txt:free() end
    end
end

local function closeDialogClean(dlg)
    if not dlg then return end
    if dlg.onClose then pcall(dlg.onClose, dlg) end
    UIManager:close(dlg)
end

-- --------------------------------------------------------------- mutations
local function jumpToAnno(ui, plugin, anno)
    UIManager:nextTick(function()
        if ui.rolling and type(anno.page) == "string" and not isXPointerValid(ui, anno.page) then
            return
        end
        if plugin and not plugin.origin and plugin.setOriginIfNeeded then
            plugin:setOriginIfNeeded()
        elseif ui.link and ui.link.addCurrentLocationToStack then
            pcall(ui.link.addCurrentLocationToStack, ui.link)
        end
        if plugin then plugin._navigating = true end
        local ok, err = pcall(function()
            ui.bookmark:gotoBookmark(anno.page, anno.pos0)
        end)
        if plugin then plugin._navigating = false end
        if not ok then logger.warn("orbitreader: bookmark jump failed:", err) end
    end)
end

local function openNoteEditor(ui, anno, on_saved)
    local is_hl = anno.drawer ~= nil
    local dlg
    dlg = InputDialog:new{
        title = is_hl and _("Edit note") or _("Rename bookmark"),
        input = anno.note or "",
        allow_newline = is_hl,
        input_hint = is_hl and _("Add a note…") or _("Custom bookmark label…"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        closeDialogClean(dlg)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local raw = dlg:getInputText()
                        closeDialogClean(dlg)
                        local idx = resolveLiveIndex(ui, anno)
                        if not idx then
                            if on_saved then on_saved() end
                            return
                        end
                        if is_hl then
                            local new_note = trimToNil(raw)
                            local had_note = anno.note ~= nil and anno.note ~= ""
                            anno.note = new_note
                            if ui.highlight and ui.highlight.writePdfAnnotation then
                                pcall(ui.highlight.writePdfAnnotation, ui.highlight, "content", anno, new_note or "")
                            end
                            local payload = { anno, modify_datetime = true }
                            if (new_note ~= nil) ~= had_note then
                                payload.nb_highlights_added = new_note and -1 or 1
                                payload.nb_notes_added = new_note and 1 or -1
                            end
                            ui:handleEvent(Event:new("AnnotationsModified", payload))
                        else
                            -- Dogear: write item.note only (<= 500 bytes); never touch item.text,
                            -- item.page, item.datetime, or bookorbit_exchanged_at.
                            local new_note = utf8Truncate(trimToNil(raw), 500)
                            anno.note = new_note
                            ui:handleEvent(Event:new("AnnotationsModified", { anno, modify_datetime = true }))
                        end
                        if on_saved then on_saved() end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    if dlg.onShowKeyboard then pcall(dlg.onShowKeyboard, dlg) end
end

local function deleteAnno(ui, anno)
    local idx = resolveLiveIndex(ui, anno)
    if not idx then return false end
    local is_plain_dogear = (anno.drawer == nil and (anno.note == nil or anno.note == ""))
    local is_current_page = false
    if is_plain_dogear and ui.getCurrentPage then
        is_current_page = (resolvePageNumber(ui, anno) == ui:getCurrentPage())
    end

    if ui.bookmark and ui.bookmark.removeItem then
        pcall(ui.bookmark.removeItem, ui.bookmark, anno, idx)
    elseif anno.drawer and ui.highlight and ui.highlight.deleteHighlight then
        pcall(ui.highlight.deleteHighlight, ui.highlight, idx)
    elseif ui.bookmark and ui.bookmark.removeItemByIndex then
        pcall(ui.bookmark.removeItemByIndex, ui.bookmark, idx)
    end

    -- KOReader's removeItemByIndex omits AnnotationsModified for plain dogears
    -- and ReaderDogear:onSetDogearVisibility does not dirty the screen.
    if is_plain_dogear then
        ui:handleEvent(Event:new("AnnotationsModified", { anno, index_modified = -idx }))
        if is_current_page then
            local region
            if ui.view and ui.view.dogear and ui.view.dogear.getRefreshRegion then
                local ok, r = pcall(ui.view.dogear.getRefreshRegion, ui.view.dogear)
                if ok then region = r end
            end
            Theme.dirtyUnder(ui, region)
        end
    end
    return true
end

-- ------------------------------------------------------------------- sheet
local function openSheet(ui, bm, plugin, stock_fn)
    OrbitBookmarks.close(ui)
    if plugin and plugin.closeOverlay then pcall(plugin.closeOverlay, plugin) end
    if plugin and plugin.closeSearchStepper then pcall(plugin.closeSearchStepper, plugin) end

    local p = plugin and plugin:palette() or Theme.palette()
    local filter = (plugin and plugin:getSetting("bookmarks_filter")) or "all"
    local sort_mode = (plugin and plugin:getSetting("bookmarks_sort")) or "book"
    local entries = {}
    local counts = { all = 0, highlight = 0, note = 0, bookmark = 0 }
    local action_anno = nil

    local function collect()
        entries = {}
        counts = { all = 0, highlight = 0, note = 0, bookmark = 0 }
        local raw = (ui.annotation and ui.annotation.annotations) or {}
        for i, anno in ipairs(raw) do
            local kind = OrbitBookmarks.classify(anno)
            counts.all = counts.all + 1
            counts[kind] = counts[kind] + 1
            if filter == "all" or filter == kind then
                table.insert(entries, {
                    anno = anno,
                    kind = kind,
                    raw_order = i,
                    page_num = resolvePageNumber(ui, anno),
                    sort_dt = tostring(anno.datetime_updated or anno.datetime or ""),
                })
            end
        end
        if sort_mode == "recent" then
            table.sort(entries, function(a, b)
                if a.sort_dt ~= b.sort_dt then return a.sort_dt > b.sort_dt end
                return a.raw_order > b.raw_order
            end)
        end
    end
    collect()

    local function buildCardRow(entry, inner, hits, probe)
        local anno = entry.anno
        local kind = entry.kind
        local is_hl = anno.drawer ~= nil
        local pad_h, pad_v = px(12), px(10)
        local bar_w = px(3)
        local bar_gap = px(10)
        local content_w = inner - 2 * pad_h - (is_hl and (bar_w + bar_gap) or 0)

        local chapter = resolveChapter(ui, anno)
        local page_lbl = resolvePageLabel(ui, anno)
        local menu_pill = Theme.pill{
            palette = p, hits = hits, h = 28, w = px(32), kind = "ghost",
            icon = "orbit.more", icon_size = 16,
            action = (not probe) and { kind = "item_menu", anno = anno } or nil,
        }
        local meta_left_parts = {}
        if not is_hl then
            table.insert(meta_left_parts, Theme.icon("orbit.bookmark-filled", px(14)))
            table.insert(meta_left_parts, HorizontalSpan:new{ width = px(6) })
        end
        local page_txt = Theme.text(page_lbl, { s = 12, col = p.muted })
        local lead_icon_w = is_hl and 0 or px(20)
        local ch_max = math.max(px(40), content_w - menu_pill:getSize().w - page_txt:getSize().w - lead_icon_w - px(22))
        if chapter ~= "" then
            table.insert(meta_left_parts, Theme.text(chapter, { s = 12, b = true, col = p.secondary, max_w = ch_max }))
            table.insert(meta_left_parts, HorizontalSpan:new{ width = px(8) })
        end
        table.insert(meta_left_parts, page_txt)
        local meta_left = hgroup(meta_left_parts, "center")
        local meta_sp = math.max(px(6), content_w - meta_left:getSize().w - menu_pill:getSize().w)
        local meta_row = hgroup({ meta_left, HorizontalSpan:new{ width = meta_sp }, menu_pill }, "center")

        local body_parts = { meta_row }
        local body_text = is_hl and (anno.text or "") or ((anno.text and anno.text ~= "") and anno.text or _("Bookmarked page"))
        if body_text ~= "" then
            table.insert(body_parts, VerticalSpan:new{ width = px(4) })
            table.insert(body_parts, makeWrappedText(
                body_text, Theme.face(13), 13, content_w, p.fg, p.card_bg, 3, probe
            ))
        end

        -- Render note callout for BOTH noted highlights and noted dogears.
        if anno.note ~= nil and anno.note ~= "" then
            local note_bg = (p.style == "soft") and INK.white or INK.ge
            local note_pad = px(8)
            local note_tb = makeWrappedText(
                anno.note, Theme.face(12), 12, content_w - 2 * note_pad, p.secondary, note_bg, 2, probe
            )
            local note_box = Theme.RoundedBox:new{
                width = content_w,
                radius = px(8),
                bg = note_bg,
                padding_h = note_pad,
                padding_v = px(6),
                align = "left",
                valign = "top",
                note_tb,
            }
            table.insert(body_parts, VerticalSpan:new{ width = px(6) })
            table.insert(body_parts, note_box)
        end

        local body_col = vgroup(body_parts, "left")
        local inner_row
        if is_hl then
            local bar_h = math.max(px(28), body_col:getSize().h)
            local bar = Theme.rect(bar_w, bar_h, highlightColor(ui, anno.color), px(2))
            inner_row = hgroup({ bar, HorizontalSpan:new{ width = bar_gap }, body_col }, "top")
        else
            inner_row = body_col
        end

        local card = Theme.RoundedBox:new{
            width = inner,
            radius = px(10),
            bg = p.card_bg,
            border = (p.style == "soft") and 0 or Theme.hair(),
            border_col = INK.gc,
            padding_h = pad_h,
            padding_v = pad_v,
            align = "left",
            valign = "top",
            inner_row,
        }
        if not probe and hits then
            return Theme.hit(card, { kind = "jump", anno = anno }, hits)
        end
        return card
    end

    local function buildActionPopover(s, inner, _max_h, hits)
        local anno = action_anno
        local is_hl = anno.drawer ~= nil
        local gap = px(10)
        local back = Theme.pill{
            palette = p, hits = hits, h = 34, s = 12, pad_x = 12,
            icon = "orbit.arrow-left", icon_size = 15, label = _("Back"),
            action = { kind = "popover_back" },
        }
        local close = Theme.pill{
            palette = p, hits = hits, h = 34, w = px(34), kind = "ghost",
            icon = "orbit.close", icon_size = 18,
            action = { kind = "close" },
        }
        local title_str = is_hl and _("Highlight actions") or _("Bookmark actions")
        local title = Theme.text(title_str, { s = 15, b = true, col = p.fg })
        local sp = math.max(gap, inner - back:getSize().w - title:getSize().w - close:getSize().w)
        local ls = math.floor(sp / 2)
        local rows = {
            hgroup({ back, HorizontalSpan:new{ width = ls }, title, HorizontalSpan:new{ width = sp - ls }, close }, "center"),
            VerticalSpan:new{ width = gap },
            Theme.divider(inner, p.divider),
            VerticalSpan:new{ width = gap },
        }

        -- Color & drawer style controls for highlights only.
        if is_hl then
            local swatches = swatchList(anno.color)
            local is_color = Theme.isColor()
            local style_pill = Theme.pill{
                palette = p, hits = hits, h = 34, s = 12, pad_x = 12,
                label = STYLE_LABELS[anno.drawer] or _("Fill"),
                action = { kind = "style", anno = anno },
            }
            local sw_gap = px(6)
            local avail = inner - style_pill:getSize().w - gap - sw_gap * (#swatches - 1)
            local diam = Theme.clamp(math.floor(avail / #swatches), px(26), px(36))
            local row1 = {}
            for i, cname in ipairs(swatches) do
                if i > 1 then table.insert(row1, HorizontalSpan:new{ width = sw_gap }) end
                local sw = Swatch:new{
                    diameter = diam,
                    color = highlightColor(ui, cname),
                    active = anno.color == cname,
                    monogram = MONOGRAMS[cname] or cname:sub(1, 2),
                    is_color = is_color,
                    palette = p,
                }
                table.insert(row1, Theme.hit(sw, { kind = "swatch", anno = anno, color = cname }, hits))
            end
            local used = #swatches * diam + (#swatches - 1) * sw_gap
            table.insert(row1, HorizontalSpan:new{ width = math.max(gap, inner - used - style_pill:getSize().w) })
            table.insert(row1, style_pill)
            table.insert(rows, hgroup(row1, "center"))
            table.insert(rows, VerticalSpan:new{ width = gap })
        end

        local btn_w = math.floor((inner - 2 * gap) / 3)
        table.insert(rows, hgroup({
            Theme.pill{
                palette = p, hits = hits, h = 42, w = btn_w, s = 13, pad_x = 8,
                icon = "orbit.note", icon_size = 17,
                label = is_hl and _("Edit note") or _("Rename"),
                action = { kind = "edit_note", anno = anno },
            },
            HorizontalSpan:new{ width = gap },
            Theme.pill{
                palette = p, hits = hits, h = 42, w = btn_w, s = 13, pad_x = 8,
                icon = "orbit.arrow-left", icon_size = 17,
                label = _("Go to"),
                action = { kind = "jump", anno = anno },
            },
            HorizontalSpan:new{ width = gap },
            Theme.pill{
                palette = p, hits = hits, h = 42, w = inner - 2 * btn_w - 2 * gap, s = 13, pad_x = 8,
                icon = "orbit.trash", icon_size = 17,
                label = _("Delete"),
                action = { kind = "delete", anno = anno },
            },
        }, "center"))
        return vgroup(rows, "left")
    end

    local sheet
    sheet = OrbitList.Sheet:new{
        ui = ui,
        plugin = plugin,
        palette = p,
        title = _("Bookmarks"),
        mode = "packed",
        row_gap = px(8),
        badge_fn = function()
            return counts.all > 0 and tostring(counts.all) or nil
        end,
        extra_chips_fn = function(_s, hits)
            local bookmarked = ui.bookmark.isPageBookmarked and ui.bookmark:isPageBookmarked() == true
            return {
                Theme.pill{
                    palette = p, hits = hits, h = 32, s = 12, pad_x = 10,
                    label = (sort_mode == "recent") and _("Recent") or _("Book"),
                    kind = "soft",
                    action = { kind = "toggle_sort" },
                },
                Theme.pill{
                    palette = p, hits = hits, h = 32, s = 12, pad_x = 10,
                    icon = bookmarked and "orbit.bookmark-filled" or "orbit.bookmark",
                    icon_size = 15,
                    label = bookmarked and _("Saved") or _("+ Page"),
                    active = bookmarked,
                    action = { kind = "toggle_page_bm" },
                },
            }
        end,
        filter_fn = function(_s, inner, hits)
            local sel = 1
            for i, k in ipairs(FILTER_KEYS) do
                if k == filter then sel = i; break end
            end
            return Theme.segmented{
                palette = p, w = inner, h = 36, s = 12, hits = hits,
                selected = sel,
                items = {
                    { label = string.format(_("All (%d)"), counts.all) },
                    { label = string.format(_("Highlights (%d)"), counts.highlight) },
                    { label = string.format(_("Notes (%d)"), counts.note) },
                    { label = string.format(_("Bookmarks (%d)"), counts.bookmark) },
                },
                action_for = function(i)
                    return { kind = "filter", value = FILTER_KEYS[i] }
                end,
            }
        end,
        count_fn = function() return #entries end,
        initial_index_fn = function()
            if sort_mode ~= "book" or #entries == 0 then return 1 end
            local cur = (ui.getCurrentPage and ui:getCurrentPage()) or 1
            local best = 1
            for i, e in ipairs(entries) do
                if e.page_num <= cur then best = i end
            end
            return best
        end,
        empty_text = _("No bookmarks or highlights yet"),
        empty_action_fn = function(_s, hits)
            return Theme.pill{
                palette = p, hits = hits, h = 38, s = 13, pad_x = 14,
                icon = "orbit.bookmark", icon_size = 16,
                label = _("Bookmark current page"),
                action = { kind = "toggle_page_bm" },
            }
        end,
        on_stock = function()
            local ok, err = pcall(stock_fn, bm)
            if not ok then logger.warn("orbitreader: stock bookmarks failed:", err) end
        end,
        measure_row_fn = function(_s, i, inner)
            local probe = buildCardRow(entries[i], inner, nil, true)
            local h = probe:getSize().h
            if probe.free then probe:free() end
            return h
        end,
        build_row_fn = function(_s, i, inner, hits)
            return buildCardRow(entries[i], inner, hits, false)
        end,
        hold_action_fn = function(s, action)
            if action.kind == "jump" and action.anno then
                action_anno = action.anno
                s.custom_body_fn = buildActionPopover
                s:refresh(false, false)
                return true
            end
            return false
        end,
        on_action = function(s, action)
            if action.kind == "filter" then
                filter = action.value
                if plugin and plugin.setSetting then plugin:setSetting("bookmarks_filter", filter) end
                collect()
                s:refresh(true, true)
            elseif action.kind == "toggle_sort" then
                sort_mode = (sort_mode == "recent") and "book" or "recent"
                if plugin and plugin.setSetting then plugin:setSetting("bookmarks_sort", sort_mode) end
                collect()
                s:refresh(true, true)
            elseif action.kind == "toggle_page_bm" then
                if ui.bookmark.onToggleBookmark then
                    pcall(ui.bookmark.onToggleBookmark, ui.bookmark)
                end
                collect()
                s:refresh(true, false)
            elseif action.kind == "jump" then
                s:close()
                jumpToAnno(ui, plugin, action.anno)
            elseif action.kind == "item_menu" then
                action_anno = action.anno
                s.custom_body_fn = buildActionPopover
                s:refresh(false, false)
            elseif action.kind == "popover_back" then
                action_anno = nil
                s.custom_body_fn = nil
                s:refresh(true, false)
            elseif action.kind == "swatch" then
                local idx = resolveLiveIndex(ui, action.anno)
                if idx and action.anno.drawer then
                    action.anno.color = action.color
                    if ui.highlight and ui.highlight.applyHighlightChanges then
                        pcall(ui.highlight.applyHighlightChanges, ui.highlight, action.anno)
                    end
                    s:refresh(false, false)
                end
            elseif action.kind == "style" then
                local idx = resolveLiveIndex(ui, action.anno)
                if idx and action.anno.drawer then
                    action.anno.drawer = nextDrawer(action.anno.drawer)
                    if ui.highlight and ui.highlight.applyHighlightChanges then
                        pcall(ui.highlight.applyHighlightChanges, ui.highlight, action.anno)
                    end
                    s:refresh(false, false)
                end
            elseif action.kind == "edit_note" then
                openNoteEditor(ui, action.anno, function()
                    if s._closed then return end
                    action_anno = nil
                    s.custom_body_fn = nil
                    collect()
                    s:refresh(true, false)
                end)
            elseif action.kind == "delete" then
                deleteAnno(ui, action.anno)
                action_anno = nil
                s.custom_body_fn = nil
                collect()
                s:refresh(true, false)
            end
        end,
        on_close = function(s)
            if open_sheets[ui] == s then open_sheets[ui] = nil end
        end,
    }

    open_sheets[ui] = sheet
    UIManager:show(sheet)
    return sheet
end

-- -------------------------------------------------------------- public API
function OrbitBookmarks.enable(ui, plugin)
    if not (ui and ui.bookmark) or states[ui] then return end
    local ok, ReaderBookmark = pcall(require, "apps/reader/modules/readerbookmark")
    if not ok or type(ReaderBookmark) ~= "table" then return end

    local bm = ui.bookmark
    local st = {
        bm = bm,
        prev = rawget(bm, "onShowBookmark"),
    }
    local function stockShow(this, ...)
        local fn = st.prev or ReaderBookmark.onShowBookmark
        return fn(this, ...)
    end
    st.shadow = function(this, ...)
        if plugin and plugin.active and plugin:getSetting("bookmarks_sheet") then
            local ok2, sheet = pcall(openSheet, ui, this, plugin, stockShow)
            if ok2 and sheet then return true end
            if not ok2 then logger.warn("orbitreader: bookmarks sheet failed, using stock:", sheet) end
        end
        return stockShow(this, ...)
    end
    bm.onShowBookmark = st.shadow
    states[ui] = st
end

function OrbitBookmarks.disable(ui)
    local st = states[ui]
    if not st then return end
    states[ui] = nil
    OrbitBookmarks.close(ui)
    if rawget(st.bm, "onShowBookmark") == st.shadow then
        st.bm.onShowBookmark = st.prev
    end
end

function OrbitBookmarks.isEnabled(ui)
    return states[ui] ~= nil
end

function OrbitBookmarks.close(ui)
    local s = open_sheets[ui]
    if s then
        open_sheets[ui] = nil
        s:close()
    end
end

function OrbitBookmarks.current(ui)
    return open_sheets[ui]
end

return OrbitBookmarks
