--[[--
orbitreader: a reader-only BookOrbit-style chrome for KOReader.

  * strict ReaderUI gate (never runs in the File Manager or on Home)
  * own LuaSettings file (never G_reader_settings)
  * Gear-menu entries with live enable / disable
  * BookOrbitBridge: pcall-guarded, single-dispatch runtime bridge
  * reading cards (orbit_overlay) on a centre, wide or top tap zone
  * bottom settings sheet (orbit_configsheet) through an instance-level
    shadow of ReaderConfig:onShowConfigMenu
  * optional footer restyle (orbit_footer), instance-level and reversible
  * selection & highlight card (orbit_highlight) on ui.highlight
  * dictionary & Wikipedia sheet (orbit_dict) on ui.dictionary + ui.wikipedia
  * table of contents sheet (orbit_toc) on ui.toc
  * bookmarks & annotations sheet (orbit_bookmarks) on ui.bookmark
  * full-text search sheet & floating match steppers (orbit_search) on ui.search
  * frontlight & warmth card (orbit_frontlight) on ui.devicelistener
  * 3-tab BookOrbit client & system menu (orbit_sysmenu) on unified ui.menu hook
  * dedicated BookOrbit client mode (onHome + ui.status.openFileBrowser)

See ARCHITECTURE.md for the audited contracts behind each choice.
]]

local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Theme = require("orbit_theme")

-- ------------------------------------------------------------------ helpers
--- Optional module loader: a broken module must never take the reader down.
local module_cache = {}
local function loadModule(name)
    local cached = module_cache[name]
    if cached ~= nil then return cached or nil end
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then
        module_cache[name] = mod
        return mod
    end
    if not ok and not tostring(mod):find("module '" .. name .. "' not found", 1, true) then
        logger.warn("orbitreader: failed to load", name, mod)
    end
    module_cache[name] = false
    return nil
end

local function notice(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 2 })
end

-- --------------------------------------------------------------- settings
local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/orbitreader.lua"

local DEFAULTS = {
    overlay_enabled = true,   -- tap opens the orbit reading cards
    tap_zone = "center",      -- center | wide | top
    card_style = "outline",   -- outline | soft
    config_sheet = true,      -- replace the stock bottom ConfigDialog
    custom_footer = true,     -- restyle the persistent reading footer
    footer_item_icons = true, -- show crisp pure-Blitbuffer mini-icons on footer items
    footer_position = "bottom", -- bottom | top | both
    top_bar_left = "author_title", -- author_title | book_title | chapter_title | title_chapter | none
    top_bar_right_status = true,   -- battery + bold clock on dual top bar
    top_bar_divider = false,       -- optional 1px hairline under top bar
    top_progress_bar = "book",     -- book | chapter | off (X4 Pro top progress bar in dual mode)
    top_progress_style = "pill",   -- pill | thick | thin
    top_progress_ticks = false,    -- show chapter ticks on top progress bar (book mode)
    dedup_bottom_status = true,    -- hide battery & clock on bottom bar when shown on top
    dedup_bottom_progress = true,  -- hide bottom progress bar when shown on dual top bar
    hide_bars_on_hud = true,       -- suppress passive top/bottom status bars while center HUD is open
    highlight_menu = true,    -- replace text-selection & highlight popups
    dict_sheet = true,        -- replace dictionary & Wikipedia popups
    toc_sheet = true,         -- replace Table of Contents with BookOrbit sheet
    bookmarks_sheet = true,   -- replace Bookmarks & annotations browser
    search_sheet = true,      -- replace full-text search results & match steppers
    bookmarks_filter = "all", -- all | highlight | note | bookmark
    bookmarks_sort = "book",  -- book | recent
    sys_menu = true,          -- replace ReaderMenu / TouchMenu with OrbitSysMenu
    frontlight_card = true,   -- replace FrontLightWidget via ui.devicelistener
    client_mode = true,       -- route Home / FileManager requests to BookOrbit
    frontlight_driver = "auto", -- auto | powerd | onyx_sdk | onyx_warmth | off
    auto_check_updates = false, -- passive 24h GitHub release check when online
    last_update_check_ts = 0,   -- epoch timestamp of last successful update check
    ui_scale = 1.05,          -- BookOrbit interface size step
}

-- Older values from the Phase 1 menu.
local ZONE_ALIASES = { medium = "center", narrow = "center" }

-- Centre zones stay inside y in [1/8, 7/8] (defaults.lua:59-69).
local CENTER_ZONES = {
    center = { ratio_x = 1/4, ratio_y = 1/5, ratio_w = 1/2, ratio_h = 3/5 },
    wide   = { ratio_x = 1/8, ratio_y = 1/8, ratio_w = 3/4, ratio_h = 3/4 },
}

local ZONE_CENTER = "orbitreader_tap"
local ZONE_TOP = "orbitreader_top_tap"
local ZONE_TOP_EXT = "orbitreader_top_ext_tap"
local OUR_ZONES = { ZONE_CENTER, ZONE_TOP, ZONE_TOP_EXT }
-- Links and existing highlights keep priority over our zones (KT/main.lua:33-46).
local ZONES_BEFORE_US = { "tap_link", "readerhighlight_tap", "readerhighlight_tap_select_mode" }

local function defaultZone(name, fallback)
    local z = G_defaults and G_defaults.readSetting and G_defaults:readSetting(name)
    if type(z) == "table" and z.x then return z end
    return fallback
end

local function ratio(z)
    return { ratio_x = z.x, ratio_y = z.y, ratio_w = z.w, ratio_h = z.h }
end

-- ---------------------------------------------------------- BookOrbitBridge
--[[--
Bridge to bookorbit.koplugin, resolved at call time (ARCHITECTURE.md §1).

  * Instance: ui.bookorbit (ReaderUI:registerModule, readerui.lua:94-98,
    464-477), else PluginLoader:getPluginInstance("bookorbit"), accepted
    only when it belongs to this ReaderUI (never a FileManager instance).
  * Single dispatch: a step falls back to the next one only when its method
    is missing or raised an error. The opener methods legitimately return
    nil, and that counts as success.
  * Open BookOrbit = openBookOrbit() → onBookOrbitOpenDashboard() →
    "BookOrbitOpenDashboard" event.
  * This book = isLoggedIn() ? openBookSheet() : openSignIn(on_signed_in)
    (bookorbit_main_menu.lua:385-414, bookorbit_signin_page.lua:338) →
    onBookOrbitThisBook() → "BookOrbitThisBook" event.
]]
local Bridge = {}

local function belongsTo(inst, ui)
    if type(inst) ~= "table" then return false end
    local iui = rawget(inst, "ui") or inst.ui
    return iui == ui and ui ~= nil and ui.document ~= nil
end

function Bridge.instance(ui)
    if not (ui and ui.document) then return nil end
    local bo = rawget(ui, "bookorbit")
    if belongsTo(bo, ui) then return bo end
    local ok, PluginLoader = pcall(require, "pluginloader")
    if ok and type(PluginLoader) == "table" and PluginLoader.getPluginInstance then
        local ok2, inst = pcall(PluginLoader.getPluginInstance, PluginLoader, "bookorbit")
        if ok2 and belongsTo(inst, ui) then return inst end
    end
    return nil
end

function Bridge.available(ui)
    return Bridge.instance(ui) ~= nil
end

--- Returns "ok", "absent" or "error".
local function callMethod(bo, method, ...)
    local fn = bo and bo[method]
    if type(fn) ~= "function" then return "absent" end
    local ok, err = pcall(fn, bo, ...)
    if not ok then
        logger.warn("orbitreader: BookOrbit", method, "failed:", err)
        return "error"
    end
    return "ok"
end
Bridge._call = callMethod

local function fireEvent(ui, name)
    local ok, err = pcall(function()
        if ui and ui.handleEvent then
            ui:handleEvent(Event:new(name))
        else
            UIManager:sendEvent(Event:new(name))
        end
    end)
    if not ok then logger.warn("orbitreader: event", name, "failed:", err) end
    return ok
end

local function deferred(fn)
    UIManager:tickAfterNext(function()
        local ok, err = pcall(fn)
        if not ok then logger.warn("orbitreader: bridge error:", err) end
    end)
end

function Bridge.openDashboard(ui)
    deferred(function()
        local bo = Bridge.instance(ui)
        if not bo then
            notice(_("BookOrbit is not installed or not enabled."))
            return
        end
        if callMethod(bo, "openBookOrbit") == "ok" then return end
        if callMethod(bo, "onBookOrbitOpenDashboard") == "ok" then return end
        fireEvent(ui, "BookOrbitOpenDashboard")
    end)
end

function Bridge.openThisBook(ui)
    deferred(function()
        if not (ui and ui.document) then return end
        local bo = Bridge.instance(ui)
        if not bo then
            notice(_("BookOrbit is not installed or not enabled."))
            return
        end
        local logged_in = false
        if type(bo.isLoggedIn) == "function" then
            local ok, res = pcall(bo.isLoggedIn, bo)
            logged_in = ok and res == true
        end
        local status
        if logged_in then
            status = callMethod(bo, "openBookSheet")
        else
            status = callMethod(bo, "openSignIn", function()
                if type(bo.openBookSheet) == "function" then
                    local ok, err = pcall(bo.openBookSheet, bo)
                    if not ok then logger.warn("orbitreader: openBookSheet after sign-in failed:", err) end
                end
            end)
        end
        if status == "ok" then return end
        if callMethod(bo, "onBookOrbitThisBook") == "ok" then return end
        fireEvent(ui, "BookOrbitThisBook")
    end)
end

local function showToast(text)
    local ok, Notification = pcall(require, "ui/widget/notification")
    if ok and type(Notification) == "table" and Notification.new then
        UIManager:show(Notification:new{ text = text })
    else
        notice(text)
    end
end

function Bridge.syncBook(ui, on_done)
    deferred(function()
        if not (ui and ui.document) then return end
        local bo = Bridge.instance(ui)
        if not bo then
            notice(_("BookOrbit is not installed or not enabled."))
            return
        end
        local logged_in = true
        if type(bo.isLoggedIn) == "function" then
            local ok, res = pcall(bo.isLoggedIn, bo)
            logged_in = ok and res == true
        end
        if not logged_in and type(bo.openSignIn) == "function" then
            callMethod(bo, "openSignIn", function() Bridge.syncBook(ui, on_done) end)
            return
        end
        local function cb(err)
            if err then
                local msg = tostring(err)
                if type(bo.syncErrorLabel) == "function" then
                    local ok, lbl = pcall(bo.syncErrorLabel, bo, err)
                    if ok and type(lbl) == "string" and lbl ~= "" then msg = lbl end
                end
                showToast(msg)
            else
                showToast(_("Synced with BookOrbit"))
            end
            if on_done then pcall(on_done, err) end
        end
        if callMethod(bo, "onBookOrbitSyncBook", { quiet = true, on_done = cb }) == "ok" then return end
        fireEvent(ui, "BookOrbitSyncBook")
    end)
end

-- -------------------------------------------------------------- the plugin
local OrbitReader = WidgetContainer:extend{
    name = "orbitreader",
    -- Not loaded by the File Manager at all; init is gated as well.
    is_doc_only = true,
}

OrbitReader.Bridge = Bridge
OrbitReader.loadModule = loadModule
OrbitReader.DEFAULTS = DEFAULTS

function OrbitReader:init()
    -- Strict ReaderUI gate: nothing below may run on Home / File Manager,
    -- which belong to bookorbit.koplugin.
    if not self.ui or not self.ui.document then return end
    self.active = true
    self.summary_mode = 1

    self.settings = LuaSettings:open(SETTINGS_FILE)
    Theme.setUserScale(self:getSetting("ui_scale"))

    if self.ui.menu then self.ui.menu:registerToMainMenu(self) end
    -- ReaderConfig and the footer exist already (core modules are registered
    -- before plugins, readerui.lua:153-464).
    self:applyConfigSheetHook()
    self:applyMenuHook()
end

-- ---------------------------------------------------------------- settings
function OrbitReader:getSetting(key)
    local v = self.settings and self.settings:readSetting(key)
    if v == nil then v = DEFAULTS[key] end
    if key == "tap_zone" then v = ZONE_ALIASES[v] or v end
    return v
end

function OrbitReader:setSetting(key, value)
    if not self.settings then return end
    self.settings:saveSetting(key, value)
    self.settings:flush()
end

function OrbitReader:palette()
    return Theme.palette(self:getSetting("card_style"))
end

-- --------------------------------------------------------------- lifecycle
function OrbitReader:onReaderReady()
    if not self.active then return end
    -- ReaderMenu registers its zones on ReaderReady before plugins see it
    -- (readermenu.lua:174), so the ordering fix-up has every id available.
    self:applyTapZone()
    self:applyFooterHook()
    self:applyHighlightHook()
    self:applyDictHook()
    self:applyTocHook()
    self:applyBookmarksHook()
    self:applySearchHook()
    self:applyFrontlightHook()
    self:applyMenuHook()
    self:applyStatusHook()
    local Updater = loadModule("orbit_updater")
    if Updater and Updater.maybeAutoCheck then
        pcall(Updater.maybeAutoCheck, self)
    end
end

function OrbitReader:closeAllSurfaces(except)
    if except ~= "overlay" then self:closeOverlay() end
    local list = {
        { "configsheet", "orbit_configsheet" },
        { "highlight", "orbit_highlight" },
        { "dict", "orbit_dict" },
        { "toc", "orbit_toc" },
        { "bookmarks", "orbit_bookmarks" },
        { "search", "orbit_search" },
        { "frontlight", "orbit_frontlight" },
        { "sysmenu", "orbit_sysmenu" },
    }
    for _i, entry in ipairs(list) do
        if except ~= entry[1] then
            local mod = loadModule(entry[2])
            if mod and mod.close then pcall(mod.close, self.ui) end
        end
    end
end

function OrbitReader:onSetDimensions()
    if not self.active then return end
    self:closeAllSurfaces()
    UIManager:nextTick(function()
        if self.active then self:applyTapZone() end
    end)
end

function OrbitReader:onPageUpdate()
    if not self.active then return end
    if self.overlay then
        pcall(self.overlay.onReaderPageUpdate, self.overlay)
    elseif self.origin and not self._navigating then
        -- The reader turned a page on its own: that is the new spot.
        self:clearOrigin()
    end
end
OrbitReader.onPosUpdate = OrbitReader.onPageUpdate

function OrbitReader:onCloseDocument()
    if not self.active then return end
    self:clearOrigin()
    self:closeAllSurfaces()
end

function OrbitReader:onCloseWidget()
    if not self.active then return end
    self:closeAllSurfaces()
    self:removeConfigSheetHook()
    self:removeMenuHook()
    self:removeStatusHook()
    local Footer = loadModule("orbit_footer")
    if Footer and Footer.disable then pcall(Footer.disable, self.ui) end
    local Hl = loadModule("orbit_highlight")
    if Hl and Hl.disable then pcall(Hl.disable, self.ui) end
    local Dict = loadModule("orbit_dict")
    if Dict and Dict.disable then pcall(Dict.disable, self.ui) end
    local Toc = loadModule("orbit_toc")
    if Toc and Toc.disable then pcall(Toc.disable, self.ui) end
    local Bm = loadModule("orbit_bookmarks")
    if Bm and Bm.disable then pcall(Bm.disable, self.ui) end
    local Search = loadModule("orbit_search")
    if Search and Search.disable then pcall(Search.disable, self.ui) end
    local Fl = loadModule("orbit_frontlight")
    if Fl and Fl.disable then pcall(Fl.disable, self.ui) end
    self.active = false
end

-- ------------------------------------------------------- jump-back origin
function OrbitReader:setOriginIfNeeded()
    if self.origin then return end
    local ui = self.ui
    local location
    if ui.link and ui.link.getCurrentLocation then
        local ok, loc = pcall(ui.link.getCurrentLocation, ui.link)
        if ok then location = loc end
    end
    self.origin = { location = location, page = ui:getCurrentPage() }
    if location and ui.link and ui.link.addCurrentLocationToStack then
        pcall(ui.link.addCurrentLocationToStack, ui.link, location)
    end
end

function OrbitReader:getOriginPage()
    local o = self.origin
    if not o then return nil end
    local ui = self.ui
    if ui.rolling and o.location and o.location.xpointer and ui.document.getPageFromXPointer then
        local ok, page = pcall(ui.document.getPageFromXPointer, ui.document, o.location.xpointer)
        if ok and type(page) == "number" then return page end
    end
    return o.page
end

function OrbitReader:goToOrigin()
    local o = self.origin
    if not o then return end
    local ui = self.ui
    self._navigating = true
    local ok = false
    if o.location then
        ok = pcall(function() ui:handleEvent(Event:new("RestoreBookLocation", o.location)) end)
    end
    if not ok and o.page then
        pcall(function() ui:handleEvent(Event:new("GotoPage", o.page)) end)
    end
    self._navigating = false
    local stack = ui.link and ui.link.location_stack
    if stack and stack[#stack] == o.location then table.remove(stack) end
    self:clearOrigin()
end

function OrbitReader:clearOrigin()
    self.origin = nil
end

-- ------------------------------------------------------------- tap overlay
function OrbitReader:highlightBusy()
    local hl = self.ui and self.ui.highlight
    if not hl then return false end
    return hl.hold_pos ~= nil or hl.select_mode == true or hl.selected_text ~= nil
end

function OrbitReader:onOrbitTap(ges)
    if not (self.active and self:getSetting("overlay_enabled")) then return false end
    if self:highlightBusy() then return false end -- let ReaderHighlight finish
    if not loadModule("orbit_overlay") then return false end
    return self:toggleOverlay(ges)
end

function OrbitReader:closeSearchStepper()
    local Search = loadModule("orbit_search")
    if Search and Search.close then pcall(Search.close, self.ui) end
end

function OrbitReader:toggleOverlay()
    if self.overlay then
        self:closeOverlay()
        return true
    end
    self:closeSearchStepper()
    local Overlay = loadModule("orbit_overlay")
    if not Overlay then return false end
    local ok, widget = pcall(Overlay.new, Overlay, {
        ui = self.ui,
        plugin = self,
        palette = self:palette(),
        bridge = Bridge,
        on_close = function(w) if self.overlay == w then self.overlay = nil end end,
    })
    if not ok or not widget then
        logger.warn("orbitreader: overlay failed:", widget)
        return false
    end
    self.overlay = widget
    UIManager:show(widget)
    return true
end

function OrbitReader:closeOverlay()
    local w = self.overlay
    self.overlay = nil
    if w then
        if w.close then pcall(w.close, w) else pcall(function() UIManager:close(w) end) end
    end
end

function OrbitReader:unregisterTapZones()
    local ui = self.ui
    if not (ui and ui._zones and ui.unRegisterTouchZones) then return end
    local zones = {}
    for _i, id in ipairs(OUR_ZONES) do
        if ui._zones[id] then table.insert(zones, { id = id }) end
    end
    if #zones > 0 then ui:unRegisterTouchZones(zones) end
end

function OrbitReader:applyTapZone()
    local ui = self.ui
    if not (ui and ui.registerTouchZones and Device:isTouchDevice()) then return end
    self:unregisterTapZones()
    if not (self:getSetting("overlay_enabled") and loadModule("orbit_overlay")) then return end
    self:hookZoneRegistration()
    local handler = function(ges) return self:onOrbitTap(ges) end
    local mode = self:getSetting("tap_zone")
    if mode == "top" then
        -- Replace KOReader's top tap only; the top-edge swipe-down stays stock.
        local menu = defaultZone("DTAP_ZONE_MENU", { x = 0, y = 0, w = 1, h = 1/8 })
        local menu_ext = defaultZone("DTAP_ZONE_MENU_EXT", { x = 1/4, y = 0, w = 2/4, h = 1/5 })
        ui:registerTouchZones({
            { id = ZONE_TOP, ges = "tap", screen_zone = ratio(menu),
              overrides = { "readermenu_tap", "tap_forward", "tap_backward" }, handler = handler },
            { id = ZONE_TOP_EXT, ges = "tap", screen_zone = ratio(menu_ext),
              overrides = { "readermenu_ext_tap", "readermenu_tap", ZONE_TOP, "tap_forward", "tap_backward" },
              handler = handler },
        })
    else
        local zone = CENTER_ZONES[mode] or CENTER_ZONES.center
        ui:registerTouchZones({
            { id = ZONE_CENTER, ges = "tap", screen_zone = zone,
              -- The centre lies inside tap_forward (DTAP_ZONE_FORWARD).
              overrides = { "tap_forward", "tap_backward", "readermenu_ext_tap", "readerconfigmenu_ext_tap" },
              handler = handler },
        })
    end
    self:fixZoneOrder()
end

--- Puts link and highlight taps before ours (port of KT/main.lua:339-361).
function OrbitReader:fixZoneOrder()
    local ui = self.ui
    local dg = ui and ui.touch_zone_dg
    if not (dg and ui._zones) then return end
    local changed = false
    for _i, ours in ipairs(OUR_ZONES) do
        if ui._zones[ours] and dg:checkNode(ours) then
            for _j, id in ipairs(ZONES_BEFORE_US) do
                if dg:checkNode(id) then
                    dg:addNodeDep(ours, id)
                    changed = true
                end
            end
        end
    end
    if changed then
        local ordered = {}
        for _i, zone_id in ipairs(dg:serialize()) do
            if ui._zones[zone_id] then table.insert(ordered, ui._zones[zone_id]) end
        end
        ui._ordered_touch_zones = ordered
    end
end

--- Other modules re-register zones at times; re-assert our ordering after
--- every (un)registration (KT/main.lua:363-380). Instance-level and chained.
function OrbitReader:hookZoneRegistration()
    local ui = self.ui
    if rawget(ui, "_orbitreader_zone_hook") then return end
    ui._orbitreader_zone_hook = true
    local plugin = self
    local orig_register = ui.registerTouchZones
    local orig_unregister = ui.unRegisterTouchZones
    ui.registerTouchZones = function(this, zones)
        orig_register(this, zones)
        if plugin.active then pcall(plugin.fixZoneOrder, plugin) end
    end
    ui.unRegisterTouchZones = function(this, zones)
        orig_unregister(this, zones)
        if plugin.active then pcall(plugin.fixZoneOrder, plugin) end
    end
end

-- ----------------------------------------------- bottom config sheet hook
--[[--
Instance-level shadow of ReaderConfig:onShowConfigMenu (readerconfig.lua:133-151).
Every path (tap, swipe, key, ShowConfigMenu event) calls
self:onShowConfigMenu(), and event dispatch looks the handler up on the
instance, so one shadow covers them all. Removing it restores the class
method exactly. G_reader_settings is never touched.

With `show_bottom_menu` (default on), ReaderMenu fires ShowConfigMenu right
before it shows the top menu (readermenu.lua:472-491). Those two entry points
are shadowed too, only to raise a flag, so the stock top and bottom menus
still open as the native pair.
]]
function OrbitReader:applyConfigSheetHook()
    local cfg = self.ui and self.ui.config
    if not cfg then return end -- document without configurable options
    local want = self:getSetting("config_sheet") and loadModule("orbit_configsheet") ~= nil
    if want then
        self:installConfigSheetHook(cfg)
    else
        self:removeConfigSheetHook()
    end
end

function OrbitReader:stockMenuActive()
    if self._menu_opening then return true end
    local menu = self.ui and self.ui.menu
    local mc = menu and menu.menu_container
    if mc and UIManager.isWidgetShown then
        local ok, shown = pcall(UIManager.isWidgetShown, UIManager, mc)
        return ok and shown == true
    end
    return false
end

function OrbitReader:installConfigSheetHook(cfg)
    if self._config_hook then return end
    local ok, ReaderConfig = pcall(require, "apps/reader/modules/readerconfig")
    if not ok or type(ReaderConfig) ~= "table" then return end
    local ui, plugin = self.ui, self
    local hook = { cfg = cfg }
    hook.prev_show = rawget(cfg, "onShowConfigMenu")
    hook.prev_close = rawget(cfg, "onCloseConfigMenu")
    local function stockShow(this, ...)
        local fn = hook.prev_show or ReaderConfig.onShowConfigMenu
        return fn(this, ...)
    end
    local function stockClose(this, ...)
        local fn = hook.prev_close or ReaderConfig.onCloseConfigMenu
        if fn then return fn(this, ...) end
    end
    hook.show = function(this, ...)
        local Sheet = loadModule("orbit_configsheet")
        if Sheet and plugin.active and plugin:getSetting("config_sheet") and not plugin:stockMenuActive() then
            plugin:closeOverlay()
            plugin:closeSearchStepper()
            local ok2, shown = pcall(Sheet.open, ui, this.options, this.configurable, plugin)
            if ok2 and shown then
                ui:handleEvent(Event:new("HandledAsSwipe"))
                return true
            end
            if not ok2 then logger.warn("orbitreader: config sheet failed, using stock:", shown) end
        end
        return stockShow(this, ...)
    end
    hook.close = function(this, ...)
        local Sheet = loadModule("orbit_configsheet")
        if Sheet and Sheet.close then pcall(Sheet.close, ui) end
        return stockClose(this, ...)
    end
    hook.stock = function(...) return stockShow(cfg, ...) end
    cfg.onShowConfigMenu = hook.show
    cfg.onCloseConfigMenu = hook.close
    self._config_hook = hook
end

function OrbitReader:removeConfigSheetHook()
    local hook = self._config_hook
    if not hook then return end
    self._config_hook = nil
    local Sheet = loadModule("orbit_configsheet")
    if Sheet and Sheet.close then pcall(Sheet.close, self.ui) end
    local cfg = hook.cfg
    -- Only unwind our own shadows; if someone wrapped on top of us, leave it.
    if rawget(cfg, "onShowConfigMenu") == hook.show then cfg.onShowConfigMenu = hook.prev_show end
    if rawget(cfg, "onCloseConfigMenu") == hook.close then cfg.onCloseConfigMenu = hook.prev_close end
end

-- --------------------------------------------------- unified ui.menu hook
local MENU_METHODS = { "onTapShowMenu", "onSwipeShowMenu", "onPressMenu", "onShowMenu", "onCloseReaderMenu", "onRebuildMenu" }

function OrbitReader:applyMenuHook()
    local menu = self.ui and self.ui.menu
    if not menu then return end
    local want_sys = self.active and self:getSetting("sys_menu") and loadModule("orbit_sysmenu") ~= nil
    local want_cfg = self.active and self:getSetting("config_sheet") and self.ui.config ~= nil and loadModule("orbit_configsheet") ~= nil
    if want_sys or want_cfg then
        self:installMenuHook(menu)
    else
        self:removeMenuHook()
    end
end

function OrbitReader:installMenuHook(menu)
    if self._menu_hook then return end
    local ok, ReaderMenu = pcall(require, "apps/reader/modules/readermenu")
    local cls = ok and type(ReaderMenu) == "table" and ReaderMenu or nil
    local ui, plugin = self.ui, self
    local hook = { menu = menu, prev = {}, shadows = {} }
    for _i, name in ipairs(MENU_METHODS) do
        hook.prev[name] = rawget(menu, name)
    end
    local function stock(name, this, ...)
        local fn = hook.prev[name] or (cls and cls[name]) or getmetatable(this)[name]
        if type(fn) == "function" then return fn(this, ...) end
    end
    hook.stock = stock

    local function sysMenuWant()
        return plugin.active and plugin:getSetting("sys_menu") and loadModule("orbit_sysmenu") ~= nil
    end
    local function withMenuFlag(name, this, ...)
        plugin._menu_opening = true
        local res = { pcall(stock, name, this, ...) }
        plugin._menu_opening = false
        if not res[1] then error(res[2], 0) end
        return unpack(res, 2)
    end
    local function openSysMenu(tab_index_or_state)
        local SysMenu = loadModule("orbit_sysmenu")
        if not SysMenu then return false end
        local ok2, sm = pcall(SysMenu.open, ui, plugin, tab_index_or_state)
        if ok2 and sm then return true end
        if not ok2 then logger.warn("orbitreader: sysmenu failed, using stock:", sm) end
        return false
    end

    hook.shadows.onSwipeShowMenu = function(this, ges)
        if this.activation_menu == "tap" or (ges and ges.direction ~= "south") then
            return false
        end
        if sysMenuWant() and not plugin._stock_menu_bypass then
            if openSysMenu() then
                ui:handleEvent(Event:new("HandledAsSwipe"))
                return true
            end
        end
        return withMenuFlag("onSwipeShowMenu", this, ges)
    end

    hook.shadows.onTapShowMenu = function(this, ges)
        if ges and this.activation_menu == "swipe" then
            return false
        end
        if sysMenuWant() and not plugin._stock_menu_bypass then
            if openSysMenu() then return true end
        end
        return withMenuFlag("onTapShowMenu", this, ges)
    end

    hook.shadows.onPressMenu = function(this, ...)
        if sysMenuWant() and not plugin._stock_menu_bypass then
            if openSysMenu() then return true end
        end
        return withMenuFlag("onPressMenu", this, ...)
    end

    hook.shadows.onShowMenu = function(this, tab_index, do_not_show)
        if do_not_show or plugin._stock_menu_bypass or not sysMenuWant() then
            return stock("onShowMenu", this, tab_index, do_not_show)
        end
        if ui.keyselection and ui.keyselection.stopHighlightIndicator then
            pcall(ui.keyselection.stopHighlightIndicator, ui.keyselection, true)
        end
        if openSysMenu() then return true end
        return stock("onShowMenu", this, tab_index, do_not_show)
    end

    hook.shadows.onCloseReaderMenu = function(this, ...)
        local SysMenu = loadModule("orbit_sysmenu")
        if SysMenu and SysMenu.close then pcall(SysMenu.close, ui) end
        return stock("onCloseReaderMenu", this, ...)
    end

    hook.shadows.onRebuildMenu = function(this, ...)
        local SysMenu = loadModule("orbit_sysmenu")
        local sm = SysMenu and SysMenu.current and SysMenu.current(ui)
        if sm then
            local state = sm.getState and sm:getState() or nil
            SysMenu.close(ui)
            local res = stock("onRebuildMenu", this, ...)
            UIManager:nextTick(function()
                if plugin.active and plugin:getSetting("sys_menu") then
                    openSysMenu(state)
                end
            end)
            return res
        end
        return stock("onRebuildMenu", this, ...)
    end

    for _i, name in ipairs(MENU_METHODS) do
        menu[name] = hook.shadows[name]
    end
    self._menu_hook = hook
end

function OrbitReader:removeMenuHook()
    local hook = self._menu_hook
    if not hook then return end
    self._menu_hook = nil
    local SysMenu = loadModule("orbit_sysmenu")
    if SysMenu and SysMenu.close then pcall(SysMenu.close, self.ui) end
    local menu = hook.menu
    for _i, name in ipairs(MENU_METHODS) do
        if rawget(menu, name) == hook.shadows[name] then
            menu[name] = hook.prev[name]
        end
    end
    self._menu_opening = false
    self._stock_menu_bypass = false
end

--- Opens KOReader's stock TouchMenu (paired with stock ConfigDialog when
--- show_bottom_menu is on) regardless of sys_menu.
function OrbitReader:openStockMenu(tab_index)
    local ui = self.ui
    if not (ui and ui.menu) then return end
    self:closeAllSurfaces()
    self._menu_opening = true
    self._stock_menu_bypass = true
    local ok, err = pcall(function()
        if Device:isTouchDevice() and (G_reader_settings == nil or G_reader_settings:nilOrTrue("show_bottom_menu")) then
            ui:handleEvent(Event:new("ShowConfigMenu"))
        end
        if self._menu_hook then
            self._menu_hook.stock("onShowMenu", ui.menu, tab_index)
        else
            ui.menu:onShowMenu(tab_index)
        end
    end)
    self._menu_opening = false
    self._stock_menu_bypass = false
    if not ok then logger.warn("orbitreader: openStockMenu failed:", err) end
end

-- ------------------------------------------- client mode & FileManager escape
function OrbitReader:openFileBrowserEscape()
    self:closeAllSurfaces()
    local bo = Bridge.instance(self.ui)
    if bo then bo.skip_return_home_once = true end
    self._allow_filemanager_once = true
    self.ui:handleEvent(Event:new("Home"))
end

function OrbitReader:onHome()
    if not (self.active and self:getSetting("client_mode") and self.ui and self.ui.document) then
        return false
    end
    local bo = Bridge.instance(self.ui)
    if not bo then return false end
    if bo.skip_return_home_once or self._allow_filemanager_once then
        self._allow_filemanager_once = nil
        return false
    end
    -- Stacked widgets suspend repaints before unwinding Home (uimanager.lua:166-195).
    if UIManager.setSuspendRepaints then UIManager:setSuspendRepaints(false) end
    self:closeAllSurfaces()
    Theme.dirtyUnder(self.ui)
    Bridge.openDashboard(self.ui)
    return true
end

function OrbitReader:applyStatusHook()
    local st = self.ui and self.ui.status
    if not st then return end
    if self.active and self:getSetting("client_mode") then
        if self._status_hook then return end
        local ui, plugin = self.ui, self
        local prev = rawget(st, "openFileBrowser")
        local shadow = function(this, ...)
            local bo = Bridge.instance(ui)
            if plugin.active and plugin:getSetting("client_mode") and bo
                and not bo.skip_return_home_once and not plugin._allow_filemanager_once then
                Bridge.openDashboard(ui)
                return true
            end
            local fn = prev or getmetatable(this).openFileBrowser
            if type(fn) == "function" then return fn(this, ...) end
        end
        st.openFileBrowser = shadow
        self._status_hook = { st = st, prev = prev, shadow = shadow }
    else
        self:removeStatusHook()
    end
end

function OrbitReader:removeStatusHook()
    local h = self._status_hook
    if not h then return end
    self._status_hook = nil
    if rawget(h.st, "openFileBrowser") == h.shadow then
        h.st.openFileBrowser = h.prev
    end
end

--- Opens KOReader's stock ConfigDialog regardless of our hook (the sheet's
--- "Stock" escape hatch).
function OrbitReader:showStockConfig()
    local cfg = self.ui and self.ui.config
    if not cfg then return end
    if self._config_hook then return self._config_hook.stock() end
    return cfg:onShowConfigMenu()
end

-- ---------------------------------------------------------- footer hook
function OrbitReader:applyFooterHook()
    local Footer = loadModule("orbit_footer")
    if not (Footer and self.ui and self.ui.view and self.ui.view.footer) then return end
    if self.active and self:getSetting("custom_footer") then
        local ok, err = pcall(Footer.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: footer enable failed:", err) end
    else
        pcall(Footer.disable, self.ui)
    end
end

-- -------------------------------------------------- highlight & dict hooks
function OrbitReader:applyHighlightHook()
    local Hl = loadModule("orbit_highlight")
    if not (Hl and self.ui and self.ui.highlight) then return end
    if self.active and self:getSetting("highlight_menu") then
        local ok, err = pcall(Hl.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: highlight enable failed:", err) end
    else
        pcall(Hl.disable, self.ui)
    end
end

function OrbitReader:applyDictHook()
    local Dict = loadModule("orbit_dict")
    if not (Dict and self.ui and (self.ui.dictionary or self.ui.wikipedia)) then return end
    if self.active and self:getSetting("dict_sheet") then
        local ok, err = pcall(Dict.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: dict enable failed:", err) end
    else
        pcall(Dict.disable, self.ui)
    end
end

function OrbitReader:applyTocHook()
    local Toc = loadModule("orbit_toc")
    if not (Toc and self.ui and self.ui.toc) then return end
    if self.active and self:getSetting("toc_sheet") then
        local ok, err = pcall(Toc.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: toc enable failed:", err) end
    else
        pcall(Toc.disable, self.ui)
    end
end

function OrbitReader:applyBookmarksHook()
    local Bm = loadModule("orbit_bookmarks")
    if not (Bm and self.ui and self.ui.bookmark) then return end
    if self.active and self:getSetting("bookmarks_sheet") then
        local ok, err = pcall(Bm.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: bookmarks enable failed:", err) end
    else
        pcall(Bm.disable, self.ui)
    end
end

function OrbitReader:applySearchHook()
    local Search = loadModule("orbit_search")
    if not (Search and self.ui and self.ui.search) then return end
    if self.active and self:getSetting("search_sheet") then
        local ok, err = pcall(Search.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: search enable failed:", err) end
    else
        pcall(Search.disable, self.ui)
    end
end

function OrbitReader:applyFrontlightHook()
    local Fl = loadModule("orbit_frontlight")
    if not (Fl and self.ui and self.ui.devicelistener) then return end
    if self.active and self:getSetting("frontlight_card") then
        local ok, err = pcall(Fl.enable, self.ui, self)
        if not ok then logger.warn("orbitreader: frontlight enable failed:", err) end
    else
        pcall(Fl.disable, self.ui)
    end
end

-- --------------------------------------------------------------- Gear menu
function OrbitReader:addToMainMenu(menu_items)
    local plugin = self
    local function radio(key, value, text)
        return {
            text = text,
            radio = true,
            checked_func = function() return plugin:getSetting(key) == value end,
            callback = function()
                plugin:setSetting(key, value)
                plugin:onSettingChanged(key)
            end,
        }
    end
    local function toggle(key, text, help, enabled_func, separator)
        return {
            text = text,
            help_text = help,
            enabled_func = enabled_func,
            separator = separator,
            checked_func = function() return plugin:getSetting(key) == true end,
            callback = function()
                plugin:setSetting(key, not plugin:getSetting(key))
                plugin:onSettingChanged(key)
            end,
        }
    end

    menu_items.orbitreader = {
        text = _("OrbitReader"),
        sorting_hint = "setting",
        sub_item_table = {
            {
                text = _("Open BookOrbit"),
                enabled_func = function() return Bridge.available(plugin.ui) end,
                callback = function() Bridge.openDashboard(plugin.ui) end,
            },
            {
                text = _("This book"),
                enabled_func = function() return Bridge.available(plugin.ui) end,
                callback = function() Bridge.openThisBook(plugin.ui) end,
                separator = true,
            },
            toggle("overlay_enabled", _("Reading cards on tap"),
                _("Tap to show the BookOrbit-style top and bottom reading cards. Swiping down from the top edge still opens KOReader's menu."),
                function() return loadModule("orbit_overlay") ~= nil end),
            {
                text = _("Tap zone"),
                enabled_func = function() return plugin:getSetting("overlay_enabled") end,
                sub_item_table = {
                    radio("tap_zone", "center", _("Center of the page")),
                    radio("tap_zone", "wide", _("Wide center")),
                    radio("tap_zone", "top", _("Top edge (replaces the menu tap)")),
                },
            },
            {
                text = _("Card style"),
                sub_item_table = {
                    radio("card_style", "outline", _("Outline")),
                    radio("card_style", "soft", _("Soft")),
                },
            },
            {
                text = _("Interface size"),
                sub_item_table = {
                    radio("ui_scale", 1, "100 %"),
                    radio("ui_scale", 1.05, "105 %"),
                    radio("ui_scale", 1.1, "110 %"),
                    radio("ui_scale", 1.15, "115 %"),
                    radio("ui_scale", 1.2, "120 %"),
                },
                separator = true,
            },
            toggle("config_sheet", _("BookOrbit-style bottom settings sheet"),
                _("Replaces KOReader's bottom configuration strip with a tabbed BookOrbit-style sheet. Turn off to get the stock panel back."),
                function() return plugin.ui.config ~= nil and loadModule("orbit_configsheet") ~= nil end),
            {
                text = _("Reader status bar"),
                sub_item_table = {
                    toggle("custom_footer", _("Style reader status bar"),
                        _("Restyles KOReader's reading status bar with the BookOrbit battery/clock cluster, clean separators, and a pill progress bar with chapter ticks. The footer keeps its exact height, so the page layout does not change."),
                        function() return loadModule("orbit_footer") ~= nil end),
                    toggle("footer_item_icons", _("Show status bar icons"),
                        _("Shows crisp monochrome BookOrbit mini-icons beside chapter progress, time left, frontlight, Wi-Fi, RAM, and bookmark count items."),
                        function() return plugin:getSetting("custom_footer") == true end),
                    {
                        text = _("Position"),
                        enabled_func = function() return plugin:getSetting("custom_footer") == true end,
                        sub_item_table = {
                            radio("footer_position", "bottom", _("Bottom")),
                            radio("footer_position", "top", _("Top")),
                            radio("footer_position", "both", _("Top & Bottom")),
                        },
                    },
                    {
                        text = _("Top bar left content"),
                        enabled_func = function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                        end,
                        sub_item_table = {
                            radio("top_bar_left", "author_title", _("Author · Book Title")),
                            radio("top_bar_left", "book_title", _("Book Title")),
                            radio("top_bar_left", "chapter_title", _("Chapter Title")),
                            radio("top_bar_left", "title_chapter", _("Book Title · Chapter")),
                            radio("top_bar_left", "none", _("None")),
                        },
                    },
                    toggle("top_bar_right_status", _("Show battery & clock on top"),
                        _("Displays the BookOrbit battery bar and bold clock on the right side of the dual top bar."),
                        function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                        end),
                    toggle("dedup_bottom_status", _("Hide duplicate battery & clock on bottom"),
                        _("Omits battery and clock from the bottom bar when they are already shown on the dual top bar."),
                        function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                                and plugin:getSetting("top_bar_right_status") == true
                        end),
                    toggle("top_bar_divider", _("Top bar hairline divider"),
                        _("Draws a subtle 1 px hairline under the top status bar."),
                        function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") ~= "bottom"
                        end),
                    {
                        text = _("Top progress bar"),
                        enabled_func = function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                        end,
                        sub_item_table = {
                            radio("top_progress_bar", "book", _("Book progress")),
                            radio("top_progress_bar", "chapter", _("Chapter progress")),
                            radio("top_progress_bar", "off", _("Off")),
                        },
                    },
                    {
                        text = _("Top progress bar style"),
                        enabled_func = function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                                and plugin:getSetting("top_progress_bar") ~= "off"
                        end,
                        sub_item_table = {
                            radio("top_progress_style", "pill", _("Slim pill")),
                            radio("top_progress_style", "thick", _("Medium pill")),
                            radio("top_progress_style", "thin", _("Hairline")),
                        },
                    },
                    toggle("top_progress_ticks", _("Show chapter ticks on top progress bar"),
                        _("Draws inverted chapter ticks along the top bar when showing book progress."),
                        function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                                and plugin:getSetting("top_progress_bar") == "book"
                        end),
                    toggle("dedup_bottom_progress", _("Hide duplicate progress bar on bottom"),
                        _("Suppresses the bottom progress bar in Top & Bottom mode when the top progress bar is active, without changing footer height or re-paginating."),
                        function()
                            return plugin:getSetting("custom_footer") == true
                                and plugin:getSetting("footer_position") == "both"
                                and plugin:getSetting("top_progress_bar") ~= "off"
                        end),
                    toggle("hide_bars_on_hud", _("Hide status bars while reader HUD is open"),
                        _("Temporarily hides the passive top and bottom reading status bars while the center-tap reader HUD is open, without changing footer height or re-paginating."),
                        function() return plugin:getSetting("custom_footer") == true end),
                },
            },
            toggle("highlight_menu", _("Selection & highlight card"),
                _("Replaces KOReader's text-selection and highlight popups with a BookOrbit-style floating card with 1-tap colors, styles, and actions. Turn off to restore stock popups."),
                function() return plugin.ui.highlight ~= nil and loadModule("orbit_highlight") ~= nil end),
            toggle("dict_sheet", _("Dictionary & Wikipedia sheet"),
                _("Replaces KOReader's dictionary and Wikipedia popups with an adaptive BookOrbit card and bottom sheet with breadcrumb navigation. Turn off to restore stock popups."),
                function() return (plugin.ui.dictionary ~= nil or plugin.ui.wikipedia ~= nil) and loadModule("orbit_dict") ~= nil end),
            toggle("toc_sheet", _("Table of contents sheet"),
                _("Replaces KOReader's Table of Contents with a collapsible BookOrbit-style bottom sheet. Turn off to restore the stock menu."),
                function() return plugin.ui.toc ~= nil and loadModule("orbit_toc") ~= nil end),
            toggle("bookmarks_sheet", _("Bookmarks & highlights sheet"),
                _("Replaces KOReader's Bookmarks browser with a filterable BookOrbit-style bottom sheet preserving BookOrbit highlight and bookmark sync. Turn off to restore the stock browser."),
                function() return plugin.ui.bookmark ~= nil and loadModule("orbit_bookmarks") ~= nil end),
            toggle("search_sheet", _("Full-text search sheet"),
                _("Replaces KOReader's search results list and floating match steppers with BookOrbit-style surfaces while reusing KOReader's search engine and input dialog. Turn off to restore stock search UI."),
                function() return plugin.ui.search ~= nil and loadModule("orbit_search") ~= nil end),
            toggle("frontlight_card", _("Frontlight & warmth card"),
                _("Replaces KOReader's frontlight dialog with a BookOrbit-style card with interactive brightness and warmth sliders."),
                function() return plugin.ui.devicelistener ~= nil and loadModule("orbit_frontlight") ~= nil end),
            {
                text = _("Frontlight driver"),
                sub_item_table = {
                    radio("frontlight_driver", "auto", _("Auto")),
                    radio("frontlight_driver", "powerd", _("KOReader native")),
                    radio("frontlight_driver", "onyx_direct", _("Boox Direct CTM (mixed)")),
                    radio("frontlight_driver", "onyx_ctm", _("Boox Onyx CTM (JNI)")),
                    radio("frontlight_driver", "onyx_sdk", _("Boox Onyx SDK (raw)")),
                    radio("frontlight_driver", "onyx_warmth", _("Boox Onyx Warmth (JNI)")),
                    radio("frontlight_driver", "onyx_color", _("Boox Nova 3 Color (legacy cold-only)")),
                    radio("frontlight_driver", "off", _("Hide frontlight controls")),
                },
            },
            {
                text = _("Frontlight diagnostics…"),
                callback = function()
                    local Fl = loadModule("orbit_frontlight")
                    if Fl and Fl.showDiagnostics then
                        Fl.showDiagnostics(plugin.ui, plugin)
                    end
                end,
            },
            toggle("sys_menu", _("System & reader menu sheet"),
                _("Replaces KOReader's top menu with a 3-tab BookOrbit sheet (Book · Device · System). Turn off to restore the stock menu."),
                function() return plugin.ui.menu ~= nil and loadModule("orbit_sysmenu") ~= nil end),
            toggle("client_mode", _("Dedicated BookOrbit client mode"),
                _("Routes Home and end-of-book File Browser requests back to BookOrbit when installed. Use KOReader File Browser in System to escape."),
                function() return true end,
                true),
            {
                text_func = function()
                    local U = loadModule("orbit_updater")
                    local ver = (U and U.getInstalledVersion and U.getInstalledVersion()) or "1.2.0"
                    return string.format(_("Check for updates (v%s)"), ver)
                end,
                keep_menu_open = false,
                callback = function()
                    local U = loadModule("orbit_updater")
                    if not U then
                        notice(_("Updater module unavailable."))
                        return
                    end
                    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
                    if ok_nm and NetworkMgr and NetworkMgr.runWhenOnline then
                        NetworkMgr:runWhenOnline(function()
                            U.checkForUpdates({ interactive = true, plugin = plugin })
                        end)
                    else
                        U.checkForUpdates({ interactive = true, plugin = plugin })
                    end
                end,
            },
            toggle("auto_check_updates", _("Automatically check for updates"),
                _("Quietly checks GitHub once per day when already online, without prompting to enable Wi-Fi."),
                function() return loadModule("orbit_updater") ~= nil end),
        },
    }
end

function OrbitReader:onSettingChanged(key)
    if not self.active then return end
    if key == "overlay_enabled" or key == "tap_zone" then
        self:closeOverlay()
        self:applyTapZone()
    elseif key == "card_style" or key == "ui_scale" then
        Theme.setUserScale(self:getSetting("ui_scale"))
        self:closeAllSurfaces()
        if self:getSetting("custom_footer") then self:applyFooterHook() end
    elseif key == "config_sheet" then
        self:applyConfigSheetHook()
        self:applyMenuHook()
    elseif key == "sys_menu" then
        if not self:getSetting("sys_menu") then
            local SysMenu = loadModule("orbit_sysmenu")
            if SysMenu and SysMenu.close then pcall(SysMenu.close, self.ui) end
        end
        self:applyMenuHook()
    elseif key == "frontlight_card" or key == "frontlight_driver" then
        self:applyFrontlightHook()
        if self.overlay then pcall(self.overlay.refresh, self.overlay) end
    elseif key == "client_mode" then
        self:applyStatusHook()
    elseif key == "custom_footer" or key == "footer_item_icons" or key == "footer_position"
        or key == "top_bar_left" or key == "top_bar_right_status" or key == "top_bar_divider"
        or key == "top_progress_bar" or key == "top_progress_style" or key == "top_progress_ticks"
        or key == "dedup_bottom_status" or key == "dedup_bottom_progress"
        or key == "hide_bars_on_hud" then
        self:applyFooterHook()
    elseif key == "highlight_menu" then
        self:applyHighlightHook()
    elseif key == "dict_sheet" then
        self:applyDictHook()
    elseif key == "toc_sheet" then
        self:applyTocHook()
    elseif key == "bookmarks_sheet" then
        self:applyBookmarksHook()
    elseif key == "search_sheet" then
        self:applySearchHook()
    end
end

return OrbitReader
