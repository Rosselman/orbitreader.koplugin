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
    custom_footer = false,    -- restyle the persistent reading footer
    highlight_menu = true,    -- replace text-selection & highlight popups
    dict_sheet = true,        -- replace dictionary & Wikipedia popups
    toc_sheet = true,         -- replace Table of Contents with BookOrbit sheet
    bookmarks_sheet = true,   -- replace Bookmarks & annotations browser
    search_sheet = true,      -- replace full-text search results & match steppers
    bookmarks_filter = "all", -- all | highlight | note | bookmark
    bookmarks_sort = "book",  -- book | recent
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
end

function OrbitReader:onSetDimensions()
    if not self.active then return end
    self:closeOverlay()
    local Sheet = loadModule("orbit_configsheet")
    if Sheet then pcall(Sheet.close, self.ui) end
    local Hl = loadModule("orbit_highlight")
    if Hl and Hl.close then pcall(Hl.close, self.ui) end
    local Dict = loadModule("orbit_dict")
    if Dict and Dict.close then pcall(Dict.close, self.ui) end
    local Toc = loadModule("orbit_toc")
    if Toc and Toc.close then pcall(Toc.close, self.ui) end
    local Bm = loadModule("orbit_bookmarks")
    if Bm and Bm.close then pcall(Bm.close, self.ui) end
    local Search = loadModule("orbit_search")
    if Search and Search.close then pcall(Search.close, self.ui) end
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
    self:closeOverlay()
    self:clearOrigin()
    local Sheet = loadModule("orbit_configsheet")
    if Sheet and Sheet.close then pcall(Sheet.close, self.ui) end
    local Hl = loadModule("orbit_highlight")
    if Hl and Hl.close then pcall(Hl.close, self.ui) end
    local Dict = loadModule("orbit_dict")
    if Dict and Dict.close then pcall(Dict.close, self.ui) end
    local Toc = loadModule("orbit_toc")
    if Toc and Toc.close then pcall(Toc.close, self.ui) end
    local Bm = loadModule("orbit_bookmarks")
    if Bm and Bm.close then pcall(Bm.close, self.ui) end
    local Search = loadModule("orbit_search")
    if Search and Search.close then pcall(Search.close, self.ui) end
end

function OrbitReader:onCloseWidget()
    if not self.active then return end
    self:closeOverlay()
    self:removeConfigSheetHook()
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

    -- Flag ReaderMenu's own ShowConfigMenu so it gets the stock dialog.
    local menu = ui.menu
    if menu then
        hook.menu = menu
        for _i, name in ipairs({ "onTapShowMenu", "onSwipeShowMenu" }) do
            local prev = rawget(menu, name)
            local shadow = function(this, ...)
                local fn = prev or getmetatable(this)[name]
                plugin._menu_opening = true
                local res = { pcall(fn, this, ...) }
                plugin._menu_opening = false
                if not res[1] then error(res[2], 0) end
                return unpack(res, 2)
            end
            hook[name] = { prev = prev, shadow = shadow }
            menu[name] = shadow
        end
    end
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
    local menu = hook.menu
    if menu then
        for _i, name in ipairs({ "onTapShowMenu", "onSwipeShowMenu" }) do
            local h = hook[name]
            if h and rawget(menu, name) == h.shadow then menu[name] = h.prev end
        end
    end
    self._menu_opening = false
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
    local function toggle(key, text, help, enabled_func)
        return {
            text = text,
            help_text = help,
            enabled_func = enabled_func,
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
            toggle("custom_footer", _("BookOrbit-style reading footer"),
                _("Restyles KOReader's status bar progress into a BookOrbit track with chapter ticks. The footer keeps its height, so the page layout does not change."),
                function() return loadModule("orbit_footer") ~= nil end),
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
        self:closeOverlay()
        local Sheet = loadModule("orbit_configsheet")
        if Sheet then pcall(Sheet.close, self.ui) end
        local Hl = loadModule("orbit_highlight")
        if Hl and Hl.close then pcall(Hl.close, self.ui) end
        local Dict = loadModule("orbit_dict")
        if Dict and Dict.close then pcall(Dict.close, self.ui) end
        local Toc = loadModule("orbit_toc")
        if Toc and Toc.close then pcall(Toc.close, self.ui) end
        local Bm = loadModule("orbit_bookmarks")
        if Bm and Bm.close then pcall(Bm.close, self.ui) end
        local Search = loadModule("orbit_search")
        if Search and Search.close then pcall(Search.close, self.ui) end
        if self:getSetting("custom_footer") then self:applyFooterHook() end
    elseif key == "config_sheet" then
        self:applyConfigSheetHook()
    elseif key == "custom_footer" then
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
