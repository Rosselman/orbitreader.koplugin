--[[
orbitreader smoke suite: behavioural tests with stubbed KOReader modules.

Run from the repository root:
    luajit tests/smoke.lua
(or `python3 tests/run_smoke.py`, which uses lupa's bundled LuaJIT 2.1)
]]

package.path = "orbitreader.koplugin/?.lua;" .. package.path

-- ======================================================== tiny test runner
local passed, failed = 0, 0
local log -- forward
local function test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    -- Swallowed (pcall-guarded) errors are surfaced so they cannot hide.
    for _, e in ipairs(log or {}) do
        if e.kind == "warn" then
            local parts = {}
            for i = 1, #e do parts[#parts + 1] = tostring(e[i]) end
            print("       warn: " .. table.concat(parts, " "))
        end
    end
    if ok then
        passed = passed + 1
        print("  ok   " .. name)
    else
        failed = failed + 1
        print("  FAIL " .. name .. "\n" .. tostring(err))
    end
end
local function eq(a, b, msg)
    if a ~= b then error((msg or "values differ") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end
local function truthy(v, msg) if not v then error(msg or "expected truthy", 2) end end

-- ================================================================== stubs
log = {}
local function rec(kind, ...) table.insert(log, { kind = kind, ... }) end
local function count(kind, pred)
    local n = 0
    for _, e in ipairs(log) do if e.kind == kind and (not pred or pred(e)) then n = n + 1 end end
    return n
end
local function last(kind)
    for i = #log, 1, -1 do if log[i].kind == kind then return log[i] end end
end
local function clearLog() for i = #log, 1, -1 do log[i] = nil end end

-- Classes, KOReader style: Widget:extend / Widget:new (widget.lua)
local Widget = {}
Widget.__index = Widget
function Widget:extend(sub)
    sub = sub or {}
    setmetatable(sub, self)
    self.__index = self
    return sub
end
function Widget:new(o)
    o = self:extend(o)
    if o.init then o:init() end
    return o
end
function Widget:getSize() return self.dimen or { w = 0, h = 0 } end
function Widget:paintTo() end
function Widget:free() end
function Widget:handleEvent(ev)
    if self[ev.handler] then return self[ev.handler](self, unpack(ev.args, 1, ev.argc)) end
end

local Geom = {}
Geom.__index = Geom
function Geom:new(o)
    o = o or {}
    o.x = o.x or 0; o.y = o.y or 0; o.w = o.w or 0; o.h = o.h or 0
    return setmetatable(o, Geom)
end
function Geom:copy() return Geom:new{ x = self.x, y = self.y, w = self.w, h = self.h } end
function Geom:combine(b)
    if not b then return self:copy() end
    local x, y = math.min(self.x, b.x), math.min(self.y, b.y)
    local x2 = math.max(self.x + self.w, b.x + b.w)
    local y2 = math.max(self.y + self.h, b.y + b.h)
    return Geom:new{ x = x, y = y, w = x2 - x, h = y2 - y }
end

local WidgetContainer = Widget:extend{}
function WidgetContainer:getSize()
    if self.dimen and self.dimen.w then return self.dimen end
    return self[1] and self[1]:getSize() or Geom:new{}
end
function WidgetContainer:paintTo(bb, x, y)
    if self[1] then self[1]:paintTo(bb, x, y) end
end
function WidgetContainer:free()
    for _, c in ipairs(self) do if c.free then c:free() end end
end
function WidgetContainer:handleEvent(ev)
    for _, c in ipairs(self) do
        if c.handleEvent and c:handleEvent(ev) then return true end
    end
    return Widget.handleEvent(self, ev)
end

local InputContainer = WidgetContainer:extend{}
function InputContainer:getSize() return self.dimen end

-- HorizontalGroup / VerticalGroup follow the real widgets' caching contract
-- (frontend/ui/widget/verticalgroup.lua, horizontalgroup.lua): getSize()
-- computes _size and _offsets only while _size is nil, paintTo() indexes
-- _offsets[i] unguarded, resetLayout()/free() clear both.
local function checkSize(widget, who)
    local s = widget:getSize()
    assert(type(s) == "table" and type(s.w) == "number" and type(s.h) == "number",
        who .. ": child getSize() must return numeric w and h")
    return s
end
local HorizontalGroup = WidgetContainer:extend{ align = "center", _size = nil }
function HorizontalGroup:getSize()
    if not self._size then
        self._size = { w = 0, h = 0 }
        self._offsets = {}
        for i, widget in ipairs(self) do
            local w_size = checkSize(widget, "HorizontalGroup")
            self._offsets[i] = { x = self._size.w, y = w_size.h }
            self._size.w = self._size.w + w_size.w
            if w_size.h > self._size.h then self._size.h = w_size.h end
        end
    end
    return self._size
end
function HorizontalGroup:paintTo(bb, x, y)
    local size = self:getSize()
    for i, widget in ipairs(self) do
        if self.align == "center" then
            widget:paintTo(bb, x + self._offsets[i].x, y + math.floor((size.h - self._offsets[i].y) / 2))
        elseif self.align == "top" then
            widget:paintTo(bb, x + self._offsets[i].x, y)
        elseif self.align == "bottom" then
            widget:paintTo(bb, x + self._offsets[i].x, y + size.h - self._offsets[i].y)
        end
    end
end
function HorizontalGroup:resetLayout() self._size = nil; self._offsets = {} end
function HorizontalGroup:free() self:resetLayout(); WidgetContainer.free(self) end
local VerticalGroup = WidgetContainer:extend{ align = "center", _size = nil, _offsets = {} }
function VerticalGroup:getSize()
    if not self._size then
        self._size = { w = 0, h = 0 }
        self._offsets = {}
        for i, widget in ipairs(self) do
            local w_size = checkSize(widget, "VerticalGroup")
            self._offsets[i] = { x = w_size.w, y = self._size.h }
            self._size.h = self._size.h + w_size.h
            if w_size.w > self._size.w then self._size.w = w_size.w end
        end
    end
    return self._size
end
function VerticalGroup:paintTo(bb, x, y)
    local size = self:getSize()
    for i, widget in ipairs(self) do
        if self.align == "center" then
            widget:paintTo(bb, x + math.floor((size.w - self._offsets[i].x) / 2), y + self._offsets[i].y)
        elseif self.align == "left" then
            widget:paintTo(bb, x, y + self._offsets[i].y)
        elseif self.align == "right" then
            widget:paintTo(bb, x + size.w - self._offsets[i].x, y + self._offsets[i].y)
        end
    end
end
function VerticalGroup:resetLayout() self._size = nil; self._offsets = {} end
function VerticalGroup:free() self:resetLayout(); WidgetContainer.free(self) end
local HorizontalSpan = Widget:extend{ width = 0 }
function HorizontalSpan:getSize() return Geom:new{ w = self.width, h = 0 } end
local VerticalSpan = Widget:extend{ width = 0 }
function VerticalSpan:getSize() return Geom:new{ w = 0, h = self.width } end
local CenterContainer = WidgetContainer:extend{}
function CenterContainer:getSize() return self.dimen end
function CenterContainer:paintTo(bb, x, y)
    local s = self[1]:getSize()
    self[1]:paintTo(bb, x + math.floor((self.dimen.w - s.w) / 2), y + math.floor((self.dimen.h - s.h) / 2))
end
local LeftContainer = WidgetContainer:extend{}
function LeftContainer:getSize() return self.dimen end
function LeftContainer:paintTo(bb, x, y)
    local s = self[1]:getSize()
    self[1]:paintTo(bb, x, y + math.floor((self.dimen.h - s.h) / 2))
end
local TextWidget = Widget:extend{ padding = 0 }
function TextWidget:getSize()
    local w = #tostring(self.text) * 9
    if self.max_width then w = math.min(w, self.max_width) end
    return Geom:new{ w = w, h = 22 }
end
function TextWidget:getBaseline() return 16 end
function TextWidget:paintTo(bb, x, y)
    assert(type(x) == "number" and type(y) == "number", "text paint coords")
    rec("text", self.text, self.fgcolor)
end
local IconWidget = Widget:extend{}
function IconWidget:init() rec("icon", self.icon or self.file) end
function IconWidget:getSize() return Geom:new{ w = self.width, h = self.height } end
function IconWidget:paintTo(bb, x, y) assert(type(x) == "number", "icon x") end

-- Blitbuffer
local function color(v) return { v = v } end
local BB = {
    COLOR_BLACK = color(0), COLOR_WHITE = color(255), TYPE_BB8 = 1, TYPE_BBRGB16 = 3, TYPE_BBRGB32 = 5,
}
for _, n in ipairs({ "GRAY_1","GRAY_2","GRAY_3","GRAY_4","GRAY_5","GRAY_6","GRAY_7","DARK_GRAY","GRAY_9",
                     "GRAY","GRAY_B","LIGHT_GRAY","GRAY_D","GRAY_E" }) do
    BB["COLOR_" .. n] = color(n)
end
BB.isColor8 = function(c) return not c.rgb end
BB.ColorRGB32 = function(r, g, b, a) return { rgb = true, r = r, g = g, b = b, a = a } end

local paint_calls = {}
local FakeBB = {}
FakeBB.__index = FakeBB
local function newBB(w, h) return setmetatable({ w = w or 1072, h = h or 1448 }, FakeBB) end
local function checkArgs(name, x, y, w, h, c)
    assert(type(x) == "number" and type(y) == "number" and type(w) == "number" and type(h) == "number",
        name .. ": non-numeric geometry")
    assert(c ~= nil, name .. ": nil colour")
    paint_calls[name] = (paint_calls[name] or 0) + 1
end
function FakeBB:paintRect(x, y, w, h, c) checkArgs("paintRect", x, y, w, h, c); assert(BB.isColor8(c), "gray painter got RGB") end
function FakeBB:paintRectRGB32(x, y, w, h, c) checkArgs("paintRectRGB32", x, y, w, h, c) end
function FakeBB:paintRoundedRect(x, y, w, h, c, r) checkArgs("paintRoundedRect", x, y, w, h, c); assert(BB.isColor8(c), "gray rounded got RGB") end
function FakeBB:paintRoundedRectRGB32(x, y, w, h, c, r) checkArgs("paintRoundedRectRGB32", x, y, w, h, c) end
function FakeBB:paintBorder(x, y, w, h, bw, c, r) checkArgs("paintBorder", x, y, w, h, c); assert(BB.isColor8(c)) end
function FakeBB:paintBorderRGB32(x, y, w, h, bw, c, r) checkArgs("paintBorderRGB32", x, y, w, h, c) end
function FakeBB:colorblitFrom() paint_calls.colorblit = (paint_calls.colorblit or 0) + 1 end
function FakeBB:colorblitFromRGB32() paint_calls.colorblitRGB = (paint_calls.colorblitRGB or 0) + 1 end
function FakeBB:fill() end
function FakeBB:free() end
function FakeBB:getWidth() return self.w end
function FakeBB:getHeight() return self.h end
BB.new = function(w, h) return newBB(w, h) end

-- Device
local color_screen = false
local Screen = {
    getWidth = function() return 1072 end, getHeight = function() return 1448 end,
    getDPI = function() return 300 end,
    scaleBySize = function(_, v) return math.ceil(v * 1072 / 600) end,
    isColorScreen = function() return color_screen end,
    isColorEnabled = function() return color_screen end,
}
local powerd = {
    getCapacity = function() return 82 end, isCharging = function() return false end,
    isFrontlightOn = function() return true end,
}
local Device = {
    screen = Screen,
    input = { group = { Back = { "Back" } } },
    isTouchDevice = function() return true end,
    hasKeys = function() return false end,
    hasEinkScreen = function() return true end,
    isAndroid = function() return false end,
    hasFrontlight = function() return true end,
    hasWifiToggle = function() return true end,
    hasColorScreen = function() return color_screen end,
    getPowerDevice = function() return powerd end,
    showLightDialog = function() rec("lightdialog") end,
}

-- UIManager
local UIManager = { _stack = {}, _queue = {} }
function UIManager:show(w, ...)
    table.insert(self._stack, w)
    rec("show", w)
    if w.onShow then w:onShow() end
end
function UIManager:close(w)
    for i = #self._stack, 1, -1 do
        if self._stack[i] == w then
            table.remove(self._stack, i)
            rec("close", w)
            if w.onCloseWidget then w:onCloseWidget() end
            return
        end
    end
end
function UIManager:isWidgetShown(w)
    for _, x in ipairs(self._stack) do if x == w then return true end end
    return false
end
function UIManager:setDirty(w, mode, region, dither)
    if type(mode) == "function" then mode, region, dither = mode() end
    assert(w ~= nil, "setDirty received a nil widget")
    rec("dirty", w, mode, region, dither)
end
function UIManager:scheduleIn(t, fn) table.insert(self._queue, fn) end
function UIManager:unschedule(fn)
    for i = #self._queue, 1, -1 do if self._queue[i] == fn then table.remove(self._queue, i) end end
end
function UIManager:nextTick(fn) fn() end
function UIManager:tickAfterNext(fn) fn() end
function UIManager:sendEvent(ev) rec("sendEvent", ev.name) end
function UIManager:runScheduled()
    local q = self._queue
    self._queue = {}
    for _, fn in ipairs(q) do fn() end
end
function UIManager:top() return self._stack[#self._stack] end

local Event = {}
function Event:new(name, ...)
    return { name = name, handler = "on" .. name, args = { ... }, argc = select("#", ...) }
end

-- Settings
local gsettings_writes = 0
G_reader_settings = {
    data = { night_mode = false },
    isTrue = function(self, k) return self.data[k] == true end,
    nilOrTrue = function(self, k) return self.data[k] ~= false end,
    readSetting = function(self, k) return self.data[k] end,
    saveSetting = function(self, k, v) gsettings_writes = gsettings_writes + 1; self.data[k] = v end,
}
G_defaults = { readSetting = function(_, k)
    if k == "DTAP_ZONE_MENU" then return { x = 0, y = 0, w = 1, h = 1/8 } end
    if k == "DTAP_ZONE_MENU_EXT" then return { x = 1/4, y = 0, w = 2/4, h = 1/5 } end
end }
local settings_store = {}
local LuaSettings = { open = function()
    return {
        readSetting = function(_, k) return settings_store[k] end,
        saveSetting = function(_, k, v) settings_store[k] = v end,
        flush = function() end,
    }
end }

-- ReaderConfig / ConfigDialog stubs
local ReaderConfig = Widget:extend{}
function ReaderConfig:onShowConfigMenu() rec("stockshow"); return true end
function ReaderConfig:onCloseConfigMenu() rec("stockclose") end
local ConfigDialog = {
    onConfigChoice = function(self, name, value) self.ui:handleEvent(Event:new("ConfigChange", name, value)) end,
    onConfigEvent = function(self, event, arg, cb) self.ui:handleEvent(Event:new(event, arg, cb)) end,
    onConfigMoreChoose = function(self, values, default, name, event, args, name_text, param)
        rec("morechoose", name, event, param, default)
    end,
    onMakeDefault = function(self, name, name_text, values, labels, pos) rec("makedefault", name, pos) end,
    findOptionByName = function(self, name)
        for _, tab in ipairs(self.config_options) do
            for _, o in ipairs(tab.options) do if o.name == name then return o end end
        end
    end,
}

local pluginloader_instance = nil
local stubs = {
    ["ffi/blitbuffer"] = BB, ["device"] = Device, ["ui/geometry"] = Geom, ["ui/uimanager"] = UIManager,
    ["ui/event"] = Event, ["ui/font"] = { getFace = function(_, f, s) return { file = f, size = s } end },
    ["ui/gesturerange"] = Widget:extend{},
    ["ui/widget/widget"] = Widget, ["ui/widget/container/widgetcontainer"] = WidgetContainer,
    ["ui/widget/container/inputcontainer"] = InputContainer,
    ["ui/widget/container/centercontainer"] = CenterContainer,
    ["ui/widget/container/leftcontainer"] = LeftContainer,
    ["ui/widget/horizontalgroup"] = HorizontalGroup, ["ui/widget/verticalgroup"] = VerticalGroup,
    ["ui/widget/horizontalspan"] = HorizontalSpan, ["ui/widget/verticalspan"] = VerticalSpan,
    ["ui/widget/textwidget"] = TextWidget, ["ui/widget/iconwidget"] = IconWidget,
    ["ui/widget/infomessage"] = Widget:extend{ init = function(self) rec("info", self.text) end },
    ["ui/widget/menu"] = Widget:extend{ init = function(self) rec("menu", self.item_table) end },
    ["ui/widget/configdialog"] = ConfigDialog,
    ["apps/reader/modules/readerconfig"] = ReaderConfig,
    ["ui/bidi"] = { mirroredUILayout = function() return false end },
    ["ui/network/manager"] = { isWifiOn = function() return true end },
    ["datastorage"] = { getSettingsDir = function() return "/tmp" end },
    ["luasettings"] = LuaSettings,
    ["logger"] = { warn = function(...) rec("warn", ...) end, dbg = function() end, info = function() end },
    ["gettext"] = function(s) return s end,
    ["pluginloader"] = { getPluginInstance = function() return pluginloader_instance end },
}
for k, v in pairs(stubs) do package.preload[k] = function() return v end end

-- ============================================================ fake reader
local function DepGraph()
    local g = { nodes = {}, order = {}, deps = {} }
    function g:addNode(id) if not self.nodes[id] then self.nodes[id] = true; table.insert(self.order, id); self.deps[id] = {} end end
    function g:removeNode(id) self.nodes[id] = nil end
    function g:checkNode(id) return self.nodes[id] == true end
    function g:addNodeDep(node, dep) self:addNode(node); self:addNode(dep); self.deps[node][dep] = true end
    function g:removeNodeDep(node, dep) if self.deps[node] then self.deps[node][dep] = nil end end
    function g:serialize()
        local out, seen = {}, {}
        local function visit(id)
            if seen[id] or not self.nodes[id] then return end
            seen[id] = true
            for d in pairs(self.deps[id] or {}) do visit(d) end
            table.insert(out, id)
        end
        for _, id in ipairs(self.order) do visit(id) end
        return out
    end
    return g
end

local CreOptions = {
    prefix = "copt",
    { icon = "appbar.crop", options = {
        { name = "h_page_margins", name_text = "L/R Margins", buttonprogress = true,
          values = { {6,6},{10,10},{15,15},{20,20},{25,25},{30,30},{40,40} },
          args = { {6,6},{10,10},{15,15},{20,20},{25,25},{30,30},{40,40} },
          event = "SetPageHorizMargins", hide_on_apply = true },
    } },
    { icon = "appbar.textsize", options = {
        { name = "font_size", name_text = "Font Size", item_text = { "18","20","22","24","26","28" },
          item_font_size = { 14, 16, 17, 18, 20, 22 }, -- a table, as in the real CreOptions
          values = { 18, 20, 22, 24, 26, 28 }, args = { 18, 20, 22, 24, 26, 28 }, event = "SetFontSize" },
        { name = "font_fine_tune", name_text = "Font Size", toggle = { "decrease", "increase" },
          values = {}, args = { -0.5, 0.5 }, event = "ChangeSize", more_options = true,
          more_options_param = { value_min = 12, value_max = 255, value_step = 0.5, name = "font_size", event = "SetFontSize" } },
        { name = "word_spacing", name_text = "Word Spacing", toggle = { "small", "medium", "large" },
          values = { {75,50},{95,75},{100,90} }, args = { {75,50},{95,75},{100,90} },
          default_value = {95,75}, event = "SetWordSpacing", more_options = true,
          more_options_param = { left_min = 10, left_max = 500, right_min = 25, right_max = 100 },
          show_true_value_func = function(v) return "x" end },
    } },
    { icon = "appbar.contrast", options = {
        { name = "font_gamma", name_text = "Contrast", buttonprogress = true,
          values = {10, 15, 25, 30, 36, 43, 49, 56}, args = {10, 15, 25, 30, 36, 43, 49, 56},
          labels = {0.8, 1.0, 1.45, 1.90, 2.50, 4.0, 8.0, 15.0}, event = "SetFontGamma" },
    } },
    { icon = "appbar.settings", options = {
        { name = "status_line", name_text = "Alt Status Bar", toggle = { "off", "on" },
          values = { 1, 0 }, args = { 1, 0 }, event = "SetStatusLine" },
        { name = "embedded_css", name_text = "Embedded Style", toggle = { "off", "on" },
          values = { 0, 1 }, args = { false, true }, event = "ToggleEmbeddedStyleSheet" },
        { name = "embedded_fonts", name_text = "Embedded Fonts", toggle = { "off", "on" },
          values = { 0, 1 }, args = { false, true }, event = "ToggleEmbeddedFonts",
          enabled_func = function(configurable) return configurable.embedded_css == 1 end },
        { name = "nightmode_images", name_text = "Invert Images", toggle = { "off", "on" },
          values = { 0, 1 }, args = { false, true }, event = "ToggleNightmodeImages",
          show_func = function() return G_reader_settings.data.night_mode end },
    } },
}
-- A long tab to exercise pagination.
local long_tab = { icon = "appbar.pagefit", options = {} }
for i = 1, 14 do
    table.insert(long_tab.options, { name = "opt" .. i, name_text = "Option " .. i, toggle = { "a", "b" },
        values = { 0, 1 }, args = { 0, 1 }, event = "Dummy" .. i })
end
table.insert(CreOptions, long_tab)

local KoptOptions = {
    prefix = "kopt",
    { icon = "appbar.rotation", options = {
        { name = "rotation_mode", name_text = "Rotation", item_icons_func = function() return { "rot.a", "rot.b", "rot.c", "rot.d" } end,
          current_func = function() return 1 end, values = { 0, 1, 2, 3 }, args = { 0, 1, 2, 3 }, event = "SetRotationMode" },
    } },
    { icon = "appbar.crop", options = {
        { name = "trim_page", name_text = "Crop", toggle = { "auto", "manual", "semi", "none" },
          values = { 3, 1, 2, 0 }, args = { "auto", "manual", "semi", "none" }, event = "PageCrop" },
        { name = "page_margin", name_text = "Margin", buttonprogress = true,
          values = { 0.05, 0.1, 0.2, 0.3, 0.5, 0.8 }, args = { 0.05, 0.1, 0.2, 0.3, 0.5, 0.8 },
          labels = { "XS", "S", "M", "L", "XL", "XXL" }, event = "MarginUpdate", more_options = true,
          more_options_param = { value_min = 0, value_max = 1.5, value_step = 0.05 } },
    } },
    { icon = "appbar.pagefit", options = {
        { name = "zoom_mode_genus", name_text = "Fit", item_icons = { "z1", "z2", "z3", "z4", "z5" },
          values = { 4, 3, 2, 1, 0 }, args = { 4, 3, 2, 1, 0 }, event = "DefineZoom" },
        { name = "zoom_factor", name_text = "Zoom", toggle = { "a", "b", "c" }, values = { 1, 2, 3 }, args = { 1, 2, 3 },
          event = "DefineZoom", show_func = function(c) return (c.zoom_mode_genus or 4) == 0 end },
        { name = "zoom_overlap_h", name_text = "Overlap", buttonprogress = true, values = { 0, 12, 24, 36, 48, 60, 72 },
          args = { 0, 12, 24, 36, 48, 60, 72 }, event = "DefineZoom",
          enabled_func = function(c) return (c.text_wrap or 0) == 0 end },
    } },
    { icon = "appbar.textsize", options = {
        { name = "font_size", name_text = "Font Size", item_text = { "A","B","C","D","E","F" }, item_font_size = { 14, 16, 18, 20, 22, 24 },
          values = { 0.2, 0.4, 0.6, 0.8, 1.0, 1.4 }, args = { 0.2, 0.4, 0.6, 0.8, 1.0, 1.4 }, event = "FontSizeUpdate" },
        { name = "text_wrap", name_text = "Reflow", toggle = { "off", "on" }, values = { 0, 1 }, args = { 0, 1 }, event = "ReflowUpdated" },
        { name = "word_spacing", name_text = "Word Gap", toggle = { "s", "m", "l" }, values = { 0, 1, 2 }, args = { 0, 1, 2 } },
    } },
    { icon = "appbar.contrast", options = {
        { name = "contrast", name_text = "Contrast", buttonprogress = true, values = { 0.8, 1, 2, 5, 10, 25, 50 },
          args = { 0.8, 1, 2, 5, 10, 25, 50 }, event = "GammaUpdate" },
        { name = "saturation", name_text = "Saturation", show = false, buttonprogress = true, values = { 0, 1 }, args = { 0, 1 } },
    } },
    { icon = "appbar.settings", options = {
        { name = "doc_language", name_text = "Lang", toggle = { "en", "pt" }, values = { "en", "pt" }, args = { "en", "pt" }, event = "DocLangUpdate" },
        { name = "max_columns", name_text = "Columns", item_icons = { "c1", "c2", "c3" }, values = { 1, 2, 3 }, args = { 1, 2, 3 } },
    } },
}

local function makeFooter()
    local ReaderFooter = Widget:extend{}
    function ReaderFooter:updateFooterContainer()
        rec("ufc")
        self.footer_text.fgcolor = BB.COLOR_BLACK -- a rebuild that resets the caption
    end
    function ReaderFooter:onTocReset() rec("footer_tocreset") end
    function ReaderFooter:onUpdateFooter(force) rec("onUpdateFooter", force) end
    function ReaderFooter:refreshFooter() rec("refreshFooter") end
    function ReaderFooter:getHeight() return self.height + self.bottom_padding end
    local ProgressWidget = Widget:extend{}
    function ProgressWidget:paintTo() rec("stockbarpaint") end
    local footer = ReaderFooter:new{
        height = 30, bottom_padding = 2, pages = 200, pageno = 10,
        settings = { progress_style_thin = false, toc_markers = true },
        progress_bar = ProgressWidget:new{ width = 900, height = 14, margin_h = 3, percentage = 0.05 },
        footer_text = TextWidget:new{ text = "10 / 200" },
        footer_content = { dimen = Geom:new{ x = 0, y = 1400, w = 1072, h = 32 } },
    }
    return footer
end

local function makeMenuClass(ui)
    local ReaderMenu = Widget:extend{}
    function ReaderMenu:onShowMenu() rec("showmenu"); self.menu_container = { menu = true }; UIManager:show(self.menu_container); return true end
    function ReaderMenu:onTapShowMenu(ges)
        if G_reader_settings:nilOrTrue("show_bottom_menu") then ui:handleEvent(Event:new("ShowConfigMenu")) end
        return self:onShowMenu()
    end
    function ReaderMenu:onSwipeShowMenu(ges)
        if ges and ges.direction ~= "south" then return end
        rec("swipemenu")
        if G_reader_settings:nilOrTrue("show_bottom_menu") then ui:handleEvent(Event:new("ShowConfigMenu")) end
        return self:onShowMenu()
    end
    return ReaderMenu
end

local function makeUI(o)
    o = o or {}
    local ui = { _zones = {}, events = {}, current = 10, total = 200, handlers = {} }
    ui.touch_zone_dg = DepGraph()
    ui.document = {
        file = "/books/A Book.epub",
        configurable = { font_size = 22, word_spacing = {95,75}, status_line = 0, font_gamma = 25,
                         embedded_css = 0, embedded_fonts = 0, h_page_margins = {15,15} },
        getPageCount = function() return ui.total end,
        getCurrentPage = function() return ui.current end,
        getPageFromXPointer = function(_, xp) return tonumber(xp:match("(%d+)")) end,
    }
    ui.doc_props = { display_title = "A Book" }
    ui.rolling = {}
    function ui:getCurrentPage() return self.current end
    ui.toc = {
        toc = {},
        getTocTitleByPage = function(_, p) return "Chapter " .. (math.floor((p - 1) / 40) + 1) end,
        getTocTicksFlattened = function() return { 1, 41, 81, 121, 161 } end,
        getPreviousChapter = function(_, p) local c = math.floor((p - 1) / 40) * 40 + 1; if c >= p then c = c - 40 end; return c >= 1 and c or nil end,
        getNextChapter = function(_, p) local n = math.floor((p - 1) / 40) * 40 + 41; return n <= 200 and n or nil end,
        getChapterPagesLeft = function(_, p) return 40 - ((p - 1) % 40) - 1 end,
        onShowToc = function() rec("showtoc") end,
    }
    ui.bookmarked = false
    ui.bookmark = {
        isPageBookmarked = function() return ui.bookmarked end,
        onToggleBookmark = function() ui.bookmarked = not ui.bookmarked; rec("togglebookmark") end,
        onShowBookmark = function() rec("showbookmarks") end,
    }
    ui.search = { onShowFulltextSearchInput = function() rec("search") end }
    ui.link = { location_stack = {} }
    function ui.link:getCurrentLocation() return { xpointer = "/body/p" .. ui.current } end
    function ui.link:addCurrentLocationToStack(loc) table.insert(self.location_stack, loc) end
    ui.highlight = {}
    ui.font = { font_face = "Noto Serif", face_table = {
        { text = "Font settings", sub_item_table = {} },
        { text = "Noto Serif", menu_item_id = "Noto Serif", callback = function() rec("setfont", "Noto Serif") end },
        { text = "Literata", menu_item_id = "Literata", callback = function() rec("setfont", "Literata") end },
    } }
    ui.menu = makeMenuClass(ui):new{}
    ui.menu.registerToMainMenu = function() rec("registermenu") end
    ui.config = ReaderConfig:new{ options = CreOptions, configurable = ui.document.configurable }
    ui.view = { footer = makeFooter(), footer_visible = true }
    ui.view.footer.view = ui.view
    ui.view.footer.ui = ui
    function ui:registerTouchZones(zones)
        for _, z in ipairs(zones) do
            if self._zones[z.id] then self.touch_zone_dg:removeNode(z.id) end
            self._zones[z.id] = { def = z, handler = z.handler }
            self.touch_zone_dg:addNode(z.id)
            for _, ov in ipairs(z.overrides or {}) do self.touch_zone_dg:addNodeDep(ov, z.id) end
        end
        self._ordered_touch_zones = {}
        for _, id in ipairs(self.touch_zone_dg:serialize()) do
            if self._zones[id] then table.insert(self._ordered_touch_zones, self._zones[id]) end
        end
    end
    function ui:unRegisterTouchZones(zones)
        for _, z in ipairs(zones) do self._zones[z.id] = nil; self.touch_zone_dg:removeNode(z.id) end
    end
    function ui:handleEvent(ev)
        table.insert(self.events, ev)
        local name, a = ev.name, ev.args
        if name == "GotoPage" then
            self.current = a[1]
            if self.plugin then self.plugin:onPageUpdate(a[1]) end
        elseif name == "RestoreBookLocation" then
            self.current = tonumber(a[1].xpointer:match("(%d+)$"))
            if self.plugin then self.plugin:onPageUpdate(self.current) end
        elseif name == "ConfigChange" then
            self.document.configurable[a[1]] = a[2]
        elseif name == "ShowConfigMenu" then
            if self.config then return self.config:onShowConfigMenu() end
        end
        if self.handlers[name] then return self.handlers[name](unpack(a, 1, ev.argc)) end
        return true
    end
    -- the tap_link / highlight zones exist before us
    ui:registerTouchZones({
        { id = "tap_forward", ges = "tap", screen_zone = {} },
        { id = "tap_link", ges = "tap", screen_zone = {}, overrides = { "tap_forward" } },
        { id = "readerhighlight_tap", ges = "tap", screen_zone = {}, overrides = { "tap_forward" } },
        { id = "readermenu_tap", ges = "tap", screen_zone = {}, overrides = { "tap_forward" } },
    })
    return ui
end

local function reset()
    clearLog()
    UIManager._stack, UIManager._queue = {}, {}
    for k in pairs(settings_store) do settings_store[k] = nil end
    for k in pairs(paint_calls) do paint_calls[k] = nil end
    G_reader_settings.data = { night_mode = false }
    gsettings_writes = 0
    color_screen = false
    pluginloader_instance = nil
end

local Theme = require("orbit_theme")
local OrbitReader = require("main")
local Overlay = require("orbit_overlay")
local Sheet = require("orbit_configsheet")
local Footer = require("orbit_footer")

local function newPlugin(ui)
    local plugin = OrbitReader:new{ ui = ui }
    ui.plugin = plugin
    return plugin
end

local function events(ui, name)
    local out = {}
    for _, e in ipairs(ui.events) do if e.name == name then table.insert(out, e) end end
    return out
end

-- =================================================================== tests
print("orbitreader smoke suite")

-- ---------------------------------------------------------------- guard
test("ReaderUI guard: FileManager-like ui stays inert", function()
    reset()
    local fm = { file_chooser = {}, menu = { registerToMainMenu = function() rec("registermenu") end } }
    local p = OrbitReader:new{ ui = fm }
    eq(p.active, nil, "inactive")
    eq(count("registermenu"), 0, "no menu registration")
    p:onReaderReady(); p:onCloseDocument(); p:onCloseWidget()
    eq(OrbitReader:new{ ui = nil }.active, nil)
end)

test("ReaderUI guard: reader ui activates and registers menu", function()
    reset()
    local ui = makeUI()
    local p = newPlugin(ui)
    truthy(p.active)
    eq(count("registermenu"), 1)
end)

-- ---------------------------------------------------------------- bridge
test("Bridge: openBookOrbit returning nil is a success (single dispatch)", function()
    reset()
    local ui = makeUI()
    local calls = {}
    ui.bookorbit = { ui = ui,
        openBookOrbit = function() table.insert(calls, "openBookOrbit") return nil end,
        onBookOrbitOpenDashboard = function() table.insert(calls, "onOpen") end }
    OrbitReader.Bridge.openDashboard(ui)
    eq(#calls, 1); eq(calls[1], "openBookOrbit")
    eq(#events(ui, "BookOrbitOpenDashboard"), 0, "no event fallback")
end)

test("Bridge: error falls back once, absent methods fall back to the event", function()
    reset()
    local ui = makeUI()
    local calls = {}
    ui.bookorbit = { ui = ui,
        openBookOrbit = function() error("boom") end,
        onBookOrbitOpenDashboard = function() table.insert(calls, "onOpen") end }
    OrbitReader.Bridge.openDashboard(ui)
    eq(#calls, 1); eq(calls[1], "onOpen")
    ui.bookorbit = { ui = ui }
    OrbitReader.Bridge.openDashboard(ui)
    eq(#events(ui, "BookOrbitOpenDashboard"), 1)
end)

test("Bridge: This book when logged in calls openBookSheet once", function()
    reset()
    local ui = makeUI()
    local calls = {}
    ui.bookorbit = { ui = ui, isLoggedIn = function() return true end,
        openBookSheet = function() table.insert(calls, "sheet") end,
        onBookOrbitThisBook = function() table.insert(calls, "event") end }
    OrbitReader.Bridge.openThisBook(ui)
    eq(#calls, 1); eq(calls[1], "sheet")
end)

test("Bridge: This book when signed out passes a post-login callback", function()
    reset()
    local ui = makeUI()
    local calls, cb = {}, nil
    ui.bookorbit = { ui = ui, isLoggedIn = function() return false end,
        openSignIn = function(_, on_signed_in) table.insert(calls, "signin"); cb = on_signed_in end,
        openBookSheet = function() table.insert(calls, "sheet") end }
    OrbitReader.Bridge.openThisBook(ui)
    eq(#calls, 1); eq(calls[1], "signin")
    truthy(type(cb) == "function", "callback passed")
    cb()
    eq(calls[2], "sheet")
end)

test("Bridge: PluginLoader instance from another ui (FileManager) is rejected", function()
    reset()
    local ui = makeUI()
    local called = false
    pluginloader_instance = { ui = { file_chooser = {} }, openBookOrbit = function() called = true end }
    eq(OrbitReader.Bridge.available(ui), false)
    OrbitReader.Bridge.openDashboard(ui)
    eq(called, false)
    eq(count("info"), 1, "notice shown")
    pluginloader_instance = { ui = ui, openBookOrbit = function() called = true end }
    eq(OrbitReader.Bridge.available(ui), true)
    OrbitReader.Bridge.openDashboard(ui)
    eq(called, true)
end)

-- ----------------------------------------------------------------- theme
test("Theme.dirtyUnder targets ui itself when ui.dialog is nil", function()
    reset()
    local ui = makeUI()
    Theme.dirtyUnder(ui, Geom:new{ w = 10, h = 10 })
    eq(last("dirty")[1], ui)
    local dialog = {}
    ui.dialog = dialog
    Theme.dirtyUnder(ui)
    eq(last("dirty")[1], dialog)
    Theme.dirtyUnder(nil)
    eq(last("dirty")[1], "all")
end)

test("Theme: grayscale vs colour palettes and painters", function()
    reset()
    local p = Theme.palette("outline")
    truthy(BB.isColor8(p.accent), "gray accent without colour")
    color_screen = true
    local pc = Theme.palette("soft")
    truthy(not BB.isColor8(pc.accent), "RGB accent on colour")
    eq(pc.card_border, 0, "soft has no border")
    local bb = newBB()
    Theme.paintTrack(bb, 0, 0, 300, 20, { palette = pc, frac = 0.4, ticks = { 0.2, 0.6 }, knob = true, marker = 0.1 })
    truthy((paint_calls.paintRoundedRectRGB32 or 0) >= 1, "RGB fill used")
    local card = Theme.card{ palette = pc, w = 400, child = Theme.text("x", { col = pc.accent }) }
    card:paintTo(bb, 0, 0)
    truthy((paint_calls.colorblitRGB or 0) >= 1, "RGB text via mask")
    local top = Theme.RoundedBox:new{ width = 300, height = 100, radius = 20, bg = BB.COLOR_WHITE,
        border = 2, border_col = BB.COLOR_BLACK, top_only = true, Theme.span(1) }
    top:paintTo(bb, 0, 0)
end)

test("Theme: hit testing picks the smallest area and honours slop", function()
    local hits = {}
    local a = Theme.hit(Theme.span(100, 100), { id = "big" }, hits)
    local b = Theme.hit(Theme.span(10, 10), { id = "small" }, hits)
    a.dimen = Geom:new{ x = 0, y = 0, w = 100, h = 100 }
    b.dimen = Geom:new{ x = 20, y = 20, w = 10, h = 10 }
    eq(Theme.findHit(hits, { x = 25, y = 25 }).action.id, "small")
    eq(Theme.findHit(hits, { x = 80, y = 80 }).action.id, "big")
    eq(Theme.findHit(hits, { x = 105, y = 50 }, 10).action.id, "big", "slop")
    eq(Theme.findHit(hits, { x = 500, y = 500 }), nil)
end)

-- --------------------------------------------------------------- overlay
local function openOverlay(ui, plugin)
    plugin:onReaderReady()
    local zone = ui._zones["orbitreader_tap"]
    truthy(zone, "centre zone registered")
    truthy(zone.handler({ pos = { x = 500, y = 700 } }), "tap consumed")
    local ov = plugin.overlay
    truthy(ov and UIManager:isWidgetShown(ov), "overlay shown")
    ov:paintTo(newBB(), 0, 0)
    return ov
end

local function hitCenter(ov, kind)
    for _, h in ipairs(ov.hits) do
        if h.action and h.action.kind == kind and h.dimen then
            return { x = h.dimen.x + math.floor(h.dimen.w / 2), y = h.dimen.y + math.floor(h.dimen.h / 2) }
        end
    end
    error("no hit for " .. kind)
end

test("Overlay: zone order keeps links and highlights first", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    local order = {}
    for i, z in ipairs(ui._ordered_touch_zones) do order[z.def.id] = i end
    truthy(order.tap_link < order.orbitreader_tap, "tap_link first")
    truthy(order.readerhighlight_tap < order.orbitreader_tap, "highlight first")
    truthy(order.orbitreader_tap < order.tap_forward, "before page turns")
end)

test("Overlay: opens, paints both cards, outside tap closes and repaints the page", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    truthy(ov.top_rect.h > 0 and ov.bottom_rect.h > 0)
    truthy(ov.top_rect.y + ov.top_rect.h < ov.bottom_rect.y, "cards do not overlap")
    clearLog()
    ov:onOrbitTap(nil, { pos = { x = 500, y = 700 } })
    truthy(not UIManager:isWidgetShown(ov), "closed")
    eq(plugin.overlay, nil)
    eq(last("dirty")[1], ui, "page repainted under the cards")
end)

test("Overlay: BookOrbit pill closes first, then bridges", function()
    reset()
    local ui = makeUI()
    local calls = {}
    ui.bookorbit = { ui = ui, openBookOrbit = function() table.insert(calls, UIManager:isWidgetShown(ui.plugin.overlay or {}) and "while-open" or "after-close") end }
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "bookorbit") })
    eq(calls[1], "after-close")
    truthy(not UIManager:isWidgetShown(ov))
end)

test("Overlay: top-edge swipe down forwards to ReaderMenu", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    ov:onOrbitSwipe(nil, { direction = "south", pos = { x = 500, y = 20 } })
    truthy(not UIManager:isWidgetShown(ov), "closed")
    eq(count("swipemenu"), 1)
    eq(count("stockshow"), 1, "stock bottom menu pairs with the stock top menu")
    eq(Sheet.current(ui), nil, "orbit sheet not opened for the stock pair")
end)

test("Overlay: swipe outside the cards closes and re-dispatches to the reader", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    local ges = { direction = "west", pos = { x = 900, y = 700 } }
    ov:onOrbitSwipe(nil, ges)
    truthy(not UIManager:isWidgetShown(ov))
    local g = events(ui, "Gesture")
    eq(#g, 1); eq(g[1].args[1], ges)
end)

test("Overlay: pan previews locally, pan_release commits once, jump-back works", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    local r = ov.track.dimen
    truthy(r and r.w > 0, "track painted")
    local start = { x = r.x + 5, y = r.y + 10 }
    ov:onOrbitPan(nil, { start_pos = start, pos = { x = r.x + math.floor(r.w / 2), y = r.y + 10 } })
    ov:onOrbitPan(nil, { start_pos = start, pos = { x = r.x + math.floor(r.w * 0.75), y = r.y + 10 } })
    eq(#events(ui, "GotoPage"), 0, "no jump while dragging")
    truthy(ov.preview_page and ov.preview_page > 100, "preview follows finger")
    ov:paintTo(newBB(), 0, 0)
    ov:onOrbitPanRelease(nil, { pos = { x = r.x + math.floor(r.w * 0.75), y = r.y + 10 } })
    local jumps = events(ui, "GotoPage")
    eq(#jumps, 1, "one commit")
    truthy(ui.current > 100)
    truthy(plugin.origin, "origin recorded")
    eq(plugin.origin.page, 10)
    eq(#ui.link.location_stack, 1, "location stack pushed")
    eq(plugin:getOriginPage(), 10)
    -- jump-back chip
    ov:paintTo(newBB(), 0, 0)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "return") })
    eq(ui.current, 10, "restored")
    eq(#events(ui, "RestoreBookLocation"), 1)
    eq(plugin.origin, nil, "origin cleared")
    eq(#ui.link.location_stack, 0, "stack popped")
end)

test("Overlay: manual page turn outside the overlay clears the origin", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    ov:goToPage(150)
    truthy(plugin.origin)
    ov:close()
    plugin:onPageUpdate(151)
    eq(plugin.origin, nil)
end)

test("Overlay: track tap commits immediately; chapter buttons jump", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    local r = ov.track.dimen
    ov:onOrbitTap(nil, { pos = { x = r.x + r.w - 1, y = r.y + 5 } })
    eq(ui.current, 200)
    ov:paintTo(newBB(), 0, 0)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "prev_chapter") })
    eq(ui.current, 161)
end)

test("Overlay: bookmark toggles in place and shows the active state", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "bookmark") })
    truthy(ui.bookmarked)
    truthy(UIManager:isWidgetShown(ov), "still open")
    truthy(ov.state.bookmarked, "active state")
end)

test("Overlay: declined while a highlight selection is active", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    ui.highlight.hold_pos = { x = 1, y = 1 }
    eq(ui._zones["orbitreader_tap"].handler({ pos = { x = 500, y = 700 } }), false)
    eq(plugin.overlay, nil)
end)

test("Overlay: top tap mode replaces only the menu taps", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("tap_zone", "top")
    plugin:onReaderReady()
    eq(ui._zones["orbitreader_tap"], nil, "no centre zone")
    truthy(ui._zones["orbitreader_top_tap"] and ui._zones["orbitreader_top_ext_tap"])
    plugin:setSetting("tap_zone", "center"); plugin:onSettingChanged("tap_zone")
    eq(ui._zones["orbitreader_top_tap"], nil)
    truthy(ui._zones["orbitreader_tap"])
end)

test("Overlay: Style closes cards and opens the orbit sheet", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "style") })
    truthy(not UIManager:isWidgetShown(ov))
    truthy(Sheet.current(ui), "sheet open")
    Sheet.close(ui)
end)

-- ---------------------------------------------------------------- sheet
local function opt(tab, name)
    for _, o in ipairs(CreOptions[tab].options) do if o.name == name then return o end end
end

test("Sheet: nearest-match index (exact, fine-tuned, tables, inverted, gamma, nil)", function()
    local fs = opt(2, "font_size")
    eq(Sheet.currentIndex(fs, { font_size = 22 }), 3, "exact")
    local i, exact = Sheet.currentIndex(fs, { font_size = 21 })
    eq(i, 3, "fine-tuned: last nearest wins"); eq(exact, false)
    local ws = opt(2, "word_spacing")
    local wi, wexact = Sheet.currentIndex(ws, { word_spacing = { 95, 75 } })
    eq(wi, 2, "table compared on [1]"); eq(wexact, true)
    eq(Sheet.currentIndex(ws, { word_spacing = { 98, 10 } }), 3, "table nearest")
    local sl = opt(4, "status_line")
    eq(Sheet.currentIndex(sl, { status_line = 0 }), 2, "inverted {1,0}")
    eq(Sheet.currentIndex(sl, { status_line = 1 }), 1)
    local ft = opt(2, "font_fine_tune")
    eq(Sheet.kindOf(ft, {}), "action")
    eq(Sheet.currentIndex(ft, {}), nil, "no highlight for stateless rows")
    local fg = opt(3, "font_gamma")
    eq(Sheet.currentIndex(fg, { font_gamma = 25 }), 3, "gamma index")
    eq(Sheet.labelFor(fg, 3), "1.45", "gamma label")
    eq(Sheet.currentIndex(fs, {}), 6, "nil value -> last item, as stock")
    eq(Sheet.kindOf(fs, {}), "stepper")
    eq(Sheet.kindOf(ws, {}), "segmented")
end)

test("Sheet: opens through the hook, paints, re-evaluates enabled_func after a change", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    truthy(ui.config:onShowConfigMenu())
    local sheet = Sheet.current(ui)
    truthy(sheet, "orbit sheet open")
    eq(count("stockshow"), 0)
    truthy(#events(ui, "DisableHinting") == 1)
    sheet:setTab(4)
    sheet:paintTo(newBB(), 0, 0)
    local function fontsEnabled()
        for _, h in ipairs(sheet.hits) do
            if h.action and h.action.kind == "choose" and h.action.opt.name == "embedded_fonts" then return h.enabled end
        end
    end
    eq(fontsEnabled(), false, "disabled while embedded_css is off")
    sheet:choose(opt(4, "embedded_css"), 2)
    eq(ui.document.configurable.embedded_css, 1)
    eq(fontsEnabled(), true, "enabled after the change")
    -- show_func: nightmode_images hidden until night mode
    local names = {}
    for _, r in ipairs(sheet:visibleRows(CreOptions[4])) do names[r.opt.name] = true end
    eq(names.nightmode_images, nil)
    G_reader_settings.data.night_mode = true
    names = {}
    for _, r in ipairs(sheet:visibleRows(CreOptions[4])) do names[r.opt.name] = true end
    eq(names.nightmode_images, true)
    sheet:dismiss()
    eq(#events(ui, "RestoreHinting"), 1, "hinting restored")
end)

test("Sheet: commits copy table values (never the schema's tables)", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, plugin)
    local ws = opt(2, "word_spacing")
    sheet:choose(ws, 1)
    local cc = events(ui, "ConfigChange")
    eq(cc[#cc].args[1], "word_spacing")
    truthy(cc[#cc].args[2] ~= ws.values[1], "ConfigChange got a copy")
    eq(cc[#cc].args[2][1], 75)
    local ev = events(ui, "SetWordSpacing")
    truthy(ev[1].args[1] ~= ws.args[1], "event got a copy")
    eq(ev[1].args[1][2], 50)
    sheet:dismiss()
end)

test("Sheet: stateless font_fine_tune fires the event without ConfigChange", function()
    reset()
    local ui = makeUI()
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, newPlugin(ui))
    sheet:fire(opt(2, "font_fine_tune"), 2)
    eq(#events(ui, "ConfigChange"), 0)
    local ev = events(ui, "ChangeSize")
    eq(#ev, 1); eq(ev[1].args[1], 0.5)
    sheet:dismiss()
end)

test("Sheet: stepper debounces rapid taps into one commit, flushed on tab switch", function()
    reset()
    local ui = makeUI()
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, newPlugin(ui))
    local fs = opt(2, "font_size")
    sheet:setTab(2)
    sheet:step(fs, 1); sheet:step(fs, 1)
    eq(#events(ui, "SetFontSize"), 0, "nothing yet")
    UIManager:runScheduled()
    local ev = events(ui, "SetFontSize")
    eq(#ev, 1, "one re-layout"); eq(ev[1].args[1], 26)
    sheet:step(fs, -1)
    sheet:setTab(1)
    eq(#events(ui, "SetFontSize"), 2, "flushed on tab switch")
    sheet:dismiss()
end)

test("Sheet: hide_on_apply gets out of the way and comes back when applied", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local applied
    ui.handlers.SetPageHorizMargins = function(v, cb) applied = cb end
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, plugin)
    sheet:choose(opt(1, "h_page_margins"), 4)
    truthy(sheet.closed, "dismissed")
    eq(Sheet.current(ui), nil)
    truthy(type(applied) == "function", "when_applied_callback passed")
    applied()
    truthy(Sheet.current(ui), "re-opened after apply")
    Sheet.close(ui)
end)

test("Sheet: ⋯ uses ConfigDialog's picker without mutating the schema", function()
    reset()
    local ui = makeUI()
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, newPlugin(ui))
    local ws = opt(2, "word_spacing")
    sheet:more(ws)
    local m = last("morechoose")
    eq(m[1], "word_spacing"); eq(m[2], "SetWordSpacing")
    truthy(m[3].show_true_value_func, "true-value formatter passed")
    eq(ws.more_options_param.show_true_value_func, nil, "schema untouched")
    sheet:dismiss()
end)

test("Sheet: hold on a choice sets default via ConfigDialog; label hold shows help", function()
    reset()
    local ui = makeUI()
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, newPlugin(ui))
    sheet:makeDefault(opt(4, "status_line"), 1)
    eq(last("makedefault")[1], "status_line")
    sheet:makeDefault(opt(2, "font_fine_tune"), 1)
    eq(count("makedefault"), 1, "never for font_fine_tune")
    sheet:dismiss()
end)

test("Sheet: show_bottom_menu pairing and open ReaderMenu use the stock dialog", function()
    reset()
    local ui = makeUI()
    newPlugin(ui)
    ui.menu:onTapShowMenu()
    eq(count("stockshow"), 1, "stock dialog for the menu pair")
    eq(Sheet.current(ui), nil)
    -- menu already open: a later ShowConfigMenu also goes stock
    ui.config:onShowConfigMenu()
    eq(count("stockshow"), 2)
    UIManager:close(ui.menu.menu_container)
    ui.config:onShowConfigMenu()
    truthy(Sheet.current(ui), "orbit sheet once the menu is gone")
    Sheet.close(ui)
end)

test("Sheet: pagination, font row and Stock escape hatch", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, plugin)
    sheet:setTab(5)
    truthy(sheet.page_count > 1, "long tab paginates")
    truthy(sheet.sheet_rect.h <= math.floor(1448 * 0.6) + 2, "height capped")
    sheet:onSheetSwipe(nil, { direction = "north", pos = { x = 500, y = sheet.sheet_rect.y + 50 } })
    eq(sheet.page, 2)
    sheet:setTab(2)
    local rows = sheet:visibleRows(CreOptions[2])
    truthy(rows[1].font, "font row first on Aa tab")
    sheet:showFontMenu()
    local items = last("menu")[1]
    eq(#items, 2, "only fonts listed"); eq(items[1].mandatory, "✓")
    sheet:showStock()
    eq(Sheet.current(ui), nil)
    eq(count("stockshow"), 1, "stock dialog on demand")
end)

test("Sheet hook: turning it off restores the class methods exactly", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    truthy(rawget(ui.config, "onShowConfigMenu"))
    truthy(rawget(ui.menu, "onTapShowMenu"))
    plugin:setSetting("config_sheet", false); plugin:onSettingChanged("config_sheet")
    eq(rawget(ui.config, "onShowConfigMenu"), nil)
    eq(rawget(ui.config, "onCloseConfigMenu"), nil)
    eq(rawget(ui.menu, "onTapShowMenu"), nil)
    eq(rawget(ui.menu, "onSwipeShowMenu"), nil)
    ui.config:onShowConfigMenu()
    eq(count("stockshow"), 1)
    eq(gsettings_writes, 0, "G_reader_settings untouched")
end)


-- ------------------------------------------- layout invariants (all tabs)
local function walkSheet(sheet, label)
    if sheet.closed then return end -- hide_on_apply options dismiss the sheet by design
    local bb = newBB()
    local size = sheet:getSize()
    assert(type(size.w) == "number" and type(size.h) == "number", label .. ": size")
    local ok, err = pcall(function()
        sheet:paintTo(bb, 0, 0)
        sheet.card:getSize()
        sheet.card:paintTo(bb, sheet.sheet_rect.x, sheet.sheet_rect.y)
    end)
    if not ok then error(label .. ": " .. tostring(err), 0) end
    truthy(sheet.sheet_rect.y + sheet.sheet_rect.h <= 1448, label .. ": inside the screen")
end

local function sweepSheet(options, label)
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    ui.config.options = options
    local sheet = Sheet.open(ui, options, ui.document.configurable, plugin)
    walkSheet(sheet, label .. " open")
    local function tapKind(kind, pred)
        for _, h in ipairs(sheet.hits) do
            if h.action and h.action.kind == kind and (not pred or pred(h.action)) and h.dimen then
                sheet:onSheetTap(nil, { pos = { x = h.dimen.x + math.floor(h.dimen.w / 2), y = h.dimen.y + math.floor(h.dimen.h / 2) } })
                return true
            end
        end
    end
    for round = 1, 2 do
        for i = 1, #options do
            if sheet.closed then -- hide_on_apply: the reader re-opens it once applied
                sheet = Sheet.open(ui, options, ui.document.configurable, plugin, { tab = i })
            end
            sheet:paintTo(newBB(), 0, 0) -- hit areas record where they were painted
            truthy(tapKind("tab", function(a) return a.i == i end), label .. ": tab " .. i .. " tappable")
            eq(sheet.tab, i)
            walkSheet(sheet, label .. " tab " .. i)
            for pg = 1, (sheet.page_count or 1) do
                sheet:setPage(pg)
                walkSheet(sheet, label .. " tab " .. i .. " page " .. pg)
            end
            sheet:setPage(1)
            -- change every option on the page
            for _, h in ipairs(sheet.hits) do
                local a = h.action
                if a and (a.kind == "choose" or a.kind == "fire") and h.enabled then
                    local fn = a.kind == "choose" and sheet.choose or sheet.fire
                    fn(sheet, a.opt, a.pos)
                    walkSheet(sheet, label .. " tab " .. i .. " after " .. a.opt.name)
                    if sheet.closed then
                        sheet = Sheet.open(ui, options, ui.document.configurable, plugin, { tab = i })
                    end
                    break
                end
            end
            for _, row in ipairs(sheet:visibleRows(options[i])) do
                if row.opt and row.kind == "stepper" then
                    sheet:step(row.opt, 1)
                    walkSheet(sheet, label .. " tab " .. i .. " step " .. row.opt.name)
                    sheet:step(row.opt, -1)
                    sheet:flushPending()
                    walkSheet(sheet, label .. " tab " .. i .. " flush " .. row.opt.name)
                    if sheet.closed then
                        sheet = Sheet.open(ui, options, ui.document.configurable, plugin, { tab = i })
                    end
                end
                if row.opt and sheet:canMore(row.opt) then
                    sheet:more(row.opt)
                end
            end
        end
    end
    sheet:dismiss()
end

test("Sheet layout: every CreOptions tab survives tab/page/option changes + paintTo", function()
    sweepSheet(CreOptions, "CreOptions")
end)

test("Sheet layout: every KoptOptions tab survives tab/page/option changes + paintTo", function()
    sweepSheet(KoptOptions, "KoptOptions")
end)

test("Sheet layout: stepper, font row, dimmed rows and ⋯ paint inside full widget trees", function()
    reset()
    local ui = makeUI()
    local sheet = Sheet.open(ui, CreOptions, ui.document.configurable, newPlugin(ui))
    sheet:setTab(2)
    walkSheet(sheet, "Aa tab")
    sheet:setTab(4)
    walkSheet(sheet, "settings tab (dimmed embedded_fonts)")
    local p = Theme.palette()
    local st = Theme.stepper{ palette = p, value = "20", unit = "pt", progress = 0.5, on_minus = {}, on_plus = {} }
    st:getSize(); st:paintTo(newBB(), 0, 0)
    local st2 = Theme.stepper{ palette = p, value = "20", on_minus = {}, on_plus = {}, minus_enabled = false }
    st2:paintTo(newBB(), 0, 0)
    sheet:dismiss()
end)

test("Overlay layout: refresh and scrubber previews rebuild clean widget trees", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local ov = openOverlay(ui, plugin)
    for page = 1, 200, 37 do
        ov.preview_page = page
        ov:refresh("fast")
        ov:paintTo(newBB(), 0, 0)
    end
    ov.preview_page = nil
    ov:goToPage(120)
    ov:paintTo(newBB(), 0, 0)
    ov:close()
end)

-- ---------------------------------------------------------------- footer
test("Footer: enable/disable symmetry, survives updateFooterContainer, no geometry change", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local footer = ui.view.footer
    local h0 = footer:getHeight()
    local settings_before = {}
    for k, v in pairs(footer.settings) do settings_before[k] = v end
    plugin:setSetting("custom_footer", true)
    plugin:onReaderReady()
    truthy(Footer.isEnabled(ui))
    truthy(rawget(footer.progress_bar, "paintTo"), "bar shadowed")
    eq(footer.footer_text.fgcolor, Theme.INK.g4, "muted caption")
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    eq(count("stockbarpaint"), 0, "custom paint")
    truthy(footer.progress_bar.dimen and footer.progress_bar.dimen.w == 900)
    footer:updateFooterContainer()
    eq(count("ufc"), 1, "original called")
    eq(footer.footer_text.fgcolor, Theme.INK.g4, "re-muted after rebuild")
    footer:onTocReset()
    eq(count("footer_tocreset"), 1, "original onTocReset called")
    eq(footer:getHeight(), h0, "height unchanged")
    for k, v in pairs(settings_before) do eq(footer.settings[k], v, "footer.settings untouched") end
    plugin:setSetting("custom_footer", false); plugin:onSettingChanged("custom_footer")
    truthy(not Footer.isEnabled(ui))
    eq(rawget(footer.progress_bar, "paintTo"), nil, "bar restored")
    eq(rawget(footer, "updateFooterContainer"), nil)
    eq(rawget(footer, "onTocReset"), nil)
    eq(rawget(footer.footer_text, "fgcolor"), nil, "caption colour restored")
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    eq(count("stockbarpaint"), 1, "stock paint back")
    truthy(count("onUpdateFooter", function(e) return e[1] == true end) >= 2, "repainted via onUpdateFooter(true)")
    eq(count("refreshFooter"), 0, "never refreshFooter")
    eq(gsettings_writes, 0, "G_reader_settings untouched")
end)

test("Footer: colour accent on colour screens, ticks cached per ToC", function()
    reset()
    color_screen = true
    local ui = makeUI()
    local plugin = newPlugin(ui)
    Footer.enable(ui, plugin)
    local footer = ui.view.footer
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    truthy((paint_calls.paintRoundedRectRGB32 or 0) >= 1, "accent fill")
    local calls = 0
    local orig = ui.toc.getTocTicksFlattened
    ui.toc.getTocTicksFlattened = function(...) calls = calls + 1; return orig(...) end
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    eq(calls, 0, "cached")
    footer:onTocReset()
    footer.progress_bar:paintTo(newBB(), 0, 1400)
    eq(calls, 1, "recomputed after ToC reset")
    Footer.disable(ui)
end)

-- ------------------------------------------------------------- lifecycle
test("Lifecycle: close document tears everything down", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("custom_footer", true)
    local ov = openOverlay(ui, plugin)
    plugin:onCloseDocument()
    truthy(not UIManager:isWidgetShown(ov))
    plugin:onCloseWidget()
    eq(rawget(ui.config, "onShowConfigMenu"), nil)
    truthy(not Footer.isEnabled(ui))
    eq(plugin.active, false)
end)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
