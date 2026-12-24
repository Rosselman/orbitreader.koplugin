--[[--
orbit_sysmenu: BookOrbit-styled 3-tab reader & system menu (`Book · Device · System`).

Replaces KOReader's stock ReaderMenu / TouchMenu via the unified `ui.menu`
instance hook in `main.lua`, extending `InputContainer` and acting directly
as a `touchmenu_instance`-compatible shim (ARCHITECTURE.md §10.2).

  * Book tab: title/author + `← BookOrbit`, `This book`, `Sync now`, plus
    curated 1-tap reader tools matched dynamically to live modules/items.
  * Device tab: Frontlight & Warmth status, Night Mode, Full E Ink Refresh,
    Screen Rotation, Wi-Fi, SSH Server (when installed), OrbitReader Settings.
  * System tab: dynamic paginated drill-down explorer over
    `ui.menu.tab_item_table` with breadcrumbs, exact TouchMenu tap/hold
    priority, `.item_table` reassignment sync, `Stock Menu…`,
    `KOReader File Browser` escape, `Sleep`, `Restart`, and `Exit`.
]]

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local OrbitList = require("orbit_list_ui")
local Theme = require("orbit_theme")

local function frontlightMod()
    local ok, mod = pcall(require, "orbit_frontlight")
    if ok and type(mod) == "table" then return mod end
    return nil
end

local Screen = Device.screen
local INK = Theme.INK
local px = Theme.px
local hgroup = OrbitList.hgroup
local vgroup = OrbitList.vgroup
local inside = OrbitList.inside

local OrbitSysMenu = {}

local open_menus = setmetatable({}, { __mode = "k" })

local TAB_TITLES = {
    navi = _("Navigation"),
    typeset = _("Document & Style"),
    setting = _("Settings"),
    tools = _("Tools"),
    search = _("Search & Lookup"),
    main = _("KOReader"),
}
local TAB_ICONS = {
    navi = "orbit.list",
    typeset = "orbit.font",
    setting = "orbit.sliders",
    tools = "orbit.more",
    search = "orbit.search",
    main = "orbit.menu",
}

-- ----------------------------------------------------------------- helpers
local function callFn(fn, ...)
    if type(fn) ~= "function" then return nil, false end
    local ok, res = pcall(fn, ...)
    if ok then return res, true end
    logger.warn("orbitreader: menu callback error:", res)
    return nil, false
end

local function isItemEnabled(item)
    if type(item.enabled_func) == "function" then
        local v, ok = callFn(item.enabled_func)
        if ok then return v ~= false end
    end
    return item.enabled ~= false
end

local function isItemChecked(item)
    if type(item.checked_func) == "function" then
        local v, ok = callFn(item.checked_func)
        if ok then return v == true end
    end
    return item.checked == true
end

local function isItemCheckable(item)
    return item.checked_func ~= nil or item.checked ~= nil
end

local function itemText(item)
    local t
    if type(item.text_func) == "function" then
        local v, ok = callFn(item.text_func)
        if ok and v ~= nil then t = tostring(v) end
    end
    if not t then t = tostring(item.text or "") end
    if type(item.text_star_func) == "function" then
        local s, ok = callFn(item.text_star_func)
        if ok and s then t = t .. "  \u{2605}" end
    end
    return t
end

local function filterItems(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for _i, item in ipairs(raw) do
        if type(item) == "table" and item.text ~= "KOMenu:separator" then
            table.insert(out, item)
        end
    end
    return out
end

local function hasSubmenu(item)
    return type(item.sub_item_table_func) == "function"
        or (type(item.sub_item_table) == "table" and #item.sub_item_table > 0)
end

local function resolveSubmenu(item)
    if type(item.sub_item_table_func) == "function" then
        local sub, ok = callFn(item.sub_item_table_func)
        if ok and type(sub) == "table" then return sub end
        return nil
    end
    if type(item.sub_item_table) == "table" then
        return item.sub_item_table
    end
    return nil
end

local function findMenuItem(tab_item_table, want_id, want_text, depth, seen)
    if type(tab_item_table) ~= "table" or (depth or 0) > 6 then return nil end
    seen = seen or {}
    if seen[tab_item_table] then return nil end
    seen[tab_item_table] = true
    for _i, node in ipairs(tab_item_table) do
        if type(node) == "table" then
            if want_id and node.id == want_id then return node end
            if want_text and node.text == want_text then return node end
            if type(node.sub_item_table) == "table" then
                local hit = findMenuItem(node.sub_item_table, want_id, want_text, (depth or 0) + 1, seen)
                if hit then return hit end
            end
        end
    end
    return nil
end

local function ensureMenuTable(ui)
    local menu = ui and ui.menu
    if not menu then return {} end
    -- One-shot invariant: never call setUpdateItemTable() while tab_item_table is non-nil.
    if menu.tab_item_table == nil and type(menu.setUpdateItemTable) == "function" then
        local ok, err = pcall(menu.setUpdateItemTable, menu)
        if not ok then logger.warn("orbitreader: setUpdateItemTable failed:", err) end
    end
    return menu.tab_item_table or {}
end

local function frontlightStatusText()
    local ok, powerd = pcall(Device.getPowerDevice, Device)
    if not ok or type(powerd) ~= "table" then return "" end
    local on = false
    if type(powerd.isFrontlightOn) == "function" then
        local ok_on, v = pcall(powerd.isFrontlightOn, powerd)
        on = ok_on and v == true
    end
    if not on then return _("Off") end
    local ok_i, cur = pcall(powerd.frontlightIntensity, powerd)
    if ok_i and type(cur) == "number" and type(powerd.fl_min) == "number" and type(powerd.fl_max) == "number"
        and powerd.fl_max > powerd.fl_min then
        local pct = math.floor(((cur - powerd.fl_min) / (powerd.fl_max - powerd.fl_min)) * 100 + 0.5)
        return tostring(Theme.clamp(pct, 0, 100)) .. "%"
    end
    return _("On")
end

local function isWifiOn()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and type(NetworkMgr) == "table" and type(NetworkMgr.isWifiOn) == "function" then
        local ok2, v = pcall(NetworkMgr.isWifiOn, NetworkMgr)
        if ok2 then return v == true end
    end
    return false
end

local function toggleWifi(ui)
    if ui.networklistener then
        ui:handleEvent(Event:new("ToggleWifi"))
        return
    end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not (ok and type(NetworkMgr) == "table") then return end
    pcall(function()
        if NetworkMgr:isWifiOn() then
            NetworkMgr:toggleWifiOff(nil, true)
        else
            NetworkMgr:toggleWifiOn(nil, nil, true)
        end
    end)
end

local function bookMeta(ui)
    local props = ui.doc_props or {}
    local title = props.display_title or props.title
    if not title or title == "" then
        local f = ui.document and ui.document.file or ""
        title = tostring(f):match("([^/]+)$") or _("Current book")
    end
    local author = props.authors or ""
    return tostring(title), tostring(author)
end

local function bookSubtitle(ui, author)
    local ok_c, cur = pcall(function() return ui:getCurrentPage() end)
    local ok_t, total = pcall(function() return ui.document:getPageCount() end)
    if ok_c and type(cur) == "number" and ok_t and type(total) == "number" and total > 0 then
        local pct = math.floor(Theme.clamp(cur / total, 0, 1) * 100 + 0.5)
        if author ~= "" then
            return author .. " · " .. tostring(pct) .. "%"
        end
        return string.format(_("p. %d / %d · %d%%"), cur, total, pct)
    end
    return author
end

local function showInfo(text)
    if type(text) == "string" and text ~= "" then
        UIManager:show(InfoMessage:new{ text = text })
    end
end

local function rectsEqual(a, b)
    if a == b then return true end
    if not a or not b then return false end
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h
end

-- Fixed-size top container so multi-page tabs keep constant outer height.
local TopBox = InputContainer:extend{ width = 0, height = 0 }
function TopBox:getSize() return Geom:new{ w = self.width, h = self.height } end
function TopBox:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    if self[1] then self[1]:paintTo(bb, x, y) end
end

-- ----------------------------------------------------------------- SysMenu
local SysMenu = InputContainer:extend{
    covers_fullscreen = false,
    ui = nil,
    plugin = nil,
    palette = nil,
    anchor = "top",
    backdrop = true,
    backdrop_bb = nil,
    active_tab = 2, -- 1=Book (when non-empty), 2=Device (default), 3=System
    page = 1,
    tab_item_table = nil,
    item_table = nil,
    nav_stack = nil,
    show_parent = nil,
    card = nil,
    card_rect = nil,
    hits = nil,
    tracks = nil,
    plan = nil,
    _closed = false,
    _scrub_target = nil,
    _preview_brightness = nil,
    _preview_warmth = nil,
}

function SysMenu:init()
    self.palette = self.palette or Theme.palette()
    self.show_parent = self
    self.nav_stack = self.nav_stack or {}
    self.tab_item_table = ensureMenuTable(self.ui)
    self:_syncItemTable()

    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.hits = {}
    self.tracks = {}
    if self.backdrop then
        self.backdrop_bb = OrbitList.captureBackdrop(sw, sh)
    end

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        Pan = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back }, doc = "back or close" },
        }
        if Device.input.group.PgFwd then
            self.key_events.PageNext = { { Device.input.group.PgFwd }, doc = "next page" }
        end
        if Device.input.group.PgBack then
            self.key_events.PagePrev = { { Device.input.group.PgBack }, doc = "previous page" }
        end
    end

    self:build()
end

function SysMenu:_syncItemTable()
    if self.active_tab == 3 and #self.nav_stack > 0 then
        self.item_table = self.nav_stack[#self.nav_stack].items
    else
        self.item_table = nil
    end
end

function SysMenu:getState()
    local titles = {}
    for i, frame in ipairs(self.nav_stack) do
        titles[i] = frame.title
    end
    return { tab = self.active_tab, nav_titles = titles }
end

function SysMenu:_restoreState(state)
    if type(state) ~= "table" then return end
    if type(state.tab) == "number" then
        self.active_tab = Theme.clamp(state.tab, 1, 3)
    end
    if self.active_tab == 3 and type(state.nav_titles) == "table" and #state.nav_titles > 0 then
        local first_title = state.nav_titles[1]
        for _i, tab in ipairs(self.tab_item_table) do
            if type(tab) == "table" and #tab > 0 then
                local label = TAB_TITLES[tab.id] or tab.title or tab.id
                if label == first_title then
                    self.nav_stack = { { title = label, items = tab } }
                    break
                end
            end
        end
        self:_syncItemTable()
    end
end

-- -------------------------------------------------- touchmenu_instance API
function SysMenu:updateItems(target_page, target_item_id)
    if self._closed then return end
    -- Detect if a third-party plugin reassigned self.item_table in place.
    if self.active_tab == 3 and #self.nav_stack > 0 then
        local top = self.nav_stack[#self.nav_stack]
        if self.item_table and top.items ~= self.item_table then
            top.items = self.item_table
        end
    end
    if type(target_page) == "number" then
        self.page = math.max(1, target_page)
    elseif target_item_id ~= nil and self.active_tab == 3 and #self.nav_stack > 0 then
        local visible = filterItems(self.nav_stack[#self.nav_stack].items)
        for i, item in ipairs(visible) do
            if item.menu_item_id == target_item_id then
                self._want_item_index = i
                break
            end
        end
    end
    self:_refresh()
end

function SysMenu:closeMenu()
    self:close()
end

function SysMenu:close_callback()
    self:closeMenu()
end

function SysMenu:_isTopWindow()
    if self._closed then return false end
    if UIManager.getTopmostVisibleWidget then
        local top = UIManager:getTopmostVisibleWidget()
        return top == nil or top == self
    elseif UIManager.top then
        local top = UIManager:top()
        return top == nil or top == self
    end
    return true
end

function SysMenu:backToUpperMenu(no_close)
    if self._closed then return end
    if #self.nav_stack > 0 then
        table.remove(self.nav_stack)
        local top = self.nav_stack[#self.nav_stack]
        if top and type(top.items) == "table" and top.items.needs_refresh and type(top.items.refresh_func) == "function" then
            local fresh, ok = callFn(top.items.refresh_func)
            top.items.needs_refresh = nil
            if ok and type(fresh) == "table" then top.items = fresh end
        end
        self:_syncItemTable()
        self.page = 1
        self:_refresh()
    elseif not no_close then
        self:closeMenu()
    end
end

function SysMenu:switchMenuTab(tab_num)
    if self._closed then return end
    local n = Theme.clamp(tonumber(tab_num) or 1, 1, 3)
    if n == self.active_tab and (n ~= 3 or #self.nav_stack == 0) then return end
    self.active_tab = n
    self.page = 1
    if n ~= 3 then self.nav_stack = {} end
    self:_syncItemTable()
    self:_refresh()
end

function SysMenu:pushSubmenu(title, items)
    if type(items) ~= "table" or #items == 0 then return false end
    self.active_tab = 3
    table.insert(self.nav_stack, { title = tostring(title or ""), items = items })
    self.item_table = items
    self.page = 1
    if type(items.open_on_menu_item_id_func) == "function" then
        local target_id, ok = callFn(items.open_on_menu_item_id_func)
        if ok and target_id ~= nil then
            local visible = filterItems(items)
            for i, it in ipairs(visible) do
                if it.menu_item_id == target_id then
                    self._want_item_index = i
                    break
                end
            end
        end
    end
    self:_refresh()
    return true
end

function SysMenu:popToDepth(depth)
    if depth >= #self.nav_stack then return end
    while #self.nav_stack > depth do
        table.remove(self.nav_stack)
    end
    local top = self.nav_stack[#self.nav_stack]
    if top and type(top.items) == "table" and top.items.needs_refresh and type(top.items.refresh_func) == "function" then
        local fresh, ok = callFn(top.items.refresh_func)
        top.items.needs_refresh = nil
        if ok and type(fresh) == "table" then top.items = fresh end
    end
    self:_syncItemTable()
    self.page = 1
    self:_refresh()
end

-- ------------------------------------------------------------- row lists
function SysMenu:_bookRows()
    local rows = {}
    local matched = {
        { id = "go_to", icon = "orbit.arrow-left", label = _("Go to Page") },
        { id = "page_browser", icon = "orbit.list", label = _("Page Browser") },
        { id = "book_map", icon = "orbit.book", label = _("Book Map") },
        { id = "skim_to", icon = "orbit.sliders", label = _("Skim Document") },
        { id = "book_info", icon = "orbit.note", label = _("Document Info") },
        { id = "book_status", icon = "orbit.note", label = _("Book Status") },
        { id = "statistics", icon = "orbit.list", label = _("Reading Statistics") },
        { id = "autoturn", icon = "orbit.refresh", label = _("Autoturn") },
    }
    for _i, spec in ipairs(matched) do
        local item = findMenuItem(self.tab_item_table, spec.id)
        if item and isItemEnabled(item) then
            table.insert(rows, {
                kind = "sys_item", icon = spec.icon, label = spec.label, item = item,
            })
        end
    end
    return rows
end

function SysMenu:_deviceRows()
    local ui = self.ui
    local rows = {}
    table.insert(rows, {
        kind = "curated", icon = "orbit.moon", label = _("Night Mode"),
        checkable = true,
        checked = G_reader_settings ~= nil and G_reader_settings:isTrue("night_mode"),
        run = function()
            ui:handleEvent(Event:new("ToggleNightMode"))
            self:updateItems()
        end,
    })
    table.insert(rows, {
        kind = "curated", icon = "orbit.refresh", label = _("Full E Ink Refresh"),
        run = function()
            self:closeMenu()
            if Screen.refreshFull then
                pcall(Screen.refreshFull, Screen, 0, 0, Screen:getWidth(), Screen:getHeight())
            end
        end,
    })
    local rot = findMenuItem(self.tab_item_table, "screen_rotation")
    if rot then
        table.insert(rows, { kind = "sys_item", icon = "orbit.sliders", label = _("Screen Rotation"), item = rot })
    end
    if Device.hasWifiToggle and Device:hasWifiToggle() then
        local wifi_on = isWifiOn()
        table.insert(rows, {
            kind = "curated", icon = wifi_on and "orbit.wifi" or "orbit.wifi-off",
            label = _("Wi-Fi"),
            checkable = true,
            checked = wifi_on,
            run = function()
                toggleWifi(ui)
                self:updateItems()
            end,
        })
    end
    local ssh = findMenuItem(self.tab_item_table, "ssh")
    if ssh then
        table.insert(rows, { kind = "sys_item", icon = "orbit.globe", label = _("SSH Server"), item = ssh })
    end
    local orbit_item = findMenuItem(self.tab_item_table, "orbitreader", "OrbitReader")
    if orbit_item and hasSubmenu(orbit_item) then
        table.insert(rows, {
            kind = "curated", icon = "orbit.style", label = _("OrbitReader Settings"),
            has_sub = true,
            run = function()
                local sub = resolveSubmenu(orbit_item)
                if sub and #sub > 0 then self:pushSubmenu(_("OrbitReader"), sub) end
            end,
        })
    end
    return rows
end

function SysMenu:_systemRootRows()
    local plugin = self.plugin
    local rows = {}
    for i, tab in ipairs(self.tab_item_table) do
        if type(tab) == "table" and #tab > 0 then
            local label = TAB_TITLES[tab.id] or tab.title or tab.id or ("Menu " .. i)
            local icon = TAB_ICONS[tab.id] or "orbit.menu"
            table.insert(rows, {
                kind = "sys_tab", icon = icon, label = label, tab = tab,
            })
        end
    end
    table.insert(rows, {
        kind = "curated", icon = "orbit.book", label = _("KOReader File Browser"),
        run = function()
            self:closeMenu()
            if plugin and plugin.openFileBrowserEscape then plugin:openFileBrowserEscape() end
        end,
    })
    if Device.canSuspend and Device:canSuspend() then
        table.insert(rows, {
            kind = "curated", icon = "orbit.moon", label = _("Sleep"),
            run = function() self:closeMenu(); UIManager:suspend() end,
        })
    end
    if Device.canRestart and Device:canRestart() then
        table.insert(rows, {
            kind = "curated", icon = "orbit.refresh", label = _("Restart KOReader"),
            run = function() self:closeMenu(); UIManager:broadcastEvent(Event:new("Restart")) end,
        })
    end
    table.insert(rows, {
        kind = "curated", icon = "orbit.power", label = _("Exit KOReader"),
        run = function() self:closeMenu(); UIManager:broadcastEvent(Event:new("Exit")) end,
    })
    return rows
end

function SysMenu:_activeRows()
    if self.active_tab == 1 then return self:_bookRows(), false end
    if self.active_tab == 2 then return self:_deviceRows(), false end
    if #self.nav_stack > 0 then
        return filterItems(self.nav_stack[#self.nav_stack].items), true
    end
    return self:_systemRootRows(), false
end

-- ------------------------------------------------------------ rendering
function SysMenu:freeCard()
    if self.card and self.card.free then self.card:free() end
    self.card = nil
end

function SysMenu:_renderPillGrid(entries, inner_w, hits)
    local p = self.palette
    local gap = px(8)
    local col_w = math.floor((inner_w - gap) / 2)
    local rows = {}
    local i = 1
    while i <= #entries do
        local left = entries[i]
        local right = entries[i + 1]
        local row_widgets = {}
        local function makePill(entry, pw)
            local is_toggle = (entry.checkable == true)
            local is_active = is_toggle and (entry.checked == true)
            local action
            if entry.kind == "curated" then
                action = { kind = "curated", label = entry.label, run = entry.run }
            elseif entry.kind == "sys_item" then
                action = { kind = "sys_item", item = entry.item }
            elseif entry.kind == "sys_tab" then
                action = { kind = "sys_tab", tab = entry.tab }
            end
            return Theme.pill{
                palette = p,
                hits = hits,
                h = 40,
                w = pw,
                s = 12,
                pad_x = 10,
                icon = entry.icon,
                icon_size = 16,
                label = entry.label,
                active = is_active,
                enabled = (entry.kind ~= "sys_item") or isItemEnabled(entry.item),
                action = action,
            }
        end
        if right then
            table.insert(row_widgets, makePill(left, col_w))
            table.insert(row_widgets, HorizontalSpan:new{ width = gap })
            table.insert(row_widgets, makePill(right, inner_w - col_w - gap))
        else
            table.insert(row_widgets, makePill(left, inner_w))
        end
        if #rows > 0 then
            table.insert(rows, VerticalSpan:new{ width = gap })
        end
        table.insert(rows, hgroup(row_widgets, "center"))
        i = i + 2
    end
    return vgroup(rows, "left")
end

function SysMenu:_renderRow(entry, is_raw_item, row_w, row_h, hits)
    local p = self.palette
    local icon, label, value, checkable, checked, is_radio, enabled, has_sub, has_check_cb

    if is_raw_item then
        enabled = isItemEnabled(entry)
        label = itemText(entry)
        checkable = isItemCheckable(entry)
        checked = checkable and isItemChecked(entry)
        is_radio = entry.radio == true
        has_sub = hasSubmenu(entry)
        has_check_cb = type(entry.checkmark_callback) == "function"
    else
        enabled = true
        icon = entry.icon
        label = entry.label
        value = entry.value
        if entry.kind == "sys_item" then
            local it = entry.item
            enabled = isItemEnabled(it)
            checkable = isItemCheckable(it)
            checked = checkable and isItemChecked(it)
            is_radio = it.radio == true
            has_sub = hasSubmenu(it)
            has_check_cb = type(it.checkmark_callback) == "function"
        else
            checkable = entry.checkable == true
            checked = entry.checked == true
            has_sub = entry.kind == "sys_tab" or entry.has_sub == true
        end
    end

    local left_items = {}
    local lead_w = 0
    if icon then
        table.insert(left_items, Theme.icon(icon, px(18)))
        table.insert(left_items, HorizontalSpan:new{ width = px(10) })
        lead_w = lead_w + px(28)
    end
    if checkable then
        local box_d = px(22)
        local badge = Theme.RoundedBox:new{
            width = box_d, height = box_d,
            radius = is_radio and math.floor(box_d / 2) or px(6),
            bg = checked and p.active_bg or p.pill_bg,
            border = checked and 0 or Theme.line(),
            border_col = INK.g6,
            align = "center", valign = "center",
            checked and Theme.icon("orbit.check", px(14), { invert = true }) or Theme.span(0),
        }
        if is_raw_item and has_check_cb and enabled then
            table.insert(left_items, Theme.hit(badge, { kind = "sys_check", item = entry }, hits, true))
        else
            table.insert(left_items, badge)
        end
        table.insert(left_items, HorizontalSpan:new{ width = px(10) })
        lead_w = lead_w + box_d + px(10)
    end

    local right_items = {}
    local right_w = 0
    if value and value ~= "" then
        local vt = Theme.text(value, { s = 12, b = true, col = p.muted })
        table.insert(right_items, vt)
        right_w = right_w + vt:getSize().w
    end
    if has_sub then
        if right_w > 0 then
            table.insert(right_items, HorizontalSpan:new{ width = px(6) })
            right_w = right_w + px(6)
        end
        table.insert(right_items, Theme.icon("orbit.chevron-right", px(16)))
        right_w = right_w + px(16)
    end

    local text_max = math.max(px(60), row_w - lead_w - right_w - px(12))
    table.insert(left_items, Theme.text(label, {
        s = 14, b = (checked == true and is_radio), col = enabled and p.fg or p.disabled, max_w = text_max,
    }))
    local left_grp = hgroup(left_items, "center")
    local spacer = math.max(px(8), row_w - left_grp:getSize().w - right_w)
    local row_items = { left_grp, HorizontalSpan:new{ width = spacer } }
    for _i, w in ipairs(right_items) do table.insert(row_items, w) end

    local box = Theme.RoundedBox:new{
        width = row_w, height = row_h,
        radius = 0,
        bg = nil,
        border = 0,
        padding_h = 0, padding_v = 0,
        align = "left", valign = "center",
        hgroup(row_items, "center"),
    }
    local action = is_raw_item and { kind = "sys_tap", item = entry } or entry
    -- Keep hit active even on disabled raw items so hold can display help_text.
    return Theme.hit(box, action, hits, true)
end

function SysMenu:_wrapGroupCard(inner, row_widgets, has_icons)
    local p = self.palette
    local group_border = (p.style == "soft") and 0 or Theme.line()
    local group_pad = px(14)
    local row_w = inner - 2 * (group_pad + group_border)
    local inset = has_icons and px(28) or 0
    local children = {}
    for i, w in ipairs(row_widgets) do
        if i > 1 then
            if inset > 0 then
                table.insert(children, hgroup({
                    HorizontalSpan:new{ width = inset },
                    Theme.divider(math.max(1, row_w - inset), INK.gb),
                }, "center"))
            else
                table.insert(children, Theme.divider(row_w, INK.gb))
            end
        end
        table.insert(children, w)
    end
    return Theme.RoundedBox:new{
        width = inner,
        radius = px(12),
        bg = INK.white,
        border = group_border,
        border_col = INK.g8,
        padding_h = group_pad,
        padding_v = 0,
        align = "left",
        valign = "top",
        vgroup(children, "left"),
    }
end

function SysMenu:build()
    local prev_rect = self.card_rect and self.card_rect:copy() or nil
    self:freeCard()
    self.hits = {}
    self.tracks = {}

    local p = self.palette
    local ui = self.ui
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen.w, self.dimen.h = sw, sh
    local m = Theme.margin()
    local wide = Theme.metrics().LW >= 700
    local pad, pad_v = p.pad, px(14)
    local border = Theme.firm()
    local border_col = (p.style == "soft") and INK.g8 or INK.black
    local card_w, sx, sy, top_only, bottom_only
    if wide then
        card_w = math.min(px(560), sw - 2 * m)
        sx = math.floor((sw - card_w) / 2)
        sy = px(24)
        top_only = false
        bottom_only = false
    else
        card_w, sx, sy = sw, 0, 0
        top_only = false
        bottom_only = true
    end
    local v_borders = (top_only or bottom_only) and border or (2 * border)
    local inner = card_w - 2 * (pad + border)
    local max_h = math.floor(sh * 0.85)
    local gap = px(10)

    -- BookOrbit-matched header row: title + subtitle | statusCluster + close (no duplicate search icon).
    local right_grp = hgroup({
        Theme.statusCluster(ui, { palette = p }),
        HorizontalSpan:new{ width = px(6) },
        Theme.pill{
            palette = p, hits = self.hits, h = 34, w = px(34), kind = "ghost",
            icon = "orbit.close", icon_size = 18, action = { kind = "close" },
        },
    }, "center")
    local right_w = right_grp:getSize().w

    local b_title, b_author = bookMeta(ui)
    local b_sub = bookSubtitle(ui, b_author)
    local title_w = math.max(px(60), inner - right_w - px(8))
    local left_parts = { Theme.text(b_title, { s = 17, b = true, col = p.fg, max_w = title_w }) }
    if b_sub ~= "" then
        table.insert(left_parts, VerticalSpan:new{ width = px(2) })
        table.insert(left_parts, Theme.text(b_sub, { s = 12, col = p.muted, max_w = title_w }))
    end
    local left_blk = vgroup(left_parts, "left")
    local header = hgroup({
        left_blk,
        HorizontalSpan:new{ width = math.max(px(8), inner - left_blk:getSize().w - right_w) },
        right_grp,
    }, "center")

    -- Collapse Book tab cleanly when no non-HUD book utilities remain.
    local book_rows = self:_bookRows()
    local has_book_tab = #book_rows > 0
    if (not has_book_tab) and self.active_tab == 1 then
        self.active_tab = 2
    end
    local tab_items, tab_map, selected_seg
    if has_book_tab then
        tab_items = { { label = _("Book") }, { label = _("Device") }, { label = _("System") } }
        tab_map = { 1, 2, 3 }
        selected_seg = self.active_tab
    else
        tab_items = { { label = _("Device") }, { label = _("System") } }
        tab_map = { 2, 3 }
        selected_seg = (self.active_tab == 3) and 2 or 1
    end
    local tabs = Theme.segmented{
        palette = p, w = inner, h = 38, s = 13, hits = self.hits,
        selected = selected_seg,
        items = tab_items,
        action_for = function(i) return { kind = "tab", index = tab_map[i] } end,
    }
    local parts = {
        header,
        VerticalSpan:new{ width = gap },
        tabs,
    }
    local chrome_h = 2 * pad_v + v_borders + header:getSize().h + gap + tabs:getSize().h + gap

    -- BookOrbit action pill bar (visible across tabs right below the segmented bar).
    local bo_avail = self.plugin and self.plugin.Bridge and self.plugin.Bridge.available and self.plugin.Bridge.available(ui)
    local bo_bar = nil
    if bo_avail then
        local bgap = px(8)
        local has_sync = self.plugin.Bridge.syncBook ~= nil
        local cols = has_sync and 3 or 2
        local bw = math.floor((inner - (cols - 1) * bgap) / cols)
        local bo_items = {
            Theme.pill{
                palette = p, hits = self.hits, h = 36, w = bw, s = 12, pad_x = 8,
                icon = "orbit.arrow-left", icon_size = 15, label = _("BookOrbit"),
                action = { kind = "bo_dashboard" },
            },
            HorizontalSpan:new{ width = bgap },
            Theme.pill{
                palette = p, hits = self.hits, h = 36,
                w = has_sync and bw or (inner - bw - bgap),
                s = 12, pad_x = 8,
                icon = "orbit.book", icon_size = 15, label = _("This book"),
                action = { kind = "bo_thisbook" },
            },
        }
        if has_sync then
            table.insert(bo_items, HorizontalSpan:new{ width = bgap })
            table.insert(bo_items, Theme.pill{
                palette = p, hits = self.hits, h = 36,
                w = inner - 2 * bw - 2 * bgap,
                s = 12, pad_x = 8,
                icon = "orbit.sync", icon_size = 15, label = _("Sync"),
                action = { kind = "bo_sync" },
            })
        end
        bo_bar = hgroup(bo_items, "center")
    elseif self.plugin and self.plugin.Bridge then
        bo_bar = Theme.pill{
            palette = p, hits = self.hits, h = 36, w = inner, s = 12, pad_x = 12,
            icon = "orbit.arrow-left", icon_size = 15, label = _("BookOrbit"),
            action = { kind = "bo_dashboard" },
        }
    end
    if bo_bar then
        table.insert(parts, VerticalSpan:new{ width = px(8) })
        table.insert(parts, bo_bar)
        chrome_h = chrome_h + bo_bar:getSize().h + px(8)
    end

    -- Inline BookOrbit Frontlight & Warmth sliders at top of Device tab.
    if self.active_tab == 2 then
        local Fl = frontlightMod()
        if Fl and Fl.buildInlineCard and Fl.isAvailable and Fl.isAvailable(ui, self.plugin) then
            local fl_card = Fl.buildInlineCard(ui, self.plugin, inner, p, self.hits, self.tracks, {
                title_size = 14,
                show_close = false,
                preview_brightness = self._preview_brightness,
                preview_warmth = self._preview_warmth,
            })
            if fl_card then
                table.insert(parts, VerticalSpan:new{ width = gap })
                table.insert(parts, fl_card)
                chrome_h = chrome_h + fl_card:getSize().h + gap
            end
        end
    end

    -- Optional System drill-down breadcrumb bar.
    if self.active_tab == 3 and #self.nav_stack > 0 then
        local crumbs = {
            Theme.pill{
                palette = p, hits = self.hits, h = 30, s = 12, pad_x = 10, kind = "soft",
                label = _("System"), action = { kind = "crumb", depth = 0 },
            },
        }
        for d, frame in ipairs(self.nav_stack) do
            table.insert(crumbs, HorizontalSpan:new{ width = px(4) })
            table.insert(crumbs, Theme.text("›", { s = 13, col = p.muted }))
            table.insert(crumbs, HorizontalSpan:new{ width = px(4) })
            table.insert(crumbs, Theme.pill{
                palette = p, hits = self.hits, h = 30, s = 12, pad_x = 10,
                kind = (d == #self.nav_stack) and "outline" or "soft",
                label = frame.title,
                action = { kind = "crumb", depth = d },
            })
        end
        local crumb_bar = hgroup(crumbs, "center")
        table.insert(parts, VerticalSpan:new{ width = gap })
        table.insert(parts, crumb_bar)
        chrome_h = chrome_h + crumb_bar:getSize().h + gap
    end

    table.insert(parts, VerticalSpan:new{ width = gap })

    local rows, is_raw = self:_activeRows()
    local row_h, div_h = px(48), Theme.hair()
    local group_border = (p.style == "soft") and 0 or Theme.line()
    local group_pad = px(14)
    local row_w = inner - 2 * (group_pad + group_border)
    local pager_h = px(52)
    local max_body_h = math.max(px(96), max_h - chrome_h)
    self.plan = OrbitList.packUniform(#rows, math.max(row_h, max_body_h - 2 * group_border), row_h, div_h, pager_h)

    if self._want_item_index then
        self.page = OrbitList.pageForIndex(self.plan, self._want_item_index)
        self._want_item_index = nil
    end
    self.page = Theme.clamp(self.page or 1, 1, math.max(1, self.plan.page_count))

    local body
    if #rows == 0 then
        body = OrbitList.buildEmpty(_("No items"), nil, inner, p)
    elseif not is_raw and (self.active_tab == 1 or self.active_tab == 2) then
        -- Compact 2-column BookOrbit pill grid (zero square checkboxes).
        body = self:_renderPillGrid(rows, inner, self.hits)
    else
        local first, last = OrbitList.pageRange(self.plan, self.page)
        local has_icons = not is_raw
        local can_split = (self.active_tab == 3 and #self.nav_stack == 0 and not self.plan.has_pager)
        if can_split then
            local tabs_grp, util_entries = {}, {}
            for i = first, last do
                if rows[i].kind == "sys_tab" then
                    table.insert(tabs_grp, self:_renderRow(rows[i], false, row_w, row_h, self.hits))
                else
                    table.insert(util_entries, rows[i])
                end
            end
            if #tabs_grp > 0 and #util_entries > 0 then
                body = vgroup({
                    self:_wrapGroupCard(inner, tabs_grp, has_icons),
                    VerticalSpan:new{ width = px(10) },
                    self:_renderPillGrid(util_entries, inner, self.hits),
                }, "left")
            end
        end
        if not body then
            local widgets = {}
            for i = first, last do
                table.insert(widgets, self:_renderRow(rows[i], is_raw, row_w, row_h, self.hits))
            end
            local card_grp = self:_wrapGroupCard(inner, widgets, has_icons)
            if self.plan.has_pager then
                body = TopBox:new{ width = inner, height = self.plan.body_h + 2 * group_border, card_grp }
            else
                body = card_grp
            end
        end
    end
    table.insert(parts, body)
    if self.plan.has_pager then
        table.insert(parts, VerticalSpan:new{ width = px(8) })
        table.insert(parts, OrbitList.buildPager(self.page, self.plan.page_count, inner, p, self.hits))
    end

    self.card = Theme.RoundedBox:new{
        width = card_w,
        radius = p.sheet_radius,
        bg = p.card_bg,
        border = border,
        border_col = border_col,
        padding_h = pad,
        padding_v = pad_v,
        align = "left",
        valign = "top",
        top_only = top_only,
        bottom_only = bottom_only,
        vgroup(parts, "left"),
    }
    local ch = math.min(self.card:getSize().h, max_h)
    self.card.height = ch
    self.card_rect = Geom:new{ x = sx, y = sy, w = card_w, h = ch }
    return prev_rect, self.card_rect
end

function SysMenu:_refresh()
    if self._closed then return end
    local prev_rect, new_rect = self:build()
    if rectsEqual(prev_rect, new_rect) then
        UIManager:setDirty(self, "partial", new_rect, Theme.dither())
    elseif self.backdrop_bb then
        local dirty_rect = prev_rect and prev_rect:combine(new_rect) or self.dimen
        UIManager:setDirty(self, "ui", dirty_rect, Theme.dither())
    else
        Theme.dirtyUnder(self.ui, prev_rect and prev_rect:combine(new_rect) or new_rect)
    end
end

function SysMenu:onSetDimensions()
    self.dimen.w, self.dimen.h = Screen:getWidth(), Screen:getHeight()
    if self.backdrop then
        OrbitList.freeBackdrop(self)
        self.backdrop_bb = OrbitList.captureBackdrop(self.dimen.w, self.dimen.h)
    end
    self:build()
    UIManager:setDirty(self, "ui", self.dimen, Theme.dither())
    return true
end

function SysMenu:paintTo(bb, x, y)
    x, y = x or 0, y or 0
    self.dimen = Geom:new{ x = x, y = y, w = Screen:getWidth(), h = Screen:getHeight() }
    if self.backdrop_bb and bb.blitFrom then
        bb:blitFrom(self.backdrop_bb, x, y, 0, 0, self.dimen.w, self.dimen.h)
    end
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

-- --------------------------------------------------- TouchMenu tap & hold
function SysMenu:_execSysTap(item)
    if self._closed or self._dispatching_callback or not self:_isTopWindow() then return end
    if not isItemEnabled(item) then return end
    -- Priority 2: tap_input / tap_input_func.
    local tap_spec = (type(item.tap_input_func) == "function" and callFn(item.tap_input_func)) or item.tap_input
    if type(tap_spec) == "table" then
        if not item.keep_menu_open then self:closeMenu() end
        if self.onInput then self:onInput(tap_spec) end
        return
    end
    -- Priority 3: sub_item_table / sub_item_table_func.
    local sub = resolveSubmenu(item)
    if type(sub) == "table" then
        if #sub > 0 then self:pushSubmenu(itemText(item), sub) end
        return
    end
    -- Priority 4: callback / callback_func.
    local cb = (type(item.callback_func) == "function" and callFn(item.callback_func)) or item.callback
    if type(cb) ~= "function" then return end
    local checkable = isItemCheckable(item) or item.radio == true
    local should_close_first = (not checkable) and (not item.keep_menu_open)
    self._dispatching_callback = true
    if should_close_first then
        self:closeMenu()
    end
    local ok, err = pcall(cb, self)
    if not ok then logger.warn("orbitreader: menu item callback failed:", err) end
    if UIManager.nextTick then
        UIManager:nextTick(function() self._dispatching_callback = nil end)
    else
        self._dispatching_callback = nil
    end
    if self._closed then return end
    if checkable then
        if not item.check_callback_updates_menu and not item.check_callback_closes_menu then
            self:updateItems()
        end
    end
end

function SysMenu:_execSysHold(item)
    if self._closed or self._dispatching_callback or not self:_isTopWindow() then return false end
    -- Disabled item: show help_text_func(self) or help_text, stay open.
    if not isItemEnabled(item) then
        local ht = (type(item.help_text_func) == "function" and callFn(item.help_text_func, self)) or item.help_text
        showInfo(ht)
        return true
    end
    -- Enabled Priority 1: hold_input / hold_input_func.
    local h_spec = (type(item.hold_input_func) == "function" and callFn(item.hold_input_func)) or item.hold_input
    if type(h_spec) == "table" then
        if item.hold_keep_menu_open == false then self:closeMenu() end
        if self.onInput then self:onInput(h_spec) end
        return true
    end
    -- Enabled Priority 2: hold_callback / hold_callback_func (2nd arg `item`!).
    local hcb = (type(item.hold_callback_func) == "function" and callFn(item.hold_callback_func)) or item.hold_callback
    if type(hcb) == "function" then
        self._dispatching_callback = true
        if item.hold_keep_menu_open == false then self:closeMenu() end
        local ok, err = pcall(hcb, self, item)
        if not ok then logger.warn("orbitreader: menu hold_callback failed:", err) end
        if UIManager.nextTick then
            UIManager:nextTick(function() self._dispatching_callback = nil end)
        else
            self._dispatching_callback = nil
        end
        return true
    end
    -- Enabled Priority 3: help_text_func(self) or help_text (nil = silent, e.g. ReaderFooter).
    if type(item.help_text_func) == "function" then
        local ht = callFn(item.help_text_func, self)
        showInfo(ht)
        return true
    end
    if item.help_text then
        showInfo(item.help_text)
        return true
    end
    return false
end

function SysMenu:turn(delta)
    if not self.plan or self.plan.page_count <= 1 then return false end
    local nxt = Theme.clamp(self.page + delta, 1, self.plan.page_count)
    if nxt == self.page then return true end
    self.page = nxt
    self:_refresh()
    return true
end

function SysMenu:onTap(_args, ges)
    if self._closed or self._dispatching_callback or not self:_isTopWindow() then return true end
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:closeMenu()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if not (hit and hit.action) then return true end
    local a = hit.action
    if a.kind == "close" then
        self:closeMenu()
    elseif a.kind == "bo_dashboard" then
        self:closeMenu()
        if self.plugin and self.plugin.Bridge then self.plugin.Bridge.openDashboard(self.ui) end
    elseif a.kind == "bo_thisbook" then
        self:closeMenu()
        if self.plugin and self.plugin.Bridge then self.plugin.Bridge.openThisBook(self.ui) end
    elseif a.kind == "bo_sync" then
        self:closeMenu()
        if self.plugin and self.plugin.Bridge and self.plugin.Bridge.syncBook then
            self.plugin.Bridge.syncBook(self.ui)
        end
    elseif a.kind == "tab" then
        self:switchMenuTab(a.index)
    elseif a.kind == "page" then
        self:turn(a.d)
    elseif a.kind == "crumb" then
        self:popToDepth(a.depth)
    elseif a.kind == "fl_toggle" then
        local Fl = frontlightMod()
        if Fl and Fl.toggle then
            Fl.toggle(self.ui, self.plugin)
            self:_refresh()
        end
    elseif a.kind == "fl_step" then
        local Fl = frontlightMod()
        if Fl then
            if a.target == "brightness" then
                Fl.stepBrightness(self.ui, self.plugin, a.delta)
            elseif a.target == "warmth" then
                Fl.stepWarmth(self.ui, self.plugin, a.delta)
            end
            self:_refresh()
        end
    elseif a.kind == "fl_track" then
        local Fl = frontlightMod()
        if Fl and Fl.pctFromTrackPos then
            local pct = Fl.pctFromTrackPos(self.tracks and self.tracks[a.target], pos.x)
            if pct ~= nil then
                if a.target == "brightness" then
                    Fl.setBrightnessPct(self.ui, self.plugin, pct)
                elseif a.target == "warmth" then
                    Fl.setWarmthPct(self.ui, self.plugin, pct)
                end
                self:_refresh()
            end
        end
    elseif a.kind == "curated" then
        if a.run then a.run() end
    elseif a.kind == "sys_tab" then
        local title = TAB_TITLES[a.tab.id] or a.tab.title or a.tab.id or _("Menu")
        self:pushSubmenu(title, a.tab)
    elseif a.kind == "sys_check" then
        -- Priority 1: checkmark_callback triggers instead of submenu open.
        if type(a.item.checkmark_callback) == "function" then
            callFn(a.item.checkmark_callback)
            self:updateItems()
        end
    elseif a.kind == "sys_item" then
        self:_execSysTap(a.item)
    elseif a.kind == "sys_tap" then
        self:_execSysTap(a.item)
    end
    return true
end

function SysMenu:onHold(_args, ges)
    if self._closed or self._dispatching_callback or not self:_isTopWindow() then return false end
    local pos = ges and ges.pos
    if not (pos and inside(self.card_rect, pos)) then return false end
    local hit = Theme.findHit(self.hits, pos)
    if not (hit and hit.action) then return false end
    local a = hit.action
    if a.kind == "fl_step" and a.edge ~= nil then
        local Fl = frontlightMod()
        if Fl then
            if a.target == "brightness" then
                Fl.setBrightnessPct(self.ui, self.plugin, a.edge)
            elseif a.target == "warmth" then
                Fl.setWarmthPct(self.ui, self.plugin, a.edge)
            end
            self:_refresh()
        end
        return true
    end
    if a.kind == "sys_tap" or a.kind == "sys_item" then
        return self:_execSysHold(a.item)
    end
    return false
end

function SysMenu:onPan(_args, ges)
    if self._closed or not self:_isTopWindow() then return true end
    local pos = ges and ges.pos
    if not (pos and self.tracks) then return true end
    if not self._scrub_target then
        local start = ges.start_pos or pos
        for target, wgt in pairs(self.tracks) do
            if inside(wgt.dimen, start) then
                self._scrub_target = target
                break
            end
        end
    end
    if not self._scrub_target then return true end
    local Fl = frontlightMod()
    local pct = Fl and Fl.pctFromTrackPos and Fl.pctFromTrackPos(self.tracks[self._scrub_target], pos.x)
    if pct ~= nil then
        if self._scrub_target == "brightness" and pct ~= self._preview_brightness then
            self._preview_brightness = pct
            self:_refresh()
        elseif self._scrub_target == "warmth" and pct ~= self._preview_warmth then
            self._preview_warmth = pct
            self:_refresh()
        end
    end
    return true
end

function SysMenu:onPanRelease(_args, ges)
    if self._scrub_target then
        local target = self._scrub_target
        self._scrub_target = nil
        local pos_x = ges and ges.pos and ges.pos.x
        local Fl = frontlightMod()
        local pct = (target == "brightness" and self._preview_brightness) or (target == "warmth" and self._preview_warmth)
        self._preview_brightness = nil
        self._preview_warmth = nil
        if Fl then
            if pct == nil and pos_x then
                pct = Fl.pctFromTrackPos(self.tracks and self.tracks[target], pos_x)
            end
            if pct ~= nil then
                if target == "brightness" then
                    Fl.setBrightnessPct(self.ui, self.plugin, pct)
                else
                    Fl.setWarmthPct(self.ui, self.plugin, pct)
                end
            end
        end
        self:_refresh()
    end
    return true
end

function SysMenu:onSwipe(_args, ges)
    if self._closed or not self:_isTopWindow() then return true end
    local dir = ges and ges.direction
    if dir == "west" then self:turn(1); return true end
    if dir == "east" then self:turn(-1); return true end
    if dir == "north" and inside(self.card_rect, ges and ges.pos) then
        self:closeMenu()
        return true
    end
    return true
end

function SysMenu:onClose()
    if self.active_tab == 3 and #self.nav_stack > 0 then
        self:backToUpperMenu(false)
    else
        self:closeMenu()
    end
    return true
end

function SysMenu:onPageNext() self:turn(1); return true end
function SysMenu:onPagePrev() self:turn(-1); return true end

function SysMenu:close()
    if self._closed then return end
    self._closed = true
    local had_backdrop = self.backdrop_bb ~= nil or self.backdrop == true
    local rect = (not had_backdrop) and self.card_rect and self.card_rect:copy() or nil
    if open_menus[self.ui] == self then open_menus[self.ui] = nil end
    if self.ui and self.ui.menu then
        self.ui.menu.last_tab_index = self.active_tab
        if type(self.ui.menu.onSaveSettings) == "function" then
            pcall(self.ui.menu.onSaveSettings, self.ui.menu)
        end
    end
    UIManager:close(self)
    if UIManager.setDirty then
        UIManager:setDirty("all", "flashui")
    elseif self.ui then
        Theme.dirtyUnder(self.ui, rect)
    end
end

function SysMenu:onCloseWidget()
    OrbitList.freeBackdrop(self)
    self:freeCard()
    if open_menus[self.ui] == self then open_menus[self.ui] = nil end
end

-- -------------------------------------------------------------- public API
function OrbitSysMenu.open(ui, plugin, initial_tab_or_state)
    if not (ui and ui.menu) then return nil end
    if plugin and plugin.closeAllSurfaces then
        pcall(plugin.closeAllSurfaces, plugin, "sysmenu")
    else
        OrbitSysMenu.close(ui)
    end
    OrbitSysMenu.close(ui)

    local tab = 2 -- Default to Device tab (Book tab holds only non-HUD utilities).
    local state = nil
    if type(initial_tab_or_state) == "table" then
        state = initial_tab_or_state
        tab = state.tab or 2
    elseif type(initial_tab_or_state) == "number" then
        tab = Theme.clamp(initial_tab_or_state, 1, 3)
    end

    local sm = SysMenu:new{
        ui = ui,
        plugin = plugin,
        palette = plugin and plugin:palette() or Theme.palette(),
        active_tab = tab,
    }
    if state then
        sm:_restoreState(state)
        sm:_refresh()
    end
    open_menus[ui] = sm
    UIManager:show(sm)
    return sm
end

function OrbitSysMenu.close(ui)
    local sm = open_menus[ui]
    if sm then
        open_menus[ui] = nil
        sm:close()
    end
end

function OrbitSysMenu.current(ui)
    return open_menus[ui]
end

return OrbitSysMenu
