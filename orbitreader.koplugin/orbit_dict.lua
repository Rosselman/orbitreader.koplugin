--[[--
orbit_dict: BookOrbit-styled dictionary & Wikipedia popup with in-place
cascade breadcrumb navigation.

Shadows `showDict` strictly at the instance level on BOTH `ui.dictionary`
and `ui.wikipedia` (ReaderWikipedia extends ReaderDictionary as a separate
instance and calls `self:showDict(...)`, ARCHITECTURE.md §8.3). All StarDict,
sdcv, fuzzy, deinflection, and Wikipedia resolution stay untouched.

Key invariants enforced here:
  * self.movable = { alpha = nil } before building ScrollHtmlWidget /
    ScrollTextWidget (both access self.dialog.movable.alpha unguarded)
  * base CSS uses @page { margin: 0; font-family: 'Noto Sans'; } and only
    em / % units (no px / rem)
  * ScrollTextWidget.text_widget.bgcolor is assigned post-init for Soft cards
  * ScrollHtmlWidget:free() is preceded by unscheduleClearHighlightAndRedraw()
    on every dict switch, breadcrumb change, expand toggle, and close
  * page flips mutate scroll_widget in place via build(true) so MuPDF docs
    are never recreated per page turn
  * Wikipedia im.bb / im.hi_bb buffers are freed on pop / close
  * dismissLookupInfo() is always called on showDict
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
local ffiUtil = require("ffi/util")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")

local Theme = require("orbit_theme")

local Screen = Device.screen
local INK = Theme.INK
local px = Theme.px

local OrbitDict = {}

-- Weakly keyed per ReaderUI so documents can be collected cleanly.
local states = setmetatable({}, { __mode = "k" })
local open_popups = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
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

local function loadDictQuickLookup()
    local ok, DQL = pcall(require, "ui/widget/dictquicklookup")
    if ok and type(DQL) == "table" then return DQL end
    return nil
end

local function freeResultImages(results)
    if type(results) ~= "table" then return end
    for _i, r in ipairs(results) do
        if type(r) == "table" and type(r.images) == "table" then
            for _j, im in ipairs(r.images) do
                if type(im) == "table" then
                    if im.bb and im.bb.free then
                        pcall(im.bb.free, im.bb)
                        im.bb = nil
                    end
                    if im.hi_bb and im.hi_bb.free then
                        pcall(im.hi_bb.free, im.hi_bb)
                        im.hi_bb = nil
                    end
                end
            end
        end
    end
end

local function countNewlines(s)
    local n = 0
    for _ in tostring(s or ""):gmatch("\n") do n = n + 1 end
    return n
end

local function extractIpa(def)
    if type(def) ~= "string" then return nil end
    local head = def:sub(1, 140)
    local ipa = head:match("/([^/\n\r]+/[%s,;%.])") or head:match("(/[ˈˌa-zæɑɒɔəɜɛɪʊʌθðŋʃʒː]+/)")
    if ipa then
        ipa = ipa:gsub("[%s,;%.]+$", "")
        if #ipa >= 3 and #ipa <= 48 then return ipa end
    end
    return nil
end

local function shouldCompact(frame, entry, history_len, expanded, overflow)
    if expanded or overflow or history_len > 1 then return false end
    if frame.is_wiki or entry.is_html then return false end
    local def = tostring(entry.definition or "")
    return #def <= 320 and countNewlines(def) <= 5
end

--- Base MuPDF CSS: strictly em / % units (never px / rem) and Noto Sans so
--- IPA glyphs render properly.
function OrbitDict.baseCss(bg_hex, fg_hex)
    return "@page { margin: 0; font-family: 'Noto Sans'; }\n"
        .. "html, body { margin: 0; padding: 0; line-height: 1.35;"
        .. " background-color: " .. (bg_hex or "#FFFFFF") .. ";"
        .. " color: " .. (fg_hex or "#000000") .. "; }\n"
        .. "p { margin: 0 0 0.45em 0; }\n"
        .. "blockquote, dd { margin: 0 1em; }\n"
        .. "ol, ul, menu { margin: 0; padding: 0 1.6em; }\n"
        .. "a { color: inherit; text-decoration: underline; }\n"
end

local function getScrollAndPage(sw, is_html)
    if not sw then return 1, 1 end
    if is_html and sw.htmlbox_widget then
        local hb = sw.htmlbox_widget
        return math.max(1, hb.page_number or 1), math.max(1, hb.page_count or 1)
    elseif not is_html and sw.text_widget then
        local tb = sw.text_widget
        local vis = tb.getVisLineCount and math.max(1, tb:getVisLineCount()) or 1
        local total = tb.getAllLineCount and math.max(1, tb:getAllLineCount()) or 1
        local pages = math.max(1, math.ceil(total / vis))
        local page = 1 + math.floor(((tb.virtual_line_num or 1) - 1) / vis)
        return math.max(1, math.min(pages, page)), pages
    end
    return 1, 1
end

local function boxUnion(boxes)
    if type(boxes) ~= "table" or #boxes == 0 then return nil end
    local min_x, min_y, max_x, max_y
    for _i, b in ipairs(boxes) do
        if type(b) == "table" and b.x and b.y and b.w and b.h then
            if not min_x then
                min_x, min_y, max_x, max_y = b.x, b.y, b.x + b.w, b.y + b.h
            else
                if b.x < min_x then min_x = b.x end
                if b.y < min_y then min_y = b.y end
                if b.x + b.w > max_x then max_x = b.x + b.w end
                if b.y + b.h > max_y then max_y = b.y + b.h end
            end
        end
    end
    if not min_x then return nil end
    return Geom:new{ x = min_x, y = min_y, w = max_x - min_x, h = max_y - min_y }
end

-- ------------------------------------------------------------------- popup
local DictPopup = InputContainer:extend{
    name = "orbitreader_dict_popup",
    covers_fullscreen = false,
    ui = nil,
    plugin = nil,
    history = nil,
    expanded = false,
    overflow = false,
    overflow_page = 1,
    dict_page_start = 1,
    save_highlight = false,
    _btn_overrides = nil,
}

function DictPopup:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    -- Mandatory for ScrollHtmlWidget / ScrollTextWidget unguarded .dialog.movable.alpha access.
    self.movable = { alpha = nil }
    self.palette = (self.plugin and self.plugin.palette and self.plugin:palette()) or Theme.palette()
    self.history = self.history or {}
    self._btn_overrides = {}

    -- Provide DictQuickLookup-compatible button_table:getButtonById(id) shim
    -- so plugins such as Vocabulary Builder can update/disable their button.
    local popup = self
    self.button_table = {
        getButtonById = function(_bt, id)
            local ov = popup._btn_overrides[id]
            if not ov then
                ov = {}
                popup._btn_overrides[id] = ov
            end
            return {
                id = id,
                setText = function(_, t) ov.text = t end,
                disable = function() ov.enabled = false end,
                enable = function() ov.enabled = true end,
                enableDisable = function(_, b) ov.enabled = (b ~= false) end,
                refresh = function()
                    if not popup.closed then popup:refresh(true) end
                end,
            }
        end,
    }

    local DQL = loadDictQuickLookup()
    if DQL and type(DQL.window_list) == "table" then
        self.window_list = DQL.window_list
        table.insert(DQL.window_list, self)
    end

    if Device:isTouchDevice() then
        local function range() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end
        local hold_pan_rate = (G_defaults and G_defaults.readSetting and G_defaults:readSetting("hold_pan_rate")) or 5
        self.ges_events = {
            OrbitDictTap = { GestureRange:new{ ges = "tap", range = range } },
            OrbitDictDoubleTap = { GestureRange:new{ ges = "double_tap", range = range } },
            OrbitDictSwipe = { GestureRange:new{ ges = "swipe", range = range } },
            OrbitDictPan = { GestureRange:new{ ges = "pan", range = range } },
            OrbitDictPanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
            HoldStartText = { GestureRange:new{ ges = "hold", range = range } },
            HoldPanText = { GestureRange:new{ ges = "hold_pan", range = range, rate = hold_pan_rate } },
            HoldReleaseText = {
                GestureRange:new{ ges = "hold_release", range = range },
                args = function(selected_text, hold_duration, pos0, pos1)
                    self:onCascadeLookup(selected_text, hold_duration, pos0, pos1)
                end,
            },
        }
    end
    if Device:hasKeys() then
        self.key_events = { CloseKey = { { Device.input.group.Back } } }
    end

    self:syncFields()
    self:build(false)
end

function DictPopup:activeFrame()
    return self.history[#self.history]
end

function DictPopup:activeEntry()
    local f = self:activeFrame()
    if not (f and f.results) then return nil end
    local idx = Theme.clamp(f.dict_index or 1, 1, math.max(1, #f.results))
    f.dict_index = idx
    return f.results[idx]
end

function DictPopup:isDocless()
    return not (self.ui and self.ui.document)
end

function DictPopup:syncFields()
    local f = self:activeFrame()
    local e = self:activeEntry()
    local root = self.history[1]
    self.word = f and f.word or ""
    self.lookupword = (e and e.word) or self.word
    self.displayword = self.lookupword
    self.definition = e and e.definition or ""
    self.dictionary = e and e.dict or ""
    self.results = f and f.results or {}
    self.dict_index = f and f.dict_index or 1
    self.is_wiki = f and f.is_wiki == true or false
    self.is_wiki_fullpage = e and e.is_wiki_fullpage == true or false
    self.is_html = e and e.is_html == true or false
    self.lang = e and e.lang or nil
    local ifo = e and e.ifo_lang
    self.lang_in = ifo and ifo.lang_in or nil
    self.lang_out = ifo and ifo.lang_out or nil
    self.images = e and e.images or nil
    self.selected_link = f and f.link or nil
    self.word_boxes = f and f.boxes or nil
    self.highlight = root and root.root_highlight or nil
    self.dict_close_callback = root and root.dict_close_callback or nil
end

function DictPopup:getInitialVisibleArea()
    return self.card_rect
end

function DictPopup:freeScrollWidget()
    local sw = self.scroll_widget
    self.scroll_widget = nil
    if not sw then return end
    if sw.htmlbox_widget and sw.htmlbox_widget.unscheduleClearHighlightAndRedraw then
        pcall(sw.htmlbox_widget.unscheduleClearHighlightAndRedraw, sw.htmlbox_widget)
    end
    if sw.text_widget and sw.text_widget.unscheduleClearHighlightAndRedraw then
        pcall(sw.text_widget.unscheduleClearHighlightAndRedraw, sw.text_widget)
    end
    if sw.unscheduleClearHighlightAndRedraw then
        pcall(sw.unscheduleClearHighlightAndRedraw, sw)
    end
    if sw.free then
        pcall(sw.free, sw)
    end
end

function DictPopup:clearDictionaryHighlight()
    local sw = self.scroll_widget
    if not sw then return end
    if sw.htmlbox_widget and sw.htmlbox_widget.scheduleClearHighlightAndRedraw then
        pcall(sw.htmlbox_widget.scheduleClearHighlightAndRedraw, sw.htmlbox_widget)
    elseif sw.text_widget and sw.text_widget.scheduleClearHighlightAndRedraw then
        pcall(sw.text_widget.scheduleClearHighlightAndRedraw, sw.text_widget)
    end
end

function DictPopup:freeCard()
    -- Do NOT free the active scroll_widget when freeing only the outer chrome.
    if self.card and self.card.free then
        if self.scroll_widget then
            -- Detach temporarily so WidgetContainer:free won't double-free scroll_widget.
            self.card = nil
            return
        end
        pcall(self.card.free, self.card)
    end
    self.card = nil
end

function DictPopup:createScrollWidget(frame, entry, body_w, body_h)
    local p = self.palette
    if entry.is_html then
        local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
        local bg_hex = p.style == "soft" and "#EEEEEE" or "#FFFFFF"
        local css = OrbitDict.baseCss(bg_hex, "#000000")
        if type(entry.css) == "string" and entry.css ~= "" then
            css = css .. "\n/* dict-css */\n" .. entry.css
        end
        local sw = ScrollHtmlWidget:new{
            html_body = tostring(entry.definition or ""),
            css = css,
            html_resource_directory = entry.dictionary_resource_directory,
            default_font_size = Screen:scaleBySize(18),
            width = body_w,
            height = body_h,
            scroll_bar_width = px(4),
            text_scroll_span = px(6),
            dialog = self,
            highlight_text_selection = true,
            html_link_tapped_callback = function(link)
                local mod = frame.mod_self
                if mod and mod.onHtmlDictionaryLinkTapped then
                    mod:onHtmlDictionaryLinkTapped(entry.dict, link)
                end
            end,
        }
        if sw.setTapScrollEnabled then sw:setTapScrollEnabled(false) end
        return sw
    end

    local ScrollTextWidget = require("ui/widget/scrolltextwidget")
    local sw = ScrollTextWidget:new{
        text = tostring(entry.definition or ""),
        face = Theme.face(15, "sans"),
        fgcolor = p.fg,
        width = body_w,
        height = body_h,
        scroll_bar_width = px(4),
        text_scroll_span = px(6),
        dialog = self,
        images = entry.images,
        image_alt_face = Theme.face(12, "sans"),
        lang = entry.lang or self.lang_out,
        para_direction_rtl = entry.rtl_lang,
        highlight_text_selection = true,
    }
    -- Stock ScrollTextWidget drops bgcolor; apply card background post-init.
    if sw.text_widget then
        sw.text_widget.bgcolor = p.card_bg
    end
    if sw.setTapScrollEnabled then sw:setTapScrollEnabled(false) end
    return sw
end

-- -------------------------------------------------------------- plugin btns
function DictPopup:collectPluginButtons(exclude_id)
    local dict = self.ui and self.ui.dictionary
    local reg = dict and dict._dict_buttons
    if type(reg) ~= "table" then return {} end
    local list = {}
    for id, spec in ffiUtil.orderedPairs(reg) do
        if id ~= exclude_id and type(spec) == "table" then
            local show = true
            if spec.show_func then
                local oks, s = pcall(spec.show_func, self)
                show = oks and s ~= false
            end
            if show then
                local ov = self._btn_overrides[id]
                local enabled = spec.enabled ~= false
                if spec.enable_func then
                    local oke, e = pcall(spec.enable_func, self)
                    enabled = oke and e ~= false
                end
                if ov and ov.enabled ~= nil then enabled = ov.enabled end
                local label = ov and ov.text or spec.text
                if not label and spec.text_func then
                    local okt, t = pcall(spec.text_func, self)
                    if okt then label = t end
                end
                table.insert(list, {
                    id = id,
                    label = tostring(label or spec.menu_text or id),
                    enabled = enabled,
                    callback = spec.callback,
                })
            end
        end
    end
    return list
end

function DictPopup:vocabSpec()
    local dict = self.ui and self.ui.dictionary
    local spec = dict and dict._dict_buttons and dict._dict_buttons.vocabulary
    if type(spec) ~= "table" then return nil end
    if spec.show_func then
        local oks, s = pcall(spec.show_func, self)
        if not (oks and s ~= false) then return nil end
    end
    local ov = self._btn_overrides.vocabulary
    local enabled = spec.enabled ~= false
    if spec.enable_func then
        local oke, e = pcall(spec.enable_func, self)
        enabled = oke and e ~= false
    end
    if ov and ov.enabled ~= nil then enabled = ov.enabled end
    local label = ov and ov.text or _("Vocab")
    return { spec = spec, enabled = enabled, label = label }
end

-- ------------------------------------------------------------------- build
function DictPopup:buildBreadcrumbs(inner)
    if #self.history <= 1 then return nil end
    local p, hits = self.palette, self.hits
    local chips = {}
    local start_i = math.max(1, #self.history - 3)
    if start_i > 1 then
        table.insert(chips, Theme.text("… › ", { s = 11, col = p.muted }))
    end
    for i = start_i, #self.history do
        if i > start_i then
            table.insert(chips, Theme.text(" › ", { s = 11, col = p.muted }))
        end
        local f = self.history[i]
        local is_cur = (i == #self.history)
        local lbl = tostring(f.word or "")
        if #lbl > 16 then lbl = lbl:sub(1, 15) .. "…" end
        local chip = Theme.pill{
            palette = p, hits = hits, h = 24, s = 11, pad_x = 9,
            label = lbl,
            active = is_cur,
            kind = "soft",
            action = (not is_cur) and { kind = "crumb", i = i } or nil,
        }
        table.insert(chips, chip)
    end
    return hgroup(chips, "center")
end

function DictPopup:buildHeader(frame, entry, inner, gap, compact)
    local p, hits = self.palette, self.hits
    local rows = {}
    local crumbs = self:buildBreadcrumbs(inner)
    if crumbs then
        table.insert(rows, crumbs)
        table.insert(rows, VerticalSpan:new{ width = px(6) })
    end

    local close = Theme.pill{
        palette = p, hits = hits, h = 34, w = px(34), kind = "ghost",
        icon = "orbit.close", icon_size = 18, action = { kind = "close" },
    }
    local right_items = {}
    local right_w = close:getSize().w
    if compact then
        local exp = Theme.pill{
            palette = p, hits = hits, h = 32, s = 11, pad_x = 10,
            icon = "orbit.expand", icon_size = 14, label = _("Expand"),
            action = { kind = "expand" },
        }
        right_w = right_w + gap + exp:getSize().w
        table.insert(right_items, exp)
        table.insert(right_items, HorizontalSpan:new{ width = gap })
    end
    table.insert(right_items, close)
    local right = hgroup(right_items, "center")

    local head_w = math.max(px(40), inner - right_w - gap)
    local title_text = tostring((entry and entry.word) or frame.word or "")
    local title_parts = { Theme.text(title_text, { s = compact and 16 or 18, b = true, col = p.fg, max_w = head_w }) }
    local sub_bits = {}
    if frame.word and frame.word ~= "" and frame.word ~= title_text then
        table.insert(sub_bits, frame.word)
    end
    local ipa = (not entry.is_html) and extractIpa(entry.definition) or nil
    if ipa then table.insert(sub_bits, ipa) end
    if #sub_bits > 0 then
        table.insert(title_parts, Theme.text(table.concat(sub_bits, "  ·  "),
            { s = 12, col = p.muted, max_w = head_w }))
    end
    local title_col = vgroup(title_parts, "left")
    local spacer = math.max(gap, inner - title_col:getSize().w - right_w)
    table.insert(rows, hgroup({ title_col, HorizontalSpan:new{ width = spacer }, right }, "center"))

    -- Dictionary switcher pill chips (when > 1 hit, or show source chip in sheet mode).
    local n_res = frame.results and #frame.results or 0
    if n_res > 1 or (not compact and entry.dict and entry.dict ~= "") then
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        local max_chips = 3
        local dchips = {}
        local d_start = Theme.clamp(self.dict_page_start or 1, 1, math.max(1, n_res))
        if frame.dict_index < d_start then d_start = frame.dict_index end
        if frame.dict_index >= d_start + max_chips then d_start = frame.dict_index - max_chips + 1 end
        self.dict_page_start = d_start
        local d_end = math.min(n_res, d_start + max_chips - 1)
        for i = d_start, d_end do
            if #dchips > 0 then table.insert(dchips, HorizontalSpan:new{ width = px(6) }) end
            local r = frame.results[i]
            local label = tostring(r.dict or ("#" .. i))
            if #label > 16 then label = label:sub(1, 15) .. "…" end
            table.insert(dchips, Theme.pill{
                palette = p, hits = hits, h = 28, s = 11, pad_x = 10,
                label = label,
                active = (i == frame.dict_index),
                action = n_res > 1 and { kind = "dict", i = i } or nil,
            })
        end
        if n_res > max_chips then
            table.insert(dchips, HorizontalSpan:new{ width = px(6) })
            table.insert(dchips, Theme.pill{
                palette = p, hits = hits, h = 28, s = 11, pad_x = 10,
                label = string.format("%d/%d ›", frame.dict_index, n_res),
                action = { kind = "dict_next" },
            })
        end
        table.insert(rows, hgroup(dchips, "center"))
    end
    return vgroup(rows, "left")
end

function DictPopup:buildFooter(frame, entry, inner, gap)
    local p, hits = self.palette, self.hits
    local root = self.history[1]
    local can_hl = (root and root.root_highlight ~= nil and not self:isDocless()) == true
    local buttons = {
        { kind = "highlight", icon = "orbit.book", label = _("Highlight"), enabled = can_hl },
        { kind = "note", icon = "orbit.note", label = _("Note"), enabled = can_hl },
    }
    local vocab = self:vocabSpec()
    if vocab then
        table.insert(buttons, {
            kind = "vocab", icon = "orbit.vocab", label = vocab.label,
            enabled = vocab.enabled, callback = vocab.spec.callback,
        })
    end
    local wiki_label = (frame.is_wiki and not entry.is_wiki_fullpage) and _("Full article") or _("Wikipedia")
    table.insert(buttons, { kind = "wiki", icon = "orbit.globe", label = wiki_label, enabled = self.ui.wikipedia ~= nil })
    table.insert(buttons, { kind = "overflow", icon = "orbit.more", label = nil, fixed = px(40), enabled = true })

    local more_w = px(40)
    local n_flex = #buttons - 1
    local btn_gap = px(6)
    local cell_w = math.floor((inner - more_w - btn_gap * (#buttons - 1)) / math.max(1, n_flex))
    local show_labels = cell_w >= px(82)
    local items = {}
    for i, b in ipairs(buttons) do
        if i > 1 then table.insert(items, HorizontalSpan:new{ width = btn_gap }) end
        table.insert(items, Theme.pill{
            palette = p, hits = hits, h = 38, w = b.fixed or cell_w, s = 12, pad_x = 6,
            icon = b.icon, icon_size = 16,
            label = (show_labels and b.label) or nil,
            enabled = b.enabled,
            action = { kind = b.kind, callback = b.callback },
        })
    end
    return hgroup(items, "center")
end

function DictPopup:buildOverflow(frame, entry, inner, gap)
    local p, hits = self.palette, self.hits
    local all = self:collectPluginButtons("vocabulary")
    local root = self.history[1]
    if root and root.root_highlight then
        table.insert(all, { id = "_search", label = _("Search in book"), enabled = self.ui.search ~= nil, kind = "search" })
    end
    table.insert(all, { id = "_copy", label = _("Copy definition"), enabled = true, kind = "copy" })
    table.insert(all, { id = "_stock", label = _("Stock…"), enabled = true, kind = "stock" })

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
        icon = "orbit.close", icon_size = 18, action = { kind = "close" },
    }
    local title = Theme.text(_("More"), { s = 14, b = true, col = p.fg })
    local sp = math.max(gap, inner - back:getSize().w - title:getSize().w - close:getSize().w)
    local ls = math.floor(sp / 2)
    table.insert(rows, hgroup({
        back, HorizontalSpan:new{ width = ls }, title,
        HorizontalSpan:new{ width = sp - ls }, close,
    }, "center"))
    table.insert(rows, VerticalSpan:new{ width = px(10) })

    local col_w = math.floor((inner - gap) / 2)
    local i = start_i
    while i <= end_i do
        if i > start_i then table.insert(rows, VerticalSpan:new{ width = px(8) }) end
        local pair = {}
        for c = 0, 1 do
            local it = all[i + c]
            if it then
                if c == 1 then table.insert(pair, HorizontalSpan:new{ width = gap }) end
                local action = it.kind and { kind = it.kind }
                    or { kind = "plugin_btn", id = it.id, callback = it.callback }
                table.insert(pair, Theme.pill{
                    palette = p, hits = hits, h = 38, w = col_w, s = 13, pad_x = 10,
                    label = it.label, enabled = it.enabled, action = action,
                })
            end
        end
        table.insert(rows, hgroup(pair, "center"))
        i = i + 2
    end
    return vgroup(rows, "left")
end

function DictPopup:build(keep_scroll)
    if not keep_scroll then self:freeScrollWidget() end
    self:freeCard()
    self.hits = {}
    self:syncFields()

    local p = self.palette
    local frame = self:activeFrame()
    local entry = self:activeEntry()
    local sw, sh = self.dimen.w, self.dimen.h
    local m = Theme.margin()
    local gap = px(8)
    local pad, pad_v = p.pad, px(12)
    local border = p.card_border
    local wide = Theme.metrics().LW >= 700

    local compact = shouldCompact(frame, entry, #self.history, self.expanded, self.overflow)
    self.is_compact = compact

    local card_w, sx, bottom_gap
    if compact then
        card_w = math.min(sw - 2 * m, px(500))
        sx = math.floor((sw - card_w) / 2)
        bottom_gap = m
    elseif wide then
        card_w = math.min(px(540), sw - 2 * m)
        sx = math.floor((sw - card_w) / 2)
        bottom_gap = px(24)
    else
        card_w, sx, bottom_gap = sw, 0, 0
    end
    local inner = card_w - 2 * (pad + border)

    local content
    if self.overflow then
        content = self:buildOverflow(frame, entry, inner, gap)
        self.body_rect = nil
    else
        local header = self:buildHeader(frame, entry, inner, gap, compact)
        local footer = self:buildFooter(frame, entry, inner, gap)
        local fixed_h = header:getSize().h + footer:getSize().h + px(16) + 2 * (pad_v + border) + Theme.hair() * 2 + px(8)
        local body_h
        if compact then
            body_h = Theme.clamp(px(140), px(90), math.floor(sh * 0.28))
        else
            local sheet_max = math.floor(sh * 0.62)
            body_h = math.max(px(120), sheet_max - fixed_h - px(40))
        end
        if not self.scroll_widget then
            self.scroll_widget = self:createScrollWidget(frame, entry, inner, body_h)
        end
        local cur_pg, pg_count = getScrollAndPage(self.scroll_widget, entry.is_html)
        local rows = {
            header,
            VerticalSpan:new{ width = px(8) },
            Theme.divider(inner, p.divider),
            VerticalSpan:new{ width = px(8) },
            self.scroll_widget,
        }
        local pager_h = 0
        if pg_count > 1 then
            local prev = Theme.pill{
                palette = p, hits = self.hits, h = 32, w = px(40),
                icon = "orbit.chevron-left", icon_size = 16,
                enabled = cur_pg > 1,
                action = { kind = "page", d = -1 },
            }
            local nxt = Theme.pill{
                palette = p, hits = self.hits, h = 32, w = px(40),
                icon = "orbit.chevron-right", icon_size = 16,
                enabled = cur_pg < pg_count,
                action = { kind = "page", d = 1 },
            }
            local pl = Theme.text(string.format("%d / %d", cur_pg, pg_count), { s = 12, b = true, col = p.muted })
            local pw = prev:getSize().w + pl:getSize().w + nxt:getSize().w + px(24)
            local pager = hgroup({
                prev, HorizontalSpan:new{ width = px(12) }, pl,
                HorizontalSpan:new{ width = px(12) }, nxt,
            }, "center")
            table.insert(rows, VerticalSpan:new{ width = px(6) })
            table.insert(rows, hgroup({
                HorizontalSpan:new{ width = math.max(0, math.floor((inner - pw) / 2)) },
                pager,
            }, "center"))
            pager_h = px(38)
        end
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        table.insert(rows, Theme.divider(inner, p.divider))
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        table.insert(rows, footer)
        content = vgroup(rows, "left")

        local body_y_off = pad_v + border + header:getSize().h + px(16) + Theme.hair()
        self.body_h = body_h
        self.body_y_off = body_y_off
        self.pager_h = pager_h
    end

    self.card = Theme.RoundedBox:new{
        width = card_w,
        radius = p.sheet_radius,
        bg = p.card_bg,
        border = border,
        border_col = p.card_border_col,
        padding_h = pad,
        padding_v = pad_v,
        align = "left",
        valign = "top",
        top_only = (not compact and not wide),
        content,
    }
    local ch = self.card:getSize().h
    local cy
    if compact then
        local anchor = boxUnion(frame.boxes)
        local vgap = px(12)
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
                cy = sh - bottom_gap - ch
            end
        else
            cy = sh - bottom_gap - ch
        end
        cy = Theme.clamp(cy, m, math.max(m, sh - m - ch))
    else
        cy = sh - bottom_gap - ch
    end
    self.card_rect = Geom:new{ x = sx, y = cy, w = card_w, h = ch }
    if not self.overflow and self.body_h then
        self.body_rect = Geom:new{ x = sx + pad + border, y = cy + self.body_y_off, w = inner, h = self.body_h }
    end
end

-- ------------------------------------------------------------------ paint
function DictPopup:getSize()
    return self.dimen
end

function DictPopup:paintTo(bb, x, y)
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

function DictPopup:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.card_rect, Theme.dither()
    end)
    return true
end

function DictPopup:refresh(keep_scroll)
    if self.closed then return end
    local old = self.card_rect
    local ok, err = pcall(self.build, self, keep_scroll)
    if not ok then
        logger.warn("orbitreader: dict rebuild failed:", err)
        self:onClose()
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

-- -------------------------------------------------------- cascade & close
function DictPopup:pushFrame(frame)
    self:freeScrollWidget()
    self._btn_overrides = {}
    self.overflow = false
    self.overflow_page = 1
    self.dict_page_start = 1
    table.insert(self.history, frame)
    self:refresh(false)
end

function DictPopup:popTo(target_len)
    if target_len >= #self.history then return end
    self:freeScrollWidget()
    while #self.history > target_len do
        local popped = table.remove(self.history)
        if popped then
            freeResultImages(popped.results)
            if type(popped.dict_close_callback) == "function" then
                pcall(popped.dict_close_callback)
            end
        end
    end
    self._btn_overrides = {}
    self.overflow = false
    self.dict_page_start = 1
    self:refresh(false)
end

function DictPopup:onCascadeLookup(selected_text, hold_duration, pos0, pos1)
    if not selected_text or selected_text == "" then return false end
    local ui = self.ui
    local new_cb = function() self:clearDictionaryHighlight() end
    local switch = false
    if hold_duration and hold_duration >= 3 then switch = true end
    local use_wiki = self.is_wiki
    if switch then use_wiki = not use_wiki end
    if use_wiki then
        ui:handleEvent(Event:new("LookupWikipedia", selected_text, false, nil, false, self.lang, new_cb))
    else
        ui:handleEvent(Event:new("LookupWord", selected_text, nil, nil, nil, nil, new_cb))
    end
    return true
end

function DictPopup:onClose(no_clear)
    if self.closed then return true end
    self.closed = true
    local region = self.card_rect
    local root = self.history[1]
    local hl = root and root.root_highlight
    self:freeScrollWidget()
    UIManager:close(self)
    Theme.dirtyUnder(self.ui, region)

    if self.save_highlight and hl then
        pcall(hl.saveHighlight, hl)
        if hl.clear then pcall(hl.clear, hl) end
    elseif hl and not no_clear then
        local clear_id = hl.getClearId and hl:getClearId()
        local delay = (G_defaults and G_defaults.readSetting and G_defaults:readSetting("DELAY_CLEAR_HIGHLIGHT_S")) or 0.5
        UIManager:scheduleIn(delay, function()
            if hl.clear then pcall(hl.clear, hl, clear_id) end
        end)
    end
    -- Unwind every frame's callbacks from top to bottom.
    for i = #self.history, 1, -1 do
        local f = self.history[i]
        if f and type(f.dict_close_callback) == "function" then
            pcall(f.dict_close_callback)
        end
    end
    return true
end

function DictPopup:onHoldClose(no_clear)
    local DQL = loadDictQuickLookup()
    if DQL and type(DQL.window_list) == "table" then
        for i = #DQL.window_list, 1, -1 do
            local w = DQL.window_list[i]
            if w and w.onClose then w:onClose(no_clear) end
        end
    else
        self:onClose(no_clear)
    end
    return true
end

function DictPopup:onCloseWidget()
    self.closed = true
    if open_popups[self.ui] == self then open_popups[self.ui] = nil end
    self:freeScrollWidget()
    for _i, f in ipairs(self.history or {}) do
        freeResultImages(f.results)
    end
    self:freeCard()
    if self.window_list then
        for i = #self.window_list, 1, -1 do
            if self.window_list[i] == self then
                table.remove(self.window_list, i)
            end
        end
    end
end

-- ---------------------------------------------------------------- actions
function DictPopup:flipPage(delta)
    local sw = self.scroll_widget
    if not sw then return end
    local entry = self:activeEntry()
    local cur, total = getScrollAndPage(sw, entry and entry.is_html)
    if total <= 1 then return end
    if (delta < 0 and cur <= 1) or (delta > 0 and cur >= total) then return end
    sw:scrollText(delta)
    self:refresh(true)
end

function DictPopup:onAction(action)
    local kind = action.kind
    local frame = self:activeFrame()
    local entry = self:activeEntry()
    local root = self.history[1]
    local hl = root and root.root_highlight

    if kind == "close" then
        self:onClose()
    elseif kind == "expand" then
        self.expanded = true
        self:refresh(false)
    elseif kind == "crumb" then
        self:popTo(action.i)
    elseif kind == "dict" then
        if action.i ~= frame.dict_index then
            frame.dict_index = action.i
            self._btn_overrides = {}
            self:refresh(false)
        end
    elseif kind == "dict_next" then
        frame.dict_index = (frame.dict_index % #frame.results) + 1
        self._btn_overrides = {}
        self:refresh(false)
    elseif kind == "page" then
        self:flipPage(action.d)
    elseif kind == "highlight" then
        if hl then
            self.save_highlight = true
            self:onClose(true)
        end
    elseif kind == "note" then
        if hl then
            local idx = hl.saveHighlight and hl:saveHighlight(true)
            if hl.clear then pcall(hl.clear, hl) end
            self:onClose(true)
            if idx and hl.editNote then hl:editNote(idx, true) end
        end
    elseif kind == "vocab" or kind == "plugin_btn" then
        if type(action.callback) == "function" then
            local ok, err = pcall(action.callback, self)
            if not ok then logger.warn("orbitreader: dict button failed:", err) end
        end
        if not self.closed then self:refresh(true) end
    elseif kind == "wiki" then
        local target = (entry and entry.word) or frame.word
        local full = (frame.is_wiki and not (entry and entry.is_wiki_fullpage)) == true
        local new_cb = function() self:clearDictionaryHighlight() end
        self.ui:handleEvent(Event:new("LookupWikipedia", target, false, nil, full, self.lang, new_cb))
    elseif kind == "overflow" then
        self.overflow = true
        self.overflow_page = 1
        self:refresh(true)
    elseif kind == "overflow_back" then
        self.overflow = false
        self:refresh(true)
    elseif kind == "search" then
        self:onClose(true)
        if hl and hl.onHighlightSearch then
            pcall(hl.onHighlightSearch, hl)
        elseif self.ui.search and self.ui.search.searchText then
            pcall(self.ui.search.searchText, self.ui.search, self.word)
        end
    elseif kind == "copy" then
        if Device.hasClipboard and Device:hasClipboard() and Device.input and Device.input.setClipboardText then
            pcall(Device.input.setClipboardText, tostring(self.definition or ""))
        end
        self.overflow = false
        self:refresh(true)
    elseif kind == "stock" then
        local saved = {
            mod_self = frame.mod_self,
            word = frame.word,
            results = frame.results,
            boxes = frame.boxes,
            link = frame.link,
            cb = frame.dict_close_callback,
        }
        -- Transfer results ownership (avoid freeing Wikipedia images needed by stock popup).
        frame.results = nil
        frame.dict_close_callback = nil
        self:onClose(true)
        OrbitDict.openStock(self.ui, saved.mod_self, saved.word, saved.results, saved.boxes, saved.link, saved.cb)
    end
end

-- --------------------------------------------------------------- gestures
function DictPopup:onOrbitDictTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:onClose()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then
        self:onAction(hit.action)
        return true
    end
    -- Forward HTML <a href> link taps inside the body box.
    if not self.overflow and inside(self.body_rect, pos) and self.scroll_widget then
        local hb = self.scroll_widget.htmlbox_widget
        if hb and hb.onTapText then hb:onTapText(nil, ges) end
    end
    return true
end

function DictPopup:onOrbitDictSwipe(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:onClose()
        return true
    end
    local d = ges.direction
    if not self.overflow and inside(self.body_rect, pos) then
        if d == "west" or d == "north" then self:flipPage(1)
        elseif d == "east" or d == "south" then self:flipPage(-1) end
    elseif d == "south" then
        self:onClose()
    end
    return true
end

function DictPopup:onHoldStartText(_args, ges)
    local sw = self.scroll_widget
    local inner = sw and (sw.htmlbox_widget or sw.text_widget)
    if inner and inner.onHoldStartText then return inner:onHoldStartText(_args, ges) end
    return true
end

function DictPopup:onHoldPanText(_args, ges)
    local sw = self.scroll_widget
    local inner = sw and (sw.htmlbox_widget or sw.text_widget)
    if inner and inner.onHoldPanText then return inner:onHoldPanText(_args, ges) end
    return true
end

function DictPopup:onHoldReleaseText(callback, ges)
    local sw = self.scroll_widget
    local inner = sw and (sw.htmlbox_widget or sw.text_widget)
    if inner and inner.onHoldReleaseText then return inner:onHoldReleaseText(callback, ges) end
    return true
end

function DictPopup:onOrbitDictDoubleTap() return true end
function DictPopup:onOrbitDictPan() return true end
function DictPopup:onOrbitDictPanRelease() return true end

function DictPopup:onCloseKey()
    if self.overflow then
        self.overflow = false
        self:refresh(true)
        return true
    end
    if #self.history > 1 then
        self:popTo(#self.history - 1)
        return true
    end
    return self:onClose()
end
-- Alias InputContainer's Back key event handler name.
DictPopup.onCloseBack = DictPopup.onCloseKey

-- ------------------------------------------------------- public hook API
function OrbitDict.show(ui, plugin, mod_self, word, results, boxes, link, dict_close_callback)
    if not (results and results[1]) then
        if mod_self.dismissLookupInfo then pcall(mod_self.dismissLookupInfo, mod_self) end
        return true
    end

    local frame = {
        mod_self = mod_self,
        word = tostring(word or ""),
        results = results,
        dict_index = 1,
        is_wiki = mod_self.is_wiki == true,
        boxes = boxes,
        link = link,
        dict_close_callback = dict_close_callback,
        root_highlight = (not mod_self.is_wiki) and mod_self.highlight or nil,
    }

    local existing = open_popups[ui]
    local popup
    if existing and not existing.closed then
        popup = existing
        mod_self.dict_window = popup
        popup:pushFrame(frame)
        if mod_self.dismissLookupInfo then pcall(mod_self.dismissLookupInfo, mod_self) end
    else
        popup = DictPopup:new{
            ui = ui,
            plugin = plugin,
            history = { frame },
        }
        open_popups[ui] = popup
        mod_self.dict_window = popup
        if mod_self.lookup_progress_msg and mod_self.lookup_progress_msg.getVisibleArea then
            local ok, msg_dimen = pcall(mod_self.lookup_progress_msg.getVisibleArea, mod_self.lookup_progress_msg)
            if ok and msg_dimen and popup.card_rect and popup.card_rect.contains
                    and popup.card_rect:contains(msg_dimen) then
                mod_self.lookup_progress_msg.no_refresh_on_close = true
            end
        end
        if mod_self.dismissLookupInfo then pcall(mod_self.dismissLookupInfo, mod_self) end
        UIManager:show(popup)
    end

    if not results.lookup_cancelled and mod_self._lookup_start_time then
        local ok_t, time = pcall(require, "ui/time")
        local delay = mod_self.quick_dismiss_before_delay or 3
        if ok_t and time and time.now and (time.now() - mod_self._lookup_start_time) > delay then
            if Device.input and Device.input.inhibitInputUntil then
                pcall(Device.input.inhibitInputUntil, Device.input, true)
            end
        end
    end
    return true
end

function OrbitDict.openStock(ui, mod_self, word, results, boxes, link, dict_close_callback)
    local st = ui and states[ui]
    if not (st and mod_self) then return end
    local rec_st = (mod_self == ui.wikipedia) and st.wiki or st.dict
    local ok, RD = pcall(require, "apps/reader/modules/readerdictionary")
    local fn = (rec_st and rec_st.prev) or (ok and RD and RD.showDict)
    if fn then fn(mod_self, word, results, boxes, link, dict_close_callback) end
end

function OrbitDict.current(ui)
    return ui and open_popups[ui] or nil
end

function OrbitDict.isEnabled(ui)
    return ui ~= nil and states[ui] ~= nil
end

function OrbitDict.close(ui)
    local popup = ui and open_popups[ui]
    if popup and not popup.closed then popup:onClose(true) end
end

local function wrapInstance(ui, st, key, mod)
    if not mod then return end
    local ok, RD = pcall(require, "apps/reader/modules/readerdictionary")
    if not ok or type(RD) ~= "table" then return end
    local prev = rawget(mod, "showDict")
    local function stock(this, ...)
        local fn = prev or RD.showDict
        if fn then return fn(this, ...) end
    end
    local shadow = function(this, word, results, boxes, link, dict_close_callback)
        local active = states[ui]
        if active and active.plugin and active.plugin.active
                and active.plugin:getSetting("dict_sheet") then
            local ok2, err = pcall(OrbitDict.show, ui, active.plugin, this, word, results, boxes, link, dict_close_callback)
            if ok2 then return true end
            logger.warn("orbitreader: dict sheet failed, using stock:", err)
        end
        return stock(this, word, results, boxes, link, dict_close_callback)
    end
    st[key] = { mod = mod, prev = prev, shadow = shadow }
    mod.showDict = shadow
end

function OrbitDict.enable(ui, plugin)
    if not (ui and (ui.dictionary or ui.wikipedia)) then return false end
    local st = states[ui]
    if st then
        st.plugin = plugin or st.plugin
        return true
    end
    st = { plugin = plugin }
    states[ui] = st
    wrapInstance(ui, st, "dict", ui.dictionary)
    wrapInstance(ui, st, "wiki", ui.wikipedia)
    return true
end

function OrbitDict.disable(ui)
    local st = ui and states[ui]
    if not st then return false end
    OrbitDict.close(ui)
    states[ui] = nil
    for _i, key in ipairs({ "dict", "wiki" }) do
        local rec_st = st[key]
        if rec_st and rec_st.mod and rawget(rec_st.mod, "showDict") == rec_st.shadow then
            rec_st.mod.showDict = rec_st.prev
        end
    end
    return true
end

return OrbitDict
