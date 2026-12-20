--[[--
orbit_search: BookOrbit-styled full-text search results sheet and
bottom-docked floating match steppers.

Shadows four methods strictly on the `ui.search` instance:
  * onShowFindAllResults
  * gotoResultsItem
  * onShowSearchDialog
  * searchText
Leaves `onShowFulltextSearchInput`, `findAllText`, `search`, `searchCallback`,
`onGoToStartPage`, `restorePageView`, and `showErrorNotification` unhooked so
KOReader's InputDialog/IME/regex/Trapper engine stays native.

See ARCHITECTURE.md §9.4.
]]

local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local Notification = require("ui/widget/notification")
local TextBoxWidget = require("ui/widget/textboxwidget")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local OrbitList = require("orbit_list_ui")
local Theme = require("orbit_theme")

local Screen = Device.screen
local INK = Theme.INK
local px = Theme.px
local hgroup = OrbitList.hgroup
local vgroup = OrbitList.vgroup
local inside = OrbitList.inside

local OrbitSearch = {}

local HOOKED_METHODS = { "onShowFindAllResults", "gotoResultsItem", "onShowSearchDialog", "searchText" }
local DEFAULT_SEARCH_TYPE = { flags = 0x00FF, regex = false }

local states = setmetatable({}, { __mode = "k" })
local open_sheets = setmetatable({}, { __mode = "k" })
local open_steppers = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
local function buildSnippetText(item)
    local hdr = TextBoxWidget.PTF_HEADER or ""
    local b_start = TextBoxWidget.PTF_BOLD_START or ""
    local b_end = TextBoxWidget.PTF_BOLD_END or ""
    local parts = { hdr }
    if item.prev_text and item.prev_text ~= "" then
        table.insert(parts, item.prev_text)
        if not item.prev_text:find("%s$") then
            table.insert(parts, " ")
        end
    end
    table.insert(parts, b_start)
    if item.matched_word_prefix then table.insert(parts, item.matched_word_prefix) end
    if item.matched_text then table.insert(parts, item.matched_text) end
    if item.matched_word_suffix then table.insert(parts, item.matched_word_suffix) end
    table.insert(parts, b_end)
    if item.next_text and item.next_text ~= "" then
        if not item.next_text:find("^[%s%p]") then
            table.insert(parts, " ")
        end
        table.insert(parts, item.next_text)
    end
    return table.concat(parts)
end

local function itemPageAndChapter(ui, item)
    local pageno
    if ui.rolling then
        if ui.document and ui.document.getPageFromXPointer and item.start then
            local ok, p = pcall(ui.document.getPageFromXPointer, ui.document, item.start)
            if ok and type(p) == "number" then pageno = p end
        end
    else
        pageno = item.start
    end
    local page_lbl = pageno
    if ui.annotation and ui.annotation.getPageRef and item.start ~= nil then
        local ok, ref = pcall(ui.annotation.getPageRef, ui.annotation, item.start, pageno)
        if ok and ref ~= nil and ref ~= "" then page_lbl = ref end
    end
    local chapter = ""
    if ui.toc and ui.toc.getTocTitleByPage and item.start ~= nil then
        local ok, ch = pcall(ui.toc.getTocTitleByPage, ui.toc, item.start)
        if ok and type(ch) == "string" then chapter = ch end
    end
    return tostring(page_lbl or "?"), chapter
end

local function currentChapterIndex(ui)
    if not (ui.toc and ui.toc.getTocIndexByPage) then return nil end
    local pos = (ui.rolling and ui.rolling.xpointer) or (ui.getCurrentPage and ui:getCurrentPage())
    if pos == nil then return nil end
    local ok, idx = pcall(ui.toc.getTocIndexByPage, ui.toc, pos)
    if ok and type(idx) == "number" then return idx end
    return nil
end

local function filterByChapter(ui, raw_results)
    local cur_idx = currentChapterIndex(ui)
    if not (cur_idx and ui.toc and ui.toc.getTocIndexByPage) then return raw_results end
    local out = {}
    for _i, item in ipairs(raw_results) do
        local ok, idx = pcall(ui.toc.getTocIndexByPage, ui.toc, item.start)
        if ok and idx == cur_idx then
            table.insert(out, item)
        end
    end
    return out
end

local function recordOriginOnce(ui, plugin)
    if plugin and not plugin.origin and plugin.setOriginIfNeeded then
        plugin:setOriginIfNeeded()
    elseif ui.link and ui.link.addCurrentLocationToStack then
        pcall(ui.link.addCurrentLocationToStack, ui.link)
    end
end

-- ---------------------------------------------------------- stepper widget
local StepperBar = InputContainer:extend{
    covers_fullscreen = false,
    modal = false,
    ui = nil,
    rs = nil,
    plugin = nil,
    palette = nil,
    is_incremental = false,
    card = nil,
    card_rect = nil,
    hits = nil,
    build_content_fn = nil,
    on_action_fn = nil,
    on_hold_fn = nil,
    on_step_fn = nil,
    _restored = false,
    _closed = false,
}

function StepperBar:init()
    self.palette = self.palette or Theme.palette()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.hits = {}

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
            self.key_events.NextMatch = { { Device.input.group.PgFwd }, doc = "next match" }
        end
        if Device.input.group.PgBack then
            self.key_events.PrevMatch = { { Device.input.group.PgBack }, doc = "previous match" }
        end
    end
    self:build()
end

function StepperBar:freeCard()
    if self.card and self.card.free then self.card:free() end
    self.card = nil
end

function StepperBar:build()
    local prev_rect = self.card_rect and self.card_rect:copy() or nil
    self:freeCard()
    self.hits = {}

    local p = self.palette
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen.w, self.dimen.h = sw, sh
    local m = Theme.margin()
    local pad_h, pad_v = px(10), px(8)
    local border = p.card_border
    local card_w = math.min(sw - 2 * m, px(540))
    local inner = card_w - 2 * (pad_h + border)
    local content = self.build_content_fn(self, inner, self.hits)

    self.card = Theme.RoundedBox:new{
        width = card_w,
        radius = px(22),
        bg = p.card_bg,
        border = border,
        border_col = p.card_border_col,
        padding_h = pad_h,
        padding_v = pad_v,
        align = "center",
        valign = "center",
        content,
    }
    local ch = self.card:getSize().h
    local sx = math.floor((sw - card_w) / 2)
    local sy = sh - ch - px(20)
    self.card_rect = Geom:new{ x = sx, y = sy, w = card_w, h = ch }
    return prev_rect, self.card_rect
end

function StepperBar:refresh()
    local prev_rect, new_rect = self:build()
    local dirty_rect = prev_rect and prev_rect:combine(new_rect) or new_rect
    Theme.dirtyUnder(self.ui, dirty_rect)
end

function StepperBar:paintTo(bb, x, y)
    x, y = x or 0, y or 0
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

function StepperBar:restoreOnce()
    if self._restored then return end
    self._restored = true
    if self.is_incremental and self.rs and self.rs.search_dialog == self then
        self.rs.search_dialog = nil
    end
    if self.rs and self.rs.restorePageView then
        pcall(self.rs.restorePageView, self.rs)
    end
end

function StepperBar:close(skip_restore)
    if self._closed then return end
    self._closed = true
    if skip_restore then self._restored = true end
    local rect = self.card_rect and self.card_rect:copy() or nil
    if open_steppers[self.ui] == self then open_steppers[self.ui] = nil end
    if self.is_incremental and self.rs and self.rs.search_dialog == self then
        self.rs.search_dialog = nil
    end
    UIManager:close(self)
    if not skip_restore then
        self:restoreOnce()
    end
    if self.ui then Theme.dirtyUnder(self.ui, rect) end
end

function StepperBar:onCloseWidget()
    self:freeCard()
    if open_steppers[self.ui] == self then open_steppers[self.ui] = nil end
    if self.is_incremental and self.rs and self.rs.search_dialog == self then
        self.rs.search_dialog = nil
    end
end

function StepperBar:onTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:close()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action and self.on_action_fn then
        self.on_action_fn(self, hit.action)
    end
    return true
end

function StepperBar:onHold(_args, ges)
    local pos = ges and ges.pos
    if not (pos and inside(self.card_rect, pos) and self.on_hold_fn) then return false end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then
        return self.on_hold_fn(self, hit.action) and true or false
    end
    return false
end

function StepperBar:onSwipe(_args, ges)
    local dir = ges and ges.direction
    if dir == "west" and self.on_step_fn then
        self.on_step_fn(1)
        return true
    elseif dir == "east" and self.on_step_fn then
        self.on_step_fn(-1)
        return true
    elseif dir == "south" and inside(self.card_rect, ges.pos) then
        self:close()
        return true
    end
    return true
end

function StepperBar:onClose()
    self:close()
    return true
end

function StepperBar:onNextMatch()
    if self.on_step_fn then self.on_step_fn(1) end
    return true
end

function StepperBar:onPrevMatch()
    if self.on_step_fn then self.on_step_fn(-1) end
    return true
end

-- ------------------------------------------------------------ results sheet
local function closeSheet(ui, silent)
    local s = open_sheets[ui]
    if s then
        open_sheets[ui] = nil
        s:close(silent)
    end
end

local function closeStepper(ui, skip_restore)
    local stp = open_steppers[ui]
    if stp then
        open_steppers[ui] = nil
        stp:close(skip_restore)
    end
end

local function openResultsSheet(ui, rs, plugin, st, not_cached, stock_fn)
    if not rs.last_search_hash or (not not_cached and rs.findall_results == nil) then
        rs:onShowFulltextSearchInput()
        return true
    end

    closeStepper(ui, false)
    closeSheet(ui, true)
    if plugin and plugin.closeOverlay then pcall(plugin.closeOverlay, plugin) end

    st.raw_results = rs.findall_results or {}
    if not_cached then
        st.filter = "all"
    else
        st.filter = st.filter or "all"
    end
    local current_list = (st.filter == "chapter") and filterByChapter(ui, st.raw_results) or st.raw_results

    local p = plugin and plugin:palette() or Theme.palette()
    local row_h = px(82)

    local function runCaseToggle(s)
        rs.case_insensitive = not rs.case_insensitive
        rs.last_search_hash = nil
        if rs.last_search_text and rs.last_search_text ~= "" then
            Trapper:wrap(function()
                rs:findAllText(rs.last_search_text)
                -- If the flipped case query yields 0 hits, stock findAllText shows an InfoMessage
                -- without calling onShowFindAllResults: refresh our sheet in place so Aa stays live.
                if rs.findall_results == nil and open_sheets[ui] == s then
                    st.raw_results = {}
                    current_list = {}
                    s:refresh(true, true)
                end
            end)
        end
    end

    local sheet
    sheet = OrbitList.Sheet:new{
        ui = ui,
        plugin = plugin,
        palette = p,
        title = rs.last_search_text or _("Search"),
        mode = "uniform",
        row_h = row_h,
        row_gap = px(6),
        title_widget_fn = function(_s, inner, hits)
            local q = tostring(rs.last_search_text or _("Search"))
            local max_q = math.max(px(72), math.floor(inner * 0.42))
            local pill = Theme.pill{
                palette = p, hits = hits, h = 34, s = 13, pad_x = 12,
                icon = "orbit.search", icon_size = 15,
                label = q, kind = "soft",
                action = { kind = "edit_query" },
            }
            if pill:getSize().w > max_q then
                pill.width = max_q
            end
            return pill
        end,
        badge_fn = function()
            return tostring(#current_list)
        end,
        extra_chips_fn = function(_s, hits)
            local chips = {
                Theme.pill{
                    palette = p, hits = hits, h = 32, s = 12, pad_x = 10,
                    label = "Aa",
                    active = rs.case_insensitive == false,
                    action = { kind = "toggle_case" },
                },
            }
            if rs.start_page ~= nil then
                table.insert(chips, Theme.pill{
                    palette = p, hits = hits, h = 32, s = 12, pad_x = 10,
                    icon = "orbit.return", icon_size = 14,
                    label = _("Start"), kind = "soft",
                    action = { kind = "go_start" },
                })
            end
            return chips
        end,
        filter_fn = function(_s, inner, hits)
            return Theme.segmented{
                palette = p, w = inner, h = 36, s = 12, hits = hits,
                selected = (st.filter == "chapter") and 2 or 1,
                items = {
                    { label = string.format(_("All (%d)"), #st.raw_results) },
                    { label = _("This chapter") },
                },
                action_for = function(i)
                    return { kind = "filter", value = (i == 2) and "chapter" or "all" }
                end,
            }
        end,
        count_fn = function() return #current_list end,
        initial_index_fn = function()
            if rs.findall_results_item_index and rs.findall_results_item_index >= 1 then
                return math.min(rs.findall_results_item_index, math.max(1, #current_list))
            end
            return 1
        end,
        empty_text = _("No results in the document"),
        empty_action_fn = function(_s, hits)
            return Theme.pill{
                palette = p, hits = hits, h = 38, s = 13, pad_x = 14,
                icon = "orbit.search", icon_size = 16,
                label = _("Edit search"),
                action = { kind = "edit_query" },
            }
        end,
        on_stock = function()
            st.bypass_once = true
            local ok, err = pcall(stock_fn, rs, true)
            if not ok then logger.warn("orbitreader: stock search results failed:", err) end
        end,
        build_row_fn = function(_s, i, inner, hits)
            local item = current_list[i]
            local page_lbl, chapter = itemPageAndChapter(ui, item)
            local pad_h, pad_v = px(12), px(8)
            local cw = inner - 2 * pad_h

            local page_txt = Theme.text(page_lbl, { s = 12, b = true, col = p.muted })
            local ch_max = math.max(px(40), cw - page_txt:getSize().w - px(12))
            local ch_txt = Theme.text((chapter ~= "") and chapter or _("Match"), {
                s = 12, b = true, col = p.secondary, max_w = ch_max,
            })
            local meta_sp = math.max(px(6), cw - ch_txt:getSize().w - page_txt:getSize().w)
            local meta = hgroup({ ch_txt, HorizontalSpan:new{ width = meta_sp }, page_txt }, "center")

            local snippet_h = math.max(px(28), row_h - 2 * pad_v - meta:getSize().h - px(4))
            local snippet_tb = TextBoxWidget:new{
                text = buildSnippetText(item),
                face = Theme.face(13),
                width = cw,
                height = snippet_h,
                height_overflow_show_ellipsis = true,
                fgcolor = p.fg,
                bgcolor = p.card_bg,
            }
            local card = Theme.RoundedBox:new{
                width = inner, height = row_h,
                radius = px(10),
                bg = p.card_bg,
                border = (p.style == "soft") and 0 or Theme.hair(),
                border_col = INK.gc,
                padding_h = pad_h,
                padding_v = pad_v,
                align = "left",
                valign = "top",
                vgroup({ meta, VerticalSpan:new{ width = px(4) }, snippet_tb }, "left"),
            }
            return Theme.hit(card, { kind = "pick", index = i }, hits)
        end,
        on_action = function(s, action)
            if action.kind == "edit_query" then
                s:close()
                rs:onShowFulltextSearchInput(rs.last_search_text)
            elseif action.kind == "toggle_case" then
                runCaseToggle(s)
            elseif action.kind == "go_start" then
                s:close()
                if rs.onGoToStartPage then pcall(rs.onGoToStartPage, rs) end
            elseif action.kind == "filter" then
                st.filter = action.value
                current_list = (st.filter == "chapter") and filterByChapter(ui, st.raw_results) or st.raw_results
                s:refresh(true, true)
            elseif action.kind == "pick" then
                st.active_items = current_list
                s:close(true)
                rs:gotoResultsItem(action.index, true)
            end
        end,
        on_close = function(s)
            if open_sheets[ui] == s then open_sheets[ui] = nil end
        end,
    }

    open_sheets[ui] = sheet
    UIManager:show(sheet)
    if rs.showErrorNotification then
        pcall(rs.showErrorNotification, rs, #st.raw_results)
    end
    return true
end

-- ------------------------------------------------------- find-all stepper
local function openFindAllStepper(ui, rs, plugin, st, start_index, save_current_location)
    local items = st.active_items or rs.findall_results or {}
    local max_items = #items
    if max_items == 0 then return false end

    closeSheet(ui, true)
    closeStepper(ui, true)
    if plugin and plugin.closeOverlay then pcall(plugin.closeOverlay, plugin) end

    local current_index = Theme.clamp(start_index or 1, 1, max_items)

    local function navigateTo(index, save_loc)
        local item = items[index]
        if not item then return end
        if ui.rolling then
            if save_loc then recordOriginOnce(ui, plugin) end
            if plugin then plugin._navigating = true end
            local ok, err = pcall(function()
                -- Single-arg onGotoXPointer (no marker_xp flash) before highlighting span.
                ui.rolling:onGotoXPointer(item.start)
                if ui.document and ui.document.getTextFromXPointers then
                    ui.document:getTextFromXPointers(item.start, item["end"], true)
                end
            end)
            if plugin then plugin._navigating = false end
            if not ok then logger.warn("orbitreader: search CRE jump failed:", err) end
        else
            if not rs.skim_mode then
                rs.skim_mode = true
                if ui.paging and ui.paging.enterSkimMode then
                    ui.paging:enterSkimMode()
                end
            end
            local page = item.start
            local boxes = {}
            for j, box in ipairs(item.boxes or {}) do
                boxes[j] = ui.document:nativeToPageRectTransform(page, box)
            end
            if plugin then plugin._navigating = true end
            local ok, err = pcall(function()
                ui.link:onGotoLink({ page = page - 1 }, not save_loc)
                ui.view.highlight.temp[page] = boxes
            end)
            if plugin then plugin._navigating = false end
            if not ok then logger.warn("orbitreader: search PDF jump failed:", err) end
        end
        Theme.dirtyUnder(ui)
    end

    navigateTo(current_index, save_current_location)

    local p = plugin and plugin:palette() or Theme.palette()
    local stepper
    local function stepTo(target)
        target = Theme.clamp(target, 1, max_items)
        if target == current_index then return end
        current_index = target
        navigateTo(current_index, nil)
        if stepper then stepper:refresh() end
    end

    stepper = StepperBar:new{
        ui = ui,
        rs = rs,
        plugin = plugin,
        palette = p,
        is_incremental = false,
        build_content_fn = function(_s, _inner, hits)
            local gap = px(6)
            local prev_en = current_index > 1
            local next_en = current_index < max_items
            local prev = Theme.pill{
                palette = p, h = 36, w = px(38),
                icon = "orbit.chevron-left", icon_size = 16,
                enabled = prev_en,
                hits = prev_en and hits or nil,
                action = prev_en and { kind = "prev" } or nil,
            }
            local counter = Theme.pill{
                palette = p, hits = hits, h = 36, s = 12, pad_x = 12, kind = "soft",
                label = string.format(_("Match %d / %d"), current_index, max_items),
                action = { kind = "results" },
            }
            local nxt = Theme.pill{
                palette = p, h = 36, w = px(38),
                icon = "orbit.chevron-right", icon_size = 16,
                enabled = next_en,
                hits = next_en and hits or nil,
                action = next_en and { kind = "next" } or nil,
            }
            local results_btn = Theme.pill{
                palette = p, hits = hits, h = 36, s = 12, pad_x = 10,
                label = _("Results"),
                action = { kind = "results" },
            }
            local ret = Theme.pill{
                palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                icon = "orbit.return", icon_size = 16,
                action = { kind = "go_start" },
            }
            local cls = Theme.pill{
                palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                icon = "orbit.close", icon_size = 16,
                action = { kind = "close" },
            }
            return hgroup({
                prev, HorizontalSpan:new{ width = gap },
                counter, HorizontalSpan:new{ width = gap },
                nxt, HorizontalSpan:new{ width = gap },
                results_btn, HorizontalSpan:new{ width = px(2) },
                ret, cls,
            }, "center")
        end,
        on_action_fn = function(s, action)
            if action.kind == "prev" then
                stepTo(current_index - 1)
            elseif action.kind == "next" then
                stepTo(current_index + 1)
            elseif action.kind == "results" then
                rs.findall_results_item_index = current_index
                s:close(false)
                rs:onShowFindAllResults()
            elseif action.kind == "go_start" then
                s:close(false)
                if rs.onGoToStartPage then pcall(rs.onGoToStartPage, rs) end
                if ui.link and ui.link.popFromLocationStack then
                    pcall(ui.link.popFromLocationStack, ui.link)
                end
            elseif action.kind == "close" then
                s:close(false)
            end
        end,
        on_hold_fn = function(_s, action)
            if action.kind == "prev" then stepTo(1); return true end
            if action.kind == "next" then stepTo(max_items); return true end
            return false
        end,
        on_step_fn = function(delta)
            stepTo(current_index + delta)
        end,
    }
    open_steppers[ui] = stepper
    UIManager:show(stepper)
    return true
end

-- ---------------------------------------------------- incremental stepper
local function openIncrementalStepper(ui, rs, plugin, text, direction, search_type, case_insensitive)
    closeSheet(ui, true)
    closeStepper(ui, true)
    if plugin and plugin.closeOverlay then pcall(plugin.closeOverlay, plugin) end

    local zoom_to_page = G_reader_settings and G_reader_settings:isTrue("fulltext_search_zoom_to_page")
    local neglect_current_location = false
    local current_page

    local function runSearch(search_func, param)
        if ui.paging and zoom_to_page and not rs.skim_mode then
            rs.skim_mode = true
            if ui.paging.enterSkimMode then ui.paging:enterSkimMode() end
        end
        local no_results = true
        local res = search_func(rs, text, param, search_type, case_insensitive)
        if res then
            if ui.paging then
                if not current_page then current_page = ui.paging.current_page end
                no_results = false
                if plugin then plugin._navigating = true end
                ui.link:onGotoLink({ page = res.page - 1 }, neglect_current_location)
                ui.view.highlight.temp[res.page] = res
                if plugin then plugin._navigating = false end
            else
                local valid_link
                for _i, r in ipairs(res) do
                    local r_start, r_end = r["start"], r["end"]
                    local r_start_page = ui.document:getPageFromXPointer(r_start)
                    local r_end_page = ui.document:getPageFromXPointer(r_end)
                    local bounds = rs._expect_back_results
                        and { { r_end, r_end_page }, { r_start, r_start_page } }
                        or  { { r_start, r_start_page }, { r_end, r_end_page } }
                    for _j, b in ipairs(bounds) do
                        local xp, pg = b[1], b[2]
                        if pg then
                            if not current_page then
                                current_page = ui.document:getCurrentPage()
                                if (rs._expect_back_results and pg <= current_page) or
                                   (not rs._expect_back_results and pg >= current_page) then
                                    valid_link = xp
                                end
                            else
                                current_page = ui.document:getCurrentPage()
                                if (rs._expect_back_results and pg < current_page) or
                                   (not rs._expect_back_results and pg > current_page) then
                                    valid_link = xp
                                end
                            end
                        end
                        if valid_link then break end
                    end
                    if valid_link then break end
                end
                if valid_link then
                    no_results = false
                    if plugin then plugin._navigating = true end
                    ui.link:onGotoLink({ xpointer = valid_link }, neglect_current_location)
                    if plugin then plugin._navigating = false end
                end
            end
            if not neglect_current_location then
                if ui.rolling and ui.view and ui.view.view_mode == "page" then
                    if current_page == ui.document:getCurrentPage() then
                        if ui.link.popFromLocationStack then ui.link:popFromLocationStack() end
                        neglect_current_location = false
                    else
                        neglect_current_location = true
                    end
                end
            end
        end
        if no_results then
            if rs.skim_mode then
                rs.skim_mode = nil
                if ui.paging and ui.paging.exitSkimMode then ui.paging:exitSkimMode() end
            end
            UIManager:show(Notification:new{
                text = rs._expect_back_results and _("No results on preceding pages")
                    or _("No results on following pages"),
            })
        end
    end

    runSearch(rs.searchFromCurrent, direction)

    local p = plugin and plugin:palette() or Theme.palette()
    local function stepDir(dir)
        if ui.paging and ui.paging.onGotoViewRel and ui.paging:onGotoViewRel(dir == 1 and -1 or 1, true) then
            return
        end
        runSearch(rs.searchNext, dir)
    end

    local stepper
    stepper = StepperBar:new{
        ui = ui,
        rs = rs,
        plugin = plugin,
        palette = p,
        is_incremental = true,
        build_content_fn = function(_s, inner, hits)
            local gap = px(4)
            local fixed_w = px(34) * 6 + gap * 6
            local q_max = math.max(px(64), inner - fixed_w)
            local query_pill = Theme.pill{
                palette = p, hits = hits, h = 36, s = 12, pad_x = 10, kind = "soft",
                label = tostring(text or ""),
                action = { kind = "edit_query" },
            }
            if query_pill:getSize().w > q_max then query_pill.width = q_max end
            return hgroup({
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                    icon = "orbit.skip-back", icon_size = 16, action = { kind = "from_start" } },
                HorizontalSpan:new{ width = gap },
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34),
                    icon = "orbit.chevron-left", icon_size = 16, action = { kind = "prev" } },
                HorizontalSpan:new{ width = gap },
                query_pill,
                HorizontalSpan:new{ width = gap },
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34),
                    icon = "orbit.chevron-right", icon_size = 16, action = { kind = "next" } },
                HorizontalSpan:new{ width = gap },
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                    icon = "orbit.skip-forward", icon_size = 16, action = { kind = "from_end" } },
                HorizontalSpan:new{ width = gap },
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                    icon = "orbit.return", icon_size = 16, action = { kind = "go_start" } },
                HorizontalSpan:new{ width = gap },
                Theme.pill{ palette = p, hits = hits, h = 36, w = px(34), kind = "ghost",
                    icon = "orbit.close", icon_size = 16, action = { kind = "close" } },
            }, "center")
        end,
        on_action_fn = function(s, action)
            if action.kind == "from_start" then
                runSearch(rs.searchFromStart, 0)
            elseif action.kind == "prev" then
                stepDir(1)
            elseif action.kind == "next" then
                stepDir(0)
            elseif action.kind == "from_end" then
                runSearch(rs.searchFromEnd, 1)
            elseif action.kind == "edit_query" then
                s:close(false)
                rs:onShowFulltextSearchInput(text)
            elseif action.kind == "go_start" then
                s:close(false)
                if rs.onGoToStartPage then pcall(rs.onGoToStartPage, rs) end
                if ui.link and ui.link.popFromLocationStack then
                    pcall(ui.link.popFromLocationStack, ui.link)
                end
            elseif action.kind == "close" then
                s:close(false)
            end
        end,
        on_step_fn = function(delta)
            stepDir(delta > 0 and 0 or 1)
        end,
    }
    rs.search_dialog = stepper
    open_steppers[ui] = stepper
    UIManager:show(stepper)
    return true
end

-- -------------------------------------------------------------- public API
function OrbitSearch.enable(ui, plugin)
    if not (ui and ui.search) or states[ui] then return end
    local ok, ReaderSearch = pcall(require, "apps/reader/modules/readersearch")
    if not ok or type(ReaderSearch) ~= "table" then return end

    local rs = ui.search
    local st = {
        rs = rs,
        prev = {},
        shadows = {},
        raw_results = nil,
        active_items = nil,
        filter = "all",
        bypass_once = false,
    }
    for _i, name in ipairs(HOOKED_METHODS) do
        st.prev[name] = rawget(rs, name)
    end
    local function stock(name, this, ...)
        local fn = st.prev[name] or ReaderSearch[name]
        return fn(this, ...)
    end
    local function active()
        return plugin and plugin.active and plugin:getSetting("search_sheet")
    end

    st.shadows.searchText = function(this, text)
        if not active() then return stock("searchText", this, text) end
        if text == nil or text == "" then return end
        OrbitSearch.close(ui)
        if this.ui and this.ui.highlight and this.ui.highlight.clear then
            pcall(this.ui.highlight.clear, this.ui.highlight)
        end
        this.last_search_text = text
        this.start_page = this.ui.paging and this.view.state.page
            or (this.ui.document and this.ui.document.getXPointer and this.ui.document:getXPointer())
            or (this.ui.getCurrentPage and this.ui:getCurrentPage())
        if this.ui.doc_settings and this.ui.doc_settings.saveSetting then
            this.ui.doc_settings:saveSetting("fulltext_search_last_search_text", text)
        end
        this.case_insensitive = true
        this.whole_words = false
        this.current_search_type = this.default_search_type or DEFAULT_SEARCH_TYPE
        this.last_search_hash = nil
        local ok2, err = pcall(function()
            Trapper:wrap(function()
                this:findAllText(text)
            end)
        end)
        if not ok2 then
            logger.warn("orbitreader: searchText failed, using stock:", err)
            return stock("searchText", this, text)
        end
    end

    st.shadows.onShowFindAllResults = function(this, not_cached)
        if st.bypass_once then
            st.bypass_once = false
            return stock("onShowFindAllResults", this, not_cached)
        end
        if active() then
            local ok2, err = pcall(openResultsSheet, ui, this, plugin, st, not_cached, function(r, nc)
                return stock("onShowFindAllResults", r, nc)
            end)
            if ok2 then return true end
            logger.warn("orbitreader: search results sheet failed, using stock:", err)
        end
        return stock("onShowFindAllResults", this, not_cached)
    end

    st.shadows.gotoResultsItem = function(this, start_index, save_current_location)
        if active() then
            local ok2, err = pcall(openFindAllStepper, ui, this, plugin, st, start_index, save_current_location)
            if ok2 then return true end
            logger.warn("orbitreader: search stepper failed, using stock:", err)
        end
        return stock("gotoResultsItem", this, start_index, save_current_location)
    end

    st.shadows.onShowSearchDialog = function(this, text, direction, search_type, case_insensitive)
        if active() then
            local ok2, err = pcall(openIncrementalStepper, ui, this, plugin, text, direction, search_type, case_insensitive)
            if ok2 then return true end
            logger.warn("orbitreader: incremental search stepper failed, using stock:", err)
        end
        return stock("onShowSearchDialog", this, text, direction, search_type, case_insensitive)
    end

    for _i, name in ipairs(HOOKED_METHODS) do
        rs[name] = st.shadows[name]
    end
    states[ui] = st
end

function OrbitSearch.disable(ui)
    local st = states[ui]
    if not st then return end
    states[ui] = nil
    OrbitSearch.close(ui)
    for _i, name in ipairs(HOOKED_METHODS) do
        if rawget(st.rs, name) == st.shadows[name] then
            st.rs[name] = st.prev[name]
        end
    end
end

function OrbitSearch.isEnabled(ui)
    return states[ui] ~= nil
end

function OrbitSearch.close(ui)
    closeSheet(ui, false)
    closeStepper(ui, false)
end

function OrbitSearch.currentSheet(ui)
    return open_sheets[ui]
end

function OrbitSearch.currentStepper(ui)
    return open_steppers[ui]
end

return OrbitSearch
