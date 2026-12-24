--[[--
orbit_toc: BookOrbit-styled Table of Contents bottom sheet.

Shadows `ui.toc.onShowToc` strictly at the instance level:
  * calls `ui.toc:fillToc()` lazily (picking up ui.handmade automatically)
  * projects read-only entry tables without mutating `ui.toc.toc[i]`
  * O(1) uniform-height pagination with branch collapse/expand and
    Expand all / Collapse all
  * avoids double-pushing `ui.link.location_stack` alongside OrbitReader origin
  * passes through cleanly during stock `Stock…` / `search_string` sessions

See ARCHITECTURE.md §9.2.
]]

local BD = require("ui/bidi")
local Event = require("ui/event")
local HorizontalSpan = require("ui/widget/horizontalspan")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local OrbitList = require("orbit_list_ui")
local Theme = require("orbit_theme")

local INK = Theme.INK
local px = Theme.px
local hgroup = OrbitList.hgroup

local OrbitToc = {}

local states = setmetatable({}, { __mode = "k" })
local open_sheets = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
local function cleanTitle(toc, raw)
    local t
    if toc.cleanUpTocTitle then
        local ok, res = pcall(toc.cleanUpTocTitle, toc, raw, true)
        if ok and res ~= nil then t = res end
    end
    t = tostring(t or raw or "\u{2013}")
    t = t:gsub("\r", ""):gsub("\n", " ")
    if t:match("^%s*$") then t = "\u{2013}" end
    return t
end

local function pageLabelFor(ui, v)
    local doc = ui.document
    if ui.pagemap and ui.pagemap.wantsPageLabels and ui.pagemap:wantsPageLabels() then
        local xp = v.xpointer
        if not xp and doc and doc.getPageXPointer and v.page then
            local ok, res = pcall(doc.getPageXPointer, doc, v.page)
            if ok then xp = res end
        end
        if xp and ui.pagemap.getXPointerPageLabel then
            local ok, lbl = pcall(ui.pagemap.getXPointerPageLabel, ui.pagemap, xp, true)
            if ok and lbl ~= nil and lbl ~= "" then return tostring(lbl) end
        end
    end
    if doc and doc.hasHiddenFlows and doc:hasHiddenFlows() and v.page then
        local okf, flow = pcall(doc.getPageFlow, doc, v.page)
        local okp, pin = pcall(doc.getPageNumberInFlow, doc, v.page)
        if okf and okp and type(flow) == "number" and type(pin) == "number" then
            if flow > 0 then return string.format("[%d]%d", pin, flow) end
            return tostring(pin)
        end
    end
    return v.page ~= nil and tostring(v.page) or ""
end

local function projectEntries(ui, toc)
    local ok = pcall(toc.fillToc, toc)
    if not ok then logger.warn("orbitreader: fillToc failed") end
    local raw = toc.toc
    if type(raw) ~= "table" or #raw == 0 then return {}, 1 end

    local all = {}
    local max_depth = 1
    for i, v in ipairs(raw) do
        local depth = math.max(1, tonumber(v.depth) or 1)
        if depth > max_depth then max_depth = depth end
        all[i] = {
            raw_idx = i,
            title = cleanTitle(toc, v.title),
            depth = depth,
            page = v.page,
            xpointer = v.xpointer,
            page_label = pageLabelFor(ui, v),
            length = nil,
            has_children = false,
        }
    end

    for i = 1, #all - 1 do
        if all[i + 1].depth > all[i].depth then
            all[i].has_children = true
        end
    end

    -- Read-only hierarchical chapter lengths (KM/readertoc.lua:319-347).
    local total_pages = (ui.document and ui.document.getPageCount and ui.document:getPageCount()) or 0
    local prev_by_level = {}
    for _i, e in ipairs(all) do
        if e.page then
            for d = e.depth, max_depth do
                local prev = prev_by_level[d]
                if prev and prev.page then
                    prev.length = math.max(0, e.page - prev.page)
                    prev_by_level[d] = nil
                end
            end
            prev_by_level[e.depth] = e
        end
    end
    if total_pages > 0 then
        for _d, prev in pairs(prev_by_level) do
            if prev.page then
                prev.length = math.max(0, (total_pages + 1) - prev.page)
            end
        end
    end
    return all, max_depth
end

local function expandAncestors(all, active_raw, expanded)
    if not (active_raw and all[active_raw]) then return end
    local need_depth = all[active_raw].depth - 1
    for i = active_raw - 1, 1, -1 do
        if need_depth < 1 then break end
        local e = all[i]
        if e.depth <= need_depth then
            if e.has_children then expanded[e.raw_idx] = true end
            need_depth = e.depth - 1
        end
    end
end

local function computeVisible(all, expanded)
    local out = {}
    local hidden_above = nil
    for _i, e in ipairs(all) do
        if hidden_above ~= nil then
            if e.depth > hidden_above then
                -- Skip collapsed descendants.
            else
                hidden_above = nil
            end
        end
        if hidden_above == nil then
            table.insert(out, e)
            if e.has_children and not expanded[e.raw_idx] then
                hidden_above = e.depth
            end
        end
    end
    return out
end

local function anyCollapsed(all, expanded)
    for _i, e in ipairs(all) do
        if e.has_children and not expanded[e.raw_idx] then return true end
    end
    return false
end

local function resolveActiveRaw(ui, toc)
    local pos = (ui.rolling and ui.rolling.xpointer) or (ui.getCurrentPage and ui:getCurrentPage())
    if pos == nil or not toc.getTocIndexByPage then return nil end
    local ok, idx = pcall(toc.getTocIndexByPage, toc, pos)
    if ok and type(idx) == "number" then return idx end
    return nil
end

local function jumpToEntry(ui, plugin, entry)
    if not entry then return end
    UIManager:nextTick(function()
        if plugin and not plugin.origin and plugin.setOriginIfNeeded then
            plugin:setOriginIfNeeded()
        elseif ui.link and ui.link.addCurrentLocationToStack then
            pcall(ui.link.addCurrentLocationToStack, ui.link)
        end
        if plugin then plugin._navigating = true end
        local ok, err = pcall(function()
            if entry.xpointer then
                ui:handleEvent(Event:new("GotoXPointer", entry.xpointer, entry.xpointer))
            elseif entry.page then
                ui:handleEvent(Event:new("GotoPage", entry.page))
            end
        end)
        if plugin then plugin._navigating = false end
        if not ok then logger.warn("orbitreader: toc jump failed:", err) end
    end)
end

-- ------------------------------------------------------------------- sheet
local function openSheet(ui, toc, plugin, st, stock_fn)
    OrbitToc.close(ui)
    if plugin and plugin.closeOverlay then pcall(plugin.closeOverlay, plugin) end
    if plugin and plugin.closeSearchStepper then pcall(plugin.closeSearchStepper, plugin) end

    local all, max_depth = projectEntries(ui, toc)
    local active_raw = resolveActiveRaw(ui, toc)
    local expanded = {}
    expandAncestors(all, active_raw, expanded)
    local visible = computeVisible(all, expanded)

    local p = plugin and plugin:palette() or Theme.palette()
    local title = _("Contents")
    if toc.getTitle then
        local okt, t = pcall(toc.getTitle, toc)
        if okt and type(t) == "string" and t ~= "" then title = t end
    end

    local bidi_inverted = false
    if ui.view and ui.view.shouldInvertBiDiLayoutMirroring and ui.view:shouldInvertBiDiLayoutMirroring() == true then
        if type(BD.invert) == "function" then
            BD.invert()
            bidi_inverted = true
        end
    end

    local row_h = px(48)
    local sheet
    sheet = OrbitList.Sheet:new{
        ui = ui,
        plugin = plugin,
        palette = p,
        title = title,
        mode = "uniform",
        row_h = row_h,
        row_gap = 0,
        _bidi_inverted = bidi_inverted,
        badge_fn = function()
            return #all > 0 and tostring(#all) or nil
        end,
        extra_chips_fn = function(_s, hits)
            if max_depth <= 1 then return nil end
            local expand_all = anyCollapsed(all, expanded)
            return {
                Theme.pill{
                    palette = p, hits = hits, h = 32, s = 12, pad_x = 10,
                    label = expand_all and _("Expand all") or _("Collapse all"),
                    kind = "soft",
                    action = { kind = "toggle_all", expand = expand_all },
                },
            }
        end,
        count_fn = function() return #visible end,
        initial_index_fn = function()
            if not active_raw then return 1 end
            for i, e in ipairs(visible) do
                if e.raw_idx == active_raw then return i end
            end
            return 1
        end,
        empty_text = _("No table of contents"),
        build_row_fn = function(_s, i, inner, hits)
            local e = visible[i]
            local is_active = active_raw ~= nil and e.raw_idx == active_raw
            local row_pad_h = px(4)
            local row_inner_w = math.max(px(24), inner - 2 * row_pad_h)
            local gap = px(8)
            local indent = px(16) * (math.min(e.depth, 4) - 1)
            local chevron_slot_w = px(32)
            local dot_w = is_active and (px(6) + px(8)) or 0
            local slot_w = (e.has_children or max_depth > 1) and chevron_slot_w or 0

            local function buildMeta(with_len)
                local parts = {}
                if with_len and e.length and e.length > 0 then
                    table.insert(parts, Theme.text(string.format("%d pp", e.length), { s = 11, col = p.muted }))
                    table.insert(parts, HorizontalSpan:new{ width = px(8) })
                end
                table.insert(parts, Theme.text(e.page_label, {
                    s = 12, b = is_active, col = is_active and p.fg or p.muted,
                }))
                return hgroup(parts, "center")
            end

            local meta = buildMeta(true)
            local meta_w = meta:getSize().w
            if indent + slot_w + dot_w + meta_w + gap + px(40) > row_inner_w and e.length and e.length > 0 then
                meta = buildMeta(false)
                meta_w = meta:getSize().w
            end
            local max_indent = math.max(0, row_inner_w - slot_w - dot_w - meta_w - gap - px(40))
            if indent > max_indent then indent = max_indent end

            local left_parts = {}
            if indent > 0 then
                table.insert(left_parts, HorizontalSpan:new{ width = indent })
            end
            if e.has_children then
                local chev = Theme.pill{
                    palette = p, hits = hits, h = 32, w = chevron_slot_w, kind = "ghost",
                    icon = expanded[e.raw_idx] and "orbit.chevron-down" or "orbit.chevron-right",
                    icon_size = 16,
                    action = { kind = "toggle_branch", raw_idx = e.raw_idx },
                }
                table.insert(left_parts, chev)
            elseif max_depth > 1 then
                table.insert(left_parts, HorizontalSpan:new{ width = chevron_slot_w })
            end

            if is_active then
                table.insert(left_parts, Theme.rect(px(6), px(6), p.accent, px(3)))
                table.insert(left_parts, HorizontalSpan:new{ width = px(8) })
            end

            local lead_w = indent + slot_w + dot_w
            local title_max = row_inner_w - lead_w - meta_w - gap
            if title_max >= px(8) then
                local title_txt = Theme.text(e.title, {
                    s = (e.depth == 1) and 14 or 13,
                    b = is_active or (e.depth == 1 and e.has_children),
                    col = is_active and p.fg or ((e.depth == 1) and p.fg or p.secondary),
                    max_w = title_max,
                })
                table.insert(left_parts, title_txt)
            end
            local left_grp = hgroup(left_parts, "center")
            local spacer = math.max(0, row_inner_w - left_grp:getSize().w - meta_w)
            local row_box = Theme.RoundedBox:new{
                width = inner, height = row_h,
                radius = px(8),
                bg = is_active and p.accent_wash or nil,
                padding_h = row_pad_h, padding_v = 0,
                align = "left", valign = "center",
                hgroup({ left_grp, HorizontalSpan:new{ width = spacer }, meta }, "center"),
            }
            return Theme.hit(row_box, { kind = "jump", entry = e }, hits)
        end,
        on_action = function(s, action)
            if action.kind == "toggle_branch" then
                expanded[action.raw_idx] = not expanded[action.raw_idx] or nil
                visible = computeVisible(all, expanded)
                s:refresh(true, false)
            elseif action.kind == "toggle_all" then
                if action.expand then
                    for _i, e in ipairs(all) do
                        if e.has_children then expanded[e.raw_idx] = true end
                    end
                else
                    expanded = {}
                    expandAncestors(all, active_raw, expanded)
                end
                visible = computeVisible(all, expanded)
                s:refresh(true, false)
            elseif action.kind == "jump" then
                s:close()
                jumpToEntry(ui, plugin, action.entry)
            end
        end,
        on_close = function(s)
            if open_sheets[ui] == s then open_sheets[ui] = nil end
            if s._bidi_inverted then
                s._bidi_inverted = false
                if type(BD.resetInvert) == "function" then BD.resetInvert() end
            end
        end,
    }

    open_sheets[ui] = sheet
    UIManager:show(sheet)
    return sheet
end

-- -------------------------------------------------------------- public API
function OrbitToc.enable(ui, plugin)
    if not (ui and ui.toc) or states[ui] then return end
    local ok, ReaderToc = pcall(require, "apps/reader/modules/readertoc")
    if not ok or type(ReaderToc) ~= "table" then return end

    local toc = ui.toc
    local st = {
        toc = toc,
        prev = rawget(toc, "onShowToc"),
        stock_session = false,
        stock_clear_task = nil,
    }
    local function stockShow(this, ...)
        local fn = st.prev or ReaderToc.onShowToc
        return fn(this, ...)
    end
    local function wrapStockMenu(toc_self)
        local m = toc_self.toc_menu
        if not (m and type(m.close_callback) == "function") or m._orbit_stock_wrapped then return end
        m._orbit_stock_wrapped = true
        local orig_cb = m.close_callback
        m.close_callback = function(...)
            local res = orig_cb(...)
            if st.stock_clear_task then UIManager:unschedule(st.stock_clear_task) end
            local task
            task = function()
                st.stock_clear_task = nil
                st.stock_session = false
            end
            st.stock_clear_task = task
            UIManager:scheduleIn(0.1, task)
            return res
        end
    end

    st.shadow = function(this, ...)
        local pass_through = not (plugin and plugin.active and plugin:getSetting("toc_sheet"))
            or this.search_string ~= nil
            or st.stock_session == true
        if pass_through then
            if st.stock_clear_task then
                UIManager:unschedule(st.stock_clear_task)
                st.stock_clear_task = nil
            end
            local res = stockShow(this, ...)
            if st.stock_session then wrapStockMenu(this) end
            return res
        end
        local ok2, sheet = pcall(openSheet, ui, this, plugin, st, stockShow)
        if ok2 and sheet then return true end
        if not ok2 then logger.warn("orbitreader: toc sheet failed, using stock:", sheet) end
        return stockShow(this, ...)
    end

    toc.onShowToc = st.shadow
    states[ui] = st
end

function OrbitToc.disable(ui)
    local st = states[ui]
    if not st then return end
    states[ui] = nil
    OrbitToc.close(ui)
    if st.stock_clear_task then
        UIManager:unschedule(st.stock_clear_task)
        st.stock_clear_task = nil
    end
    st.stock_session = false
    if rawget(st.toc, "onShowToc") == st.shadow then
        st.toc.onShowToc = st.prev
    end
end

function OrbitToc.isEnabled(ui)
    return states[ui] ~= nil
end

function OrbitToc.close(ui)
    local s = open_sheets[ui]
    if s then
        open_sheets[ui] = nil
        s:close()
    end
end

function OrbitToc.current(ui)
    return open_sheets[ui]
end

return OrbitToc
