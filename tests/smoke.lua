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
function Geom:contains(b)
    return b ~= nil and b.x >= self.x and b.y >= self.y
        and (b.x + b.w) <= (self.x + self.w) and (b.y + b.h) <= (self.y + self.h)
end
function Geom.boundingBox(boxes)
    if not boxes or #boxes == 0 then return nil end
    local res = Geom:new{ x = boxes[1].x, y = boxes[1].y, w = boxes[1].w, h = boxes[1].h }
    for i = 2, #boxes do res = res:combine(boxes[i]) end
    return res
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
function TextWidget:init()
    assert(self.max_width == nil or (type(self.max_width) == "number" and self.max_width >= 1),
        "invalid TextWidget max_width <= 0: " .. tostring(self.max_width))
end
function TextWidget:getSize()
    assert(self.max_width == nil or (type(self.max_width) == "number" and self.max_width >= 1),
        "invalid TextWidget max_width <= 0: " .. tostring(self.max_width))
    local w = #tostring(self.text) * 9
    if self.max_width then w = math.min(w, self.max_width) end
    return Geom:new{ w = w, h = 22 }
end
function TextWidget:getBaseline() return 16 end
function TextWidget:paintTo(bb, x, y)
    assert(type(x) == "number" and type(y) == "number", "text paint coords")
    rec("text", self.text, self.fgcolor, self.bold == true)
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
BB.HIGHLIGHT_COLORS = {
    red = "#FF3300", orange = "#FF8800", yellow = "#FFFF33", green = "#00AA66",
    olive = "#88FF77", cyan = "#00FFEE", blue = "#0066FF", purple = "#EE00FF",
}
BB.isColor8 = function(c) return not c.rgb end
BB.ColorRGB32 = function(r, g, b, a) return { rgb = true, r = r, g = g, b = b, a = a } end
BB.colorFromString = function(hex)
    hex = tostring(hex or ""):gsub("^#", "")
    local r = tonumber(hex:sub(1, 2), 16) or 0
    local g = tonumber(hex:sub(3, 4), 16) or 0
    local b = tonumber(hex:sub(5, 6), 16) or 0
    return BB.ColorRGB32(r, g, b, 255)
end
BB.gray = function(f) return color("gray:" .. tostring(f)) end

local paint_calls = {}
local bb_stats = { copies = 0, copy_frees = 0, active_copies = {} }
local FakeBB = {}
FakeBB.__index = FakeBB
local function newBB(w, h) return setmetatable({ w = w or 1072, h = h or 1448 }, FakeBB) end
local function activeCopiedBBCount()
    local n = 0
    for _ in pairs(bb_stats.active_copies) do n = n + 1 end
    return n
end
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
function FakeBB:copy()
    local c = setmetatable({ w = self.w, h = self.h, _is_copy = true }, FakeBB)
    bb_stats.copies = bb_stats.copies + 1
    bb_stats.active_copies[c] = true
    return c
end
function FakeBB:lightenRect(x, y, w, h, amt)
    assert(type(x) == "number" and type(y) == "number" and type(w) == "number" and type(h) == "number",
        "lightenRect: non-numeric geometry")
    assert(type(amt) == "number", "lightenRect: non-numeric amount")
    rec("bb_lighten", amt)
end
function FakeBB:blitFrom(src)
    assert(src ~= nil and not src._freed, "blitFrom freed BlitBuffer")
    rec("bb_blitfrom")
end
function FakeBB:fill() end
function FakeBB:free()
    assert(not self._freed, "BlitBuffer double free")
    self._freed = true
    if self._is_copy then
        bb_stats.active_copies[self] = nil
        bb_stats.copy_frees = bb_stats.copy_frees + 1
    end
end
function FakeBB:getWidth() return self.w end
function FakeBB:getHeight() return self.h end
BB.new = function(w, h) return newBB(w, h) end

-- Device
local color_screen = false
local has_natural_light = true
local has_battery = true
local battery_cap = 82
local battery_charging = false
local wifi_on = true
local powerd = {
    getCapacity = function() return battery_cap end, isCharging = function() return battery_charging end,
    fl_min = 2, fl_max = 100, fl_intensity = 40, is_fl_on = true,
    fl_warmth_min = 0, fl_warmth_max = 255, fl_warmth = 30, warmth_scale = 100 / 255,
    resume_calls = 0, _throw = false,
}
function powerd:isFrontlightOn()
    if self._throw then error("powerd boom") end
    return self.is_fl_on == true
end
function powerd:frontlightIntensity()
    if self._throw then error("powerd boom") end
    return self.is_fl_on and self.fl_intensity or 0
end
function powerd:setIntensity(v)
    if self._throw then error("powerd boom") end
    self.fl_intensity = v
    self.is_fl_on = v > self.fl_min
    rec("fl_set_intensity", v)
end
function powerd:turnOffFrontlight()
    if self._throw then error("powerd boom") end
    -- Preserve fl_intensity, matching BasePowerD:turnOffFrontlight.
    self.is_fl_on = false
    rec("fl_turn_off")
end
function powerd:turnOnFrontlight()
    if self._throw then error("powerd boom") end
    -- BasePowerD guard: returns false when fl_intensity <= fl_min.
    if self.fl_intensity <= self.fl_min then return false end
    self.is_fl_on = true
    rec("fl_turn_on")
    -- AndroidPowerD:turnOnFrontlightHW() always returns false!
    return false
end
function powerd:toNativeWarmth(ko) return math.floor(ko / self.warmth_scale + 0.5) end
function powerd:fromNativeWarmth(nat) return math.floor(nat * self.warmth_scale + 0.5) end
function powerd:frontlightWarmth()
    if self._throw then error("powerd boom") end
    return self.fl_warmth
end
function powerd:setWarmth(ko)
    if self._throw then error("powerd boom") end
    self.fl_warmth = math.max(0, math.min(100, ko))
    rec("fl_set_warmth", self.fl_warmth)
end
function powerd:updateResumeFrontlightState()
    self.resume_calls = self.resume_calls + 1
    rec("fl_resume_state", self.resume_calls)
end

local Screen = {
    bb = newBB(1072, 1448),
    getWidth = function() return 1072 end, getHeight = function() return 1448 end,
    getDPI = function() return 300 end,
    scaleBySize = function(_, v) return math.ceil(v * 1072 / 600) end,
    isColorScreen = function() return color_screen end,
    isColorEnabled = function() return color_screen end,
    refreshFull = function(_, x, y, w, h) rec("refresh_full", x, y, w, h) end,
}
local Device = {
    screen = Screen,
    input = {
        group = { Back = { "Back" }, PgFwd = { "RPgFwd" }, PgBack = { "RPgBack" } },
        setClipboardText = function(t) rec("clipboard", t) end,
        inhibitInputUntil = function(_, v) rec("inhibit_input", v) end,
    },
    isTouchDevice = function() return true end,
    hasKeys = function() return false end,
    hasEinkScreen = function() return true end,
    isAndroid = function() return false end,
    hasBattery = function() return has_battery end,
    hasFrontlight = function() return true end,
    hasNaturalLight = function() return has_natural_light end,
    hasWifiToggle = function() return true end,
    canSuspend = function() return true end,
    canRestart = function() return true end,
    hasClipboard = function() return true end,
    canShareText = function() return true end,
    doShareText = function(_, t) rec("share", t) end,
    hasColorScreen = function() return color_screen end,
    getPowerDevice = function() return powerd end,
    showLightDialog = function() rec("lightdialog") end,
}

-- UIManager (enforces real modal _window_stack insertion rule from uimanager.lua:251-265)
local UIManager = { _stack = {}, _queue = {}, _next_ticks = {}, _defer_next_tick = false, _repaints_suspended = false }
function UIManager:setSuspendRepaints(b) self._repaints_suspended = b == true; rec("suspend_repaints", b == true) end
function UIManager:suspend() rec("ui_suspend") end
function UIManager:broadcastEvent(ev) rec("broadcast", ev.name) end
function UIManager:show(w, ...)
    for i = #self._stack, 0, -1 do
        local top = self._stack[i]
        if top and top.toast then
            if w.toast then
                table.insert(self._stack, i + 1, w)
                break
            end
        elseif w.modal or not top or not top.modal then
            table.insert(self._stack, i + 1, w)
            break
        end
    end
    rec("show", w)
    if w.onShow then w:onShow() end
end
function UIManager:getTopmostVisibleWidget()
    for i = #self._stack, 1, -1 do
        local w = self._stack[i]
        if not w.invisible then return w end
    end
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
function UIManager:nextTick(fn)
    if self._defer_next_tick then
        table.insert(self._next_ticks, fn)
    else
        fn()
    end
end
function UIManager:runNextTicks()
    local q = self._next_ticks
    self._next_ticks = {}
    for _, fn in ipairs(q) do fn() end
end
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
    if k == "DELAY_CLEAR_HIGHLIGHT_S" then return 0.5 end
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

-- Phase 3 strict stubs: time, util, ffi/util, Translator, ScrollHtmlWidget,
-- ScrollTextWidget, ReaderHighlight (+ BookOrbitNoteStamp), ReaderDictionary,
-- ReaderWikipedia, DictQuickLookup.
local fake_time = 100
local stamp_seq = 0
local function nextStamp()
    stamp_seq = stamp_seq + 1
    return string.format("2026-12-20 10:%02d:%02d", math.floor(stamp_seq / 60), stamp_seq % 60)
end
local function deepCopyStub(v)
    if type(v) ~= "table" then return v end
    local t = {}
    for k, x in pairs(v) do t[k] = deepCopyStub(x) end
    return t
end
local function orderedPairs(t)
    local keys = {}
    for k in pairs(t or {}) do table.insert(keys, k) end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local i = 0
    return function()
        i = i + 1
        local k = keys[i]
        if k ~= nil then return k, t[k] end
    end
end
local util_stub = {
    cleanupSelectedText = function(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end,
    tableDeepCopy = deepCopyStub,
}
local ffi_util_stub = {
    orderedPairs = orderedPairs,
    template = function(tmpl, ...)
        local args = { ... }
        return (tostring(tmpl):gsub("%%(%d)", function(i) return tostring(args[tonumber(i)] or "") end))
    end,
}
local time_stub = { now = function() return fake_time end, s = function(v) return v end }
local Translator_stub = {
    showTranslation = function(_, text, detailed, src, dst, hl, idx)
        rec("translate", text, hl, idx)
    end,
}

local html_stats = { allocs = 0, frees = 0, active = {} }
local text_stats = { allocs = 0, frees = 0, active = {} }
local textbox_stats = { allocs = 0, frees = 0, active = {} }
local bidi_depth = 0
local last_input_dialog = nil

local TextBoxWidget = Widget:extend{
    PTF_HEADER = "\u{FFF1}",
    PTF_BOLD_START = "\u{FFF2}",
    PTF_BOLD_END = "\u{FFF3}",
}
function TextBoxWidget:init()
    assert(type(self.text) == "string", "TextBoxWidget requires string text")
    assert(type(self.width) == "number" and self.width > 0, "TextBoxWidget requires width > 0")
    assert(type(self.face) == "table" and type(self.face.size) == "number",
        "TextBoxWidget requires face with numeric size")
    textbox_stats.allocs = textbox_stats.allocs + 1
    textbox_stats.active[self] = true
    local line_h = math.max(18, math.ceil((self.face.size or 13) * 1.4))
    local chars_per_line = math.max(12, math.floor(self.width / 8))
    local clean = self.text:gsub("[\u{FFF1}\u{FFF2}\u{FFF3}]", "")
    local lines = 0
    for part in (clean .. "\n"):gmatch("([^\n]*)\n") do
        lines = lines + math.max(1, math.ceil(#part / chars_per_line))
    end
    local natural_h = math.max(line_h, lines * line_h)
    self._h = self.height and math.min(natural_h, self.height) or natural_h
end
function TextBoxWidget:getSize() return Geom:new{ w = self.width, h = self._h } end
function TextBoxWidget:paintTo(bb, x, y)
    assert(not self._freed, "painted freed TextBoxWidget")
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self._h }
    rec("textbox_paint", self.text, self.bgcolor)
end
function TextBoxWidget:free()
    assert(not self._freed, "TextBoxWidget double free")
    self._freed = true
    textbox_stats.frees = textbox_stats.frees + 1
    textbox_stats.active[self] = nil
end

local InputDialog = Widget:extend{}
function InputDialog:init()
    self._text = self.input or ""
    self._closed_ime = false
    last_input_dialog = self
    rec("input_dialog_open", self.title, self._text)
end
function InputDialog:getInputText() return self._text end
function InputDialog:setInputText(s) self._text = s end
function InputDialog:onShowKeyboard() rec("vk_show") end
function InputDialog:onClose()
    self._closed_ime = true
    rec("ime_close", self)
end
function InputDialog:clickButton(label_or_id)
    for _, row in ipairs(self.buttons or {}) do
        for _, b in ipairs(row) do
            if b.id == label_or_id or b.text == label_or_id then
                if b.callback then b.callback() end
                return true
            end
        end
    end
    return false
end

local Notification = Widget:extend{
    init = function(self) rec("notification", self.text) end,
}

local Trapper = {
    defer = false,
    _pending = {},
}
function Trapper:wrap(fn)
    if not self.defer then return fn() end
    local co = coroutine.create(fn)
    local ok, yielded = coroutine.resume(co)
    if not ok then error(yielded, 0) end
    if coroutine.status(co) == "suspended" then
        table.insert(self._pending, { co = co, fn = yielded })
    end
end
function Trapper:dismissableRunInSubprocess(fn, info)
    if not self.defer then
        local res = fn()
        return true, res
    end
    return coroutine.yield(fn)
end
function Trapper.resumeAll()
    while #Trapper._pending > 0 do
        local entry = table.remove(Trapper._pending, 1)
        local res = entry.fn()
        local ok, yielded = coroutine.resume(entry.co, true, res)
        if not ok then error(yielded, 0) end
        if coroutine.status(entry.co) == "suspended" then
            table.insert(Trapper._pending, { co = entry.co, fn = yielded })
        end
    end
end

local ReaderToc = Widget:extend{}
function ReaderToc:fillToc()
    if self.toc then return end
    rec("toc_fill")
    self.toc = self.ui.document:getToc()
end
function ReaderToc:getTitle()
    if self.ui.handmade and self.ui.handmade.isHandmadeTocEnabled and self.ui.handmade:isHandmadeTocEnabled() then
        return "Table of contents (handmade)"
    end
    return "Table of contents"
end
function ReaderToc:cleanUpTocTitle(title, replace_empty)
    local t = tostring(title or ""):gsub("\13", "")
    if replace_empty and t:match("^%s*$") then return "\u{2013}" end
    return t
end
function ReaderToc:getTocIndexByPage(pn_or_xp)
    self:fillToc()
    if not self.toc or #self.toc == 0 then return nil end
    local pn = pn_or_xp
    if type(pn_or_xp) == "string" and self.ui.document.getPageFromXPointer then
        pn = self.ui.document:getPageFromXPointer(pn_or_xp)
    end
    if type(pn) ~= "number" then return nil end
    local best
    for i, v in ipairs(self.toc) do
        if v.page == pn then return i end
        if v.page < pn then best = i end
    end
    return best
end
function ReaderToc:onShowToc()
    rec("showtoc", self.search_string)
    local m = {
        close_callback = function() rec("stock_toc_close") end,
    }
    self.toc_menu = m
    return true
end

local ReaderBookmark = Widget:extend{}
function ReaderBookmark:isPageBookmarked() return self.ui.bookmarked == true end
function ReaderBookmark:onToggleBookmark()
    self.ui.bookmarked = not self.ui.bookmarked
    rec("togglebookmark")
end
function ReaderBookmark:removeItemByIndex(idx)
    local item = table.remove(self.ui.annotation.annotations, idx)
    if not item then return nil end
    -- Exact KOReader quirk: plain dogears (not item.note and not item.drawer) emit NO AnnotationsModified.
    if item.note then
        self.ui:handleEvent(Event:new("AnnotationsModified", { item, index_modified = -idx }))
    elseif item.drawer then
        self.ui:handleEvent(Event:new("AnnotationsModified", { item, index_modified = -idx }))
    end
    return item
end
function ReaderBookmark:removeItem(item, idx)
    if item.drawer then
        self.ui.highlight:deleteHighlight(idx)
    else
        self:removeItemByIndex(idx)
        if self.setDogearVisibility then self:setDogearVisibility(self.ui:getCurrentPage()) end
    end
end
function ReaderBookmark:setDogearVisibility(pg) rec("set_dogear_vis", pg) end
function ReaderBookmark:getBookmarkPageNumber(item)
    if self.ui.paging then return item.page end
    if type(item.page) == "string" and self.ui.document.getPageFromXPointer then
        return self.ui.document:getPageFromXPointer(item.page)
    end
    return item.pageno
end
function ReaderBookmark:getBookmarkPageString(page)
    if self.ui.rolling and type(page) == "string" then
        if self.ui.pagemap and self.ui.pagemap:wantsPageLabels() then
            return self.ui.pagemap:getXPointerPageLabel(page, true)
        end
        return tostring(self.ui.document:getPageFromXPointer(page) or "?")
    end
    return tostring(page or "?")
end
function ReaderBookmark:gotoBookmark(page, pos0)
    rec("goto_bookmark", page, pos0)
    if self.ui.rolling then
        self.ui:handleEvent(Event:new("GotoXPointer", page, pos0))
    else
        self.ui:handleEvent(Event:new("GotoPage", page, pos0))
    end
end
function ReaderBookmark:onShowBookmark() rec("showbookmarks") end

local ReaderSearch = Widget:extend{
    default_search_type = { flags = 0x00FF, regex = false },
    current_search_type = { flags = 0x00FF, regex = false },
    case_insensitive = true,
    whole_words = false,
    findall_nb_context_words = 5,
    findall_max_hits = 5000,
    max_hits = 2048,
}
function ReaderSearch:searchText(text) rec("search_text", text) end
function ReaderSearch:onShowFulltextSearchInput(q) rec("search_input", q) end
function ReaderSearch:findAllText(search_text)
    local flags = (self.current_search_type and self.current_search_type.flags) or 0x00FF
    local use_regex = self.current_search_type and self.current_search_type.regex or false
    local hash = tostring(self.last_search_text or "") .. tostring(self.case_insensitive)
        .. tostring(self.whole_words) .. tostring(flags) .. tostring(use_regex)
    local not_cached = self.last_search_hash ~= hash
    rec("find_all_text", search_text, self.case_insensitive, not_cached)
    if not_cached then
        local completed, res = Trapper:dismissableRunInSubprocess(function()
            return self.ui.document:findAllText(search_text, self.case_insensitive,
                self.findall_nb_context_words, self.findall_max_hits, use_regex, flags)
        end)
        if not completed then return end
        self.last_search_hash = hash
        self.findall_results = res
        self.findall_results_item_index = nil
    end
    if self.findall_results then
        self:onShowFindAllResults(not_cached)
    else
        UIManager:show(Notification:new{ text = "No results in the document" })
    end
end
function ReaderSearch:onShowFindAllResults(nc) rec("stock_findall", nc) end
function ReaderSearch:gotoResultsItem(idx, save_loc) rec("stock_goto_result", idx, save_loc) end
function ReaderSearch:onShowSearchDialog(text, dir) rec("stock_search_dialog", text, dir) end
function ReaderSearch:search(pattern, origin, _st, ci)
    rec("inc_search", pattern, origin, self._expect_back_results, ci)
    if self.ui.document.findText then
        return self.ui.document:findText(pattern, origin, self._expect_back_results and 1 or 0, ci)
    end
    return nil
end
function ReaderSearch:searchFromStart(p, _, st, ci) self._expect_back_results = false; return self:search(p, -1, st, ci) end
function ReaderSearch:searchFromEnd(p, _, st, ci) self._expect_back_results = true; return self:search(p, -1, st, ci) end
function ReaderSearch:searchFromCurrent(p, dir, st, ci) self._expect_back_results = (dir == 1); return self:search(p, 0, st, ci) end
function ReaderSearch:searchNext(p, dir, st, ci) self._expect_back_results = (dir == 1); return self:search(p, 1, st, ci) end
function ReaderSearch:onGoToStartPage() rec("go_start_page", self.start_page) end
function ReaderSearch:restorePageView()
    self.ui.highlight:clear()
    if self.skim_mode then
        self.skim_mode = nil
        if self.ui.paging and self.ui.paging.exitSkimMode then self.ui.paging:exitSkimMode() end
    end
    UIManager:setDirty(self.dialog, "ui")
    rec("restore_page_view")
end
function ReaderSearch:showErrorNotification(n) rec("show_error_notif", n) end

local ScrollHtmlWidget = Widget:extend{}
function ScrollHtmlWidget:init()
    assert(type(self.dialog) == "table" and type(self.dialog.movable) == "table",
        "ScrollHtmlWidget requires dialog.movable")
    local _ = self.dialog.movable.alpha
    assert(type(self.html_body) == "string", "ScrollHtmlWidget requires string html_body")
    assert(type(self.width) == "number" and self.width > 0, "ScrollHtmlWidget requires width > 0")
    assert(type(self.height) == "number" and self.height > 0, "ScrollHtmlWidget requires height > 0")
    assert(type(self.default_font_size) == "number" and self.default_font_size > 0,
        "ScrollHtmlWidget requires default_font_size > 0")
    assert(type(self.css) == "string" and self.css:find("@page", 1, true) ~= nil,
        "ScrollHtmlWidget css must include @page")
    -- Check only our generated base CSS block (or full CSS when no raw dict css is tagged).
    local check_css = self.css:gsub("/%* dict%-css %*/.*$", "")
    assert(not check_css:find("%d+%.?%d*%s*px"), "CSS contains px unit: " .. check_css)
    assert(not check_css:find("%d+%.?%d*%s*rem"), "CSS contains rem unit: " .. check_css)
    local pages = math.max(1, math.ceil(#self.html_body / 160))
    local sw = self
    self.htmlbox_widget = {
        page_number = 1,
        page_count = pages,
        unscheduled = false,
        unscheduleClearHighlightAndRedraw = function(hb) hb.unscheduled = true end,
        scheduleClearHighlightAndRedraw = function() rec("clear_dict_hl") end,
        onTapText = function(_, _, ges)
            local uri = sw.html_body:match('href="([^"]+)"')
            if uri and sw.html_link_tapped_callback then
                sw.html_link_tapped_callback({ uri = uri })
                return true
            end
        end,
        onHoldStartText = function() return true end,
        onHoldPanText = function() return true end,
        onHoldReleaseText = function(_, cb, ges)
            if cb then cb((ges and ges.word) or "nested", 0.5); return true end
        end,
    }
    html_stats.allocs = html_stats.allocs + 1
    html_stats.active[self] = true
end
function ScrollHtmlWidget:getSize() return Geom:new{ w = self.width, h = self.height } end
function ScrollHtmlWidget:paintTo(bb, x, y)
    assert(not self._freed, "painted freed ScrollHtmlWidget")
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    rec("paint_html", self.htmlbox_widget.page_number, self.htmlbox_widget.page_count)
end
function ScrollHtmlWidget:scrollText(dir)
    assert(type(self.dialog) == "table" and type(self.dialog.movable) == "table",
        "ScrollHtmlWidget:scrollText requires dialog.movable")
    local _ = self.dialog.movable.alpha
    local hb = self.htmlbox_widget
    hb.page_number = math.max(1, math.min(hb.page_count, hb.page_number + (dir or 1)))
end
function ScrollHtmlWidget:setTapScrollEnabled(b) self.tap_scroll = b end
function ScrollHtmlWidget:free()
    assert(not self._freed, "ScrollHtmlWidget double free")
    assert(self.htmlbox_widget.unscheduled, "ScrollHtmlWidget freed without unscheduleClearHighlightAndRedraw()")
    self._freed = true
    html_stats.frees = html_stats.frees + 1
    html_stats.active[self] = nil
end

local ScrollTextWidget = Widget:extend{}
function ScrollTextWidget:init()
    assert(type(self.dialog) == "table" and type(self.dialog.movable) == "table",
        "ScrollTextWidget requires dialog.movable")
    local _ = self.dialog.movable.alpha
    assert(type(self.text) == "string", "ScrollTextWidget requires string text")
    assert(type(self.face) == "table" and type(self.face.size) == "number",
        "ScrollTextWidget requires face with numeric size")
    local sw = self
    -- Intentionally ignore self.bgcolor passed to :new{...}, matching stock ScrollTextWidget:init.
    self.text_widget = {
        bgcolor = BB.COLOR_WHITE,
        virtual_line_num = 1,
        unscheduled = false,
        getVisLineCount = function() return math.max(1, math.floor(sw.height / 24)) end,
        getAllLineCount = function()
            local lines = 0
            for part in (sw.text .. "\n"):gmatch("([^\n]*)\n") do
                lines = lines + math.max(1, math.ceil(#part / 45))
            end
            return math.max(1, lines)
        end,
        unscheduleClearHighlightAndRedraw = function(tb) tb.unscheduled = true end,
        scheduleClearHighlightAndRedraw = function() rec("clear_dict_hl") end,
        onHoldStartText = function() return true end,
        onHoldPanText = function() return true end,
        onHoldReleaseText = function(_, cb, ges)
            if cb then cb((ges and ges.word) or "nested", 0.5); return true end
        end,
    }
    text_stats.allocs = text_stats.allocs + 1
    text_stats.active[self] = true
end
function ScrollTextWidget:getSize() return Geom:new{ w = self.width, h = self.height } end
function ScrollTextWidget:paintTo(bb, x, y)
    assert(not self._freed, "painted freed ScrollTextWidget")
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    rec("paint_text", self.text_widget.virtual_line_num, self.text_widget.bgcolor)
end
function ScrollTextWidget:scrollText(dir)
    assert(type(self.dialog) == "table" and type(self.dialog.movable) == "table",
        "ScrollTextWidget:scrollText requires dialog.movable")
    local _ = self.dialog.movable.alpha
    local tb = self.text_widget
    local vis = tb:getVisLineCount()
    local total = tb:getAllLineCount()
    local max_top = math.max(1, math.floor((total - 1) / vis) * vis + 1)
    tb.virtual_line_num = math.max(1, math.min(max_top, tb.virtual_line_num + (dir or 1) * vis))
end
function ScrollTextWidget:setTapScrollEnabled(b) self.tap_scroll = b end
function ScrollTextWidget:free()
    if self._freed then return end
    self._freed = true
    text_stats.frees = text_stats.frees + 1
    text_stats.active[self] = nil
end

local ReaderHighlight = Widget:extend{}
ReaderHighlight.highlight_colors = {
    { "Red", "red" }, { "Orange", "orange" }, { "Yellow", "yellow" }, { "Green", "green" },
    { "Olive", "olive" }, { "Cyan", "cyan" }, { "Blue", "blue" }, { "Purple", "purple" }, { "Gray", "gray" },
}
function ReaderHighlight:getHighlightColorCode(color_name, force_orig, honor_night_mode)
    local cc = not force_orig and self.custom_colors and self.custom_colors[color_name] and self.custom_colors[color_name].code
        or BB.HIGHLIGHT_COLORS[color_name]
    if cc and honor_night_mode and Screen.night_mode then
        local r, g, b = cc:match("#(..)(..)(..)")
        return string.format("#%02x%02x%02x", 255 - tonumber(r, 16), 255 - tonumber(g, 16), 255 - tonumber(b, 16))
    end
    return cc
end
function ReaderHighlight:onShowHighlightMenu(index) rec("stock_hl_menu", index) end
function ReaderHighlight:showHighlightDialog(index) rec("stock_hl_dialog", index) end
function ReaderHighlight:showHighlightNoteOrDialog(index)
    local item = self.ui.annotation.annotations[index]
    if item and item.note then rec("stock_hl_note_viewer", index) else self:showHighlightDialog(index) end
end
function ReaderHighlight:writePdfAnnotation(action, item, content) rec("pdf_annot", action, item, content) end
function ReaderHighlight:saveHighlight(extend_to_sentence)
    local sel = self.selected_text
    if not (sel and sel.pos0 and sel.pos1) then return nil end
    if self.ui.rolling and extend_to_sentence and self.ui.document.extendXPointersToSentenceSegment then
        local ext = self.ui.document:extendXPointersToSentenceSegment(sel.pos0, sel.pos1)
        if ext then
            -- Replicate older KOReader pitfall if caller didn't pre-preserve: replace selected_text!
            sel = { pos0 = ext.pos0, pos1 = ext.pos1, text = ext.text }
            self.selected_text = sel
        end
    end
    local item = {
        pos0 = sel.pos0, pos1 = sel.pos1,
        text = util_stub.cleanupSelectedText(sel.text),
        drawer = sel.drawer or self.view.highlight.saved_drawer,
        color = sel.color or self.view.highlight.saved_color,
        note = sel.note,
        page = self.ui.paging and sel.pos0.page or sel.pos0,
        chapter = "Chapter 1",
    }
    local idx = self.ui.annotation:addItem(item)
    self.ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = 1, index_modified = idx }))
    rec("save_highlight", idx, item.color, item.drawer)
    return idx
end
function ReaderHighlight:applyHighlightChanges(item)
    if self.ui.paging then
        self:writePdfAnnotation("delete", item)
        self:writePdfAnnotation("save", item)
        if item.note then self:writePdfAnnotation("content", item, item.note) end
    end
    UIManager:setDirty(self.dialog, "ui")
    self.ui:handleEvent(Event:new("AnnotationsModified", { item }))
    rec("apply_highlight_changes", item.color, item.drawer)
end
function ReaderHighlight:deleteHighlight(index)
    local item = self.ui.annotation.annotations[index]
    self:writePdfAnnotation("delete", item)
    self.ui.bookmark:removeItemByIndex(index)
    UIManager:setDirty(self.dialog, "ui")
    rec("delete_highlight", index)
end
function ReaderHighlight:editNote(index, is_new, text)
    local item = self.ui.annotation.annotations[index]
    if not item then return end
    local new_text = text or self._next_note_text or "Edited note"
    local flipped = (item.note == nil) ~= (new_text == nil)
    item.note = new_text
    self:writePdfAnnotation("content", item, new_text or "")
    if flipped then
        self.ui:handleEvent(Event:new("AnnotationsModified", { item, nb_notes_added = 1 }))
    else
        self.ui.annotation:onAnnotationsModified({ item })
    end
    rec("edit_note", index, new_text, is_new)
end
function ReaderHighlight:addNote(text)
    local idx = self:saveHighlight(true)
    self:clear()
    if idx then self:editNote(idx, true, text) end
end
function ReaderHighlight:getClearId()
    self.clear_id = (self.clear_id or 0) + 1
    return self.clear_id
end
function ReaderHighlight:clear(clear_id)
    if clear_id and clear_id ~= self.clear_id then return false end
    self.clear_id = nil
    self.is_word_selection = false
    -- Exact stock order (KM/readerhighlight.lua:965-981): clear view.highlight.temp
    -- unconditionally before checking self.hold_pos!
    if self.view and self.view.highlight then self.view.highlight.temp = {} end
    -- Exact stock guard: no-ops the rest when hold_pos is nil!
    if self.hold_pos then
        self.hold_pos = nil
        self.selected_text = nil
        UIManager:setDirty(self.dialog, "ui")
        rec("hl_clear")
        return true
    end
    return false
end
function ReaderHighlight:onClose(keep_highlight)
    if self.highlight_dialog then
        UIManager:close(self.highlight_dialog)
        self.highlight_dialog = nil
    end
    if not keep_highlight then self:clear() end
end
function ReaderHighlight:getHighlightVisibleBoxes(index)
    return self.view.highlight.visible_boxes[index]
end
function ReaderHighlight:lookupDict(index)
    local sel = self.selected_text
    if sel then
        local boxes = index and self:getHighlightVisibleBoxes(index) or (sel.sboxes or sel.pboxes)
        self.ui.dictionary:onLookupWord(util_stub.cleanupSelectedText(sel.text), false, boxes, self)
    end
end
function ReaderHighlight:lookupWikipedia()
    local sel = self.selected_text
    if sel then
        self.ui.wikipedia:onLookupWikipedia(util_stub.cleanupSelectedText(sel.text), false, sel.sboxes)
    end
end
function ReaderHighlight:onHighlightSearch()
    if self.highlight_dialog then
        UIManager:close(self.highlight_dialog)
        self.highlight_dialog = nil
    end
    if self.selected_text then self.ui.search:searchText(util_stub.cleanupSelectedText(self.selected_text.text)) end
end
function ReaderHighlight:translate(index)
    local text = self.selected_text and self.selected_text.text or ""
    Translator_stub:showTranslation(text, true, nil, nil, self, index)
end
function ReaderHighlight:startSelection(index) rec("start_selection", index) end

local DictQuickLookup = { window_list = {} }
local ReaderDictionary = Widget:extend{}
function ReaderDictionary:dismissLookupInfo()
    if self.lookup_progress_msg then
        rec("dismiss_msg_norefresh", self.lookup_progress_msg.no_refresh_on_close == true)
        UIManager:close(self.lookup_progress_msg)
        self.lookup_progress_msg = nil
    end
    rec("dismiss_lookup_info", self.is_wiki and "wiki" or "dict")
end
function ReaderDictionary:showDict(word, results, boxes, link, dict_close_callback)
    self:dismissLookupInfo()
    rec("stock_show_dict", self.is_wiki and "wiki" or "dict", word)
end
function ReaderDictionary:onLookupWord(word, is_sane, boxes, highlight, link, close_cb)
    self.highlight = highlight
    self._lookup_start_time = self._force_start_time or fake_time
    self._force_start_time = nil
    self.lookup_progress_msg = {
        getVisibleArea = function() return Geom:new{ x = 200, y = 1200, w = 200, h = 60 } end,
    }
    UIManager:show(self.lookup_progress_msg)
    local results = self.next_results or { { dict = "WordNet", word = word, definition = "Short plain definition." } }
    self.next_results = nil
    return self:showDict(word, results, boxes, link, close_cb)
end
function ReaderDictionary:onHtmlDictionaryLinkTapped(dict, link)
    self.highlight = nil
    self._lookup_start_time = fake_time
    local w = link and link.uri and link.uri:gsub("^bword://", "") or "link"
    local results = self.link_results or { { dict = dict or "HTML Dict", word = w, definition = "Linked definition for " .. w } }
    self.link_results = nil
    return self:showDict(w, results)
end
local ReaderWikipedia = ReaderDictionary:extend{ is_wiki = true }
function ReaderWikipedia:onLookupWikipedia(word, is_sane, boxes, fullpage, lang, close_cb)
    self._lookup_start_time = fake_time
    self.lookup_progress_msg = {
        getVisibleArea = function() return Geom:new{ x = 200, y = 1200, w = 200, h = 60 } end,
    }
    UIManager:show(self.lookup_progress_msg)
    local results = self.next_results or { {
        dict = "Wikipedia " .. (lang or "en"):upper(), word = word,
        definition = string.rep("Wiki paragraph text for testing pagination. ", 18),
        is_wiki_fullpage = fullpage == true, lang = lang or "en",
    } }
    self.next_results = nil
    return self:showDict(word, results, boxes, nil, close_cb)
end

local pluginloader_instance = nil
local stubs = {
    ["ffi/blitbuffer"] = BB, ["device"] = Device, ["ui/geometry"] = Geom, ["ui/uimanager"] = UIManager,
    ["ui/event"] = Event, ["ui/font"] = { getFace = function(_, f, s) return { file = f, size = s } end },
    ["ui/gesturerange"] = Widget:extend{},
    ["ffi/util"] = ffi_util_stub, ["util"] = util_stub, ["ui/time"] = time_stub, ["ui/translator"] = Translator_stub,
    ["ui/widget/widget"] = Widget, ["ui/widget/container/widgetcontainer"] = WidgetContainer,
    ["ui/widget/container/inputcontainer"] = InputContainer,
    ["ui/widget/container/centercontainer"] = CenterContainer,
    ["ui/widget/container/leftcontainer"] = LeftContainer,
    ["ui/widget/horizontalgroup"] = HorizontalGroup, ["ui/widget/verticalgroup"] = VerticalGroup,
    ["ui/widget/horizontalspan"] = HorizontalSpan, ["ui/widget/verticalspan"] = VerticalSpan,
    ["ui/widget/textwidget"] = TextWidget, ["ui/widget/iconwidget"] = IconWidget,
    ["ui/widget/textboxwidget"] = TextBoxWidget, ["ui/widget/inputdialog"] = InputDialog,
    ["ui/widget/notification"] = Notification, ["ui/trapper"] = Trapper,
    ["ui/widget/scrollhtmlwidget"] = ScrollHtmlWidget, ["ui/widget/scrolltextwidget"] = ScrollTextWidget,
    ["ui/widget/dictquicklookup"] = DictQuickLookup,
    ["ui/widget/infomessage"] = Widget:extend{ init = function(self) rec("info", self.text) end },
    ["ui/widget/confirmbox"] = Widget:extend{ init = function(self) rec("confirm", self.text) end },
    ["ui/widget/menu"] = Widget:extend{ init = function(self) rec("menu", self.item_table) end },
    ["ui/widget/configdialog"] = ConfigDialog,
    ["apps/reader/modules/readerconfig"] = ReaderConfig,
    ["apps/reader/modules/readerhighlight"] = ReaderHighlight,
    ["apps/reader/modules/readerdictionary"] = ReaderDictionary,
    ["apps/reader/modules/readerwikipedia"] = ReaderWikipedia,
    ["apps/reader/modules/readertoc"] = ReaderToc,
    ["apps/reader/modules/readerbookmark"] = ReaderBookmark,
    ["apps/reader/modules/readersearch"] = ReaderSearch,
    ["ui/bidi"] = {
        mirroredUILayout = function() return false end,
        invert = function() bidi_depth = bidi_depth + 1; rec("bidi_invert", bidi_depth) end,
        resetInvert = function() bidi_depth = bidi_depth - 1; rec("bidi_reset", bidi_depth) end,
    },
    ["ui/network/manager"] = {
        isWifiOn = function() return wifi_on end,
        isConnected = function() return wifi_on end,
    },
    ["datetime"] = {
        secondsToHour = function(_, twelve) return twelve and "12:43 PM" or "12:43" end,
    },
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

local DeviceListener = Widget:extend{}
function DeviceListener:onShowFlDialog() rec("stock_fl_dialog"); return false end
package.preload["device/devicelistener"] = function() return DeviceListener end

local function makeMenuClass(ui)
    local ReaderMenu = Widget:extend{}
    function ReaderMenu:setUpdateItemTable()
        rec("set_update_item_table")
        -- Simulate MenuSorter destructively nilling self.menu_items.
        local orbit_item = self.menu_items and self.menu_items.orbitreader
        self.menu_items = nil
        local checked_a = false
        local checked_b = false
        local checked_c = false
        local radio_val = 1
        local refreshed_once = false
        local dynamic_sub = {
            needs_refresh = true,
            refresh_func = function()
                refreshed_once = true
                rec("submenu_refreshed")
                return { { text = "Refreshed item", keep_menu_open = true, callback = function() rec("refreshed_cb") end } }
            end,
            { text = "Trigger refresh", sub_item_table = { { text = "Child", callback = function() end } } },
        }
        local third_party_items
        third_party_items = {
            {
                text = "Reassign table",
                keep_menu_open = true,
                callback = function(shim)
                    assert(shim.show_parent == shim, "shim.show_parent must be the menu sheet")
                    shim.item_table = {
                        { text = "Replaced item", keep_menu_open = true, callback = function() rec("replaced_cb") end },
                    }
                    shim:updateItems()
                end,
            },
        }
        self.tab_item_table = {
            {
                id = "navi",
                { id = "go_to", text = "Go to page", callback = function() rec("nav_goto") end },
                { id = "page_browser", text = "Page browser", callback = function() end },
                { id = "book_map", text = "Book map", callback = function() end },
                { id = "skim_to", text = "Skim", callback = function() end },
                { id = "autoturn", text = "Autoturn", checked_func = function() return false end, callback = function() end },
            },
            {
                id = "typeset",
                { text = "KOMenu:separator" },
                {
                    text = "Check default",
                    checked_func = function() return checked_a end,
                    callback = function() checked_a = not checked_a; rec("chk_default") end,
                },
                {
                    text = "Check updates menu",
                    checked_func = function() return checked_b end,
                    check_callback_updates_menu = true,
                    callback = function(shim) checked_b = not checked_b; rec("chk_updates_menu"); shim:updateItems() end,
                },
                {
                    text = "Check closes menu",
                    checked_func = function() return checked_c end,
                    check_callback_closes_menu = true,
                    callback = function(shim) checked_c = not checked_c; rec("chk_closes_menu"); shim:closeMenu() end,
                },
                {
                    text = "Radio 1", radio = true,
                    checked_func = function() return radio_val == 1 end,
                    callback = function() radio_val = 1 end,
                },
                {
                    text = "Keep open action",
                    keep_menu_open = true,
                    callback = function() rec("keep_open_cb") end,
                },
                {
                    text = "Auto close action",
                    callback = function() rec("auto_close_cb") end,
                },
                {
                    text = "Checkmark parent",
                    checked_func = function() return checked_a end,
                    checkmark_callback = function() checked_a = not checked_a; rec("checkmark_cb") end,
                    sub_item_table = { { text = "Inside parent", callback = function() rec("inside_parent") end } },
                },
                {
                    text = "Lazy submenu",
                    sub_item_table_func = function()
                        rec("sub_item_table_func")
                        return { { text = "Dynamic child", callback = function() rec("dyn_child") end } }
                    end,
                },
                {
                    text = "Refreshable list",
                    sub_item_table = dynamic_sub,
                },
                {
                    text = "Hold keep open",
                    hold_callback = function(shim, item) rec("hold_keep", item.text) end,
                    callback = function() end,
                },
                {
                    text = "Hold close first",
                    hold_keep_menu_open = false,
                    hold_callback = function(shim, item) rec("hold_close_first", item.text, UIManager:isWidgetShown(shim)) end,
                    callback = function() end,
                },
                {
                    text = "Footer-style help",
                    help_text_func = function(shim) shim:updateItems(); rec("help_nil_ran"); return nil end,
                    callback = function() end,
                },
                {
                    text = "3rd-party plugin",
                    sub_item_table = third_party_items,
                },
            },
            {
                id = "setting",
                { id = "screen_rotation", text = "Rotation", sub_item_table = { { text = "Portrait", callback = function() end } } },
                { id = "ssh", text = "SSH", checked_func = function() return false end, callback = function() end },
                orbit_item or { id = "orbitreader", text = "OrbitReader", sub_item_table = {} },
            },
            { id = "tools", { text = "Stats", callback = function() end } },
            { id = "search", { text = "Lookup", callback = function() end } },
            { id = "filemanager", remember = false, callback = function() rec("fm_tab") end },
            { id = "main", { id = "book_info", text = "Info", callback = function() end } },
        }
    end
    function ReaderMenu:onShowMenu(tab_index, do_not_show)
        rec("showmenu", tab_index, do_not_show)
        self.menu_container = { menu = true }
        if not do_not_show then UIManager:show(self.menu_container) end
        return true
    end
    function ReaderMenu:onTapShowMenu(ges)
        if self.activation_menu == "swipe" then return end
        if G_reader_settings:nilOrTrue("show_bottom_menu") then ui:handleEvent(Event:new("ShowConfigMenu")) end
        return self:onShowMenu()
    end
    function ReaderMenu:onSwipeShowMenu(ges)
        if ges and ges.direction ~= "south" then return end
        rec("swipemenu")
        if G_reader_settings:nilOrTrue("show_bottom_menu") then ui:handleEvent(Event:new("ShowConfigMenu")) end
        return self:onShowMenu()
    end
    function ReaderMenu:onPressMenu()
        rec("pressmenu")
        if G_reader_settings:nilOrTrue("show_bottom_menu") then ui:handleEvent(Event:new("ShowConfigMenu")) end
        return self:onShowMenu()
    end
    function ReaderMenu:onCloseReaderMenu()
        rec("close_reader_menu")
        if self.menu_container then UIManager:close(self.menu_container); self.menu_container = nil end
    end
    function ReaderMenu:onRebuildMenu()
        rec("rebuild_menu")
        self.tab_item_table = nil
        if self.menu_container then
            self:onCloseReaderMenu()
            self:onShowMenu(nil, true)
        end
    end
    return ReaderMenu
end

local function makeUI(o)
    o = o or {}
    local ui = { _zones = {}, events = {}, current = 10, total = 200, handlers = {} }
    ui.touch_zone_dg = DepGraph()
    ui.doc_settings = {
        data = { bookorbit_exchanged_at = "2026-12-19 12:00:00" },
        readSetting = function(self, k) return self.data[k] end,
        saveSetting = function(self, k, v) self.data[k] = v end,
        isTrue = function(self, k) return self.data[k] == true end,
    }
    ui.document = {
        file = "/books/A Book.epub",
        configurable = { font_size = 22, word_spacing = {95,75}, status_line = 0, font_gamma = 25,
                         embedded_css = 0, embedded_fonts = 0, h_page_margins = {15,15} },
        getPageCount = function() return ui.total end,
        getCurrentPage = function() return ui.current end,
        getXPointer = function() return "/body/p" .. ui.current end,
        getPageFromXPointer = function(_, xp) return tonumber(tostring(xp):match("(%d+)")) end,
        getPageXPointer = function(_, pg) return "/body/p" .. tostring(pg) end,
        isXPointerInDocument = function(_, xp) return xp ~= "/body/invalid" end,
        extendXPointersToSentenceSegment = function(_, p0, p1)
            return { pos0 = tostring(p0) .. ":ext", pos1 = tostring(p1) .. ":ext", text = "Extended sentence." }
        end,
        getScreenBoxesFromPositions = function() return { { x = 100, y = 300, w = 400, h = 30 } } end,
        getEPubCFIRangeFromXPointers = function() return "epubcfi(/6/2)" end,
        getTextFromXPointers = function(_, s, e, hl) rec("get_text_xpointers", s, e, hl) end,
        nativeToPageRectTransform = function(_, page, box)
            rec("native_to_page", page, box.x, box.y)
            return { x = box.x * 2, y = box.y * 2, w = box.w * 2, h = box.h * 2 }
        end,
        getToc = function() return {} end,
        findAllText = function(_, text, ci) return nil end,
    }
    ui.doc_props = { display_title = "A Book" }
    ui.rolling = not o.paging and {
        xpointer = "/body/p10",
        onGotoXPointer = function(_, xp, marker)
            rec("rolling_goto_xp", xp, marker)
            local p = tonumber(tostring(xp):match("(%d+)"))
            if p then ui.current = p end
        end,
    } or nil
    ui.paging = o.paging and {
        current_page = 10,
        skim_mode = false,
        enterSkimMode = function(self) self.skim_mode = true; rec("enter_skim") end,
        exitSkimMode = function(self) self.skim_mode = false; rec("exit_skim") end,
        onGotoPage = function(self, pg) self.current_page = pg; ui.current = pg; rec("paging_goto", pg) end,
        onGotoViewRel = function(_, d, only_pan) return false end,
    } or nil
    function ui:getCurrentPage() return self.current end
    ui.toc = ReaderToc:new{
        ui = ui,
        toc = nil,
        getTocTitleByPage = function(_, p)
            local pn = type(p) == "number" and p or (tonumber(tostring(p):match("(%d+)")) or 1)
            return "Chapter " .. (math.floor((pn - 1) / 40) + 1)
        end,
        getTocTicksFlattened = function() return { 1, 41, 81, 121, 161 } end,
        getPreviousChapter = function(_, p) local c = math.floor((p - 1) / 40) * 40 + 1; if c >= p then c = c - 40 end; return c >= 1 and c or nil end,
        getNextChapter = function(_, p) local n = math.floor((p - 1) / 40) * 40 + 41; return n <= 200 and n or nil end,
        getChapterPagesLeft = function(_, p) return 40 - ((p - 1) % 40) - 1 end,
    }
    ui.bookmarked = false
    ui.bookmark = ReaderBookmark:new{ ui = ui }
    ui.annotation = {
        annotations = {},
        addItem = function(self, item)
            item.datetime = item.datetime or nextStamp()
            table.insert(self.annotations, item)
            return #self.annotations
        end,
        getPageRef = function(_, _s, pageno) return pageno end,
        onAnnotationsModified = function(_, items)
            if items and items[1] and (items.index_modified == nil or items.modify_datetime) then
                items[1].datetime_updated = nextStamp()
            end
        end,
    }
    ui.search = ReaderSearch:new{ ui = ui, dialog = ui }
    ui.link = { location_stack = {} }
    function ui.link:getCurrentLocation() return { xpointer = "/body/p" .. ui.current } end
    function ui.link:addCurrentLocationToStack(loc)
        table.insert(self.location_stack, loc or self:getCurrentLocation())
    end
    function ui.link:popFromLocationStack()
        rec("pop_loc_stack")
        return table.remove(self.location_stack)
    end
    function ui.link:onGotoLink(link, neglect)
        if link and link.page ~= nil then
            assert(link.page >= 0, "onGotoLink page must be 0-indexed")
            ui.current = link.page + 1
            if ui.paging then ui.paging.current_page = ui.current end
        elseif link and link.xpointer then
            local p = tonumber(tostring(link.xpointer):match("(%d+)"))
            if p then ui.current = p end
        end
        rec("goto_link", link, neglect)
    end
    ui.view = { footer = makeFooter(), footer_visible = true,
        state = { page = 10 },
        highlight = { saved_drawer = "lighten", saved_color = "yellow", visible_boxes = {}, temp = {} },
        dogear = { getRefreshRegion = function() return Geom:new{ x = 980, y = 0, w = 92, h = 92 } end },
        pageToScreenTransform = function(_, _, box)
            if not box or box.offscreen then return nil end
            return { x = box.x + 10, y = box.y + 20, w = box.w, h = box.h }
        end,
    }
    ui.search.view = ui.view
    ui.view.footer.view = ui.view
    ui.view.footer.ui = ui
    ui.highlight = ReaderHighlight:new{
        ui = ui, view = ui.view, document = ui.document, dialog = ui, custom_colors = {},
        _highlight_buttons = {
            ["01_select"] = function(this, idx) return { text = idx and "Extend" or "Select", callback = function() this:startSelection(idx); this:onClose() end } end,
            ["02_highlight"] = function(this) return { text = "Highlight", enabled = this.hold_pos ~= nil, callback = function() this:saveHighlight(true); this:clear() end } end,
            ["03_copy"] = function(this) return { text = "Copy", callback = function() Device.input.setClipboardText(this.selected_text.text); this:onClose(true) end } end,
            ["04_add_note"] = function(this) return { text = "Add note", enabled = this.hold_pos ~= nil, callback = function() this:addNote() end } end,
            ["05_wikipedia"] = function(this) return { text = "Wikipedia", callback = function() this:lookupWikipedia() end } end,
            ["06_dictionary"] = function(this, idx) return { text = "Dictionary", callback = function() this:lookupDict(idx); this:onClose(true) end } end,
            ["07_translate"] = function(this, idx) return { text = "Translate", callback = function() this:translate(idx) end } end,
            ["08_share_text"] = function(this) return { text = "Share Text", callback = function() Device:doShareText(this.selected_text.text); this:onClose() end } end,
            ["12_search"] = function(this) return { text = "Search", callback = function() this:onHighlightSearch() end } end,
            ["13_xray"] = function(this) return { text = "X-Ray", callback = function() rec("xray", this.selected_text and this.selected_text.text); this:onClose() end } end,
        },
    }
    -- Install BookOrbitNoteStamp replica on ui.highlight.writePdfAnnotation.
    local orig_wpa = ui.highlight.writePdfAnnotation
    ui.highlight.writePdfAnnotation = function(self, action, item, content)
        if action == "content" and type(item) == "table" and item.drawer then
            item.datetime_updated = nextStamp()
            rec("notestamp", item, content)
        end
        return orig_wpa(self, action, item, content)
    end
    ui.dictionary = ReaderDictionary:new{
        ui = ui, view = ui.view, dialog = ui, quick_dismiss_before_delay = 3,
        _dict_buttons = {
            vocabulary = {
                id = "vocabulary",
                text = "Add to vocab",
                show_func = function() return true end,
                enable_func = function() return true end,
                callback = function(popup)
                    local b = popup.button_table:getButtonById("vocabulary")
                    assert(b, "button_table:getButtonById('vocabulary') must exist")
                    b:setText("✓ In Vocab")
                    b:disable()
                    b:refresh()
                    rec("vocab_cb", popup.lookupword)
                end,
            },
            ["20_custom"] = {
                id = "20_custom",
                text = "Send to Anki",
                show_func = function() return true end,
                enable_func = function() return true end,
                callback = function(popup) rec("custom_dict_btn", popup.word) end,
            },
        },
    }
    ui.wikipedia = ReaderWikipedia:new{
        ui = ui, view = ui.view, dialog = ui, quick_dismiss_before_delay = 3,
    }
    ui.font = { font_face = "Noto Serif", face_table = {
        { text = "Font settings", sub_item_table = {} },
        { text = "Noto Serif", menu_item_id = "Noto Serif", callback = function() rec("setfont", "Noto Serif") end },
        { text = "Literata", menu_item_id = "Literata", callback = function() rec("setfont", "Literata") end },
    } }
    ui.menu = makeMenuClass(ui):new{ menu_items = {}, tab_item_table = nil }
    ui.menu.registerToMainMenu = function(_, w)
        rec("registermenu")
        if w.addToMainMenu then w:addToMainMenu(ui.menu.menu_items) end
    end
    ui.devicelistener = DeviceListener:new{ ui = ui }
    local ReaderStatus = Widget:extend{}
    function ReaderStatus:openFileBrowser() rec("status_open_fm") end
    ui.status = ReaderStatus:new{ ui = ui }
    ui.config = ReaderConfig:new{ options = CreOptions, configurable = ui.document.configurable }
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
        -- Match WidgetContainer:handleEvent propagation order: plugin receives events BEFORE ReaderUI!
        if name == "Home" then
            if self.plugin and self.plugin.onHome and self.plugin:onHome() then return true end
            UIManager:setSuspendRepaints(false)
            rec("readerui_home")
            return true
        elseif name == "ShowFlDialog" then
            if self.devicelistener and self.devicelistener.onShowFlDialog then
                return self.devicelistener:onShowFlDialog()
            end
        elseif name == "GotoPage" then
            self.current = a[1]
            if self.paging then self.paging.current_page = a[1] end
            if self.plugin then self.plugin:onPageUpdate(a[1]) end
        elseif name == "GotoXPointer" then
            local p = tonumber(tostring(a[1]):match("(%d+)"))
            if p then self.current = p end
            if self.rolling then self.rolling.xpointer = a[1] end
            if self.plugin then self.plugin:onPageUpdate(self.current) end
        elseif name == "RestoreBookLocation" then
            self.current = tonumber(a[1].xpointer:match("(%d+)$"))
            if self.plugin then self.plugin:onPageUpdate(self.current) end
        elseif name == "ConfigChange" then
            self.document.configurable[a[1]] = a[2]
        elseif name == "ShowConfigMenu" then
            if self.config then return self.config:onShowConfigMenu() end
        elseif name == "AnnotationsModified" then
            if self.annotation then self.annotation:onAnnotationsModified(a[1]) end
        elseif name == "LookupWord" then
            if self.dictionary then return self.dictionary:onLookupWord(unpack(a, 1, ev.argc)) end
        elseif name == "LookupWikipedia" then
            if self.wikipedia then return self.wikipedia:onLookupWikipedia(unpack(a, 1, ev.argc)) end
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
    UIManager._stack, UIManager._queue, UIManager._next_ticks = {}, {}, {}
    UIManager._defer_next_tick = false
    for k in pairs(settings_store) do settings_store[k] = nil end
    for k in pairs(paint_calls) do paint_calls[k] = nil end
    G_reader_settings.data = { night_mode = false }
    gsettings_writes = 0
    color_screen = false
    pluginloader_instance = nil
    fake_time = 100
    Screen.night_mode = false
    html_stats.allocs, html_stats.frees, html_stats.active = 0, 0, {}
    text_stats.allocs, text_stats.frees, text_stats.active = 0, 0, {}
    textbox_stats.allocs, textbox_stats.frees, textbox_stats.active = 0, 0, {}
    bb_stats.copies, bb_stats.copy_frees, bb_stats.active_copies = 0, 0, {}
    Screen.bb = newBB(1072, 1448)
    has_battery = true; battery_cap = 82; battery_charging = false; wifi_on = true
    Trapper.defer = false
    Trapper._pending = {}
    bidi_depth = 0
    last_input_dialog = nil
    UIManager._repaints_suspended = false
    has_natural_light = true
    powerd.fl_min = 2; powerd.fl_max = 100; powerd.fl_intensity = 40; powerd.is_fl_on = true
    powerd.fl_warmth_min = 0; powerd.fl_warmth_max = 255; powerd.fl_warmth = 30
    powerd.warmth_scale = 100 / 255; powerd.resume_calls = 0; powerd._throw = false
    DictQuickLookup.window_list = {}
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

-- ---------------------------------------------------------------- meta & guard
test("Meta: _meta.lua exposes name and v1.3.9 version", function()
    local meta = dofile("orbitreader.koplugin/_meta.lua")
    eq(meta.name, "orbitreader")
    eq(meta.version, "1.3.9")
    truthy(type(meta.fullname) == "string" and meta.fullname ~= "")
    truthy(type(meta.description) == "string" and meta.description ~= "")
end)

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
    plugin:setSetting("sys_menu", false); plugin:onSettingChanged("sys_menu")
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
    local plugin = newPlugin(ui)
    plugin:setSetting("sys_menu", false); plugin:onSettingChanged("sys_menu")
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
    plugin:setSetting("sys_menu", false); plugin:onSettingChanged("sys_menu")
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

local function makeFullFooter(settings_override)
    local ProgressWidget = Widget:extend{}
    function ProgressWidget:paintTo() rec("stockbarpaint") end

    local ReaderFooter = Widget:extend{}
    ReaderFooter.textGeneratorMap = {
        page_progress = function(f) return string.format("%d / %d", f.pageno, f.pages) end,
        pages_left = function() return "⇒ 12" end,
        percentage = function(f) return string.format("⤠ %d%%", math.floor(f.pageno / f.pages * 100)) end,
        time = function() return "⌚ 12:43" end,
        battery = function() return "🔋 82%" end,
        book_title = function() return "A Very Long Book Title That Would Otherwise Push Status Off Screen Completely" end,
        book_chapter = function() return "Chapter One: The Beginning" end,
        wifi_status = function() return "" end,
        dynamic_filler = function() return nil, true, true end,
        empty = function() return "" end,
    }
    function ReaderFooter:updateFooterContainer()
        rec("full_ufc")
        self.footer_text.fgcolor = BB.COLOR_BLACK
    end
    function ReaderFooter:updateFooterText(force)
        rec("stock_uft", force)
        self.footer_text.text = "STOCK_TEXT"
    end
    function ReaderFooter:onUpdateFooter(force)
        rec("onUpdateFooter", force)
        self:updateFooterText(force)
    end
    function ReaderFooter:onTocReset() rec("footer_tocreset") end
    function ReaderFooter:refreshFooter() rec("refreshFooter") end
    function ReaderFooter:getHeight() return self.height + self.bottom_padding end

    local st = {
        all_at_once = true,
        disable_progress_bar = false,
        progress_bar_position = "above",
        progress_style_thin = false,
        toc_markers = true,
        chapter_progress_bar = false,
        progress_margin_width = 10,
        progress_bar_min_width_pct = 20,
        battery_hide_threshold = 100,
        text_font_size = 14,
        text_font_bold = false,
        text_font_face = "./fonts/noto/NotoSans-Regular.ttf",
        items_separator = "bar",
        item_prefix = "icons",
        align = "center",
        book_title_max_width_pct = 40,
        page_progress = true,
        pages_left = true,
        dynamic_filler = true,
        battery = true,
        time = true,
        order = {
            [0] = "off",
            [1] = "page_progress",
            [2] = "pages_left",
            [3] = "dynamic_filler",
            [4] = "battery",
            [5] = "time",
        },
    }
    for k, v in pairs(settings_override or {}) do st[k] = v end

    local mode_index = {}
    for i = 0, #st.order do mode_index[i] = st.order[i] end

    local footer_text = TextWidget:new{ text = "STOCK", face = { file = "NotoSans-Regular.ttf", size = 14 } }
    local pb = ProgressWidget:new{ width = 900, height = 14, margin_h = 3, percentage = 0.5, tick_width = 2 }
    local hg = HorizontalGroup:new{ align = "center" }
    local tc = { dimen = Geom:new{ w = 900, h = 30 }, [1] = footer_text }
    local footer = ReaderFooter:new{
        height = 30, bottom_padding = 2, horizontal_margin = 10,
        _saved_screen_width = 1072, _saved_screen_height = 1448,
        pages = 200, pageno = 10, mode = 1, mode_index = mode_index,
        has_no_mode = false,
        settings = st,
        footer_text_face = { file = "NotoSans-Regular.ttf", size = 14 },
        footer_text = footer_text,
        progress_bar = pb,
        text_container = tc,
        horizontal_group = hg,
        footer_content = { dimen = Geom:new{ x = 0, y = 1416, w = 1072, h = 32 } },
    }
    return footer, ProgressWidget
end

test("Footer: all_at_once with Dynamic filler, adjacent battery+time cluster, no emoji/pipes, height invariant", function()
    reset()
    local ui = makeUI()
    local footer = makeFullFooter()
    ui.view.footer = footer
    footer.view = ui.view
    footer.ui = ui
    local h0 = footer:getHeight()
    local plugin = newPlugin(ui)

    -- Default is enabled in v1.0.x!
    eq(plugin:getSetting("custom_footer"), true, "custom_footer enabled by default")
    plugin:onReaderReady()
    truthy(Footer.isEnabled(ui))
    eq(footer:getHeight(), h0, "height strictly invariant after enable")

    local row = footer.text_container[1]
    truthy(row ~= nil and row ~= footer.footer_text, "custom BookOrbit row widget mounted")
    clearLog()
    local bb = newBB()
    row:getSize()
    row:paintTo(bb, 0, 1416)

    -- Inspect painted text draws.
    local texts = {}
    for _, e in ipairs(log) do
        if e.kind == "text" then table.insert(texts, { text = e[1], col = e[2], bold = e[3] }) end
    end
    local joined = ""
    local saw_pct, saw_clock, saw_pages_left = false, false, false
    for _, t in ipairs(texts) do
        joined = joined .. t.text
        truthy(not t.text:find("|", 1, true), "no pipe separator: " .. t.text)
        truthy(not t.text:find("🔋", 1, true), "no battery emoji")
        truthy(not t.text:find("🕓", 1, true), "no clock emoji")
        truthy(not t.text:find("⌚", 1, true), "no watch emoji")
        truthy(not t.text:find("⇒", 1, true), "no stock arrow prefix")
        if t.text == "82%" then
            eq(t.col, Theme.INK.g4, "battery % muted INK.g4")
            eq(t.bold, false, "battery % regular weight")
            saw_pct = true
        elseif t.text == "12:43" then
            eq(t.col, Theme.INK.black, "clock primary ink")
            eq(t.bold, true, "clock bold")
            saw_clock = true
        elseif t.text == "12" then
            saw_pages_left = true
        end
    end
    truthy(saw_pct, "battery % rendered")
    truthy(saw_clock, "clock rendered")
    truthy(saw_pages_left, "pages_left stripped cleanly to 12")
    truthy(joined:find(" · ", 1, true), "bar separator replaced with middle dot")
    -- Adjacent battery+time must NOT have a separator between "82%" and "12:43".
    truthy(joined:find("82%12:43", 1, true), "no separator between adjacent battery and time")
    -- Dynamic filler spans the available width.
    truthy(row:getSize().w >= 900, "dynamic filler stretches row to available width")

    -- Reversed adjacent order [time, battery] also omits separator.
    footer.settings.order = { [0] = "off", [1] = "page_progress", [2] = "dynamic_filler", [3] = "time", [4] = "battery" }
    footer.mode_index = { [0] = "off", [1] = "page_progress", [2] = "dynamic_filler", [3] = "time", [4] = "battery" }
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    local joined_rev = ""
    for _, e in ipairs(log) do if e.kind == "text" then joined_rev = joined_rev .. e[1] end end
    truthy(joined_rev:find("12:4382%", 1, true), "no separator between adjacent time and battery")

    -- Right-only filler [dynamic_filler, battery, time] stays stretched right.
    footer.settings.order = { [0] = "off", [1] = "dynamic_filler", [2] = "battery", [3] = "time" }
    footer.mode_index = { [0] = "off", [1] = "dynamic_filler", [2] = "battery", [3] = "time" }
    footer:onUpdateFooter(true)
    truthy(footer.text_container[1]:getSize().w >= 900, "leading filler preserves right-aligned width")

    -- Battery hide threshold respected in all_at_once.
    footer.settings.battery_hide_threshold = 50
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    for _, e in ipairs(log) do
        if e.kind == "text" then truthy(e[1] ~= "82%", "battery hidden above threshold") end
    end

    -- Clean detach restores stock widget, methods, and exact height.
    eq(footer:getHeight(), h0, "height unchanged before disable")
    Footer.disable(ui)
    eq(footer.text_container[1], footer.footer_text, "stock footer_text restored")
    eq(rawget(footer.progress_bar, "paintTo"), nil)
    eq(rawget(footer, "updateFooterText"), nil)
    eq(rawget(footer, "updateFooterContainer"), nil)
    eq(rawget(footer, "onTocReset"), nil)
    eq(footer:getHeight(), h0, "height unchanged after disable")
    eq(gsettings_writes, 0)
end)

test("Footer: single-item tap-cycle, long title truncation, custom font & Night Mode", function()
    reset()
    local ui = makeUI()
    local footer = makeFullFooter({
        all_at_once = false,
        item_prefix = "icons",
    })
    ui.view.footer = footer
    footer.view = ui.view
    footer.ui = ui
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    -- Mode 1: page_progress
    footer.mode = 1
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    truthy(count("text", function(e) return e[1] == "10 / 200" end) == 1)

    -- Mode 4: battery
    footer.mode = 4
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    truthy(count("text", function(e) return e[1] == "82%" end) == 1)

    -- Mode 5: time (bold, no clock glyph)
    footer.mode = 5
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    truthy(count("text", function(e) return e[1] == "12:43" and e[3] == true end) == 1)

    -- Overflow protection with long book_title keeps battery+time inside max_w.
    footer.settings.all_at_once = true
    footer.settings.book_title = true
    footer.settings.order = { [0] = "off", [1] = "book_title", [2] = "dynamic_filler", [3] = "battery", [4] = "time" }
    footer.mode_index = { [0] = "off", [1] = "book_title", [2] = "dynamic_filler", [3] = "battery", [4] = "time" }
    footer:onUpdateFooter(true)
    truthy(footer.text_container[1]:getSize().w <= 1072, "row fits inside screen width with long title")

    -- Custom non-NotoSans font preserved; default NotoSans uses UI NotoSans.
    footer.settings.text_font_face = "./fonts/Literata-Regular.ttf"
    footer.footer_text_face = { file = "Literata-Regular.ttf", size = 15 }
    local row_custom = Footer.buildRow(footer, { plugin = plugin }, 900)
    truthy(row_custom ~= nil, "custom font row built")

    -- Night Mode does NOT double-invert INK.black / INK.g4.
    G_reader_settings.data.night_mode = true
    footer:onUpdateFooter(true)
    clearLog()
    footer.text_container[1]:paintTo(newBB(), 0, 1416)
    truthy(count("text", function(e) return e[1] == "12:43" and e[2] == Theme.INK.black and e[3] == true end) == 1,
        "clock keeps INK.black for single-pass Night Mode inversion")
    Footer.disable(ui)
end)

test("Footer: instance-only progress_bar (thick pill + inverted ticks vs thin hairline)", function()
    reset()
    local ui = makeUI()
    local footer, ProgressWidget = makeFullFooter({
        progress_style_thin = false,
        toc_markers = true,
        chapter_progress_bar = false,
    })
    ui.view.footer = footer
    footer.view = ui.view
    footer.ui = ui
    -- A separate ProgressWidget instance anywhere else in KOReader must stay unpatched!
    local other_bar = ProgressWidget:new{ width = 300, height = 10, percentage = 0.3 }
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    eq(rawget(other_bar, "paintTo"), nil, "other ProgressWidget untouched")
    clearLog()
    other_bar:paintTo(newBB(), 0, 0)
    eq(count("stockbarpaint"), 1, "other bar uses stock paintTo")

    -- Record colors painted by our thick pill bar (ticks at 0.2/0.4/0.6/0.8 against 0.5 fill).
    local rects, rounded = {}, {}
    local probe_bb = newBB()
    function probe_bb:paintRect(x, y, w, h, c) table.insert(rects, { x = x, y = y, w = w, h = h, c = c }) end
    function probe_bb:paintRoundedRect(x, y, w, h, c, r) table.insert(rounded, { x = x, y = y, w = w, h = h, c = c, r = r }) end
    ui.toc.getTocTicksFlattened = function() return { 40, 120 } end -- 0.2 (filled), 0.6 (unfilled)
    footer.progress_bar.percentage = 0.5
    footer.progress_bar:paintTo(probe_bb, 0, 1400)
    truthy(#rounded >= 3, "thick pill draws border + track + fill rounded rects")
    local saw_white_tick, saw_black_tick = false, false
    for _, r in ipairs(rects) do
        if r.c == BB.COLOR_WHITE then saw_white_tick = true end
        if r.c == BB.COLOR_BLACK then saw_black_tick = true end
    end
    truthy(saw_white_tick, "filled-region tick inverted white")
    truthy(saw_black_tick, "unfilled-region tick black")

    -- Thin hairline bar uses flat paintRect (zero rounded rects).
    footer.settings.progress_style_thin = true
    footer.progress_bar.height = 3
    rects, rounded = {}, {}
    footer.progress_bar:paintTo(probe_bb, 0, 1445)
    eq(#rounded, 0, "thin hairline bar draws flat rects only")
    truthy(#rects >= 4, "thin hairline draws track + fill + ticks")

    -- toc_markers = false omits ticks.
    footer.settings.toc_markers = false
    rects = {}
    footer.progress_bar:paintTo(probe_bb, 0, 1445)
    eq(#rects, 2, "only track + fill when toc_markers is false")

    Footer.disable(ui)
end)

test("Theme.StatusIcon: all 9 monochrome mini-icons render & footer_item_icons toggle works", function()
    reset()
    local kinds = {
        "chapter_progress", "pages_left", "time_left", "chapter_time_left",
        "frontlight", "frontlight_warmth", "wifi", "mem_usage", "bookmark_count",
    }
    for _, kind in ipairs(kinds) do
        local drawn = 0
        local probe_bb = newBB()
        function probe_bb:paintRect() drawn = drawn + 1 end
        function probe_bb:paintRoundedRect() drawn = drawn + 1 end
        function probe_bb:paintBorder() drawn = drawn + 1 end
        local icon = Theme.StatusIcon:new{ kind = kind, height = 11, fg = Theme.INK.g3 }
        local s = icon:getSize()
        truthy(s.w > 0 and s.h > 0, kind .. " size > 0")
        icon:paintTo(probe_bb, 10, 20)
        truthy(drawn > 0, kind .. " drew geometry")
        truthy(icon.dimen and icon.dimen.x == 10 and icon.dimen.y == 20, kind .. " recorded dimen")
    end

    -- Verify STATUS_ICON_MAP covers the right items and omits time/page_progress/percentage.
    eq(Footer.STATUS_ICON_MAP.pages_left, "chapter_progress")
    eq(Footer.STATUS_ICON_MAP.pages_left_book, "pages_left")
    eq(Footer.STATUS_ICON_MAP.book_time_to_read, "time_left")
    eq(Footer.STATUS_ICON_MAP.chapter_time_to_read, "chapter_time_left")
    eq(Footer.STATUS_ICON_MAP.frontlight, "frontlight")
    eq(Footer.STATUS_ICON_MAP.frontlight_warmth, "frontlight_warmth")
    eq(Footer.STATUS_ICON_MAP.wifi_status, "wifi")
    eq(Footer.STATUS_ICON_MAP.mem_usage, "mem_usage")
    eq(Footer.STATUS_ICON_MAP.bookmark_count, "bookmark_count")
    eq(Footer.STATUS_ICON_MAP.time, nil)
    eq(Footer.STATUS_ICON_MAP.page_progress, nil)
    eq(Footer.STATUS_ICON_MAP.percentage, nil)
    eq(Footer.STATUS_ICON_MAP.battery, nil)

    -- Compare painted draw counts with footer_item_icons = true vs false.
    local ui = makeUI()
    local footer = makeFullFooter({
        page_progress = true,
        pages_left = true,
        dynamic_filler = false,
        battery = false,
        time = false,
    })
    ui.view.footer = footer
    footer.view = ui.view
    footer.ui = ui
    local plugin = newPlugin(ui)
    plugin:setSetting("footer_item_icons", true)
    plugin:onReaderReady()
    local draws_on = 0
    local bb_on = newBB()
    function bb_on:paintRect() draws_on = draws_on + 1 end
    footer.text_container[1]:paintTo(bb_on, 0, 1416)
    truthy(draws_on > 0, "pages_left draws StatusIcon when footer_item_icons = true")

    plugin:setSetting("footer_item_icons", false)
    plugin:onSettingChanged("footer_item_icons")
    local draws_off = 0
    local bb_off = newBB()
    function bb_off:paintRect() draws_off = draws_off + 1 end
    footer.text_container[1]:paintTo(bb_off, 0, 1416)
    eq(draws_off, 0, "no StatusIcon drawn when footer_item_icons = false")
    Footer.disable(ui)
end)

test("Footer: Bottom, Top, and Dual (both) bar placement + dedup_bottom_status + clean detach", function()
    reset()
    local ReaderView = Widget:extend{}
    function ReaderView:paintTo(bb, x, y)
        rec("view_paint", self.footer_visible)
        if self.footer_visible then
            rec("bottom_footer_painted")
            if self.footer and self.footer.text_container and self.footer.text_container[1] then
                self.footer.text_container[1]:paintTo(bb, x or 0, 1416)
            end
        end
    end

    local ui = makeUI()
    ui.doc_props = { authors = "Frank Herbert", display_title = "Dune" }
    ui.toc.getTocTitleByPage = function() return "Chapter 1" end
    local footer = makeFullFooter({
        all_at_once = true,
        page_progress = true,
        pages_left = true,
        dynamic_filler = true,
        battery = true,
        time = true,
    })
    local view = ReaderView:new{ footer = footer, footer_visible = true, dialog = ui }
    local other_view = ReaderView:new{ footer_visible = true }
    ui.view = view
    footer.view = view
    footer.ui = ui

    local plugin = newPlugin(ui)
    -- Mode 1: Bottom (default)
    plugin:setSetting("footer_position", "bottom")
    plugin:onReaderReady()
    eq(rawget(other_view, "paintTo"), nil, "other ReaderView class/instance untouched")
    clearLog()
    view:paintTo(newBB(), 0, 0)
    eq(count("bottom_footer_painted"), 1, "bottom footer painted in bottom mode")
    eq(Footer.getLastTopRect(ui), nil, "no top bar in bottom mode")

    -- Mode 2: Top (bottom suppressed during paintTo, footer_visible preserved, painted at y = 0)
    plugin:setSetting("footer_position", "top")
    plugin:setSetting("top_bar_divider", true)
    plugin:onSettingChanged("footer_position")
    clearLog()
    local bb_top = newBB()
    local top_rects = {}
    function bb_top:paintRect(x, y, w, h, c) table.insert(top_rects, { x = x, y = y, w = w, h = h, c = c }) end
    view:paintTo(bb_top, 0, 0)
    eq(count("bottom_footer_painted"), 0, "bottom footer suppressed in top mode")
    eq(view.footer_visible, true, "footer_visible preserved outside paintTo")
    local tr = Footer.getLastTopRect(ui)
    truthy(tr ~= nil and tr.y == 0 and tr.w == 1072, "top bar painted flush at y = 0")
    local saw_divider = false
    for _, r in ipairs(top_rects) do
        if r.y == tr.h - 1 and r.h == 1 and r.c == Theme.INK.g2 then saw_divider = true end
    end
    truthy(saw_divider, "1px INK.g2 hairline divider painted when top_bar_divider = true")

    -- Mode 3: Both (Dual) with dedup_bottom_status = true
    plugin:setSetting("footer_position", "both")
    plugin:setSetting("top_bar_left", "author_title")
    plugin:setSetting("top_bar_right_status", true)
    plugin:setSetting("dedup_bottom_status", true)
    plugin:onSettingChanged("footer_position")
    clearLog()
    view:paintTo(newBB(), 0, 0)
    eq(count("bottom_footer_painted"), 1, "bottom footer painted in dual mode")
    local tr2 = Footer.getLastTopRect(ui)
    truthy(tr2 ~= nil and tr2.y == 0 and tr2.w == 1072, "top bar painted flush at y = 0 in dual mode")
    local texts = {}
    for _, e in ipairs(log) do if e.kind == "text" then table.insert(texts, e[1]) end end
    local joined = table.concat(texts, "||")
    truthy(joined:find("Frank Herbert · Dune", 1, true), "top bar renders Author · Book Title")
    -- Bottom bar must omit battery/time (appear ONLY once, from top bar!).
    eq(count("text", function(e) return e[1] == "82%" end), 1, "battery deduplicated to top bar only")
    eq(count("text", function(e) return e[1] == "12:43" end), 1, "clock deduplicated to top bar only")
    eq(count("text", function(e) return e[1] == "10 / 200" end), 1, "bottom bar keeps page_progress")
    eq(count("text", function(e) return e[1] == "12" end), 1, "bottom bar keeps pages_left")

    -- Test top_bar_left presets: book_title, chapter_title, title_chapter, none
    for _, preset in ipairs({
        { mode = "book_title", expect = "Dune" },
        { mode = "chapter_title", expect = "Chapter 1" },
        { mode = "title_chapter", expect = "Dune · Chapter 1" },
        { mode = "none", expect = nil },
    }) do
        plugin:setSetting("top_bar_left", preset.mode)
        clearLog()
        view:paintTo(newBB(), 0, 0)
        if preset.expect then
            truthy(count("text", function(e) return e[1] == preset.expect end) == 1, "preset " .. preset.mode)
        else
            eq(count("text", function(e) return e[1] == "Dune" or e[1] == "Chapter 1" end), 0, "none omits left text")
        end
    end

    -- Disabling dedup_bottom_status shows battery & clock on both bars.
    plugin:setSetting("dedup_bottom_status", false)
    plugin:onSettingChanged("dedup_bottom_status")
    clearLog()
    view:paintTo(newBB(), 0, 0)
    eq(count("text", function(e) return e[1] == "82%" end), 2, "battery shown on both bars when dedup off")
    eq(count("text", function(e) return e[1] == "12:43" end), 2, "clock shown on both bars when dedup off")

    -- Clean detach restores ReaderView.paintTo and all ReaderFooter slots.
    Footer.disable(ui)
    eq(rawget(view, "paintTo"), nil, "ReaderView.paintTo restored")
    eq(rawget(view, "onReaderFooterVisibilityChange"), nil, "onReaderFooterVisibilityChange restored")
    eq(rawget(footer.progress_bar, "paintTo"), nil, "progress_bar.paintTo restored")
    eq(rawget(footer, "updateFooterText"), nil, "updateFooterText restored")
    eq(rawget(footer, "updateFooterContainer"), nil, "updateFooterContainer restored")
    eq(rawget(footer, "onTocReset"), nil, "onTocReset restored")
    eq(footer.text_container[1], footer.footer_text, "stock footer_text restored")
    eq(gsettings_writes, 0)
end)

test("Footer: top-bar (x,y) offsets, thumbnail guard, render_mode=0, partial dirty rects & visibility hook", function()
    reset()
    local ReaderView = Widget:extend{}
    function ReaderView:paintTo(bb, x, y)
        rec("view_paint", x, y, self.footer_visible)
    end
    function ReaderView:onReaderFooterVisibilityChange()
        rec("orig_vis_change")
    end

    local ui = makeUI()
    ui.doc_props = { authors = "Ursula K. Le Guin", display_title = "Earthsea" }
    local footer = makeFullFooter({
        all_at_once = true,
        page_progress = true,
        battery = true,
        time = true,
    })
    -- Simulate real KOReader where view.render_mode = 0 (DjVu/PDF color render mode).
    local view = ReaderView:new{
        footer = footer, footer_visible = true, dialog = ui,
        render_mode = 0,
        dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    }
    ui.view = view
    footer.view = view
    footer.ui = ui

    local plugin = newPlugin(ui)
    plugin:setSetting("footer_position", "both")
    plugin:setSetting("top_bar_divider", true)
    plugin:onReaderReady()

    -- 1. Normal full-size screen BB with view.render_mode == 0 DOES paint top bar at non-zero (x, y)!
    local offset_rects = {}
    local bb_full = newBB(1072, 1448)
    function bb_full:paintRect(x, y, w, h, c) table.insert(offset_rects, { x = x, y = y, w = w, h = h, c = c }) end
    view:paintTo(bb_full, 40, 80)
    local tr = Footer.getLastTopRect(ui)
    truthy(tr ~= nil, "top bar painted even when view.render_mode == 0")
    eq(tr.x, 40, "top bar anchored at x = 40")
    eq(tr.y, 80, "top bar anchored at y = 80")
    truthy(offset_rects[1] and offset_rects[1].x == 40 and offset_rects[1].y == 80,
        "background strip painted at (x, y) = (40, 80)")

    -- 2. Off-screen thumbnail BB narrower than view.dimen.w skips painting the custom top strip.
    local thumb_rects = {}
    local bb_thumb = newBB(240, 320)
    function bb_thumb:paintRect(x, y, w, h, c) table.insert(thumb_rects, { x = x, y = y, w = w, h = h, c = c }) end
    clearLog()
    view:paintTo(bb_thumb, 0, 0)
    eq(#thumb_rects, 0, "thumbnail BB skipped top bar background & divider")
    eq(count("text"), 0, "thumbnail BB skipped top bar text")

    -- 3. Live updates (auto_refresh_time / onUpdateFooter) and visibility changes emit top-strip dirty rect.
    local function sawTopDirty(expected_y, expected_h)
        for _, e in ipairs(log) do
            if e.kind == "dirty" and e[1] == ui and e[2] == "ui" and e[3] then
                local r = e[3]
                if r.x == 0 and r.y == expected_y and r.w == 1072 and r.h == expected_h then
                    return true
                end
            end
        end
        return false
    end

    for _, mode in ipairs({ "top", "both" }) do
        plugin:setSetting("footer_position", mode)
        plugin:onSettingChanged("footer_position")
        local expect_h = Footer.getTopBarHeight(ui)
        clearLog()
        footer:onUpdateFooter(true)
        truthy(sawTopDirty(0, expect_h), mode .. ": onUpdateFooter(true) marked top strip dirty")

        clearLog()
        view:onReaderFooterVisibilityChange()
        eq(count("orig_vis_change"), 1, mode .. ": chained original onReaderFooterVisibilityChange")
        truthy(sawTopDirty(0, expect_h), mode .. ": visibility change marked top strip dirty")
    end

    -- 4. Switching from "both" -> "bottom" marks old top strip dirty so removed strip clears cleanly.
    clearLog()
    plugin:setSetting("footer_position", "bottom")
    plugin:onSettingChanged("footer_position")
    truthy(sawTopDirty(0, tr.h), "both -> bottom dirtied old top strip")

    -- 5. Clean detach restores view.onReaderFooterVisibilityChange and view.paintTo.
    Footer.disable(ui)
    eq(rawget(view, "paintTo"), nil, "ReaderView.paintTo restored")
    eq(rawget(view, "onReaderFooterVisibilityChange"), nil, "ReaderView.onReaderFooterVisibilityChange restored")
    eq(gsettings_writes, 0)
end)

test("Footer: X4 Pro top progress bar (book/chapter/no-TOC/off, pill/thick/thin, ticks & dedup_bottom_progress)", function()
    reset()
    local ReaderView = Widget:extend{}
    function ReaderView:paintTo(bb, x, y)
        rec("view_paint", x, y)
    end

    local ui = makeUI()
    ui.doc_props = { authors = "Frank Herbert", display_title = "Dune" }
    -- Chapter runs pages 11..30 (20 pages); on page 16 -> 6/20 = 0.30.
    ui.toc.getChapterPagesDone = function(_, p) return (p >= 11 and p <= 30) and (p - 11) or nil end
    ui.toc.getChapterPageCount = function(_, p) return (p >= 11 and p <= 30) and 20 or nil end
    ui.toc.getTocTicksFlattened = function() return { 40, 120 } end -- 0.2 (filled at 0.5), 0.6 (unfilled)

    local footer = makeFullFooter({
        all_at_once = true,
        progress_bar_position = "above",
        page_progress = true,
        battery = true,
        time = true,
    })
    footer.pageno = 100
    footer.pages = 200
    footer.percent_finished = 0.5
    local h0 = footer:getHeight()
    local settings_copy = {}
    for k, v in pairs(footer.settings) do settings_copy[k] = v end

    local view = ReaderView:new{
        footer = footer, footer_visible = true, dialog = ui,
        dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    }
    ui.view = view
    footer.view = view
    footer.ui = ui

    local plugin = newPlugin(ui)
    plugin:setSetting("footer_position", "both")
    plugin:setSetting("top_progress_bar", "off")
    plugin:onReaderReady()
    local h_off = Footer.getTopBarHeight(ui)
    truthy(h_off > 0, "base top bar height > 0")

    -- 1. top_progress_bar = "book", style = "pill" (expands height, draws bordered pill rounded rects)
    plugin:setSetting("top_progress_bar", "book")
    plugin:setSetting("top_progress_style", "pill")
    plugin:setSetting("top_progress_ticks", false)
    plugin:onSettingChanged("top_progress_bar")
    local h_pill = Footer.getTopBarHeight(ui)
    truthy(h_pill > h_off, "pill top progress bar expands topBarHeight")

    local rects, rounded, text_ys = {}, {}, {}
    local orig_tw_paint = TextWidget.paintTo
    TextWidget.paintTo = function(self, bb_, x_, y_)
        table.insert(text_ys, { text = self.text, y = y_ })
        return orig_tw_paint(self, bb_, x_, y_)
    end
    local bb = newBB()
    function bb:paintRect(x, y, w, h, c) table.insert(rects, { x = x, y = y, w = w, h = h, c = c }) end
    function bb:paintRoundedRect(x, y, w, h, c, r) table.insert(rounded, { x = x, y = y, w = w, h = h, c = c, r = r }) end
    view:paintTo(bb, 0, 0)
    truthy(#rounded >= 3, "pill draws border + track + fill rounded rects")

    -- X4 layout: slim bordered pill sits strictly ABOVE the status text row.
    local expected_pill_h = math.max(4, Theme.px(3))
    local prog_outer = nil
    for _, r in ipairs(rounded) do
        if r.w > 200 then
            if not prog_outer or r.h > prog_outer.h then prog_outer = r end
        end
    end
    truthy(prog_outer ~= nil, "found wide progress track pill")
    eq(prog_outer.h, expected_pill_h, "slim pill height == max(4, px(3))")
    local min_text_y = nil
    for _, t in ipairs(text_ys) do
        if not min_text_y or t.y < min_text_y then min_text_y = t.y end
    end
    truthy(min_text_y ~= nil and (prog_outer.y + prog_outer.h) <= min_text_y, "top progress pill y-band strictly above status text row")

    -- 2. top_progress_style = "thick" is taller than "pill", and ticks invert white/black.
    plugin:setSetting("top_progress_style", "thick")
    plugin:setSetting("top_progress_ticks", true)
    plugin:onSettingChanged("top_progress_style")
    local h_thick = Footer.getTopBarHeight(ui)
    truthy(h_thick > h_pill, "thick top progress bar taller than medium pill")
    rects, rounded, text_ys = {}, {}, {}
    view:paintTo(bb, 0, 0)
    local saw_white_tick, saw_black_tick = false, false
    for _, r in ipairs(rects) do
        if r.w <= 4 and r.h > 2 then
            if r.c == BB.COLOR_WHITE then saw_white_tick = true end
            if r.c == BB.COLOR_BLACK then saw_black_tick = true end
        end
    end
    truthy(saw_white_tick, "top bar book tick inverted white over filled region")
    truthy(saw_black_tick, "top bar book tick black over unfilled region")

    -- 3. top_progress_style = "thin" draws flat rects only in the progress band (above text, ignoring BatteryIcon).
    plugin:setSetting("top_progress_style", "thin")
    plugin:onSettingChanged("top_progress_style")
    rects, rounded, text_ys = {}, {}, {}
    view:paintTo(bb, 0, 0)
    local thin_band_bottom = Theme.px(2) + math.max(2, Theme.px(2)) + 1
    local prog_rounded = 0
    for _, r in ipairs(rounded) do
        if r.y < thin_band_bottom then prog_rounded = prog_rounded + 1 end
    end
    eq(prog_rounded, 0, "thin hairline top progress bar draws flat rects only")
    truthy(#rects >= 3, "thin top bar draws bg + track + fill")
    TextWidget.paintTo = orig_tw_paint

    -- 4. top_progress_bar = "chapter" computes chapter fraction, falls back to book when no TOC.
    plugin:setSetting("top_progress_bar", "chapter")
    footer.pageno = 16
    local f_chap = Footer.topProgressFraction(footer, { ui = ui, plugin = plugin })
    truthy(math.abs(f_chap - 0.30) < 0.001, "chapter progress fraction == 6/20")
    ui.toc.getChapterPageCount = function() return nil end
    ui.toc.getChapterPagesDone = function() return nil end
    footer.pageno = 100
    footer.percent_finished = 0.5
    local f_fallback = Footer.topProgressFraction(footer, { ui = ui, plugin = plugin })
    truthy(math.abs(f_fallback - 0.5) < 0.001, "no-TOC falls back gracefully to book progress")

    -- 5. Switching thick -> off marks the FULL previous height dirty so pill remnants clear cleanly.
    plugin:setSetting("top_progress_bar", "book")
    plugin:setSetting("top_progress_style", "thick")
    plugin:onSettingChanged("top_progress_style")
    view:paintTo(newBB(), 0, 0)
    clearLog()
    plugin:setSetting("top_progress_bar", "off")
    plugin:onSettingChanged("top_progress_bar")
    local saw_full_clear = false
    for _, e in ipairs(log) do
        if e.kind == "dirty" and e[3] and e[3].h >= h_thick then saw_full_clear = true end
    end
    truthy(saw_full_clear, "thick -> off dirties at least previous thick height")
    eq(Footer.getTopBarHeight(ui), h_off, "topBarHeight shrinks back when off")

    -- 6. dedup_bottom_progress suppresses bottom progress bar without mutating footer.height or settings.
    plugin:setSetting("top_progress_bar", "book")
    plugin:setSetting("dedup_bottom_progress", true)
    plugin:onSettingChanged("dedup_bottom_progress")
    local pb_rects, pb_rounded = {}, {}
    local pb_bb = newBB()
    function pb_bb:paintRect(x, y, w, h, c) table.insert(pb_rects, { x = x, y = y, w = w, h = h, c = c }) end
    function pb_bb:paintRoundedRect(x, y, w, h, c, r) table.insert(pb_rounded, { x = x, y = y, w = w, h = h, c = c, r = r }) end
    footer.progress_bar:paintTo(pb_bb, 0, 1400)
    eq(#pb_rects + #pb_rounded, 0, "bottom progress_bar suppressed when dedup_bottom_progress = true")
    eq(footer:getHeight(), h0, "footer.height unchanged")
    for k, v in pairs(settings_copy) do eq(footer.settings[k], v, "footer.settings untouched: " .. k) end

    -- Alongside mode reclaims progress_bar.width = 0 cleanly when deduplicated.
    footer.settings.progress_bar_position = "alongside"
    footer:onUpdateFooter(true)
    eq(footer.progress_bar.width, 0, "alongside progress_bar.width == 0 when deduplicated")
    footer.settings.progress_bar_position = "above"

    -- Turning dedup_bottom_progress off restores bottom progress bar immediately.
    plugin:setSetting("dedup_bottom_progress", false)
    plugin:onSettingChanged("dedup_bottom_progress")
    footer.progress_bar:paintTo(pb_bb, 0, 1400)
    truthy(#pb_rounded > 0, "bottom progress_bar paints again when dedup_bottom_progress = false")

    -- Clean detach restores stock progress_bar & ReaderView.
    Footer.disable(ui)
    eq(rawget(footer.progress_bar, "paintTo"), nil)
    eq(rawget(view, "paintTo"), nil)
    eq(gsettings_writes, 0)
end)

test("Footer: 300 PPI slim bordered pill keeps inner lane >= 2 px and ReaderTypeset top-margin floor", function()
    reset()
    -- 1. Verify Theme.paintTrack keeps >= 2 px inner lane at 300 PPI (scale = 1.5, border > 1).
    local hi_rounded = {}
    local hi_bb = newBB()
    function hi_bb:paintRoundedRect(x, y, w, h, c, r)
        table.insert(hi_rounded, { x = x, y = y, w = w, h = h, c = c, r = r })
    end
    Theme.paintTrack(hi_bb, 20, 4, 400, 5, {
        frac = 0.5, bar_h = 5, border = 2, border_col = BB.COLOR_DARK_GRAY,
        track = BB.COLOR_WHITE, fill = BB.COLOR_BLACK, knob = false,
    })
    truthy(#hi_rounded >= 3, "300 PPI slim pill paints outer border + inner track + inner fill")
    eq(hi_rounded[1].h, 5, "outer pill stays 5 px tall")
    truthy(hi_rounded[2].h >= 2, "inner track lane >= 2 px tall (no border collapse)")
    truthy(hi_rounded[3].h >= 2, "inner fill lane >= 2 px tall")

    -- 2. Verify "top" mode with progress_bar_position == "below" flips progress bar ABOVE status text.
    local ReaderView = Widget:extend{}
    function ReaderView:paintTo(bb, x, y) end
    local ui = makeUI()
    local orig_scale = Screen.scaleBySize
    Screen.scaleBySize = function(_, n) return math.floor(n * 1.5 + 0.5) end
    local margin_calls = {}
    ui.document = {
        getPageCount = function() return 100 end,
        configurable = { h_page_margins = { 10, 10 }, t_page_margin = 5, b_page_margin = 10 },
        setPageMargins = function(_, l, t, r, b)
            table.insert(margin_calls, { l = l, t = t, r = r, b = b })
        end,
    }
    local ReaderTypeset = Widget:extend{}
    function ReaderTypeset:onSetPageMargins(margins, cb)
        local l = Screen:scaleBySize(margins[1])
        local t = Screen:scaleBySize(margins[2])
        local r = Screen:scaleBySize(margins[3])
        local b = Screen:scaleBySize(margins[4]) + (self.view.footer.reclaim_height and 0 or self.view.footer:getHeight())
        self.ui.document:setPageMargins(l, t, r, b)
        if cb then cb() end
    end
    local footer = makeFullFooter({
        all_at_once = true,
        progress_bar_position = "below",
        page_progress = true,
        battery = true,
        time = true,
    })
    footer.pageno = 25
    footer.pages = 100
    footer.percent_finished = 0.25
    local view = ReaderView:new{
        footer = footer, footer_visible = true, dialog = ui,
        dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    }
    ui.view = view
    footer.view = view
    footer.ui = ui
    local saved_unscaled = { 10, 5, 10, 10 }
    ui.typeset = ReaderTypeset:new{
        ui = ui, view = view,
        unscaled_margins = { 10, 5, 10, 10 },
        configurable = ui.document.configurable,
    }

    local plugin = newPlugin(ui)
    plugin:setSetting("footer_position", "both")
    plugin:setSetting("top_progress_bar", "book")
    plugin:setSetting("top_progress_style", "pill")
    plugin:onReaderReady()

    -- Small stock top margin (5 * 1.5 = 8 px) raised to >= topBarHeight + px(3).
    truthy(#margin_calls >= 1, "initial syncTopMargin applied")
    local min_floor = Footer.getTopBarHeight(ui) + Theme.px(3)
    truthy(margin_calls[#margin_calls].t >= min_floor, "top margin raised >= topBarHeight + px(3)")
    eq(ui.typeset.unscaled_margins[2], saved_unscaled[2], "unscaled_margins untouched")
    eq(ui.document.configurable.t_page_margin, 5, "configurable.t_page_margin untouched")
    eq(gsettings_writes, 0, "G_reader_settings untouched")

    -- Manual onSetPageMargins call still respects floor and leaves saved margins untouched.
    local cb_ran = false
    ui.typeset:onSetPageMargins({ 10, 4, 10, 10 }, function() cb_ran = true end)
    truthy(cb_ran, "when_applied_callback forwarded")
    truthy(margin_calls[#margin_calls].t >= min_floor, "onSetPageMargins enforces top margin floor")

    -- Switching to "top" mode with progress_bar_position = "below" paints bar strictly above text.
    plugin:setSetting("footer_position", "top")
    plugin:onSettingChanged("footer_position")
    local top_text_ys, top_bar_y = {}, nil
    local orig_tw_paint = TextWidget.paintTo
    TextWidget.paintTo = function(self, bb_, x_, y_)
        table.insert(top_text_ys, y_)
        return orig_tw_paint(self, bb_, x_, y_)
    end
    local orig_pb_paint = footer.progress_bar.paintTo
    footer.progress_bar.paintTo = function(bar, bb_, x_, y_)
        top_bar_y = y_
        return orig_pb_paint(bar, bb_, x_, y_)
    end
    view:paintTo(newBB(), 0, 0)
    TextWidget.paintTo = orig_tw_paint
    footer.progress_bar.paintTo = orig_pb_paint
    truthy(top_bar_y ~= nil and #top_text_ys > 0, "top mode painted both bar and text")
    truthy(top_bar_y + footer.progress_bar.height <= top_text_ys[1], "top mode flipped 'below' progress bar above text")

    -- Switching to "bottom" restores stock top margin (8 px at 1.5x).
    plugin:setSetting("footer_position", "bottom")
    plugin:onSettingChanged("footer_position")
    eq(margin_calls[#margin_calls].t, Screen:scaleBySize(5), "bottom mode restores stock top margin")

    -- Re-enable "both" then disable() cleanly restores ui.typeset hook and stock top margin.
    plugin:setSetting("footer_position", "both")
    plugin:onSettingChanged("footer_position")
    truthy(margin_calls[#margin_calls].t >= Footer.getTopBarHeight(ui) + Theme.px(3), "both mode raises again")
    Footer.disable(ui)
    eq(rawget(ui.typeset, "onSetPageMargins"), nil, "ui.typeset.onSetPageMargins shadow removed")
    eq(margin_calls[#margin_calls].t, Screen:scaleBySize(5), "disable() restores stock top margin")
    Screen.scaleBySize = orig_scale
    eq(gsettings_writes, 0)
end)

-- ------------------------------------------------------------- Phase 3B
local OrbitHighlight = require("orbit_highlight")
local OrbitDict = require("orbit_dict")

local function tapHit(widget, kind, pred)
    for _, h in ipairs(widget.hits or {}) do
        if h.action and h.action.kind == kind and (not pred or pred(h.action)) and h.dimen then
            local pos = { x = h.dimen.x + math.floor(h.dimen.w / 2), y = h.dimen.y + math.floor(h.dimen.h / 2) }
            if widget.onOrbitHlTap then
                widget:onOrbitHlTap(nil, { pos = pos })
            elseif widget.onOrbitDictTap then
                widget:onOrbitDictTap(nil, { pos = pos })
            end
            return true
        end
    end
    return false
end

local function newSelection(ui, y)
    ui.highlight.hold_pos = { x = 120, y = y or 900, page = ui.current }
    ui.highlight.selected_text = {
        text = "  serendipity  ",
        pos0 = "/body/p10/1",
        pos1 = "/body/p10/2",
        sboxes = { { x = 120, y = y or 900, w = 220, h = 30 } },
    }
end

local function activeHtmlCount()
    local n = 0
    for _ in pairs(html_stats.active) do n = n + 1 end
    return n
end

test("Highlight: new selection places card clear, toggles style, saves preserving color across sentence extension", function()
    reset()
    color_screen = true
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    truthy(OrbitHighlight.isEnabled(ui))
    newSelection(ui, 950)
    ui.highlight:onShowHighlightMenu()
    local card = ui.highlight.highlight_dialog
    truthy(card and UIManager:isWidgetShown(card), "card shown")
    card:paintTo(newBB(), 0, 0)
    -- Lower-half selection -> card placed above selection.
    truthy(card.card_rect.y + card.card_rect.h <= 950, "placed above lower-half selection")
    -- Cycle style Fill -> Line (underscore).
    truthy(tapHit(card, "style"))
    eq(card.pending_drawer, "underscore")
    card:paintTo(newBB(), 0, 0)
    -- 1-tap green swatch saves with green + underscore despite sentence extension returning fresh table.
    truthy(tapHit(card, "swatch", function(a) return a.color == "green" end))
    eq(#ui.annotation.annotations, 1)
    local saved = ui.annotation.annotations[1]
    eq(saved.color, "green", "color preserved across sentence extension")
    eq(saved.drawer, "underscore", "drawer preserved across sentence extension")
    truthy(saved.pos0:find(":ext", 1, true), "sentence extension ran")
    eq(ui.view.highlight.saved_color, "green")
    eq(ui.view.highlight.saved_drawer, "underscore")
    eq(ui.highlight.highlight_dialog, nil, "closed after save")
    eq(ui.highlight.selected_text, nil, "selection cleared")
    -- Upper-half selection places card below; monochrome renders cleanly.
    color_screen = false
    newSelection(ui, 120)
    ui.highlight:onShowHighlightMenu()
    card = ui.highlight.highlight_dialog
    card:paintTo(newBB(), 0, 0)
    truthy(card.card_rect.y >= 150, "placed below upper-half selection")
    -- Outside-tap cancel clears selection.
    card:onOrbitHlTap(nil, { pos = { x = 500, y = 1300 } })
    eq(ui.highlight.highlight_dialog, nil)
    eq(ui.highlight.selected_text, nil)
    eq(ui.highlight.hold_pos, nil)
end)

test("Highlight: handoffs (Copy, Define, Note, Translate, overflow 3rd-party, Stock) preserve invariants", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    -- Copy
    newSelection(ui, 900)
    ui.highlight:onShowHighlightMenu()
    ui.highlight.highlight_dialog:paintTo(newBB(), 0, 0)
    truthy(tapHit(ui.highlight.highlight_dialog, "copy"))
    eq(last("clipboard")[1], "serendipity")
    eq(ui.highlight.selected_text, nil, "cleared after copy")

    -- Define keeps selected_text alive into dictionary popup.
    newSelection(ui, 900)
    ui.highlight:onShowHighlightMenu()
    ui.highlight.highlight_dialog:paintTo(newBB(), 0, 0)
    truthy(tapHit(ui.highlight.highlight_dialog, "define"))
    local dp = OrbitDict.current(ui)
    truthy(dp, "dict popup opened")
    truthy(dp.highlight == ui.highlight, "root highlight handed off")
    truthy(ui.highlight.selected_text ~= nil, "selected_text survived Define")
    dp:onClose(true)

    -- Note on new selection saves + opens editNote(idx, true) hitting BookOrbitNoteStamp.
    newSelection(ui, 900)
    ui.highlight._next_note_text = "My first note"
    ui.highlight:onShowHighlightMenu()
    ui.highlight.highlight_dialog:paintTo(newBB(), 0, 0)
    truthy(tapHit(ui.highlight.highlight_dialog, "note"))
    local ann = ui.annotation.annotations[#ui.annotation.annotations]
    eq(ann.note, "My first note")
    truthy(count("notestamp") >= 1, "BookOrbitNoteStamp hit on note save")
    truthy(ann.datetime_updated ~= nil, "datetime_updated stamped")

    -- Translate handoff via overflow closes dialog while keeping selected_text for Translator.
    newSelection(ui, 900)
    ui.highlight:onShowHighlightMenu()
    ui.highlight.highlight_dialog:paintTo(newBB(), 0, 0)
    truthy(tapHit(ui.highlight.highlight_dialog, "overflow"))
    ui.highlight.highlight_dialog:paintTo(newBB(), 0, 0)
    truthy(tapHit(ui.highlight.highlight_dialog, "hl_button", function(a) return a.key == "07_translate" end))
    local tr = last("translate")
    truthy(tr and tr[2] == ui.highlight, "translator received ui.highlight")
    eq(ui.highlight.highlight_dialog, nil, "dialog closed for translator")
    truthy(ui.highlight.selected_text ~= nil, "selected_text kept alive for Add to note")
    ui.highlight:clear()

    -- 3rd-party button ("13_xray") and Stock escape hatch.
    newSelection(ui, 900)
    ui.highlight:onShowHighlightMenu()
    local card = ui.highlight.highlight_dialog
    card:paintTo(newBB(), 0, 0)
    truthy(tapHit(card, "overflow"))
    card:paintTo(newBB(), 0, 0)
    truthy(tapHit(card, "hl_button", function(a) return a.key == "13_xray" end))
    eq(last("xray")[1], "  serendipity  ")

    newSelection(ui, 900)
    ui.highlight:onShowHighlightMenu()
    card = ui.highlight.highlight_dialog
    card:paintTo(newBB(), 0, 0)
    truthy(tapHit(card, "overflow"))
    card:paintTo(newBB(), 0, 0)
    eq(tapHit(card, "stock"), false, "no Stock button on Highlight overflow")
    ui.highlight:clear()
end)

test("Highlight: existing highlight (with/without note), live recolor/style stamps datetime_updated, delete, cancel cleans temp copy", function()
    reset()
    color_screen = true
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    local idx = ui.annotation:addItem({
        pos0 = "/body/p5/1", pos1 = "/body/p5/2", text = "existing phrase",
        color = "cyan", drawer = "lighten", note = "Existing note text here", chapter = "Ch 1",
    })
    ui.view.highlight.visible_boxes[idx] = { { x = 80, y = 400, w = 300, h = 28 } }
    local item = ui.annotation.annotations[idx]
    eq(item.datetime_updated, nil)

    -- showHighlightNoteOrDialog intercepted directly (no stock TextViewer!).
    ui.highlight:showHighlightNoteOrDialog(idx)
    eq(count("stock_hl_note_viewer"), 0)
    local card = ui.highlight.highlight_dialog
    truthy(card and UIManager:isWidgetShown(card))
    card:paintTo(newBB(), 0, 0)
    -- Custom "cyan" substituted into swatches list.
    local has_cyan = false
    for _, c in ipairs(card:swatchList()) do if c == "cyan" then has_cyan = true end end
    truthy(has_cyan, "cyan swatch shown")

    -- Live recolor calls applyHighlightChanges -> AnnotationsModified -> datetime_updated.
    truthy(tapHit(card, "swatch", function(a) return a.color == "green" end))
    eq(item.color, "green")
    truthy(item.datetime_updated ~= nil, "recolor bumped datetime_updated")
    local stamp1 = item.datetime_updated
    card:paintTo(newBB(), 0, 0)
    truthy(tapHit(card, "style"))
    eq(item.drawer, "underscore")
    truthy(item.datetime_updated ~= stamp1, "style swap bumped datetime_updated")
    truthy(UIManager:isWidgetShown(card), "card stayed open for live edits")

    -- Outside-tap cancel on existing highlight clears temp selected_text even though hl.hold_pos is nil.
    card:ensureTempSelection()
    truthy(ui.highlight.selected_text ~= nil)
    card:onOrbitHlTap(nil, { pos = { x = 500, y = 1300 } })
    eq(ui.highlight.selected_text, nil, "temp selected_text cleared on cancel")

    -- Inline note preview tap opens editNote and hits BookOrbitNoteStamp.
    ui.highlight:showHighlightNoteOrDialog(idx)
    card = ui.highlight.highlight_dialog
    card:paintTo(newBB(), 0, 0)
    clearLog()
    ui.highlight._next_note_text = "Rewritten note"
    truthy(tapHit(card, "edit_note"))
    eq(item.note, "Rewritten note")
    eq(count("notestamp"), 1, "BookOrbitNoteStamp stamped rewrite")

    -- Delete removes item and emits AnnotationsModified with index_modified = -idx.
    ui.highlight:showHighlightDialog(idx)
    card = ui.highlight.highlight_dialog
    card:paintTo(newBB(), 0, 0)
    truthy(tapHit(card, "delete"))
    eq(#ui.annotation.annotations, 0)
    eq(count("delete_highlight"), 1)
    eq(ui.highlight.selected_text, nil)
end)

test("Highlight hook: enable/disable restores exact rawget slots", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    truthy(rawget(ui.highlight, "onShowHighlightMenu") ~= nil)
    truthy(rawget(ui.highlight, "showHighlightDialog") ~= nil)
    truthy(rawget(ui.highlight, "showHighlightNoteOrDialog") ~= nil)
    plugin:setSetting("highlight_menu", false); plugin:onSettingChanged("highlight_menu")
    eq(rawget(ui.highlight, "onShowHighlightMenu"), nil)
    eq(rawget(ui.highlight, "showHighlightDialog"), nil)
    eq(rawget(ui.highlight, "showHighlightNoteOrDialog"), nil)
    ui.highlight:onShowHighlightMenu()
    eq(count("stock_hl_menu"), 1)
    eq(gsettings_writes, 0)
end)

test("Dict: compact card, Expand to sheet, Soft bgcolor, VocabBuilder shim, dismissLookupInfo & clear_id", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("card_style", "soft")
    plugin:onReaderReady()
    ui.highlight.hold_pos = { x = 100, y = 200, page = 10 }
    ui.highlight.selected_text = { text = "ephemeral", pos0 = "/body/p1", pos1 = "/body/p2" }
    ui.dictionary.next_results = {
        { dict = "WordNet", word = "ephemeral", definition = "/ɪˈfɛmərəl/ Lasting for a very short time." },
    }
    ui.dictionary._force_start_time = 100
    fake_time = 105 -- simulate 5s lookup (>3s threshold) so inhibitInputUntil fires
    ui.dictionary:onLookupWord("ephemeral", false, { { x = 100, y = 200, w = 140, h = 28 } }, ui.highlight)
    local dp = OrbitDict.current(ui)
    truthy(dp and UIManager:isWidgetShown(dp), "dict popup shown")
    eq(dp.is_compact, true, "short plain text opens compact card")
    eq(count("dismiss_lookup_info"), 1, "dismissLookupInfo always called")
    eq(last("inhibit_input")[1], true, "slow lookup inhibits input")
    -- Soft card propagates bgcolor to inner text_widget despite ScrollTextWidget dropping it!
    eq(dp.scroll_widget.text_widget.bgcolor, Theme.INK.ge, "Soft card bgcolor applied")
    dp:paintTo(newBB(), 0, 0)

    -- Expand in-place promotes to bottom sheet.
    truthy(tapHit(dp, "expand"))
    eq(dp.expanded, true)
    eq(dp.is_compact, false, "promoted to bottom sheet")
    dp:paintTo(newBB(), 0, 0)

    -- VocabBuilder callback mutates button via button_table:getButtonById('vocabulary').
    truthy(tapHit(dp, "vocab"))
    eq(last("vocab_cb")[1], "ephemeral")
    eq(dp._btn_overrides.vocabulary.text, "✓ In Vocab")
    eq(dp._btn_overrides.vocabulary.enabled, false)

    -- Close schedules highlight:clear(clear_id).
    dp:onClose()
    eq(OrbitDict.current(ui), nil)
    truthy(ui.highlight.selected_text ~= nil, "delayed clear")
    UIManager:runScheduled()
    eq(ui.highlight.selected_text, nil, "cleared after scheduled delay")
    eq(activeHtmlCount(), 0)
end)

test("Dict: HTML dict switching, page flip reuse, CSS safety, cascade breadcrumb push/pop & zero leaks", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    local html1 = '<p>First entry with <a href="bword://cosmos">cosmos</a> link. ' .. string.rep("Long text. ", 25) .. '</p>'
    local html2 = '<p>Second HTML dictionary entry.</p>'
    ui.dictionary.next_results = {
        { dict = "Oxford", word = "universe", definition = html1, is_html = true, css = "p { font-size: 14px; }" },
        { dict = "Collins", word = "universe", definition = html2, is_html = true },
    }
    ui.dictionary:onLookupWord("universe", false, nil, nil)
    local dp = OrbitDict.current(ui)
    truthy(dp and not dp.is_compact, "HTML opens as bottom sheet")
    eq(dp.scroll_widget.htmlbox_widget.page_count > 1, true, "multi-page HTML")
    eq(html_stats.allocs, 1); eq(activeHtmlCount(), 1)
    dp:paintTo(newBB(), 0, 0)

    -- Page flip reuses existing ScrollHtmlWidget without reallocating.
    truthy(tapHit(dp, "page", function(a) return a.d == 1 end))
    eq(dp.scroll_widget.htmlbox_widget.page_number, 2)
    eq(html_stats.allocs, 1, "page flip did not reallocate MuPDF doc")
    dp:paintTo(newBB(), 0, 0)

    -- Switching dictionary frees previous ScrollHtmlWidget cleanly before creating next.
    truthy(tapHit(dp, "dict", function(a) return a.i == 2 end))
    eq(html_stats.allocs, 2); eq(html_stats.frees, 1); eq(activeHtmlCount(), 1)
    dp:paintTo(newBB(), 0, 0)

    -- Switch back to Oxford and tap the bword://cosmos link -> in-place cascade push!
    truthy(tapHit(dp, "dict", function(a) return a.i == 1 end))
    dp:paintTo(newBB(), 0, 0)
    local linked_freed = false
    ui.dictionary.link_results = {
        { dict = "Oxford", word = "cosmos", definition = "<p>The universe seen as a well-ordered whole.</p>", is_html = true,
          images = { { bb = { free = function() linked_freed = true end } } } },
    }
    dp:onOrbitDictTap(nil, { pos = { x = dp.body_rect.x + 10, y = dp.body_rect.y + 10 } })
    eq(#dp.history, 2, "cascade pushed frame 2 in place")
    eq(dp.lookupword, "cosmos")
    dp:paintTo(newBB(), 0, 0)

    -- Hold-release word selection inside definition cascades to frame 3.
    dp:onHoldReleaseText(dp.ges_events.HoldReleaseText.args, { word = "order" })
    eq(#dp.history, 3, "hold lookup pushed frame 3")

    -- Back pops one frame at a time; tapping breadcrumb chip 1 pops to root.
    dp:onCloseKey()
    eq(#dp.history, 2)
    dp:paintTo(newBB(), 0, 0)
    truthy(tapHit(dp, "crumb", function(a) return a.i == 1 end))
    eq(#dp.history, 1)
    truthy(linked_freed, "popped frame image bb freed")

    dp:onClose()
    eq(html_stats.allocs, html_stats.frees, "all ScrollHtmlWidgets freed")
    eq(activeHtmlCount(), 0, "zero leaked HTML widgets")
end)

test("Dict: Wikipedia interception, image bb/hi_bb cleanup, Stock escape & dual disable symmetry", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    truthy(rawget(ui.dictionary, "showDict") ~= nil)
    truthy(rawget(ui.wikipedia, "showDict") ~= nil)

    local bb_freed, hi_freed = false, false
    ui.wikipedia.next_results = {
        { dict = "Wikipedia EN", word = "E-ink", is_wiki_fullpage = false, lang = "en",
          definition = string.rep("Electronic paper article paragraph. ", 20),
          images = { { bb = { free = function() bb_freed = true end }, hi_bb = { free = function() hi_freed = true end } } } },
    }
    ui.wikipedia:onLookupWikipedia("E-ink", false, nil, false, "en")
    local dp = OrbitDict.current(ui)
    truthy(dp and dp.is_wiki and not dp.is_compact, "Wikipedia opens as bottom sheet")
    eq(count("dismiss_lookup_info", function(e) return e[1] == "wiki" end), 1)
    dp:paintTo(newBB(), 0, 0)
    -- Close frees Wikipedia images.
    dp:onClose()
    truthy(bb_freed and hi_freed, "Wikipedia im.bb and im.hi_bb freed")

    -- No Stock escape button on Dict overflow.
    ui.dictionary:onLookupWord("test", false)
    dp = OrbitDict.current(ui)
    dp:paintTo(newBB(), 0, 0)
    truthy(tapHit(dp, "overflow"))
    dp:paintTo(newBB(), 0, 0)
    eq(tapHit(dp, "stock"), false, "no Stock button on Dict overflow")
    dp:onClose()

    -- Disable restores both instances cleanly.
    plugin:setSetting("dict_sheet", false); plugin:onSettingChanged("dict_sheet")
    eq(rawget(ui.dictionary, "showDict"), nil)
    eq(rawget(ui.wikipedia, "showDict"), nil)
    ui.wikipedia:onLookupWikipedia("plain", false)
    eq(count("stock_show_dict", function(e) return e[1] == "wiki" end), 1)
    eq(gsettings_writes, 0)
end)

-- ------------------------------------------------------------- Phase 4B
local OrbitList = require("orbit_list_ui")
local OrbitToc = require("orbit_toc")
local OrbitBookmarks = require("orbit_bookmarks")
local OrbitSearch = require("orbit_search")

local function tapSheetHit(widget, kind, pred)
    for _, h in ipairs(widget.hits or {}) do
        if h.action and h.action.kind == kind and (not pred or pred(h.action)) and h.dimen then
            local pos = { x = h.dimen.x + math.floor(h.dimen.w / 2), y = h.dimen.y + math.floor(h.dimen.h / 2) }
            widget:onTap(nil, { pos = pos })
            return true
        end
    end
    return false
end

local function activeTextBoxCount()
    local n = 0
    for _ in pairs(textbox_stats.active) do n = n + 1 end
    return n
end

local function assertSnapshotEq(a, b, msg)
    for k, v in pairs(a) do
        if b[k] ~= v then error((msg or "table mutated") .. " key=" .. tostring(k) .. ": " .. tostring(v) .. " vs " .. tostring(b[k]), 2) end
    end
    for k, v in pairs(b) do
        if a[k] ~= v then error((msg or "table gained key") .. " key=" .. tostring(k), 2) end
    end
end

test("ListUI: packUniform 5000 items O(1), packPages oversized safety, gestures, zero probe leaks", function()
    reset()
    -- Uniform 5000 items allocates zero TextBoxWidgets.
    local plan_u = OrbitList.packUniform(5000, 800, 80, 6, 52)
    eq(textbox_stats.allocs, 0, "uniform uses zero probes")
    truthy(plan_u.has_pager and plan_u.page_count > 500)
    local f, l = OrbitList.pageRange(plan_u, 1)
    eq(f, 1); truthy(l >= 8 and l <= 10)
    eq(OrbitList.pageForIndex(plan_u, plan_u.per_page + 1), 2)

    -- Variable packPages handles oversized single item without dropping or looping.
    local plan_p = OrbitList.packPages(3, 200, 10, 52, function(i)
        return (i == 2) and 999 or 80
    end)
    eq(plan_p.has_pager, true)
    eq(plan_p.page_count, 3)
    eq(plan_p.pages[2].first, 2); eq(plan_p.pages[2].last, 2)

    -- Sheet gestures & keys: west/east/PgFwd/PgBack turn pages, south/Back close, dirtyUnder fires on close.
    local ui = makeUI()
    local items = {}
    for i = 1, 5 do items[i] = "row " .. i end
    local s = OrbitList.Sheet:new{
        ui = ui, palette = Theme.palette(), title = "Demo", mode = "packed", row_gap = 8,
        count_fn = function() return #items end,
        measure_row_fn = function(_s, i, inner)
            local tb = TextBoxWidget:new{ text = items[i], face = Theme.face(14), width = inner, for_measurement_only = true }
            local h = (i == 1) and 1400 or tb:getSize().h
            tb:free()
            return h
        end,
        build_row_fn = function(_s, i, inner, hits)
            local tb = TextBoxWidget:new{ text = items[i], face = Theme.face(14), width = inner }
            return Theme.hit(tb, { kind = "row", i = i }, hits)
        end,
    }
    UIManager:show(s)
    s:paintTo(newBB(), 0, 0)
    eq(s.page_idx, 1)
    s:onSwipe(nil, { direction = "west", pos = { x = 500, y = 1000 } })
    eq(s.page_idx, 2)
    s:onSwipe(nil, { direction = "east", pos = { x = 500, y = 1000 } })
    eq(s.page_idx, 1)
    s:onPageNext()
    eq(s.page_idx, 2)
    s:onPagePrev()
    eq(s.page_idx, 1)
    clearLog()
    s:onSwipe(nil, { direction = "south", pos = { x = s.card_rect.x + 20, y = s.card_rect.y + 20 } })
    truthy(not UIManager:isWidgetShown(s), "south swipe closes sheet")
    truthy(count("dirty") >= 1, "close dirtied reader under sheet")
    eq(textbox_stats.allocs, textbox_stats.frees, "all probe and row TextBoxWidgets freed")
    eq(activeTextBoxCount(), 0)
end)

test("ToC: lazy fillToc, handmade shadow, unmutated raw entries, collapse/expand, single push, stock bypass, BiDi", function()
    reset()
    local ui = makeUI()
    local raw_toc = {
        { title = "Part I\nIntro", page = 1, depth = 1, xpointer = "/body/p1" },
        { title = "Ch 1", page = 5, depth = 2, xpointer = "/body/p5" },
        { title = "Ch 2", page = 10, depth = 2, xpointer = "/body/p10" },
        { title = "Part II", page = 50, depth = 1, xpointer = "/body/p50" },
        { title = "Ch 3", page = 60, depth = 2, xpointer = "/body/p60" },
    }
    -- Snapshot before opening to assert zero in-place mutation of ui.toc.toc[i].
    local snapshots = {}
    for i, e in ipairs(raw_toc) do
        local c = {}; for k, v in pairs(e) do c[k] = v end; snapshots[i] = c
    end
    -- Simulate ReaderHandMade shadowing document.getToc.
    ui.handmade = { isHandmadeTocEnabled = function() return true end }
    ui.document.getToc = function() return raw_toc end
    ui.view.shouldInvertBiDiLayoutMirroring = function() return true end
    ui.current = 10
    ui.rolling.xpointer = "/body/p10"

    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    truthy(OrbitToc.isEnabled(ui))
    eq(ui.toc.toc, nil, "toc starts nil before lazy fillToc")

    ui.toc:onShowToc()
    eq(count("toc_fill"), 1, "fillToc called lazily")
    eq(bidi_depth, 1, "BiDi inverted on open")
    local s = OrbitToc.current(ui)
    truthy(s and UIManager:isWidgetShown(s))
    truthy(s.title:find("handmade", 1, true), "handmade badge preserved via getTitle")
    s:paintTo(newBB(), 0, 0)

    -- Verify active chapter (Ch 2, depth 2) ancestor Part I was auto-expanded, Part II stays collapsed.
    local jump_titles = {}
    for _, h in ipairs(s.hits) do
        if h.action and h.action.kind == "jump" then table.insert(jump_titles, h.action.entry.title) end
    end
    eq(#jump_titles, 4, "Part I + Ch 1 + Ch 2 + Part II visible; Ch 3 collapsed")

    -- Toggle Part II branch via its chevron pill.
    truthy(tapSheetHit(s, "toggle_branch", function(a) return a.raw_idx == 4 end))
    s:paintTo(newBB(), 0, 0)
    -- Expand/Collapse all toggles cleanly.
    truthy(tapSheetHit(s, "toggle_all"))
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "toggle_all"))
    s:paintTo(newBB(), 0, 0)

    -- Raw ui.toc.toc[i] remained untouched.
    for i, snap in ipairs(snapshots) do
        assertSnapshotEq(ui.toc.toc[i], snap, "raw toc entry " .. i)
    end

    -- Jump performs single location_stack push and preserves plugin.origin.
    truthy(tapSheetHit(s, "jump", function(a) return a.entry.page == 50 end))
    eq(bidi_depth, 0, "BiDi reset on close")
    eq(ui.current, 50)
    eq(#ui.link.location_stack, 1, "single location_stack push (no double push)")
    truthy(plugin.origin ~= nil and plugin.origin.page == 10, "OrbitOverlay origin recorded")

    -- No Stock… escape button on OrbitToc header.
    ui.toc:onShowToc()
    s = OrbitToc.current(ui); s:paintTo(newBB(), 0, 0)
    eq(tapSheetHit(s, "stock"), false, "no Stock button on OrbitToc header")
    OrbitToc.close(ui)

    -- Disable restores exact rawget slot.
    plugin:setSetting("toc_sheet", false); plugin:onSettingChanged("toc_sheet")
    eq(rawget(ui.toc, "onShowToc"), nil)
    eq(gsettings_writes, 0)
end)

test("Bookmarks: 5 shapes, exact dogear classification, sidecar fallback, note/rename/recolor/delete & pointer survival", function()
    reset()
    color_screen = true
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    local a_hl = { drawer = "lighten", color = "yellow", text = "Plain highlight",
                   page = "/body/p10", pos0 = "/body/p10", pos1 = "/body/p11",
                   chapter = "Chapter 1", datetime = "2026-12-20 08:00:00" }
    local a_note = { drawer = "lighten", color = "blue", text = "Noted highlight", note = "My margin note",
                     page = "/body/p20", pos0 = "/body/p20", pos1 = "/body/p21",
                     chapter = "Chapter 1", datetime = "2026-12-20 08:01:00" }
    local a_dg_plain = { drawer = nil, text = "in Chapter 1",
                         page = "/body/p10", pageno = 10, chapter = "Chapter 1",
                         datetime = "2026-12-20 08:02:00" }
    local a_dg_noted = { drawer = nil, text = "in Chapter 2", note = "Custom title",
                         page = "/body/p45", pageno = 45, chapter = "Chapter 2",
                         datetime = "2026-12-20 08:03:00" }
    local a_dg_web = { drawer = nil, chapter = nil, text = nil,
                       page = "/body/div[2]", pageno = 80,
                       datetime = "2026-12-20 08:04:00" }
    ui.annotation.annotations = { a_hl, a_note, a_dg_plain, a_dg_noted, a_dg_web }
    local exchanged_before = ui.doc_settings.data.bookorbit_exchanged_at

    -- Exact classification check: noted dogear is "bookmark", NOT "note".
    eq(OrbitBookmarks.classify(a_hl), "highlight")
    eq(OrbitBookmarks.classify(a_note), "note")
    eq(OrbitBookmarks.classify(a_dg_plain), "bookmark")
    eq(OrbitBookmarks.classify(a_dg_noted), "bookmark")
    eq(OrbitBookmarks.classify(a_dg_web), "bookmark")

    ui.bookmark:onShowBookmark()
    local s = OrbitBookmarks.current(ui)
    truthy(s and UIManager:isWidgetShown(s))
    s:paintTo(newBB(), 0, 0)
    -- Sidecar web dogear fallback did not mutate item.chapter or item.text.
    eq(a_dg_web.chapter, nil, "sidecar web dogear chapter stayed nil")
    eq(a_dg_web.text, nil, "sidecar web dogear text stayed nil")

    -- Shift annotations array externally while sheet is open; pointer-identity lookup must still hit right item.
    local injected = { drawer = "lighten", color = "green", text = "Async synced", page = "/body/p5", pos0 = "/body/p5", datetime = "2026-12-20 09:00:00" }
    table.insert(ui.annotation.annotations, 1, injected)

    -- Rename noted dogear: writes item.note <= 500B, preserves text/page/datetime/bookorbit_exchanged_at, closes IME before UIManager:close.
    local orig_close = UIManager.close
    local ime_checked = false
    UIManager.close = function(self, w)
        if w == last_input_dialog then
            assert(w._closed_ime == true, "InputDialog:onClose() must run before UIManager:close(dlg)")
            ime_checked = true
        end
        return orig_close(self, w)
    end
    truthy(tapSheetHit(s, "item_menu", function(a) return a.anno == a_dg_noted end))
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "edit_note"))
    local long_title = string.rep("é", 300) -- 600 bytes UTF-8
    last_input_dialog:setInputText(long_title)
    last_input_dialog:clickButton("Save")
    UIManager.close = orig_close
    truthy(ime_checked, "IME closed before UIManager:close")
    truthy(#a_dg_noted.note <= 500, "dogear note truncated <= 500 bytes")
    eq(#a_dg_noted.note % 2, 0, "UTF-8 boundary preserved")
    eq(a_dg_noted.text, "in Chapter 2", "dogear text untouched")
    eq(a_dg_noted.page, "/body/p45", "dogear page untouched")
    eq(a_dg_noted.datetime, "2026-12-20 08:03:00", "dogear datetime untouched")
    eq(ui.doc_settings.data.bookorbit_exchanged_at, exchanged_before, "exchange marker untouched")
    truthy(a_dg_noted.datetime_updated ~= nil, "datetime_updated stamped")

    -- Highlight note edit hits BookOrbitNoteStamp and emits type-flip delta counts.
    s:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(s, "item_menu", function(a) return a.anno == a_hl end))
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "edit_note"))
    last_input_dialog:setInputText("New highlight note")
    last_input_dialog:clickButton("Save")
    eq(count("notestamp"), 1, "BookOrbitNoteStamp hit")
    eq(a_hl.note, "New highlight note")
    local evs = events(ui, "AnnotationsModified")
    local last_ev = evs[#evs]
    eq(last_ev.args[1].nb_highlights_added, -1)
    eq(last_ev.args[1].nb_notes_added, 1)

    -- Recolor calls applyHighlightChanges.
    s:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(s, "item_menu", function(a) return a.anno == a_hl end))
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "swatch", function(a) return a.color == "green" end))
    eq(a_hl.color, "green")
    eq(count("apply_highlight_changes"), 1)
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "popover_back"))

    -- Plain dogear delete emits AnnotationsModified despite KOReader quirk & dirties dogear region.
    s:paintTo(newBB(), 0, 0)
    clearLog()
    local ev_before = #events(ui, "AnnotationsModified")
    truthy(tapSheetHit(s, "item_menu", function(a) return a.anno == a_dg_plain end))
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "delete"))
    eq(#events(ui, "AnnotationsModified"), ev_before + 1, "plain dogear delete emitted AnnotationsModified")
    truthy(count("dirty", function(e) return e[3] ~= nil and e[3].x == 980 end) >= 1, "dogear region dirtied")

    -- Tap card calls gotoBookmark(anno.page, anno.pos0).
    s:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(s, "jump", function(a) return a.anno == a_note end))
    local gb = last("goto_bookmark")
    eq(gb[1], "/body/p20"); eq(gb[2], "/body/p20")

    -- Filter/sort persist in orbitreader.lua, zero G_reader_settings writes.
    eq(gsettings_writes, 0)
    eq(textbox_stats.allocs, textbox_stats.frees, "all bookmark TextBoxWidget probes freed")
    eq(activeTextBoxCount(), 0)

    -- Disable restores exact rawget slot.
    plugin:setSetting("bookmarks_sheet", false); plugin:onSettingChanged("bookmarks_sheet")
    eq(rawget(ui.bookmark, "onShowBookmark"), nil)
end)

test("Search (CRE): direct searchText, 5000-hit O(1) pagination, PTF snippets, Aa toggle, stepper & teardown", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    local big = {}
    for i = 1, 5000 do
        big[i] = {
            start = "/body/p" .. ((i % 150) + 1),
            ["end"] = "/body/p" .. ((i % 150) + 1) .. ":e",
            prev_text = "before match",
            matched_word_prefix = "",
            matched_text = "needle",
            matched_word_suffix = "s",
            next_text = "after match",
        }
    end
    ui.document.findAllText = function(_, q, ci)
        if ci == false then return nil end -- simulate 0 hits when case-sensitive toggled on
        return big
    end

    -- Direct phrase searchText skips InputDialog & check_button_case.
    ui.search.check_button_case = nil
    ui.search:searchText("needle")
    eq(count("input_dialog_open"), 0, "skipped InputDialog")
    local s = OrbitSearch.currentSheet(ui)
    truthy(s and UIManager:isWidgetShown(s), "results sheet shown")
    eq(textbox_stats.allocs, s.plan.per_page, "O(1): only visible page rows allocated TextBoxWidgets")
    s:paintTo(newBB(), 0, 0)
    local pt_text = last("textbox_paint")[1]
    truthy(pt_text:find(TextBoxWidget.PTF_BOLD_START, 1, true), "PTF bold span present")
    truthy(not pt_text:find("<b", 1, true), "no literal HTML tags in TextBoxWidget")

    -- Page turn frees old visible rows.
    s:onPageNext()
    eq(activeTextBoxCount(), s.plan.per_page, "previous page TextBoxWidgets freed")
    s:paintTo(newBB(), 0, 0)

    -- Pick match -> closes sheet, runs single-arg onGotoXPointer BEFORE getTextFromXPointers.
    clearLog()
    truthy(tapSheetHit(s, "pick"))
    local stp = OrbitSearch.currentStepper(ui)
    truthy(stp and UIManager:isWidgetShown(stp), "floating match stepper shown")
    local go_idx, hl_idx
    for idx, e in ipairs(log) do
        if e.kind == "rolling_goto_xp" and not go_idx then
            eq(e[2], nil, "single-arg onGotoXPointer (no marker_xp flash)")
            go_idx = idx
        elseif e.kind == "get_text_xpointers" and not hl_idx then
            hl_idx = idx
        end
    end
    truthy(go_idx and hl_idx and go_idx < hl_idx, "onGotoXPointer called before getTextFromXPointers")

    -- Results pill closes stepper with restorePageView and reopens sheet.
    stp:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(stp, "results"))
    eq(count("restore_page_view"), 1)
    s = OrbitSearch.currentSheet(ui)
    truthy(s and UIManager:isWidgetShown(s))
    s:paintTo(newBB(), 0, 0)

    -- Aa pill flips case_insensitive, busts last_search_hash, updates to empty state cleanly when 0 hits.
    truthy(tapSheetHit(s, "toggle_case"))
    eq(ui.search.case_insensitive, false)
    eq(s.plan.total, 0, "empty state shown after 0-hit case toggle")
    s:paintTo(newBB(), 0, 0)
    -- Flip Aa back -> restores results in a fresh sheet.
    truthy(tapSheetHit(s, "toggle_case"))
    s = OrbitSearch.currentSheet(ui)
    eq(ui.search.case_insensitive, true)
    eq(s.plan.total, 5000)

    -- Opening OrbitOverlay closes active floating search stepper with restorePageView.
    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "pick"))
    truthy(OrbitSearch.currentStepper(ui) ~= nil)
    clearLog()
    plugin:toggleOverlay()
    eq(OrbitSearch.currentStepper(ui), nil, "stepper closed on overlay open")
    eq(count("restore_page_view"), 1)
    plugin:closeOverlay()

    eq(textbox_stats.allocs, textbox_stats.frees, "all search TextBoxWidgets freed")
    eq(activeTextBoxCount(), 0)
    eq(gsettings_writes, 0)
end)

test("Search (PDF): skim_mode, nativeToPageRectTransform, 0-indexed onGotoLink, 1-indexed temp, incremental stepper & disable", function()
    reset()
    local ui = makeUI({ paging = true })
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    ui.document.findAllText = function()
        return {
            { start = 15, boxes = { { x = 10, y = 20, w = 50, h = 12 } },
              prev_text = "foo", matched_text = "bar", next_text = "baz" },
            { start = 22, boxes = { { x = 30, y = 40, w = 60, h = 12 } },
              prev_text = "hi", matched_text = "bar", next_text = "bye" },
        }
    end
    ui.search:searchText("bar")
    local s = OrbitSearch.currentSheet(ui)
    s:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(s, "pick"))
    eq(count("enter_skim"), 1, "entered skim_mode for PDF hit")
    eq(count("native_to_page"), 1, "nativeToPageRectTransform called")
    local gl = last("goto_link")
    eq(gl[1].page, 14, "onGotoLink used 0-indexed page - 1")
    truthy(ui.view.highlight.temp[15] ~= nil, "view.highlight.temp used 1-indexed page")
    eq(ui.view.highlight.temp[15][1].x, 20, "transformed box stored")

    local stp = OrbitSearch.currentStepper(ui)
    stp:paintTo(newBB(), 0, 0)
    clearLog()
    stp:onTap(nil, { pos = { x = 500, y = 200 } }) -- outside tap closes stepper
    eq(count("restore_page_view"), 1)
    eq(count("exit_skim"), 1, "exited skim_mode on close")
    eq(ui.view.highlight.temp[15], nil, "temp highlight cleared")

    -- Incremental stepper stores rs.search_dialog, steps, and cleans up.
    ui.document.findText = function(_, _p, origin, dir)
        return { page = (origin == -1 and dir == 1) and 90 or 12, { x = 1, y = 2, w = 3, h = 4 } }
    end
    ui.search:onShowSearchDialog("bar", 0)
    truthy(ui.search.search_dialog ~= nil, "rs.search_dialog set")
    ui.search.search_dialog:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(ui.search.search_dialog, "from_end"))
    eq(ui.current, 90)
    ui.search.search_dialog:close()
    eq(ui.search.search_dialog, nil)

    -- Disable restores all 4 rawget slots on ui.search.
    plugin:setSetting("search_sheet", false); plugin:onSettingChanged("search_sheet")
    for _, name in ipairs({ "onShowFindAllResults", "gotoResultsItem", "onShowSearchDialog", "searchText" }) do
        eq(rawget(ui.search, name), nil, "restored " .. name)
    end
    eq(gsettings_writes, 0)
end)

test("Search (CRE): yielding Trapper:wrap defers searchText and Aa 0-hit refresh until coroutine resumes", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    local hits = {
        { start = "/body/p1", ["end"] = "/body/p1:e", prev_text = "a", matched_text = "needle", next_text = "b" },
        { start = "/body/p2", ["end"] = "/body/p2:e", prev_text = "c", matched_text = "needle", next_text = "d" },
    }
    ui.document.findAllText = function(_, _q, ci)
        if ci == false then return nil end
        return hits
    end

    Trapper.defer = true
    ui.search:searchText("needle")
    eq(OrbitSearch.currentSheet(ui), nil, "sheet not opened before coroutine resumes")
    Trapper.resumeAll()
    local s = OrbitSearch.currentSheet(ui)
    truthy(s and UIManager:isWidgetShown(s), "sheet opened after resume")
    eq(s.plan.total, 2)

    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "toggle_case"))
    eq(s.plan.total, 2, "Aa did not prematurely refresh on yield")
    Trapper.resumeAll()
    eq(s.plan.total, 0, "Aa 0-hit refresh ran inside resumed coroutine")

    s:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(s, "toggle_case"))
    eq(s.plan.total, 0, "second Aa did not prematurely refresh on yield")
    Trapper.resumeAll()
    s = OrbitSearch.currentSheet(ui)
    truthy(s and s.plan.total == 2, "results restored after resume")

    OrbitSearch.close(ui)
    Trapper.defer = false
    eq(activeTextBoxCount(), 0)
end)

-- ------------------------------------------------------------- Phase 5B
local OrbitFrontlight = require("orbit_frontlight")
local OrbitSysMenu = require("orbit_sysmenu")

local MENU_METHODS = { "onTapShowMenu", "onSwipeShowMenu", "onPressMenu", "onShowMenu", "onCloseReaderMenu", "onRebuildMenu" }

local function holdSheetHit(widget, kind, pred)
    for _, h in ipairs(widget.hits or {}) do
        if h.action and h.action.kind == kind and (not pred or pred(h.action)) and h.dimen then
            local pos = { x = h.dimen.x + math.floor(h.dimen.w / 2), y = h.dimen.y + math.floor(h.dimen.h / 2) }
            widget:onHold(nil, { pos = pos })
            return true
        end
    end
    return false
end

test("Menu hook: toggle permutations restore exact rawget slots, suppress ShowConfigMenu, do_not_show, rebuild & Overlay hold", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    -- sys_menu = true suppresses ShowConfigMenu on tap, swipe, and onPressMenu.
    ui.menu:onTapShowMenu()
    truthy(OrbitSysMenu.current(ui) ~= nil, "onTapShowMenu opened OrbitSysMenu")
    eq(count("stockshow"), 0); eq(Sheet.current(ui), nil)
    OrbitSysMenu.close(ui)

    -- Non-south swipe returns false without opening menu.
    eq(ui.menu:onSwipeShowMenu({ direction = "west" }), false)
    eq(OrbitSysMenu.current(ui), nil)
    truthy(ui.menu:onSwipeShowMenu({ direction = "south" }))
    truthy(OrbitSysMenu.current(ui) ~= nil)
    eq(count("stockshow"), 0)
    OrbitSysMenu.close(ui)

    ui.menu:onPressMenu()
    truthy(OrbitSysMenu.current(ui) ~= nil)
    eq(count("stockshow"), 0)

    -- onRebuildMenu closes and reopens OrbitSysMenu in System-only mode.
    local sm = OrbitSysMenu.current(ui)
    ui.menu:onRebuildMenu()
    sm = OrbitSysMenu.current(ui)
    truthy(sm ~= nil and sm.active_tab == 3, "reopened on System-only view after rebuild")
    eq(count("set_update_item_table"), 2, "rebuilt once after teardownMenu cleared tab_item_table")
    OrbitSysMenu.close(ui)

    -- onShowMenu(nil, true) (do_not_show) passes straight through to stock.
    clearLog()
    ui.menu:onShowMenu(nil, true)
    eq(count("showmenu"), 1)
    eq(OrbitSysMenu.current(ui), nil)
    ui.menu:onCloseReaderMenu()

    -- openStockMenu pairs stock ConfigDialog + TouchMenu cleanly.
    clearLog()
    plugin:openStockMenu()
    eq(count("stockshow"), 1)
    eq(count("showmenu"), 1)
    eq(plugin._menu_opening, false); eq(plugin._stock_menu_bypass, false)
    ui.menu:onCloseReaderMenu()

    -- Overlay hold on Menu pill no longer exposes a stock menu shortcut.
    local ov = openOverlay(ui, plugin)
    clearLog()
    ov:onOrbitHold(nil, { pos = hitCenter(ov, "menu") })
    eq(count("stockshow"), 0); eq(count("showmenu"), 0)
    ov:close()

    -- Toggle permutation 1: off sys_menu first, then config_sheet.
    plugin:setSetting("sys_menu", false); plugin:onSettingChanged("sys_menu")
    truthy(rawget(ui.menu, "onTapShowMenu") ~= nil, "menu hook retained for config_sheet")
    -- onPressMenu also pairs stock when sys_menu = false!
    clearLog()
    ui.menu:onPressMenu()
    eq(count("stockshow"), 1); eq(count("showmenu"), 1)
    ui.menu:onCloseReaderMenu()
    plugin:setSetting("config_sheet", false); plugin:onSettingChanged("config_sheet")
    eq(rawget(ui.config, "onShowConfigMenu"), nil)
    for _, m in ipairs(MENU_METHODS) do eq(rawget(ui.menu, m), nil, "restored " .. m) end

    -- Toggle permutation 2: on config_sheet + sys_menu, off config_sheet first, then sys_menu.
    plugin:setSetting("config_sheet", true); plugin:onSettingChanged("config_sheet")
    plugin:setSetting("sys_menu", true); plugin:onSettingChanged("sys_menu")
    plugin:setSetting("config_sheet", false); plugin:onSettingChanged("config_sheet")
    eq(rawget(ui.config, "onShowConfigMenu"), nil)
    truthy(rawget(ui.menu, "onTapShowMenu") ~= nil, "menu hook retained for sys_menu")
    plugin:setSetting("sys_menu", false); plugin:onSettingChanged("sys_menu")
    for _, m in ipairs(MENU_METHODS) do eq(rawget(ui.menu, m), nil, "restored2 " .. m) end
    eq(gsettings_writes, 0)
end)

test("SysMenu: Book/Device/System tabs, one-shot setUpdateItemTable & full touchmenu_shim matrix", function()
    reset()
    local ui = makeUI()
    local bo_calls = {}
    ui.bookorbit = {
        ui = ui,
        isLoggedIn = function() return true end,
        onBookOrbitSyncBook = function(_, opts)
            table.insert(bo_calls, opts)
            if opts.on_done then opts.on_done(nil) end
        end,
    }
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    ui.menu:onShowMenu()
    local sm = OrbitSysMenu.current(ui)
    truthy(sm and UIManager:isWidgetShown(sm))
    eq(count("set_update_item_table"), 1, "one-shot lazy init")
    sm:paintTo(newBB(), 0, 0)
    -- Re-open does not call setUpdateItemTable again while tab_item_table is populated.
    OrbitSysMenu.close(ui)
    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    eq(count("set_update_item_table"), 1, "never called while tab_item_table non-nil")
    sm:paintTo(newBB(), 0, 0)

    -- System-only SysMenu keeps header, full-width ← BookOrbit pill, tab_item_table categories,
    -- and bottom utility pills — NO tab switcher, NO Device tab, NO inline Frontlight card.
    eq(sm.active_tab, 3, "SysMenu opens directly on System view")
    local has_bo_dash, has_tab_hit, has_fl_hit = false, false, false
    for _, h in ipairs(sm.hits) do
        local a = h.action
        if a then
            if a.kind == "bo_dashboard" then has_bo_dash = true end
            if a.kind == "tab" then has_tab_hit = true end
            if a.kind == "fl_toggle" then has_fl_hit = true end
            truthy(a.kind ~= "header_search", "no duplicate header search icon")
        end
    end
    truthy(has_bo_dash, "← BookOrbit pill button kept in OrbitSysMenu")
    eq(has_tab_hit, false, "no segmented tab bar in System-only OrbitSysMenu")
    eq(has_fl_hit, false, "no inline Frontlight card in System-only OrbitSysMenu")

    -- Overlay Row 1 exposes compact Sync pill when BookOrbit is available.
    OrbitSysMenu.close(ui)
    local ov = openOverlay(ui, plugin)
    clearLog()
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "sync") })
    eq(#bo_calls, 1, "Overlay Sync dispatched onBookOrbitSyncBook")
    eq(bo_calls[1].quiet, true)
    truthy(count("notification", function(e) return e[1] == "Synced with BookOrbit" end) == 1)

    -- Center menu OrbitFrontlight card exposes Full E Ink Refresh & Screen Rotation.
    local fl = OrbitFrontlight.open(ui, plugin)
    truthy(fl ~= nil)
    fl:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(fl, "fl_refresh_screen"), "Full E Ink Refresh pill on OrbitFrontlight")
    eq(last("dirty")[1], "all")
    eq(last("dirty")[2], "full")

    -- System view: action tab `filemanager` omitted, `typeset` drills in, separator filtered.
    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    sm:paintTo(newBB(), 0, 0)
    local has_fm_tab = false
    for _, h in ipairs(sm.hits) do
        if h.action and h.action.kind == "sys_tab" and h.action.tab.id == "filemanager" then has_fm_tab = true end
    end
    eq(has_fm_tab, false, "empty filemanager action tab skipped")
    truthy(tapSheetHit(sm, "sys_tab", function(a) return a.tab.id == "typeset" end))
    sm:paintTo(newBB(), 0, 0)
    for _, h in ipairs(sm.hits) do
        if h.action and h.action.kind == "sys_tap" then
            truthy(h.action.item.text ~= "KOMenu:separator", "separator sentinel filtered")
        end
    end

    local function hitAnyPage(act_fn, kind, pred)
        for pg = 1, sm.plan.page_count do
            if sm.page ~= pg then sm.page = pg; sm:_refresh() end
            sm:paintTo(newBB(), 0, 0)
            if act_fn(sm, kind, pred) then return true end
        end
        return false
    end

    -- Check default stays open & auto-updates; keep_menu_open stays open.
    clearLog()
    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Check default" end))
    eq(count("chk_default"), 1); truthy(UIManager:isWidgetShown(sm))
    sm:paintTo(newBB(), 0, 0)

    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Check updates menu" end))
    eq(count("chk_updates_menu"), 1); truthy(UIManager:isWidgetShown(sm))
    sm:paintTo(newBB(), 0, 0)

    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Keep open action" end))
    eq(count("keep_open_cb"), 1); truthy(UIManager:isWidgetShown(sm))
    sm:paintTo(newBB(), 0, 0)

    -- Checkmark parent: tapping check badge triggers checkmark_callback WITHOUT entering submenu.
    clearLog()
    truthy(hitAnyPage(tapSheetHit, "sys_check", function(a) return a.item.text == "Checkmark parent" end))
    eq(count("checkmark_cb"), 1)
    eq(#sm.nav_stack, 1, "stayed on typeset list")
    sm:paintTo(newBB(), 0, 0)

    -- Hold keep open (default nil) passes 2nd `item` arg and stays open.
    clearLog()
    truthy(hitAnyPage(holdSheetHit, "sys_tap", function(a) return a.item.text == "Hold keep open" end))
    eq(last("hold_keep")[1], "Hold keep open")
    truthy(UIManager:isWidgetShown(sm))

    -- help_text_func(shim) calling updateItems() and returning nil stays silent.
    clearLog()
    truthy(hitAnyPage(holdSheetHit, "sys_tap", function(a) return a.item.text == "Footer-style help" end))
    eq(count("help_nil_ran"), 1); eq(count("info"), 0)

    -- Lazy sub_item_table_func drills down.
    sm:paintTo(newBB(), 0, 0)
    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Lazy submenu" end))
    eq(count("sub_item_table_func"), 1)
    eq(#sm.nav_stack, 2)
    sm:backToUpperMenu(false)
    eq(#sm.nav_stack, 1)
    sm:paintTo(newBB(), 0, 0)

    -- needs_refresh + refresh_func fires on Back from child submenu.
    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Refreshable list" end))
    sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Trigger refresh" end))
    sm:paintTo(newBB(), 0, 0)
    clearLog()
    sm:backToUpperMenu(false)
    eq(count("submenu_refreshed"), 1)
    sm:paintTo(newBB(), 0, 0)
    sm:backToUpperMenu(false)
    sm:paintTo(newBB(), 0, 0)

    -- 3rd-party plugin reassigns shim.item_table + checks shim.show_parent == shim.
    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "3rd-party plugin" end))
    sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Reassign table" end))
    sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Replaced item" end))
    eq(count("replaced_cb"), 1)
    sm:backToUpperMenu(false)
    sm:paintTo(newBB(), 0, 0)

    -- Hold close first (hold_keep_menu_open = false) closes BEFORE callback runs.
    truthy(hitAnyPage(holdSheetHit, "sys_tap", function(a) return a.item.text == "Hold close first" end))
    eq(last("hold_close_first")[2], false, "closed before hold_callback ran")

    -- Check closes menu & non-checkable auto-close.
    ui.menu:onShowMenu(); sm = OrbitSysMenu.current(ui)
    sm:switchMenuTab(3); sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tab", function(a) return a.tab.id == "typeset" end))
    sm:paintTo(newBB(), 0, 0)
    truthy(hitAnyPage(tapSheetHit, "sys_tap", function(a) return a.item.text == "Auto close action" end))
    eq(count("auto_close_cb"), 1)
    truthy(not UIManager:isWidgetShown(sm), "non-checkable closed after callback")
    eq(gsettings_writes, 0)
end)

test("Client mode: onHome intercepts before ReaderUI, clears suspendRepaints, honors escapes & ui.status hook", function()
    reset()
    local ui = makeUI()
    local bo_dash = 0
    ui.bookorbit = {
        ui = ui,
        openBookOrbit = function() bo_dash = bo_dash + 1 end,
    }
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    -- Suspended repaints from stacked widget Home unwind must be cleared!
    UIManager:setSuspendRepaints(true)
    ui:handleEvent(Event:new("Home"))
    eq(UIManager._repaints_suspended, false, "setSuspendRepaints(false) called")
    eq(bo_dash, 1, "routed Home to BookOrbit")
    eq(count("readerui_home"), 0, "ReaderUI:onHome not reached")

    -- End-of-book ui.status:openFileBrowser() routes to BookOrbit too.
    ui.status:openFileBrowser()
    eq(bo_dash, 2)
    eq(count("status_open_fm"), 0)

    -- bo.skip_return_home_once lets BookOrbit's own File browser escape pass through.
    ui.bookorbit.skip_return_home_once = true
    ui:handleEvent(Event:new("Home"))
    eq(count("readerui_home"), 1)
    ui.bookorbit.skip_return_home_once = nil

    -- OrbitReader's explicit KOReader File Browser escape sets BOTH flags.
    clearLog()
    plugin:openFileBrowserEscape()
    eq(ui.bookorbit.skip_return_home_once, true, "bo.skip_return_home_once set")
    eq(count("readerui_home"), 1, "reached ReaderUI:onHome")
    ui.bookorbit.skip_return_home_once = nil

    -- client_mode = false passes through and restores rawget(ui.status, 'openFileBrowser').
    plugin:setSetting("client_mode", false); plugin:onSettingChanged("client_mode")
    eq(rawget(ui.status, "openFileBrowser"), nil)
    clearLog()
    ui:handleEvent(Event:new("Home"))
    eq(count("readerui_home"), 1)
    ui.status:openFileBrowser()
    eq(count("status_open_fm"), 1)
    eq(gsettings_writes, 0)
end)

test("Frontlight: interactive sliders, top popover, long-press toggle, Onyx JNI drivers & hidden_api hint", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    truthy(OrbitFrontlight.isEnabled(ui))

    -- Long-press [☼] pill on OrbitOverlay toggles frontlight On/Off in place.
    local ov = openOverlay(ui, plugin)
    local was_on = powerd.is_fl_on
    ov:onOrbitHold(nil, { pos = hitCenter(ov, "light") })
    eq(powerd.is_fl_on, not was_on, "long-press Light pill toggled frontlight in place")
    ov:paintTo(newBB(), 0, 0)
    ov:onOrbitHold(nil, { pos = hitCenter(ov, "light") })
    eq(powerd.is_fl_on, was_on, "second long-press toggled back")

    -- Short tap [☼] pill closes Overlay and opens top-anchored OrbitFrontlight (no Stock pill!).
    ov:paintTo(newBB(), 0, 0)
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "light") })
    local card = OrbitFrontlight.current(ui)
    truthy(card and UIManager:isWidgetShown(card), "frontlight card shown")
    truthy(card.card_rect.y < 100, "frontlight popover anchored near top bezel")
    eq(count("lightdialog"), 0, "singleton Device.showLightDialog untouched")
    card:paintTo(newBB(), 0, 0)
    for _, h in ipairs(card.hits) do
        truthy(not (h.action and h.action.kind == "stock"), "no Stock pill on LightCard")
    end

    -- Off calls turnOffFrontlight() preserving fl_intensity.
    clearLog()
    local resume_before = powerd.resume_calls
    truthy(tapSheetHit(card, "fl_toggle"))
    eq(powerd.is_fl_on, false)
    eq(powerd.fl_intensity, 40, "fl_intensity preserved on turnOff")
    eq(count("fl_turn_off"), 1)
    truthy(powerd.resume_calls > resume_before, "updateResumeFrontlightState called")

    -- On re-reads isFrontlightOn() and restores previous nonzero brightness.
    card:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(card, "fl_toggle"))
    eq(powerd.is_fl_on, true)
    eq(powerd.fl_intensity, 40)

    -- Track tap maps 0%, 50%, 100% accurately.
    card:paintTo(newBB(), 0, 0)
    local b_track = card.tracks.brightness
    truthy(b_track and b_track.dimen, "brightness track registered")
    local tx, tw, ty = b_track.dimen.x, b_track.dimen.w, b_track.dimen.y + math.floor(b_track.dimen.h / 2)
    card:onTap(nil, { pos = { x = tx + math.floor(tw * 0.5), y = ty } })
    card:paintTo(newBB(), 0, 0)
    local st50 = OrbitFrontlight.getState(ui, plugin)
    truthy(math.abs(st50.brightness_pct - 50) <= 2, "50% track tap applied")

    card:onTap(nil, { pos = { x = tx + tw, y = ty } })
    card:paintTo(newBB(), 0, 0)
    eq(OrbitFrontlight.getState(ui, plugin).brightness_pct, 100, "100% track tap applied")

    card:onTap(nil, { pos = { x = tx, y = ty } })
    card:paintTo(newBB(), 0, 0)
    eq(OrbitFrontlight.getState(ui, plugin).brightness_pct, 0, "0% track tap turns off")
    eq(powerd.is_fl_on, false)

    -- Adjusting Brightness +5% while Off auto-turns light On!
    truthy(tapSheetHit(card, "fl_step", function(a) return a.target == "brightness" and a.delta == 5 end))
    eq(powerd.is_fl_on, true, "+5% auto-turned frontlight On")
    card:paintTo(newBB(), 0, 0)

    -- Long-press '+' jumps to 100%, long-press '-' jumps to 0%.
    local plus_hit, minus_hit
    for _, h in ipairs(card.hits) do
        if h.action and h.action.kind == "fl_step" and h.action.target == "brightness" then
            if h.action.delta > 0 then plus_hit = h else minus_hit = h end
        end
    end
    truthy(plus_hit and minus_hit, "stepper +/- hits found")
    card:onHold(nil, { pos = { x = plus_hit.dimen.x + 5, y = plus_hit.dimen.y + 5 } })
    eq(OrbitFrontlight.getState(ui, plugin).brightness_pct, 100, "hold + jumped to 100%")
    card:paintTo(newBB(), 0, 0)
    for _, h in ipairs(card.hits) do
        if h.action and h.action.kind == "fl_step" and h.action.target == "brightness" and h.action.delta < 0 then
            minus_hit = h
        end
    end
    card:onHold(nil, { pos = { x = minus_hit.dimen.x + 5, y = minus_hit.dimen.y + 5 } })
    eq(OrbitFrontlight.getState(ui, plugin).brightness_pct, 0, "hold - jumped to 0%")

    -- Warmth +5% step works smoothly across wide Android range (0..255).
    local w_before = OrbitFrontlight.getState(ui, plugin).warmth_pct
    truthy(OrbitFrontlight.stepWarmth(ui, plugin, 5))
    truthy(OrbitFrontlight.getState(ui, plugin).warmth_pct > w_before, "warmth +5% advanced")

    -- Test Onyx JNI driver routing ("onyx_sdk", "onyx_warmth", "off", reflection error hint).
    OrbitFrontlight.close(ui)
    local jni_state = { b = 128, w = 64, last_cls = nil }
    local fake_ctrl = {
        name = "onyx_sdk",
        min_brightness = 0, max_brightness = 255,
        min_warmth = 0, max_warmth = 255,
        hasWarmth = function() return true end,
        getBrightness = function() return jni_state.b end,
        setBrightness = function(_, v) jni_state.b = v end,
        getWarmth = function() return jni_state.w end,
        setWarmth = function(_, v) jni_state.w = v end,
    }
    OrbitFrontlight._jni_bridge = function(cls_key)
        jni_state.last_cls = cls_key
        fake_ctrl.name = cls_key
        return fake_ctrl
    end
    plugin:setSetting("frontlight_driver", "onyx_sdk")
    local ox_st = OrbitFrontlight.getState(ui, plugin)
    eq(jni_state.last_cls, "onyx_sdk")
    truthy(ox_st.available and ox_st.has_warmth)
    truthy(math.abs(ox_st.brightness_pct - 50) <= 1)
    OrbitFrontlight.setBrightnessPct(ui, plugin, 80)
    eq(jni_state.b, 204, "80% mapped to 204/255")
    OrbitFrontlight.turnOff(ui, plugin)
    eq(jni_state.b, 0, "turnOff wrote 0 to Onyx controller")
    OrbitFrontlight.turnOn(ui, plugin)
    eq(jni_state.b, 204, "turnOn restored cached 80% on Onyx controller")

    plugin:setSetting("frontlight_driver", "onyx_warmth")
    OrbitFrontlight.setWarmthPct(ui, plugin, 100)
    eq(jni_state.last_cls, "onyx_warmth")
    eq(jni_state.w, 255, "100% warmth mapped to 255")

    -- Reflection blocked by hidden_api_policy -> non-crashing hint surfaced!
    OrbitFrontlight._jni_bridge = function() return nil, "java.lang.NoSuchMethodException hidden API denied" end
    local hint_st = OrbitFrontlight.getState(ui, plugin)
    eq(hint_st.available, false)
    truthy(hint_st.hint and hint_st.hint:find("hidden_api_policy 1", 1, true) ~= nil, "hidden_api_policy hint surfaced")

    -- frontlight_driver = "off" hides [☼] on Overlay and inline card on SysMenu.
    plugin:setSetting("frontlight_driver", "off")
    eq(OrbitFrontlight.isAvailable(ui, plugin), false)
    local ov_off = openOverlay(ui, plugin)
    eq(pcall(hitCenter, ov_off, "light"), false, "[☼] pill hidden when frontlight_driver = off")
    truthy(hitCenter(ov_off, "display") ~= nil, "[↻] Display pill shown when frontlight_driver = off")
    ov_off:close()

    OrbitFrontlight._jni_bridge = nil
    plugin:setSetting("frontlight_driver", "auto")
    plugin:setSetting("frontlight_card", false); plugin:onSettingChanged("frontlight_card")
    eq(rawget(ui.devicelistener, "onShowFlDialog"), nil)
    eq(gsettings_writes, 0)
end)

test("Theme.statusCluster & RoundedBox bottom_only + OrbitOverlay status cluster", function()
    reset()
    local bb = newBB()
    -- RoundedBox bottom_only with and without border.
    for _, border in ipairs({ 0, 2 }) do
        local box = Theme.RoundedBox:new{
            width = 400, height = 120, radius = 20, bg = BB.COLOR_WHITE,
            border = border, border_col = BB.COLOR_BLACK, bottom_only = true, Theme.span(1),
        }
        eq(box:getSize().h, 120)
        box:paintTo(bb, 0, 0)
    end

    -- Exercise Wi-Fi on/off, charging true/false, 0%/50%/100%, monochrome & colour, 24h & 12h.
    for _, is_col in ipairs({ false, true }) do
        color_screen = is_col
        for _, cap in ipairs({ 0, 50, 100 }) do
            for _, w_on in ipairs({ true, false }) do
                battery_cap = cap
                wifi_on = w_on
                battery_charging = (cap == 50)
                G_reader_settings.data.twelve_hour_clock = (cap == 100)
                clearLog()
                local cl = Theme.statusCluster(nil, { palette = Theme.palette() })
                local s = cl:getSize()
                truthy(s.w > 0 and s.h > 0, "statusCluster size > 0")
                cl:paintTo(bb, 0, 0)
                local want_clock = (cap == 100) and "12:43 PM" or "12:43"
                local saw_pct, saw_clock = false, false
                for _, e in ipairs(log) do
                    if e.kind == "text" then
                        truthy(not tostring(e[1]):find("·", 1, true), "no middle dots in statusCluster: " .. tostring(e[1]))
                        if e[1] == tostring(cap) .. "%" then
                            eq(e[2], Theme.INK.g4, "battery % muted INK.g4")
                            eq(e[3], false, "battery % regular weight")
                            saw_pct = true
                        elseif e[1] == want_clock then
                            eq(e[2], Theme.INK.black, "clock primary ink")
                            eq(e[3], true, "clock bold")
                            saw_clock = true
                        end
                    end
                end
                truthy(saw_pct, "battery % painted")
                truthy(saw_clock, "clock painted")
            end
        end
    end

    -- OrbitOverlay uses Theme.statusCluster (no passive Wi-Fi glyph by default, no plain "Wi-Fi ·" text).
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    wifi_on = true
    clearLog()
    local cl_default = Theme.statusCluster(ui, { palette = Theme.palette() })
    cl_default:paintTo(newBB(), 0, 0)
    local cl_def_wifi, cl_def_pct, cl_def_clock = false, false, false
    for _, e in ipairs(log) do
        if e.kind == "icon" and tostring(e[1]):find("wifi", 1, true) then cl_def_wifi = true end
        if e.kind == "text" and e[1] == "82%" then cl_def_pct = true end
        if e.kind == "text" and e[1] == "12:43" then cl_def_clock = true end
    end
    eq(cl_def_wifi, false, "statusCluster omits passive Wi-Fi glyph by default")
    truthy(cl_def_pct, "statusCluster keeps battery % by default")
    truthy(cl_def_clock, "statusCluster keeps bold clock by default")

    clearLog()
    local cl_optin = Theme.statusCluster(ui, { palette = Theme.palette(), show_wifi = true })
    cl_optin:paintTo(newBB(), 0, 0)
    local cl_opt_wifi = false
    for _, e in ipairs(log) do
        if e.kind == "icon" and tostring(e[1]):find("wifi%.svg", 1, false) then cl_opt_wifi = true end
    end
    truthy(cl_opt_wifi, "statusCluster honors opts.show_wifi = true")

    clearLog()
    local ov = openOverlay(ui, plugin)
    local saw_pct, saw_clock, saw_scrubber_text = false, false, false
    local header_wifi_count = 0
    for _, e in ipairs(log) do
        if e.kind == "text" then
            if e[1] == "82%" then saw_pct = true end
            if e[1] == "12:43" then saw_clock = true end
            if tostring(e[1]):find("^p%. %d+ / %d+") then saw_scrubber_text = true end
        elseif e.kind == "icon" and tostring(e[1]):find("wifi%.svg", 1, false) then
            header_wifi_count = header_wifi_count + 1
        end
    end
    -- Only the quick-action Wi-Fi toggle pill icon renders (not a redundant header mini Wi-Fi glyph).
    eq(header_wifi_count, 1, "only quick-action Wi-Fi toggle icon painted on overlay")
    truthy(saw_pct, "82% painted on overlay")
    truthy(saw_clock, "12:43 painted on overlay")
    truthy(saw_scrubber_text, "HUD scrubber summary painted on overlay")
    truthy(ov.track ~= nil, "HUD scrubber track intact")
    ov:close()
    eq(activeCopiedBBCount(), 0)
end)

test("HUD: passive status bars suppressed while center HUD is open (hide_bars_on_hud + abrupt stack removal)", function()
    reset()
    local ReaderView = Widget:extend{}
    local orig_footer_paints = 0
    function ReaderView:paintTo(bb, x, y)
        if self.footer_visible then
            orig_footer_paints = orig_footer_paints + 1
            self.footer:paintTo(bb, x, y)
        end
    end

    local ui = makeUI()
    ui.doc_props = { authors = "Frank Herbert", display_title = "Dune" }
    local footer = makeFullFooter({
        all_at_once = true,
        progress_bar_position = "above",
        page_progress = true,
        battery = true,
        time = true,
    })
    footer.pageno = 87
    footer.pages = 749
    footer.percent_finished = 87 / 749
    local h0 = footer:getHeight()
    local view = ReaderView:new{
        footer = footer, footer_visible = true, dialog = ui,
        dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    }
    ui.view = view
    footer.view = view
    footer.ui = ui

    local plugin = newPlugin(ui)
    plugin:setSetting("footer_position", "both")
    plugin:setSetting("top_progress_bar", "book")
    plugin:setSetting("hide_bars_on_hud", true)
    plugin:onReaderReady()
    local top_h = Footer.getTopBarHeight(ui)
    truthy(top_h > 0, "top bar height > 0")

    -- Baseline: passive top & bottom bars paint when HUD is closed.
    local rects, rounded = {}, {}
    local bb = newBB()
    function bb:paintRect(x, y, w, h, c) table.insert(rects, { x = x, y = y, w = w, h = h, c = c }) end
    function bb:paintRoundedRect(x, y, w, h, c, r) table.insert(rounded, { x = x, y = y, w = w, h = h, c = c, r = r }) end
    orig_footer_paints = 0
    view:paintTo(bb, 0, 0)
    eq(orig_footer_paints, 1, "bottom footer painted when HUD closed")
    truthy(#rounded > 0, "top progress pill painted when HUD closed")

    -- Open center HUD: schedules both top and bottom dirty rects, suppresses both passive bars.
    clearLog()
    local ov = openOverlay(ui, plugin)
    truthy(Footer.isSuppressedByOverlay(ui), "suppressed while HUD is on stack")
    local saw_top_dirty, saw_bot_dirty = false, false
    for _, e in ipairs(log) do
        if e.kind == "dirty" and e[3] then
            if e[3].y == 0 and e[3].h >= top_h then saw_top_dirty = true end
            if e[3].y >= 1448 - h0 and e[3].h >= h0 then saw_bot_dirty = true end
        end
    end
    truthy(saw_top_dirty, "HUD open dirtied top bar strip")
    truthy(saw_bot_dirty, "HUD open dirtied bottom bar strip")
    eq(footer:getHeight(), h0, "footer.height invariant while HUD is open")
    truthy(ov.track ~= nil, "HUD keeps interactive scrubber")

    rects, rounded, orig_footer_paints = {}, {}, 0
    view:paintTo(bb, 0, 0)
    eq(orig_footer_paints, 0, "bottom footer suppressed during ReaderView:paintTo")
    eq(view.footer_visible, true, "view.footer_visible restored immediately after paintTo")
    eq(#rounded, 0, "top progress pill skipped while HUD open")
    local cleared_top, cleared_bot = false, false
    for _, r in ipairs(rects) do
        if r.c == BB.COLOR_WHITE and r.w == 1072 then
            if r.y == 0 and r.h >= top_h then cleared_top = true end
            if r.y == 1448 - h0 and r.h == h0 then cleared_bot = true end
        end
    end
    truthy(cleared_top, "opaque white clear strip painted over top bar")
    truthy(cleared_bot, "opaque white clear strip painted over bottom bar")

    -- Turning hide_bars_on_hud = false restores passive bars even while HUD stays open.
    plugin:setSetting("hide_bars_on_hud", false)
    plugin:onSettingChanged("hide_bars_on_hud")
    eq(Footer.isSuppressedByOverlay(ui), false, "hide_bars_on_hud = false disables suppression")
    rects, rounded, orig_footer_paints = {}, {}, 0
    view:paintTo(bb, 0, 0)
    eq(orig_footer_paints, 1, "bottom footer visible when hide_bars_on_hud = false")
    truthy(#rounded > 0, "top progress pill visible when hide_bars_on_hud = false")

    -- Re-enable and simulate abrupt _stack removal WITHOUT calling onCloseWidget.
    plugin:setSetting("hide_bars_on_hud", true)
    plugin:onSettingChanged("hide_bars_on_hud")
    truthy(Footer.isSuppressedByOverlay(ui), "suppressed again when hide_bars_on_hud = true")
    for i = #UIManager._stack, 1, -1 do
        if UIManager._stack[i] == ov then table.remove(UIManager._stack, i) end
    end
    eq(Footer.isSuppressedByOverlay(ui), false, "abrupt stack removal clears suppression immediately")
    rects, rounded, orig_footer_paints = {}, {}, 0
    view:paintTo(bb, 0, 0)
    eq(orig_footer_paints, 1, "bottom footer restored after abrupt stack removal")
    truthy(#rounded > 0, "top progress pill restored after abrupt stack removal")

    -- Normal open -> close dirties both top & bottom strips cleanly.
    plugin.overlay = nil
    ov = openOverlay(ui, plugin)
    truthy(Footer.isSuppressedByOverlay(ui), "re-opened HUD suppresses bars")
    clearLog()
    ov:close()
    eq(Footer.isSuppressedByOverlay(ui), false, "closing HUD removes suppression")
    saw_top_dirty, saw_bot_dirty = false, false
    for _, e in ipairs(log) do
        if e.kind == "dirty" and e[3] then
            if e[3].y == 0 and e[3].h >= top_h then saw_top_dirty = true end
            if e[3].y >= 1448 - h0 and e[3].h >= h0 then saw_bot_dirty = true end
        end
    end
    truthy(saw_top_dirty, "HUD close dirtied top bar strip")
    truthy(saw_bot_dirty, "HUD close dirtied bottom bar strip")
    eq(gsettings_writes, 0)
end)

test("OrbitList.Sheet: top-anchor & swipe symmetry vs bottom-anchor OrbitToc", function()
    reset()
    local ui = makeUI()
    local top_s = OrbitList.Sheet:new{
        ui = ui, title = "Top Sheet", anchor = "top", backdrop = true,
        mode = "uniform", row_h = 48,
        count_fn = function() return 3 end,
        build_row_fn = function(_s, i, _inner) return Theme.text("Item " .. i, { s = 14 }) end,
    }
    UIManager:show(top_s)
    eq(top_s.card_rect.x, 0)
    eq(top_s.card_rect.y, 0)
    eq(top_s.card_rect.w, 1072)
    eq(top_s.card.bottom_only, true)
    truthy(top_s.backdrop_bb ~= nil, "backdrop captured")
    eq(activeCopiedBBCount(), 1)
    top_s:paintTo(newBB(), 0, 0)
    -- South swipe inside top sheet does NOT close it; north swipe DOES close it.
    top_s:onSwipe(nil, { direction = "south", pos = { x = 300, y = 40 } })
    truthy(UIManager:isWidgetShown(top_s), "south ignored on top sheet")
    clearLog()
    top_s:onSwipe(nil, { direction = "north", pos = { x = 300, y = 40 } })
    truthy(not UIManager:isWidgetShown(top_s), "north closes top sheet")
    eq(activeCopiedBBCount(), 0, "backdrop freed on close")
    eq(last("dirty")[1], ui, "root dirtied on backdrop close")
    eq(last("dirty")[3], nil, "full-screen dirty region on backdrop close")

    -- Bottom-anchored OrbitToc still closes on south and ignores north.
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    ui.toc:onShowToc()
    local toc_s = OrbitToc.current(ui)
    truthy(toc_s and UIManager:isWidgetShown(toc_s))
    toc_s:paintTo(newBB(), 0, 0)
    toc_s:onSwipe(nil, { direction = "north", pos = { x = toc_s.card_rect.x + 20, y = toc_s.card_rect.y + 20 } })
    truthy(UIManager:isWidgetShown(toc_s), "north ignored on bottom sheet")
    toc_s:onSwipe(nil, { direction = "south", pos = { x = toc_s.card_rect.x + 20, y = toc_s.card_rect.y + 20 } })
    truthy(not UIManager:isWidgetShown(toc_s), "south closes bottom sheet")
    eq(activeTextBoxCount(), 0)
    eq(activeCopiedBBCount(), 0)
end)

test("OrbitSysMenu: top-hung geometry, scrim lifecycle, header search & BookOrbit handoff", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()
    ui.menu:onShowMenu()
    local sm = OrbitSysMenu.current(ui)
    truthy(sm and UIManager:isWidgetShown(sm))
    eq(sm.card_rect.x, 0)
    eq(sm.card_rect.y, 0)
    eq(sm.card_rect.w, 1072)
    eq(sm.card.bottom_only, true)
    truthy(sm.backdrop_bb ~= nil, "scrim captured on open")
    eq(bb_stats.copies, 1)
    eq(activeCopiedBBCount(), 1)

    -- Painting across Book / Device / System / submenu never re-captures backdrop_bb.
    clearLog()
    sm:paintTo(newBB(), 0, 0)
    truthy(count("bb_blitfrom") >= 1, "scrim blitted")
    sm:switchMenuTab(2); sm:paintTo(newBB(), 0, 0)
    sm:switchMenuTab(3); sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tab", function(a) return a.tab.id == "typeset" end))
    sm:paintTo(newBB(), 0, 0)
    eq(bb_stats.copies, 1, "scrim captured only once across tab switches")
    eq(activeCopiedBBCount(), 1)

    -- onSetDimensions frees old scrim and captures exactly 1 replacement.
    sm:onSetDimensions()
    eq(bb_stats.copies, 2)
    eq(bb_stats.copy_frees, 1)
    eq(activeCopiedBBCount(), 1)

    -- South does not close top-hung menu; north closes and frees scrim.
    sm:onSwipe(nil, { direction = "south", pos = { x = 300, y = 40 } })
    truthy(UIManager:isWidgetShown(sm), "south ignored")
    sm:onSwipe(nil, { direction = "north", pos = { x = 300, y = 40 } })
    truthy(not UIManager:isWidgetShown(sm), "north closes")
    eq(activeCopiedBBCount(), 0, "scrim freed on close")

    -- Header search button removed; ← BookOrbit pill present; closing dirties full screen with flashui.
    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    sm:paintTo(newBB(), 0, 0)
    local saw_bo = false
    for _, h in ipairs(sm.hits) do
        local k = h.action and h.action.kind
        truthy(k ~= "header_search", "removed duplicate header search")
        if k == "bo_dashboard" then saw_bo = true end
    end
    truthy(saw_bo, "← BookOrbit pill present on top-hung SysMenu")
    clearLog()
    sm:close()
    local d = last("dirty")
    truthy(d and d[1] == "all" and d[2] == "flashui", "closing top-hung menu triggers flashui full refresh")
    -- System-only view always renders expandable category rows & injects OrbitReader if absent.
    local saved_tabs = ui.menu.tab_item_table
    ui.menu.tab_item_table = { { id = "setting", { id = "screen_rotation", text = "Rotation", callback = function() end } } }
    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    sm:paintTo(newBB(), 0, 0)
    local has_tabs, has_or_injected = false, false
    for _, h in ipairs(sm.hits) do
        if h.action and h.action.kind == "tab" then has_tabs = true end
        if h.action and h.action.kind == "sys_tab" and h.action.tab.id == "setting" then
            for _, it in ipairs(h.action.tab) do
                if type(it) == "table" and it.text == "OrbitReader" then has_or_injected = true end
            end
        end
    end
    eq(has_tabs, false, "no segmented tab bar in System-only OrbitSysMenu")
    truthy(has_or_injected, "OrbitReader injected into Settings so Check for updates is always reachable")
    sm:close()
    ui.menu.tab_item_table = saved_tabs

    eq(activeTextBoxCount(), 0)
    eq(activeCopiedBBCount(), 0)
    eq(gsettings_writes, 0)
end)

test("OrbitSysMenu: non-modal z-order (SortWidget), duplicate-tap guard, keep_menu_open & proxy", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:onReaderReady()

    -- Verify OrbitSysMenu, OrbitList.Sheet, and OrbitFrontlight leave modal/always_on_top nil.
    ui.menu:onShowMenu()
    local sm = OrbitSysMenu.current(ui)
    eq(sm.modal, nil, "OrbitSysMenu must not set modal = true")
    eq(sm.always_on_top, nil, "OrbitSysMenu must not set always_on_top = true")

    local test_sheet = OrbitList.Sheet:new{
        ui = ui, title = "Non-modal", mode = "uniform", row_h = 48,
        count_fn = function() return 1 end,
        build_row_fn = function() return Theme.text("x", { s = 14 }) end,
    }
    eq(test_sheet.modal, nil, "OrbitList.Sheet must not set modal = true")
    eq(test_sheet.always_on_top, nil, "OrbitList.Sheet must not set always_on_top = true")
    test_sheet:freeCard()

    ui:handleEvent(Event:new("ShowFlDialog"))
    local fl = OrbitFrontlight.current(ui)
    truthy(fl ~= nil)
    eq(fl.modal, nil, "OrbitFrontlight must not set modal = true")
    eq(fl.always_on_top, nil, "OrbitFrontlight must not set always_on_top = true")
    OrbitFrontlight.close(ui)

    -- Test realistic SortWidget (non-modal), dynamic text_func updateItems, and action without keep_menu_open.
    local font_size = 14
    local sort_spawns = 0
    local skim_spawns = 0
    local last_sort = nil
    local last_skim = nil
    local custom_items = {
        {
            text = "Arrange items in status bar",
            keep_menu_open = true,
            callback = function(shim)
                sort_spawns = sort_spawns + 1
                last_sort = { name = "SortWidget", modal = nil }
                UIManager:show(last_sort)
                shim._last_proxy = shim
            end,
        },
        {
            text_func = function() return "Item font: default, " .. tostring(font_size) end,
            keep_menu_open = true,
            callback = function(shim)
                font_size = 18
                shim:updateItems()
            end,
        },
        {
            text = "Skim document",
            callback = function(shim)
                assert(not UIManager:isWidgetShown(shim), "menu must close BEFORE non-keep_menu_open action")
                skim_spawns = skim_spawns + 1
                last_skim = { name = "SkimWidget", modal = nil }
                UIManager:show(last_skim)
            end,
        },
    }

    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    sm:switchMenuTab(3)
    sm:pushSubmenu("Status bar", custom_items)
    sm:paintTo(newBB(), 0, 0)

    -- Enable deferred nextTick to simulate same-tick double taps.
    UIManager._defer_next_tick = true
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Arrange items in status bar" end))
    eq(sort_spawns, 1, "SortWidget spawned once on first tap")
    eq(UIManager:top(), last_sort, "non-modal SortWidget sits ABOVE OrbitSysMenu on _window_stack")
    truthy(UIManager:isWidgetShown(sm), "keep_menu_open keeps OrbitSysMenu open beneath SortWidget")

    -- Rapid/background taps while SortWidget is open AND same-tick lock active do NOT spawn duplicates.
    tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Arrange items in status bar" end)
    eq(sort_spawns, 1, "duplicate tap blocked by _dispatching_callback and _isTopWindow")
    UIManager:runNextTicks()
    tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Arrange items in status bar" end)
    eq(sort_spawns, 1, "background tap while SortWidget is topmost still blocked")

    -- Close SortWidget; OrbitSysMenu is top again and accepts taps.
    UIManager:close(last_sort)
    eq(UIManager:top(), sm)
    UIManager._defer_next_tick = false

    -- Dynamic text_func updated cleanly via proxy:updateItems().
    sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text_func ~= nil end))
    eq(font_size, 18)
    clearLog()
    sm:paintTo(newBB(), 0, 0)
    truthy(count("text", function(e) return e[1] == "Item font: default, 18" end) == 1,
        "updateItems refreshed dynamic text_func label")

    -- Proxy close_callback() works.
    sm:close_callback()
    eq(OrbitSysMenu.current(ui), nil, "close_callback closed menu")

    -- Action without keep_menu_open closes menu FIRST and leaves spawned widget on top.
    ui.menu:onShowMenu()
    sm = OrbitSysMenu.current(ui)
    sm:switchMenuTab(3)
    sm:pushSubmenu("Status bar", custom_items)
    sm:paintTo(newBB(), 0, 0)
    truthy(tapSheetHit(sm, "sys_tap", function(a) return a.item.text == "Skim document" end))
    eq(skim_spawns, 1)
    eq(OrbitSysMenu.current(ui), nil, "menu closed cleanly for non-keep_menu_open action")
    eq(UIManager:top(), last_skim, "spawned non-modal SkimWidget sits on top")
    UIManager:close(last_skim)
    eq(gsettings_writes, 0)
end)

-- --------------------------------------------------------------- OTA updater
local OrbitUpdater = require("orbit_updater")

-- Minimal lfs shim backed by POSIX filesystem for real on-disk temp-tree tests.
local function makeTestLfs()
    local function sq(p) return "'" .. tostring(p):gsub("'", "'\\''") .. "'" end
    local function modeOf(path)
        local p = io.popen("stat -c '%F' " .. sq(path) .. " 2>/dev/null")
        if not p then return nil end
        local line = p:read("*l")
        p:close()
        if not line then return nil end
        if line == "directory" then return "directory" end
        if line == "regular file" or line == "regular empty file" then return "file" end
        if line == "symbolic link" then return "link" end
        return line
    end
    return {
        attributes = function(path, what)
            local m = modeOf(path)
            if not m then return nil end
            if what == "mode" then return m end
            if what == "size" then
                local f = io.open(path, "rb")
                if not f then return 0 end
                local sz = f:seek("end") or 0
                f:close()
                return sz
            end
            return { mode = m }
        end,
        symlinkattributes = function(path, what)
            local m = modeOf(path)
            if not m then return nil end
            if what == "mode" then return m end
            return { mode = m }
        end,
        mkdir = function(path)
            return os.execute("mkdir " .. sq(path) .. " 2>/dev/null") == 0
        end,
        rmdir = function(path)
            return os.execute("rmdir " .. sq(path) .. " 2>/dev/null") == 0
        end,
        dir = function(path)
            local entries = {}
            local p = io.popen("ls -A1 " .. sq(path) .. " 2>/dev/null")
            if p then
                for line in p:lines() do table.insert(entries, line) end
                p:close()
            end
            local idx = 0
            return function()
                idx = idx + 1
                return entries[idx]
            end
        end,
    }
end

local function makeJsonStub()
    -- Minimal rapidjson stub for release JSON used by updater tests.
    return {
        null = {},
        decode = function(raw)
            local function strField(k)
                local v = raw:match('"' .. k .. '"%s*:%s*"(.-)"')
                return v and v:gsub("\\n", "\n"):gsub('\\"', '"') or nil
            end
            local assets = {}
            for block in raw:gmatch('%{[^%{%}]*"name"%s*:[^%{%}]*%}') do
                local n = block:match('"name"%s*:%s*"(.-)"')
                local u = block:match('"browser_download_url"%s*:%s*"(.-)"')
                if n and u then table.insert(assets, { name = n, browser_download_url = u }) end
            end
            if not raw:match("^%s*{") or not raw:match("}%s*$") then
                error("malformed json")
            end
            return {
                tag_name = strField("tag_name"),
                body = strField("body"),
                draft = raw:match('"draft"%s*:%s*true') ~= nil,
                prerelease = raw:match('"prerelease"%s*:%s*true') ~= nil,
                assets = assets,
            }
        end,
    }
end

local function writeTextFile(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

local function readTextFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

test("Updater: SemVer compareVersions handles v prefixes, multi-digit, and prereleases", function()
    eq(OrbitUpdater.compareVersions("1.1.1", "1.1.2"), -1)
    eq(OrbitUpdater.compareVersions("1.1.2", "1.2.0"), -1)
    eq(OrbitUpdater.compareVersions("1.10.0", "1.2.0"), 1)
    eq(OrbitUpdater.compareVersions("v1.2.0", "1.2.0"), 0)
    eq(OrbitUpdater.compareVersions("V2.0.0", "1.99.99"), 1)
    eq(OrbitUpdater.compareVersions("1.2.0-rc.1", "1.2.0"), -1)
    eq(OrbitUpdater.compareVersions("1.2.0", "1.2.0-rc.1"), 1)
    eq(OrbitUpdater.compareVersions("1.2.0-alpha.1", "1.2.0-beta.1"), -1)
    eq(OrbitUpdater.compareVersions("1.2.0-rc.2", "1.2.0-rc.10"), -1)
    eq(OrbitUpdater.compareVersions("not-a-ver", "1.2.0"), nil)
end)

test("Updater: 302 cross-host redirect drops Accept header, preserves User-Agent, and handles HTTP 403", function()
    reset()
    local seen = {}
    OrbitUpdater._http_get = function(url, headers)
        table.insert(seen, { url = url, accept = headers["Accept"], ua = headers["User-Agent"] })
        if url:find("github%.com/release%.zip") then
            return 302, "", { Location = "https://objects.githubusercontent.com/blob/orbitreader.koplugin.zip" }, "Found"
        end
        return 200, "ZIPBYTES", {}, "OK"
    end
    local code, body = OrbitUpdater.httpsGet(
        "https://github.com/release.zip",
        { ["Accept"] = "application/vnd.github+json", ["User-Agent"] = "orbitreader.koplugin/1.1.2" },
        5)
    eq(code, 200)
    eq(body, "ZIPBYTES")
    eq(#seen, 2, "followed 302 redirect")
    eq(seen[1].accept, "application/vnd.github+json")
    eq(seen[2].accept, nil, "dropped Accept header on cross-host redirect")
    eq(seen[2].ua, "orbitreader.koplugin/1.1.2", "preserved User-Agent on cross-host redirect")

    -- HTTP 403 rate limit surfaces InfoMessage cleanly without raising.
    OrbitUpdater._http_get = function() return 403, "rate limit", {}, "Forbidden" end
    clearLog()
    local res, err = OrbitUpdater.checkForUpdates({ interactive = true, local_ver = "1.1.2" })
    eq(res, nil)
    truthy(tostring(err):lower():find("rate limit", 1, true) ~= nil, "rate limit error reported")
    OrbitUpdater._http_get = nil
end)

test("Updater: SHA-256 mismatch aborts cleanly; valid digest extracts, swaps atomically, cleans up & asks restart; zip-slip rejected & rollback works", function()
    reset()
    local orig_rj = package.loaded["rapidjson"]
    package.loaded["rapidjson"] = makeJsonStub()
    local orig_ask = UIManager.askForRestart
    local restart_msg = nil
    UIManager.askForRestart = function(_self, msg) restart_msg = msg end

    local tmp_root = "/tmp/orbitreader_ota_test_" .. tostring(math.random(100000, 999999))
    local plugins_dir = tmp_root .. "/plugins"
    local live_dir = plugins_dir .. "/orbitreader.koplugin"
    os.execute("rm -rf '" .. tmp_root .. "' && mkdir -p '" .. live_dir .. "'")
    writeTextFile(live_dir .. "/_meta.lua", 'return { name = "orbitreader", version = "1.1.2" }\n')
    writeTextFile(live_dir .. "/main.lua", "-- old main\n")

    local lfs_stub = makeTestLfs()
    OrbitUpdater._lfs = lfs_stub
    OrbitUpdater._plugin_dir_override = live_dir

    local good_sha = string.rep("a", 64)
    local bad_sha = string.rep("b", 64)
    local release_json = string.format(
        '{"tag_name":"v1.2.0","draft":false,"prerelease":false,"body":"## Release\\nAdded OTA updater.","assets":[{"name":"orbitreader.koplugin.zip","browser_download_url":"https://github.com/Rosselman/orbitreader.koplugin/releases/download/v1.2.0/orbitreader.koplugin.zip"},{"name":"SHA256SUMS.txt","browser_download_url":"https://github.com/Rosselman/orbitreader.koplugin/releases/download/v1.2.0/SHA256SUMS.txt"}]}')

    local function installFakeArchiver(entries)
        OrbitUpdater._archiver_factory = function()
            return {
                Reader = {
                    new = function()
                        local arc = { err = nil }
                        function arc:open(_path) return true end
                        function arc:iterate()
                            local i = 0
                            return function()
                                i = i + 1
                                return entries[i]
                            end
                        end
                        function arc:extractToPath(ep, dest)
                            for _, e in ipairs(entries) do
                                if e.path == ep then
                                    writeTextFile(dest, e.content or "")
                                    return true
                                end
                            end
                            return false
                        end
                        function arc:close() end
                        return arc
                    end,
                },
            }
        end
    end

    -- 1. Bad SHA-256 aborts without modifying live install or leaving temp zip.
    OrbitUpdater._http_get = function(url)
        if url:find("releases/latest", 1, true) then return 200, release_json, {}, "OK" end
        if url:find("SHA256SUMS%.txt", 1, false) then return 200, good_sha .. "  orbitreader.koplugin.zip\n", {}, "OK" end
        return 200, "FAKEZIP", {}, "OK"
    end
    OrbitUpdater._sha256_fn = function() return bad_sha end
    installFakeArchiver({
        { path = "orbitreader.koplugin/_meta.lua", content = 'return { name = "orbitreader", version = "1.2.0" }\n' },
        { path = "orbitreader.koplugin/main.lua", content = "-- new main\n" },
    })

    local ok_bad, err_bad = OrbitUpdater.checkForUpdates({ interactive = true, auto_confirm = true })
    eq(ok_bad, nil)
    truthy(tostring(err_bad):lower():find("checksum mismatch", 1, true) ~= nil, "mismatch error")
    truthy(readTextFile(live_dir .. "/_meta.lua"):find("1.1.2", 1, true) ~= nil, "live _meta.lua untouched")
    eq(readTextFile(plugins_dir .. "/.orbitreader_update.zip"), nil, "temp zip deleted on mismatch")

    -- 2. Zip-slip entry (`../evil.lua`) rejected before touching live install.
    OrbitUpdater._sha256_fn = function() return good_sha end
    installFakeArchiver({
        { path = "../evil.lua", content = "pwn" },
        { path = "orbitreader.koplugin/_meta.lua", content = 'return { name = "orbitreader", version = "1.2.0" }\n' },
        { path = "orbitreader.koplugin/main.lua", content = "-- new main\n" },
    })
    local ok_slip, err_slip = OrbitUpdater.checkForUpdates({ interactive = true, auto_confirm = true })
    eq(ok_slip, nil)
    truthy(tostring(err_slip):lower():find("unsafe", 1, true) ~= nil, "zip-slip rejected")
    truthy(readTextFile(live_dir .. "/_meta.lua"):find("1.1.2", 1, true) ~= nil, "live untouched on zip-slip")
    eq(readTextFile(tmp_root .. "/evil.lua"), nil, "evil.lua never created")

    -- 3. Rollback restores orbitreader.koplugin.bak if staged rename fails.
    installFakeArchiver({
        { path = "orbitreader.koplugin/_meta.lua", content = 'return { name = "orbitreader", version = "1.2.0" }\n' },
        { path = "orbitreader.koplugin/main.lua", content = "-- new main\n" },
    })
    local rename_calls = 0
    OrbitUpdater._rename_fn = function(src, dst)
        rename_calls = rename_calls + 1
        if rename_calls == 2 then return nil, "simulated failure" end
        return os.rename(src, dst)
    end
    local ok_rb, err_rb = OrbitUpdater.checkForUpdates({ interactive = true, auto_confirm = true })
    eq(ok_rb, nil)
    truthy(tostring(err_rb):lower():find("rolled back", 1, true) ~= nil, "rollback reported")
    truthy(readTextFile(live_dir .. "/_meta.lua"):find("1.1.2", 1, true) ~= nil, "original restored by rollback")
    eq(lfs_stub.attributes(plugins_dir .. "/orbitreader.koplugin.bak", "mode"), nil, "backup moved back to live")

    -- 4. Valid digest installs cleanly, removes temp/bak/stage, and asks for restart.
    OrbitUpdater._rename_fn = nil
    restart_msg = nil
    local ok_good = OrbitUpdater.checkForUpdates({ interactive = true, auto_confirm = true })
    eq(ok_good, true, "update succeeded")
    truthy(readTextFile(live_dir .. "/_meta.lua"):find("1.2.0", 1, true) ~= nil, "updated _meta.lua on disk")
    truthy(readTextFile(live_dir .. "/main.lua"):find("new main", 1, true) ~= nil, "updated main.lua on disk")
    eq(lfs_stub.attributes(plugins_dir .. "/orbitreader.koplugin.bak", "mode"), nil, ".bak cleaned")
    eq(lfs_stub.attributes(plugins_dir .. "/.orbitreader_stage", "mode"), nil, "stage cleaned")
    eq(lfs_stub.attributes(plugins_dir .. "/.orbitreader_update.zip", "mode"), nil, "temp zip cleaned")
    truthy(restart_msg and restart_msg:find("1.2.0", 1, true) ~= nil, "askForRestart called with remote version")

    -- Clean up temp dir and globals.
    os.execute("rm -rf '" .. tmp_root .. "'")
    OrbitUpdater._http_get = nil
    OrbitUpdater._archiver_factory = nil
    OrbitUpdater._sha256_fn = nil
    OrbitUpdater._rename_fn = nil
    OrbitUpdater._plugin_dir_override = nil
    OrbitUpdater._lfs = nil
    UIManager.askForRestart = orig_ask
    package.loaded["rapidjson"] = orig_rj
end)

test("Updater: passive 24h auto_check_updates skips when offline or checked recently", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    local http_calls = 0
    OrbitUpdater._http_get = function()
        http_calls = http_calls + 1
        return 200, '{"tag_name":"v1.2.0","draft":false,"prerelease":false,"assets":[]}', {}, "OK"
    end
    local orig_rj = package.loaded["rapidjson"]
    package.loaded["rapidjson"] = makeJsonStub()
    local nm = package.loaded["ui/network/manager"]
    local online = false
    nm.isOnline = function() return online end

    -- Disabled by default.
    eq(OrbitUpdater.maybeAutoCheck(plugin), false)
    eq(http_calls, 0)

    -- Enabled, but offline -> 0 HTTP requests.
    plugin:setSetting("auto_check_updates", true)
    eq(OrbitUpdater.maybeAutoCheck(plugin), false)
    eq(http_calls, 0)

    -- Online, checked 1 hour ago -> 0 HTTP requests.
    online = true
    plugin:setSetting("last_update_check_ts", os.time() - 3600)
    eq(OrbitUpdater.maybeAutoCheck(plugin), false)
    eq(http_calls, 0)

    -- Online, checked >24h ago -> performs exactly 1 quiet check & updates timestamp.
    plugin:setSetting("last_update_check_ts", os.time() - 90000)
    eq(OrbitUpdater.maybeAutoCheck(plugin), true)
    eq(http_calls, 1)
    truthy((os.time() - plugin:getSetting("last_update_check_ts")) < 60, "timestamp refreshed")

    OrbitUpdater._http_get = nil
    package.loaded["rapidjson"] = orig_rj
    nm.isOnline = nil
end)

test("v1.3.1: ClassLoader.loadClass OnyxColor JNI, clamped slider thumb, no raw stack traces, SysMenu pill grid & flashui", function()
    reset()
    -- 1. Clamped slider thumb stays strictly inside [thumb_r, track_w - thumb_r] at 0% and 100%.
    local drawn_rounded = {}
    local bb_s = newBB()
    function bb_s:paintRoundedRect(x, y, w, h, c, r)
        table.insert(drawn_rounded, { x = x, y = y, w = w, h = h, c = c, r = r })
    end
    local tracks = {}
    local slider_w = Theme.sliderRow{
        w = 400, label = "Brightness", value_text = "0%", frac = 0,
        palette = Theme.palette(), hits = {}, tracks = tracks, kind = "brightness",
        on_minus = { kind = "m" }, on_plus = { kind = "p" }, on_track = { kind = "t" },
    }
    slider_w:getSize()
    local tw = tracks.brightness
    local r = tw.knob_outer_r
    truthy(r and r > 0, "sliderRow records knob_outer_r")
    -- Test 0%
    drawn_rounded = {}
    tw.opts.frac = 0
    tw:paintTo(bb_s, 100, 50)
    local halo0 = drawn_rounded[#drawn_rounded - 1]
    truthy(halo0.x >= 100, "0% thumb halo left edge >= track x")
    -- Test 100%
    drawn_rounded = {}
    tw.opts.frac = 1
    tw:paintTo(bb_s, 100, 50)
    local halo1 = drawn_rounded[#drawn_rounded - 1]
    truthy(halo1.x + halo1.w <= 100 + tw.width, "100% thumb halo right edge <= track right")
    -- Inverse tap mapping at outer thumb centers yields 0% and 100%.
    eq(OrbitFrontlight.pctFromTrackPos(tw, 100 + r), 0)
    eq(OrbitFrontlight.pctFromTrackPos(tw, 100 + tw.width - r), 100)

    -- 2. ClassLoader.loadClass JNI path with dot-separated OnyxColorController,
    --    NewGlobalRef, DeleteLocalRef, ExceptionCheck/Clear & dynamic (Activity, int) signature.
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end -- simulate GenericController lacking warmth

    local jni_log = { loaded = {}, global_refs = 0, local_dels = 0, ex_clears = 0, set_b = nil, set_w = nil }
    local pending_ex = false
    local function forbidVariadic() error("variadic JNI forbidden on arm64") end
    local fake_env = {
        ExceptionCheck = function() return pending_ex and 1 or 0 end,
        ExceptionClear = function() pending_ex = false; jni_log.ex_clears = jni_log.ex_clears + 1 end,
        DeleteLocalRef = function(_, ref) if ref then jni_log.local_dels = jni_log.local_dels + 1 end end,
        NewGlobalRef = function(_, ref) jni_log.global_refs = jni_log.global_refs + 1; return { global = true, ref = ref } end,
        DeleteGlobalRef = function() end,
        NewStringUTF = function(_, s) return { jstr = s } end,
        GetStringUTFChars = function(_, j) return j.jstr end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr) return #arr end,
        GetObjectArrayElement = function(_, arr, i) return arr[i + 1] end,
        GetObjectClass = function(_, obj) return { cls_of = obj } end,
        GetMethodID = function(_, cls, name, sig)
            if name == "getClassLoader" then return { m = "getClassLoader", sig = sig } end
            if name == "loadClass" then return { m = "loadClass", sig = sig } end
            if name == "getMethods" then return { m = "getMethods" } end
            if name == "getDeclaredMethods" then return { m = "getDeclaredMethods" } end
            if name == "getName" then return { m = "getName" } end
            if name == "getParameterTypes" then return { m = "getParameterTypes" } end
            if name == "<init>" and sig == "()V" then return { m = "init" } end
            if name == "hasWarmth" and sig == "()Z" then return { m = "hasWarmth" } end
            if name == "getMinBrightness" and sig == "()I" then return { m = "minB" } end
            if name == "getMaxBrightness" and sig == "()I" then return { m = "maxB" } end
            if name == "getMinWarmth" and sig == "()I" then return { m = "minW" } end
            if name == "getMaxWarmth" and sig == "()I" then return { m = "maxW" } end
            if name == "getBrightness" and sig == "(Landroid/app/Activity;)I" then return { m = "getB_act" } end
            if name == "setBrightness" and sig == "(Landroid/app/Activity;I)V" then return { m = "setB_act" } end
            if name == "getWarmth" and sig == "()I" then return { m = "getW" } end
            if name == "setWarmth" and sig == "(I)V" then return { m = "setW" } end
            -- Simulate a JNI NoSuchMethodException when probing non-matching signature.
            pending_ex = true
            return nil
        end,
        NewObject = function(_, cls) return { instance = cls } end,
        -- Forbid all variadic JNI calls (broken on arm64 LuaJIT).
        CallObjectMethod = forbidVariadic,
        CallBooleanMethod = forbidVariadic,
        CallIntMethod = forbidVariadic,
        CallVoidMethod = forbidVariadic,
        CallStaticObjectMethod = forbidVariadic,
        CallStaticBooleanMethod = forbidVariadic,
        CallStaticIntMethod = forbidVariadic,
        CallStaticVoidMethod = forbidVariadic,
        CallObjectMethodA = function(_, target, mid, jargs)
            local arg = jargs and jargs[0] and jargs[0].l or nil
            if mid.m == "getClassLoader" then
                return { loader = true }
            elseif mid.m == "loadClass" then
                table.insert(jni_log.loaded, arg.jstr)
                return { java_class = arg.jstr }
            elseif mid.m == "getMethods" then
                return {
                    { name = "getBrightness", params = { "Activity" } },
                    { name = "setBrightness", params = { "Activity", "int" } },
                    { name = "getWarmth", params = {} },
                    { name = "setWarmth", params = { "int" } },
                }
            elseif mid.m == "getDeclaredMethods" then
                return {}
            elseif mid.m == "getName" then
                return { jstr = target.name }
            elseif mid.m == "getParameterTypes" then
                return target.params
            end
            return nil
        end,
        CallBooleanMethodA = function(_, _, mid)
            if mid.m == "hasWarmth" then return 1 end
            return 0
        end,
        CallIntMethodA = function(_, _, mid)
            if mid.m == "minB" or mid.m == "minW" then return 0 end
            if mid.m == "maxB" or mid.m == "maxW" then return 255 end
            if mid.m == "getB_act" then return 128 end
            if mid.m == "getW" then return 64 end
            return 0
        end,
        CallVoidMethodA = function(_, _, mid, jargs)
            if mid.m == "setB_act" then jni_log.set_b = jargs[1].i end
            if mid.m == "setW" then jni_log.set_w = jargs[0].i end
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { activity = true } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = {
            context = function(_, _vm, fn)
                return fn({
                    env = { [0] = fake_env },
                    callObjectMethod = function(_, _obj, name)
                        if name == "getClassLoader" then return { loader = true } end
                        return nil
                    end,
                })
            end,
        },
    }

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = false }
    end
    local st = OrbitFrontlight.getState(ui, plugin)
    eq(jni_log.loaded[1], "android.onyx.hardware.DeviceController", "auto probes DeviceController for onyx_direct first")
    eq(jni_log.loaded[2], "org.koreader.launcher.device.lights.OnyxSdkLightsController", "auto falls through to OnyxSdkLightsController when DeviceController has no supported channels")
    truthy(jni_log.global_refs >= 2, "class and instance promoted to global refs")
    truthy(jni_log.local_dels >= 2, "temporary local refs deleted")
    eq(st.driver, "onyx_sdk", "auto mode unified onto onyx_sdk")
    truthy(st.available and st.has_warmth, "warmth unlocked via OnyxSdkLightsController")
    eq(OrbitFrontlight.setBrightnessPct(ui, plugin, 50), true)
    eq(jni_log.set_b, 128, "(Activity, int) signature called cleanly")
    eq(OrbitFrontlight.setWarmthPct(ui, plugin, 100), true)
    eq(jni_log.set_w, 255, "(int) signature called cleanly")

    -- Hidden-API policy blocked (-1) -> warmth_blocked + clean hint even if native C/JNI dc_unlocked is true!
    OrbitFrontlight._clearCache()
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = -1, dc_unlocked = true, can_write_settings = false }
    end
    local blocked_st = OrbitFrontlight.getState(ui, plugin)
    eq(blocked_st.warmth_blocked, true, "blocked hidden_api_policy flagged warmth_blocked despite native dc_unlocked")
    truthy(blocked_st.hint and blocked_st.hint:find("hidden_api_policy 1", 1, true) ~= nil, "clean hidden_api_policy hint surfaced")
    OrbitFrontlight._hidden_api_probe = nil

    -- 3. Zero raw Lua stack traces or `.lua:` paths appear in rendered Frontlight card.
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = function() return nil, "...orbit_frontlight.lua:249: attempt to call method 'findClass'" end
    plugin:setSetting("frontlight_driver", "onyx_color")
    clearLog()
    local fl_card = OrbitFrontlight.buildInlineCard(ui, plugin, 400, Theme.palette(), {}, {})
    if fl_card then fl_card:paintTo(newBB(), 0, 0) end
    for _, e in ipairs(log) do
        if e.kind == "text" then
            truthy(not tostring(e[1]):find("%.lua:", 1, false), "no raw Lua path in UI: " .. tostring(e[1]))
        end
    end

    -- Restore globals.
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod

    -- 4. OrbitSysMenu System-only view: BookOrbit pill + File Browser + Exit KOReader + NO tab bar,
    --    and OrbitOverlay -> Menu triggers flashui refresh.
    plugin:setSetting("frontlight_driver", "auto")
    plugin:onReaderReady()
    local ov = openOverlay(ui, plugin)
    clearLog()
    ov:onOrbitTap(nil, { pos = hitCenter(ov, "menu") })
    local saw_flash = false
    for _, e in ipairs(log) do
        if e.kind == "dirty" and e[1] == "all" and e[2] == "flashui" then saw_flash = true end
    end
    truthy(saw_flash, "Overlay -> Menu triggered flashui refresh")
    local sm = OrbitSysMenu.current(ui)
    truthy(sm ~= nil)
    clearLog()
    sm:paintTo(newBB(), 0, 0)
    local has_bo, has_fb, has_exit = false, false, false
    for _, h in ipairs(sm.hits) do
        local a = h.action
        if a then
            truthy(a.kind ~= "bo_thisbook" and a.kind ~= "bo_sync", "no This book / Sync in OrbitSysMenu")
            truthy(a.kind ~= "tab", "no tab bar in System-only OrbitSysMenu")
            if a.kind == "bo_dashboard" then has_bo = true end
            if a.kind == "curated" and a.label == "KOReader File Browser" then has_fb = true end
            if a.kind == "curated" and a.label == "Exit KOReader" then has_exit = true end
        end
    end
    truthy(has_bo and has_fb and has_exit, "BookOrbit + File Browser + Exit KOReader present")
    sm:close()

    -- 5. Pixel-level Theme.BatteryIcon test: contiguous solid mid-row fill at 0,1,15,48,50,75,100%.
    for _, pct in ipairs({ 0, 1, 15, 48, 50, 75, 100 }) do
        local grid = {}
        local pbb = newBB(64, 32)
        function pbb:paintRect(rx, ry, rw, rh, col)
            for py = ry, ry + rh - 1 do
                grid[py] = grid[py] or {}
                for px_ = rx, rx + rw - 1 do
                    grid[py][px_] = col
                end
            end
        end
        function pbb:paintRoundedRect() error("BatteryIcon must use pure scanlines, not paintRoundedRect") end
        local bi = Theme.BatteryIcon:new{ capacity = pct, charging = (pct == 48), fg = BB.COLOR_BLACK }
        bi:paintTo(pbb, 10, 10)
        local bw, bh, _nw, _nh, b, _r, ipad = bi:_dims()
        bw, bh = math.max(8, math.floor(bw + 0.5)), math.max(6, math.floor(bh + 0.5))
        b = math.max(1, math.floor(b + 0.5))
        ipad = math.max(1, math.floor(ipad + 0.5))
        local cav_w = math.max(1, bw - 2 * b)
        local fill_x = 10 + b + ipad
        local max_fw = math.max(1, cav_w - 2 * ipad)
        local fill_w = pct > 0 and math.max(1, math.floor(max_fw * pct / 100 + 0.5)) or 0
        local mid_y = 10 + math.floor(bh / 2)
        -- Every filled pixel on the mid-row must be contiguous solid black (no white halo/slit cutout).
        for px_ = fill_x, fill_x + fill_w - 1 do
            eq(grid[mid_y][px_], BB.COLOR_BLACK, "BatteryIcon solid fill at pct=" .. pct .. " x=" .. px_)
        end
        -- Every unfilled cavity pixel to the right of fill must be pure white (no stray track rail).
        for px_ = fill_x + fill_w, 10 + bw - b - 1 do
            eq(grid[mid_y][px_], BB.COLOR_WHITE, "BatteryIcon clean cavity at pct=" .. pct .. " x=" .. px_)
        end
    end

    -- Full source scan: zero user-facing "Stock" / "Stock…" button labels anywhere in orbitreader.koplugin/*.lua.
    local ls = io.popen("ls -1 orbitreader.koplugin/*.lua")
    if ls then
        for path in ls:lines() do
            local f = io.open(path, "rb")
            if f then
                local src = f:read("*a")
                f:close()
                truthy(not src:find('label%s*=%s*_%(?%s*"[Ss]tock'), "no Stock label in " .. path)
                truthy(not src:find('kind%s*=%s*"stock"'), "no stock action kind in " .. path)
                truthy(not src:find("on_stock%s*="), "no on_stock prop in " .. path)
            end
        end
        ls:close()
    end

    eq(gsettings_writes, 0)
end)

test("v1.3.4: arm64-safe Call*MethodA JNI, CTM mix round-trip, 0..32 scale, slider offset & diagnostics", function()
    reset()
    -- 1. Source scan: ZERO variadic Call*Method( calls in orbit_frontlight.lua.
    local f = assert(io.open("orbitreader.koplugin/orbit_frontlight.lua", "rb"))
    local fl_src = f:read("*a")
    f:close()
    for line in fl_src:gmatch("[^\r\n]+") do
        local stripped = line:gsub("%-%-.*$", "")
        truthy(not stripped:find("CallStaticVoidMethod%s*%("), "no variadic CallStaticVoidMethod: " .. line)
        truthy(not stripped:find("CallStaticIntMethod%s*%("), "no variadic CallStaticIntMethod: " .. line)
        truthy(not stripped:find("CallStaticBooleanMethod%s*%("), "no variadic CallStaticBooleanMethod: " .. line)
        truthy(not stripped:find("CallStaticObjectMethod%s*%("), "no variadic CallStaticObjectMethod: " .. line)
        truthy(not stripped:find("CallVoidMethod%s*%("), "no variadic CallVoidMethod: " .. line)
        truthy(not stripped:find("CallIntMethod%s*%("), "no variadic CallIntMethod: " .. line)
        truthy(not stripped:find("CallBooleanMethod%s*%("), "no variadic CallBooleanMethod: " .. line)
        truthy(not stripped:find("CallObjectMethod%s*%("), "no variadic CallObjectMethod: " .. line)
    end

    -- 2. CTM additive constant-power mixing math (Boox Control Center parity).
    local b, w = OrbitFrontlight.ctmMixToPct(32, 223, 255)
    eq(b, 100, "cold=32, warm=223, max=255 -> brightness 100%")
    eq(w, 87, "cold=32, warm=223, max=255 -> warmth 87%")
    local c_rt, w_rt = OrbitFrontlight.pctToCtmMix(100, 87, 255)
    eq(c_rt, 33, "100%/87% round-trip cold ~33")
    eq(w_rt, 222, "100%/87% round-trip warm ~222")
    eq(c_rt + w_rt, 255, "constant-power sum preserved at 255")

    local b0, w0 = OrbitFrontlight.ctmMixToPct(0, 0, 255)
    eq(b0, 0)
    eq(w0, 0)
    local b_max32, w_max32 = OrbitFrontlight.ctmMixToPct(32, 0, 32)
    eq(b_max32, 100, "discrete max=32, cur=32 -> 100%")
    eq(w_max32, 0, "discrete max=32, cold-only -> warmth 0%")

    -- 3. Strict Call*MethodA + jvalue[] test with DeviceController (0..32 discrete scale)
    --    and exact non-zero integer argument assertions (18, 16, 255).
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end

    local function forbidVariadic() error("variadic JNI forbidden on arm64") end
    local channels = { [4] = 0, [6] = 0, [7] = 32 } -- CTM: BR=7 (32/32), TEMP=6 (0/32), ALL=4
    local gate_on = true
    local gate_events = {}
    local sys_vals = { screen_brightness = 18, screen_cold_brightness = 32, screen_warm_brightness = 0,
        screen_ctm_brightness = 32, screen_ctm_temperature = 0 }
    local recorded_writes = {}
    local static_ints = {}
    local dc_methods = {
        { name = "checkCTM", params = {}, ret = "boolean", mods = 8 },
        { name = "getLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "setLightValue", params = { "int", "int" }, ret = "boolean", mods = 8 },
        { name = "getMaxLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "openFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "closeFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "isLightOn", params = { "Context", "int" }, ret = "boolean", mods = 8 },
    }
    local dc_fields = {
        { name = "LIGHT_TYPE_FL", val = 1 },
        { name = "LIGHT_TYPE_CTM_WARM", val = 2 },
        { name = "LIGHT_TYPE_CTM_COLD", val = 3 },
        { name = "LIGHT_TYPE_CTM_ALL", val = 4 },
        { name = "LIGHT_TYPE_CTM_TEMPERATURE", val = 6 },
        { name = "LIGHT_TYPE_CTM_BRIGHTNESS", val = 7 },
    }
    local fake_env = {
        ExceptionCheck = function() return 0 end,
        ExceptionClear = function() end,
        DeleteLocalRef = function() end,
        NewGlobalRef = function(_, ref) return { global = true, ref = ref } end,
        DeleteGlobalRef = function() end,
        NewStringUTF = function(_, s) return { jstr = s } end,
        GetStringUTFChars = function(_, j) return j.jstr end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr) return #arr end,
        GetObjectArrayElement = function(_, arr, i) return arr[i + 1] end,
        GetObjectClass = function(_, obj) return { cls_of = obj } end,
        GetMethodID = function(_, _cls, name) return { m = name } end,
        GetStaticMethodID = function(_, _cls, name) return { m = "static_" .. name } end,
        GetStaticFieldID = function(_, _cls, name) return { f = name } end,
        GetStaticIntField = function(_, _cls, fid)
            for _, fd in ipairs(dc_fields) do
                if fd.name == fid.f then return fd.val end
            end
            return 0
        end,
        FromReflectedMethod = function(_, m_obj) return { m = "ref_" .. m_obj.name } end,
        CallObjectMethod = forbidVariadic,
        CallBooleanMethod = forbidVariadic,
        CallIntMethod = forbidVariadic,
        CallVoidMethod = forbidVariadic,
        CallStaticObjectMethod = forbidVariadic,
        CallStaticBooleanMethod = forbidVariadic,
        CallStaticIntMethod = forbidVariadic,
        CallStaticVoidMethod = forbidVariadic,
        CallObjectMethodA = function(_, target, mid, jargs)
            if mid.m == "getClassLoader" then return { loader = true } end
            if mid.m == "loadClass" then return { java_class = jargs[0].l.jstr } end
            if mid.m == "getContentResolver" then return { cr = true } end
            if mid.m == "getMethods" then return dc_methods end
            if mid.m == "getDeclaredMethods" then return {} end
            if mid.m == "getDeclaredFields" then return dc_fields end
            if mid.m == "getName" then
                if type(target) == "string" then return { jstr = target } end
                return { jstr = target.name }
            end
            if mid.m == "getParameterTypes" then return target.params end
            if mid.m == "getReturnType" then return { name = target.ret } end
            return nil
        end,
        CallIntMethodA = function(_, target, mid)
            if mid.m == "getModifiers" then return target.mods or 0 end
            return 0
        end,
        CallStaticIntMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_getMaxLightValue" then
                local ch = jargs[0].i
                table.insert(static_ints, ch)
                if ch == 6 or ch == 7 then return 32 end
                return 0
            elseif mid.m == "ref_getLightValue" then
                local ch = jargs[0].i
                table.insert(static_ints, ch)
                return channels[ch] or 0
            elseif mid.m == "static_getInt" then
                local key = jargs[1].l.jstr
                return sys_vals[key] or jargs[2].i
            end
            return 0
        end,
        CallStaticBooleanMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_checkCTM" then
                return 1
            elseif mid.m == "ref_isLightOn" then
                return gate_on and 1 or 0
            elseif mid.m == "ref_openFrontLight" then
                gate_on = true
                table.insert(gate_events, { op = "open", ch = jargs[0].i })
                return 1
            elseif mid.m == "ref_closeFrontLight" then
                gate_on = false
                table.insert(gate_events, { op = "close", ch = jargs[0].i })
                return 1
            elseif mid.m == "ref_setLightValue" then
                local ch = jargs[0].i
                local val = jargs[1].i
                channels[ch] = val
                table.insert(recorded_writes, { ch = ch, val = val })
                return 1
            elseif mid.m == "static_canWrite" then
                return 1
            elseif mid.m == "static_putInt" then
                sys_vals[jargs[1].l.jstr] = jargs[2].i
                return 1
            end
            return 0
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { activity = true } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = {
            context = function(_, _vm, fn)
                return fn({ env = { [0] = fake_env } })
            end,
        },
    }

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = true }
    end
    local st = OrbitFrontlight.getState(ui, plugin)
    eq(st.driver, "onyx_direct", "auto selects onyx_direct using real DeviceController CTM 7/6")
    eq(st.brightness_pct, 100, "discrete 32/32 on CTM_BR (7) reads as 100% (not 13%)")
    eq(st.warmth_pct, 0, "CTM TEMP (6) = 0 reads as 0%")
    truthy(#static_ints >= 2, "CallStaticIntMethodA invoked with jvalue[].i")
    -- Setting brightness to 50% on discrete 0..32 scale writes 16 to CTM_BR (7).
    eq(OrbitFrontlight.setBrightnessPct(ui, plugin, 50), true)
    eq(channels[7], 16, "50% brightness on 0..32 scale wrote 16 to CTM_BR (7)")
    eq(channels[6], 0, "0% warmth stayed 0 on TEMP (6)")
    -- Sweep warmth 0 -> 50 -> 100 -> 0% independently without closing the panel!
    eq(OrbitFrontlight.setWarmthPct(ui, plugin, 50), true)
    eq(channels[6], 16, "50% warmth wrote 16 to TEMP (6)")
    eq(OrbitFrontlight.setWarmthPct(ui, plugin, 100), true)
    eq(channels[6], 32, "100% warmth wrote 32 to TEMP (6)")
    eq(OrbitFrontlight.getState(ui, plugin).warmth_pct, 100, "raw 32 reads 100% warmth (not 11%)")
    eq(OrbitFrontlight.setWarmthPct(ui, plugin, 0), true)
    eq(channels[6], 0, "0% warmth strictly wrote 0 to TEMP (6) returning to cold white")
    eq(gate_on, true, "setting warmth to 0 must NOT close frontlight panel")

    -- Verify Diagnostics InfoMessage opens cleanly with driver + policy + LIGHT_TYPE_* + methods.
    clearLog()
    local diag = OrbitFrontlight.showDiagnostics(ui, plugin)
    truthy(type(diag) == "string" and diag:find("onyx_direct", 1, true) ~= nil, "diagnostics names active driver")
    truthy(diag:find("hidden_api_policy", 1, true) ~= nil, "diagnostics reports hidden_api_policy")
    truthy(diag:find("screen_ctm_brightness", 1, true) ~= nil, "diagnostics reports Settings.System CTM keys")
    truthy(diag:find("LIGHT_TYPE_CTM_BRIGHTNESS", 1, true) ~= nil, "diagnostics reports LIGHT_TYPE_* fields")
    truthy(diag:find("methods:", 1, true) ~= nil, "diagnostics reports reflected DeviceController methods")

    -- Verify slider track coordinate mapping with non-zero screen offset (track.dimen.x = 140).
    local tracks = {}
    local sw = Theme.sliderRow{
        w = 400, label = "Brightness", value_text = "50%", frac = 0.5,
        palette = Theme.palette(), hits = {}, tracks = tracks, kind = "brightness",
        on_minus = { kind = "m" }, on_plus = { kind = "p" }, on_track = { kind = "t" },
    }
    sw:getSize()
    local tw = tracks.brightness
    local r = tw.knob_outer_r
    tw.dimen = { x = 140, y = 200, w = tw.width, h = tw.height }
    eq(OrbitFrontlight.pctFromTrackPos(tw, 140 + r), 0, "offset track left maps to 0%")
    eq(OrbitFrontlight.pctFromTrackPos(tw, 140 + tw.width / 2), 50, "offset track center maps to 50%")
    eq(OrbitFrontlight.pctFromTrackPos(tw, 140 + tw.width - r), 100, "offset track right maps to 100%")

    -- Cleanup globals.
    OrbitFrontlight._hidden_api_probe = nil
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod
    eq(gsettings_writes, 0)
end)

test("v1.3.5: Boox On->Off->On gate, 0% cold reset & no-duplicate OrbitReader in Settings", function()
    reset()
    -- 1. Boox DeviceController On -> Off -> On gate & 0..32 warmth/brightness independence.
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end

    local ch = { [6] = 0, [7] = 23 } -- ~72% brightness, 0% warmth
    local gate_on = true
    local gate_log = {}
    local dc_methods = {
        { name = "checkCTM", params = {}, ret = "boolean", mods = 8 },
        { name = "getLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "setLightValue", params = { "int", "int" }, ret = "boolean", mods = 8 },
        { name = "getMaxLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "openFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "closeFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "isLightOn", params = { "Context", "int" }, ret = "boolean", mods = 8 },
    }
    local fake_env = {
        ExceptionCheck = function() return 0 end,
        ExceptionClear = function() end,
        DeleteLocalRef = function() end,
        NewGlobalRef = function(_, ref) return { global = true, ref = ref } end,
        DeleteGlobalRef = function() end,
        NewStringUTF = function(_, s) return { jstr = s } end,
        GetStringUTFChars = function(_, j) return j.jstr end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr) return #arr end,
        GetObjectArrayElement = function(_, arr, i) return arr[i + 1] end,
        GetObjectClass = function(_, obj) return { cls_of = obj } end,
        GetMethodID = function(_, _cls, name) return { m = name } end,
        GetStaticMethodID = function(_, _cls, name) return { m = "static_" .. name } end,
        FromReflectedMethod = function(_, m_obj) return { m = "ref_" .. m_obj.name } end,
        CallObjectMethodA = function(_, target, mid, jargs)
            if mid.m == "getClassLoader" then return { loader = true } end
            if mid.m == "loadClass" then return { java_class = jargs[0].l.jstr } end
            if mid.m == "getMethods" then return dc_methods end
            if mid.m == "getDeclaredMethods" then return {} end
            if mid.m == "getName" then return { jstr = (type(target) == "string") and target or target.name } end
            if mid.m == "getParameterTypes" then return target.params end
            if mid.m == "getReturnType" then return { name = target.ret } end
            return nil
        end,
        CallIntMethodA = function(_, target, mid)
            if mid.m == "getModifiers" then return target.mods or 0 end
            return 0
        end,
        CallStaticIntMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_getMaxLightValue" then
                return (jargs[0].i == 6 or jargs[0].i == 7) and 32 or 0
            elseif mid.m == "ref_getLightValue" then
                return ch[jargs[0].i] or 0
            end
            return 0
        end,
        CallStaticBooleanMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_checkCTM" then return 1
            elseif mid.m == "ref_isLightOn" then return gate_on and 1 or 0
            elseif mid.m == "ref_openFrontLight" then
                gate_on = true; table.insert(gate_log, "open:" .. jargs[0].i); return 1
            elseif mid.m == "ref_closeFrontLight" then
                gate_on = false; table.insert(gate_log, "close:" .. jargs[0].i); return 1
            elseif mid.m == "ref_setLightValue" then
                ch[jargs[0].i] = jargs[1].i; return 1
            end
            return 0
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { activity = true } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = { context = function(_, _vm, fn) return fn({ env = { [0] = fake_env } }) end },
    }

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = true }
    end
    local st0 = OrbitFrontlight.getState(ui, plugin)
    eq(st0.is_on, true)
    eq(st0.brightness_pct, 72)
    -- Turn OFF -> closes master CTM switch (4) and caches 72%.
    eq(OrbitFrontlight.toggle(ui, plugin), true)
    eq(gate_on, false)
    eq(gate_log[1], "close:4", "turnOff closed LIGHT_TYPE_CTM_ALL (4)")
    eq(OrbitFrontlight.getState(ui, plugin).is_on, false)
    -- Turn ON -> opens master CTM switch (4) AND restores 72% (raw 23).
    eq(OrbitFrontlight.toggle(ui, plugin), true)
    eq(gate_on, true)
    truthy(gate_log[2] == "open:4", "turnOn opened LIGHT_TYPE_CTM_ALL (4)")
    eq(OrbitFrontlight.getState(ui, plugin).is_on, true)
    eq(OrbitFrontlight.getState(ui, plugin).brightness_pct, 72, "turnOn restored cached 72%")
    -- Moving brightness slider while OFF also opens gate.
    OrbitFrontlight.turnOff(ui, plugin)
    eq(gate_on, false)
    OrbitFrontlight.setBrightnessPct(ui, plugin, 75)
    eq(gate_on, true, "brightness > 0 while off opens gate")
    eq(ch[7], 24)

    OrbitFrontlight._hidden_api_probe = nil
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod

    -- 2. No-duplicate OrbitReader entry in OrbitSysMenu -> Settings when MenuSorter
    --    registers { text = "OrbitReader", sub_item_table = ... } WITHOUT .id = "orbitreader".
    local ui2 = makeUI()
    local plugin2 = newPlugin(ui2)
    ui2.menu.tab_item_table = {
        { id = "navi", { text = "Table of contents", callback = function() end } },
        {
            id = "setting",
            { text = "Display", sub_item_table = { { text = "Font" } } },
            { text = "OrbitReader", sub_item_table = { { text = "Frontlight driver" } } },
        },
    }
    local sm = OrbitSysMenu.open(ui2, plugin2)
    local settings_tab
    for _, h in ipairs(sm.hits) do
        if h.action and h.action.label == "Settings" then
            settings_tab = h.action.tab
        end
    end
    truthy(settings_tab ~= nil, "Settings tab found")
    local count = 0
    for _, item in ipairs(settings_tab) do
        if type(item) == "table" and item.text == "OrbitReader" then count = count + 1 end
    end
    eq(count, 1, "OrbitReader appears exactly ONCE in Settings (no duplicate)")
    sm:close()

    -- When tab_item_table has NO OrbitReader entry, fallback injects it exactly once.
    ui2.menu.tab_item_table = {
        { id = "setting", { text = "Display", sub_item_table = { { text = "Font" } } } },
    }
    local sm2 = OrbitSysMenu.open(ui2, plugin2)
    local settings_tab2
    for _, h in ipairs(sm2.hits) do
        if h.action and h.action.label == "Settings" then
            settings_tab2 = h.action.tab
        end
    end
    local count2 = 0
    for _, item in ipairs(settings_tab2) do
        if type(item) == "table" and item.text == "OrbitReader" then count2 = count2 + 1 end
    end
    eq(count2, 1, "Fallback injects OrbitReader once when absent")
    sm2:close()

    -- 3. Multi-resolution viewport bounds check (600x800, 1072x1448, 1264x1680 Tab Mini C)
    --    for OrbitToc (deep hierarchy + long titles + '22 pp  150' meta), OrbitBookmarks,
    --    OrbitSearch, OrbitSysMenu, OrbitOverlay, OrbitFrontlight, and OrbitConfigSheet.
    local orig_gw, orig_gh, orig_dpi = Device.screen.getWidth, Device.screen.getHeight, Device.screen.getDPI
    local function assertBounds(label, card, rect, sw, sh)
        local sz = card:getSize()
        truthy(sz.w <= sw, label .. " width <= sw (" .. sz.w .. " > " .. sw .. ")")
        truthy(sz.h <= sh, label .. " height <= sh (" .. sz.h .. " > " .. sh .. ")")
        if rect then
            truthy(rect.x >= 0, label .. " x >= 0 (" .. rect.x .. ")")
            truthy(rect.x + rect.w <= sw, label .. " x+w <= sw (" .. (rect.x + rect.w) .. " > " .. sw .. ")")
            truthy(rect.y >= 0, label .. " y >= 0 (" .. rect.y .. ")")
            truthy(rect.y + rect.h <= sh, label .. " y+h <= sh (" .. (rect.y + rect.h) .. " > " .. sh .. ")")
        end
    end
    for _, dim in ipairs({ { 600, 800, 167 }, { 1072, 1448, 300 }, { 1264, 1680, 300 } }) do
        local sw, sh, dpi = dim[1], dim[2], dim[3]
        Device.screen.getWidth = function() return sw end
        Device.screen.getHeight = function() return sh end
        Device.screen.getDPI = function() return dpi end
        Theme.setUserScale(1.05)

        local u = makeUI()
        local pl = newPlugin(u)
        u.toc.toc = {}
        for i = 1, 46 do
            table.insert(u.toc.toc, {
                title = "Chapter " .. i .. " Extremely Long Chapter Title Designed To Stress Overflow",
                depth = ((i - 1) % 4) + 1,
                page = i * 22,
            })
        end
        pl:onReaderReady()

        u.toc:onShowToc()
        local toc_s = OrbitToc.current(u)
        toc_s:paintTo(newBB(sw, sh), 0, 0)
        assertBounds("OrbitToc " .. sw .. "x" .. sh, toc_s.card, toc_s.card_rect, sw, sh)
        -- Every row hit rect must stay inside [0, sw].
        for _, h in ipairs(toc_s.hits) do
            if h.rect then
                truthy(h.rect.x >= 0 and h.rect.x + h.rect.w <= sw,
                    "OrbitToc hit overflow at " .. sw .. "x" .. sh .. ": x=" .. h.rect.x .. " w=" .. h.rect.w)
            end
        end
        toc_s:close()

        u.bookmark:onShowBookmark()
        local bm_s = OrbitBookmarks.current(u)
        if bm_s then
            bm_s:paintTo(newBB(sw, sh), 0, 0)
            assertBounds("OrbitBookmarks " .. sw .. "x" .. sh, bm_s.card, bm_s.card_rect, sw, sh)
            bm_s:close()
        end

        local sm_s = OrbitSysMenu.open(u, pl)
        if sm_s then
            sm_s:paintTo(newBB(sw, sh), 0, 0)
            assertBounds("OrbitSysMenu " .. sw .. "x" .. sh, sm_s.card, sm_s.card_rect, sw, sh)
            sm_s:close()
        end

        local fl_s = OrbitFrontlight.open(u, pl)
        if fl_s then
            fl_s:paintTo(newBB(sw, sh), 0, 0)
            assertBounds("OrbitFrontlight " .. sw .. "x" .. sh, fl_s.card, fl_s.card_rect, sw, sh)
            OrbitFrontlight.close(u)
        end
    end
    Device.screen.getWidth = orig_gw
    Device.screen.getHeight = orig_gh
    Device.screen.getDPI = orig_dpi
    Theme.setUserScale(1.05)

    eq(gsettings_writes, 0)
end)

test("v1.3.6: ART CheckJNI local-ref/static safety (220 methods), zero GetIntArrayRegion & Overlay fault isolation", function()
    reset()
    -- 1. Source scan: ZERO GetIntArrayRegion( calls in orbit_frontlight.lua.
    local f = assert(io.open("orbitreader.koplugin/orbit_frontlight.lua", "rb"))
    local fl_src = f:read("*a")
    f:close()
    for line in fl_src:gmatch("[^\r\n]+") do
        local stripped = line:gsub("%-%-.*$", "")
        truthy(not stripped:find("GetIntArrayRegion", 1, true), "no GetIntArrayRegion in code: " .. line)
        truthy(not stripped:find("getCTMBrightnessValues", 1, true), "no getCTMBrightnessValues probe: " .. line)
        truthy(not stripped:find("getFrontLightConfigValue", 1, true), "no getFrontLightConfigValue probe: " .. line)
        truthy(not stripped:find("java.lang.reflect.Array", 1, true), "no java.lang.reflect.Array: " .. line)
        truthy(not stripped:find("getFLBrightnessValues", 1, true), "no getFLBrightnessValues probe: " .. line)
        truthy(not stripped:find("getColdLightValues", 1, true), "no getColdLightValues probe: " .. line)
        truthy(not stripped:find("getWarmLightValues", 1, true), "no getWarmLightValues probe: " .. line)
    end

    -- 2. Strict ART CheckJNI simulator with 220 dummy methods on DeviceController.
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end

    local active_refs = {}
    local ref_count = 0
    local max_refs = 0
    local frame_stack = {}
    local next_ref_id = 1
    local pending_ex = false
    local function assertNoEx(op)
        if pending_ex then error("ART CheckJNI abort: " .. op .. " called with pending exception") end
    end
    local function newLocal(payload)
        local id = next_ref_id; next_ref_id = next_ref_id + 1
        local r = { _local = id, payload = payload }
        active_refs[id] = true
        ref_count = ref_count + 1
        if ref_count > max_refs then max_refs = ref_count end
        if ref_count > 256 then
            error("ART CheckJNI abort: local reference table overflow (" .. ref_count .. " > 256)")
        end
        if #frame_stack > 0 then
            table.insert(frame_stack[#frame_stack], id)
        end
        return r
    end
    local function delLocal(r)
        if r and r._local and active_refs[r._local] then
            active_refs[r._local] = nil
            ref_count = ref_count - 1
        end
    end

    local ch = { [6] = 0, [7] = 24 }
    local gate_on = true
    local dc_methods = {
        { name = "checkCTM", params = {}, ret = "boolean", mods = 8 },
        { name = "getLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "setLightValue", params = { "int", "int" }, ret = "boolean", mods = 8 },
        { name = "getMaxLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "openFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "closeFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "isLightOn", params = { "Context", "int" }, ret = "boolean", mods = 8 },
    }
    -- Add 220 dummy methods (mix of static & instance) to stress ART 512-entry LocalRef table.
    for i = 1, 220 do
        table.insert(dc_methods, {
            name = "dummyMethod" .. i,
            params = { "int", "java.lang.String" },
            ret = (i % 2 == 0) and "void" or "int",
            mods = (i % 3 == 0) and 8 or 0,
        })
    end

    local function assertDispatchMatch(target, mid, want_static)
        assertNoEx("CallMethodA")
        if target == nil then error("ART CheckJNI abort: NULL target in JNI call") end
        if mid == nil then error("ART CheckJNI abort: NULL jmethodID in JNI call") end
        if mid.is_static ~= nil and mid.is_static ~= want_static then
            error(string.format("ART CheckJNI abort: static/instance mismatch on %s (mid.is_static=%s, called_static=%s)",
                tostring(mid.m), tostring(mid.is_static), tostring(want_static)))
        end
    end
    local function forbidVariadic() error("variadic JNI forbidden on arm64") end
    local function forbidArrayRegion() error("GetIntArrayRegion forbidden on Onyx firmware") end

    local fake_env = {
        ExceptionCheck = function() return pending_ex and 1 or 0 end,
        ExceptionClear = function() pending_ex = false end,
        PushLocalFrame = function(_, _cap)
            assertNoEx("PushLocalFrame")
            table.insert(frame_stack, {})
            return 0
        end,
        PopLocalFrame = function(_, _ret)
            local top = table.remove(frame_stack)
            if top then
                for _, id in ipairs(top) do
                    if active_refs[id] then
                        active_refs[id] = nil
                        ref_count = ref_count - 1
                    end
                end
            end
            return nil
        end,
        DeleteLocalRef = function(_, r)
            if r == nil then error("DeleteLocalRef(nil)") end
            delLocal(r)
        end,
        NewGlobalRef = function(_, r)
            assertNoEx("NewGlobalRef")
            if r == nil then error("ART CheckJNI abort: NewGlobalRef(nil)") end
            return { _global = true, payload = r.payload }
        end,
        DeleteGlobalRef = function(_, r)
            if r == nil then error("DeleteGlobalRef(nil)") end
        end,
        NewStringUTF = function(_, s)
            assertNoEx("NewStringUTF")
            return newLocal({ jstr = s })
        end,
        GetStringUTFChars = function(_, j)
            assertNoEx("GetStringUTFChars")
            if j == nil then error("ART CheckJNI abort: GetStringUTFChars(nil)") end
            return j.payload.jstr
        end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr)
            assertNoEx("GetArrayLength")
            return #arr.payload
        end,
        GetObjectArrayElement = function(_, arr, i)
            assertNoEx("GetObjectArrayElement")
            return newLocal(arr.payload[i + 1])
        end,
        GetObjectClass = function(_, obj)
            assertNoEx("GetObjectClass")
            if obj == nil then error("ART CheckJNI abort: GetObjectClass(nil)") end
            return newLocal({ cls_of = obj.payload })
        end,
        GetMethodID = function(_, _cls, name)
            assertNoEx("GetMethodID")
            return { m = name, is_static = false }
        end,
        GetStaticMethodID = function(_, _cls, name)
            assertNoEx("GetStaticMethodID")
            return { m = "static_" .. name, is_static = true }
        end,
        FromReflectedMethod = function(_, m_obj)
            assertNoEx("FromReflectedMethod")
            if m_obj == nil then error("ART CheckJNI abort: FromReflectedMethod(nil)") end
            local p = m_obj.payload
            local is_st = (math.floor((p.mods or 0) / 8) % 2) == 1
            return { m = "ref_" .. p.name, is_static = is_st }
        end,
        GetIntArrayRegion = forbidArrayRegion,
        CallObjectMethod = forbidVariadic,
        CallBooleanMethod = forbidVariadic,
        CallIntMethod = forbidVariadic,
        CallVoidMethod = forbidVariadic,
        CallStaticObjectMethod = forbidVariadic,
        CallStaticBooleanMethod = forbidVariadic,
        CallStaticIntMethod = forbidVariadic,
        CallStaticVoidMethod = forbidVariadic,
        CallObjectMethodA = function(_, target, mid, jargs)
            assertDispatchMatch(target, mid, false)
            local p = target.payload
            if mid.m == "getClassLoader" then return newLocal({ loader = true }) end
            if mid.m == "loadClass" then return newLocal({ java_class = jargs[0].l.payload.jstr }) end
            if mid.m == "getMethods" then return newLocal(dc_methods) end
            if mid.m == "getDeclaredMethods" then return newLocal({}) end
            if mid.m == "getName" then
                return newLocal({ jstr = (type(p) == "string") and p or p.name })
            end
            if mid.m == "getParameterTypes" then return newLocal(p.params) end
            if mid.m == "getReturnType" then return newLocal({ name = p.ret }) end
            return nil
        end,
        CallIntMethodA = function(_, target, mid)
            assertDispatchMatch(target, mid, false)
            if mid.m == "getModifiers" then return target.payload.mods or 0 end
            return 0
        end,
        CallStaticIntMethodA = function(_, target, mid, jargs)
            assertDispatchMatch(target, mid, true)
            if mid.m == "ref_getMaxLightValue" then
                return (jargs[0].i == 6 or jargs[0].i == 7) and 32 or 0
            elseif mid.m == "ref_getLightValue" then
                return ch[jargs[0].i] or 0
            end
            return 0
        end,
        CallStaticBooleanMethodA = function(_, target, mid, jargs)
            assertDispatchMatch(target, mid, true)
            if mid.m == "ref_checkCTM" then return 1
            elseif mid.m == "ref_isLightOn" then return gate_on and 1 or 0
            elseif mid.m == "ref_openFrontLight" then gate_on = true; return 1
            elseif mid.m == "ref_closeFrontLight" then gate_on = false; return 1
            elseif mid.m == "ref_setLightValue" then ch[jargs[0].i] = jargs[1].i; return 1
            end
            return 0
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { payload = { activity = true } } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = { context = function(_, _vm, fn) return fn({ env = { [0] = fake_env } }) end },
    }

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = true }
    end
    local st = OrbitFrontlight.getState(ui, plugin)
    eq(st.driver, "onyx_direct")
    eq(st.brightness_pct, 75)
    truthy(max_refs < 64, "LocalRef count stayed well below 256 limit (max=" .. max_refs .. ")")
    eq(ref_count, 0, "Zero leaked local refs after reflection")
    eq(#frame_stack, 0, "All PushLocalFrame calls balanced with PopLocalFrame")

    OrbitFrontlight._hidden_api_probe = nil
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod

    -- 3. OrbitOverlay fault isolation: throwing OrbitFrontlight.getState never crashes center menu.
    local orig_gs = OrbitFrontlight.getState
    OrbitFrontlight.getState = function() error("simulated frontlight crash") end
    local ui_ov = makeUI()
    local pl_ov = newPlugin(ui_ov)
    pl_ov:onReaderReady()
    local ov = openOverlay(ui_ov, pl_ov)
    truthy(ov ~= nil, "OrbitOverlay opened cleanly even when OrbitFrontlight.getState throws")
    ov:paintTo(newBB(), 0, 0)
    ov:close()
    OrbitFrontlight.getState = orig_gs

    -- 4. Verify Theme.text(str, { max_w = 0 }) returns safe empty widget without crashing TextWidget.
    local empty_w = Theme.text("Should not crash", { max_w = 0 })
    eq(empty_w:getSize().w, 0)
    local pill_tight = Theme.pill{ label = "Very Long Label", w = 24, h = 24, pad_x = 12 }
    truthy(pill_tight:getSize().w == 24)

    eq(gsettings_writes, 0)
end)

test("v1.3.8: zero array reflection / UIManager:getTime(), full OrbitOverlay+LightCard paintTo, ±1 stepping & Pan/Swipe", function()
    reset()
    -- 1. Full source scan across orbitreader.koplugin/*.lua: ZERO UIManager:getTime() calls.
    local ls = io.popen("ls -1 orbitreader.koplugin/*.lua")
    if ls then
        for path in ls:lines() do
            local sf = io.open(path, "rb")
            if sf then
                local src = sf:read("*a")
                sf:close()
                for line in src:gmatch("[^\r\n]+") do
                    local code = line:gsub("%-%-.*$", "")
                    truthy(not code:find("UIManager:getTime", 1, true), "no UIManager:getTime in " .. path)
                    truthy(not code:find("UIManager%.getTime", 1, true), "no UIManager.getTime in " .. path)
                end
            end
        end
        ls:close()
    end

    -- 2. Strict CheckJNI scalar-only Onyx DeviceController (forbids getCTMBrightnessValues & java.lang.reflect.Array).
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end

    local ch = { [6] = 0, [7] = 32 }
    local gate_on = true
    local dc_methods = {
        { name = "checkCTM", params = {}, ret = "boolean", mods = 8 },
        { name = "getLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "setLightValue", params = { "int", "int" }, ret = "boolean", mods = 8 },
        { name = "getMaxLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "openFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "closeFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "isLightOn", params = { "Context", "int" }, ret = "boolean", mods = 8 },
    }
    local fake_env = {
        ExceptionCheck = function() return 0 end,
        ExceptionClear = function() end,
        PushLocalFrame = function() return 0 end,
        PopLocalFrame = function() return nil end,
        DeleteLocalRef = function() end,
        NewGlobalRef = function(_, r) return { _global = true, payload = r.payload } end,
        DeleteGlobalRef = function() end,
        NewStringUTF = function(_, s) return { payload = { jstr = s } } end,
        GetStringUTFChars = function(_, j) return j.payload.jstr end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr) return #arr.payload end,
        GetObjectArrayElement = function(_, arr, i) return { payload = arr.payload[i + 1] } end,
        GetObjectClass = function(_, obj) return { payload = { cls_of = obj.payload } } end,
        GetMethodID = function(_, _cls, name)
            if name == "getCTMBrightnessValues" or name == "getFrontLightConfigValue" then
                error("forbidden JNI method: " .. name)
            end
            return { m = name, is_static = false }
        end,
        GetStaticMethodID = function(_, _cls, name)
            if name == "getCTMBrightnessValues" or name == "getFrontLightConfigValue" then
                error("forbidden static JNI method: " .. name)
            end
            return { m = "static_" .. name, is_static = true }
        end,
        FromReflectedMethod = function(_, m_obj)
            local p = m_obj.payload
            local is_st = (math.floor((p.mods or 0) / 8) % 2) == 1
            return { m = "ref_" .. p.name, is_static = is_st }
        end,
        GetIntArrayRegion = function() error("GetIntArrayRegion forbidden!") end,
        CallObjectMethodA = function(_, target, mid, jargs)
            local p = target.payload
            if mid.m == "getClassLoader" then return { payload = { loader = true } } end
            if mid.m == "loadClass" then
                local cname = jargs[0].l.payload.jstr
                if cname == "java.lang.reflect.Array" or cname == "java/lang/reflect/Array" then
                    error("java.lang.reflect.Array forbidden!")
                end
                return { payload = { java_class = cname } }
            end
            if mid.m == "getMethods" then return { payload = dc_methods } end
            if mid.m == "getDeclaredMethods" then return { payload = {} } end
            if mid.m == "getName" then return { payload = { jstr = (type(p) == "string") and p or p.name } } end
            if mid.m == "getParameterTypes" then return { payload = p.params } end
            if mid.m == "getReturnType" then return { payload = { name = p.ret } } end
            return nil
        end,
        CallIntMethodA = function(_, target, mid)
            if mid.m == "getModifiers" then return target.payload.mods or 0 end
            return 0
        end,
        CallStaticIntMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_getMaxLightValue" then
                return (jargs[0].i == 6 or jargs[0].i == 7) and 32 or 0
            elseif mid.m == "ref_getLightValue" then
                return ch[jargs[0].i] or 0
            end
            return 0
        end,
        CallStaticBooleanMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_checkCTM" then return 1
            elseif mid.m == "ref_isLightOn" then return gate_on and 1 or 0
            elseif mid.m == "ref_openFrontLight" then gate_on = true; return 1
            elseif mid.m == "ref_closeFrontLight" then gate_on = false; return 1
            elseif mid.m == "ref_setLightValue" then ch[jargs[0].i] = jargs[1].i; return 1
            end
            return 0
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { payload = { activity = true } } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = { context = function(_, _vm, fn) return fn({ env = { [0] = fake_env } }) end },
    }

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = false }
    end
    plugin:onReaderReady()

    -- Full OrbitOverlay construction + paintTo under scalar-only Onyx JNI.
    local ov = openOverlay(ui, plugin)
    truthy(ov ~= nil, "OrbitOverlay opened cleanly")
    ov:paintTo(newBB(), 0, 0)
    ov:close()

    -- Linear discrete 0..32 exact +-1 stepping (32 -> 31 -> 30 -> 29).
    local st0 = OrbitFrontlight.getState(ui, plugin)
    eq(st0.b_step, 32)
    eq(st0.b_steps, 32)
    eq(st0.brightness_pct, 100)
    local ok1, n1 = OrbitFrontlight.stepBrightness(ui, plugin, -1)
    eq(ok1, true); eq(n1, 31); eq(ch[7], 31)
    local ok2, n2 = OrbitFrontlight.stepBrightness(ui, plugin, -1)
    eq(ok2, true); eq(n2, 30); eq(ch[7], 30)
    local ok3, n3 = OrbitFrontlight.stepBrightness(ui, plugin, -1)
    eq(ok3, true); eq(n3, 29); eq(ch[7], 29)

    -- LightCard full paintTo + one-shot rebuild override + hitbox + Pan/PanRelease + Swipe gestures.
    local card = OrbitFrontlight.open(ui, plugin)
    truthy(card ~= nil)
    card:paintTo(newBB(), 0, 0)
    local b_track = card.tracks.brightness
    truthy(b_track ~= nil)
    truthy(b_track.dimen.h >= b_track.btn_h, "track hitbox height >= button height")

    -- One-shot rebuild override renders target step immediately without mutating hardware.
    clearLog()
    card:rebuild({ b_step = 16, is_on = true })
    card:paintTo(newBB(), 0, 0)
    local saw_50 = false
    for _, e in ipairs(log) do
        if e.kind == "text" and e[1] == "50%" then saw_50 = true end
    end
    truthy(saw_50, "rebuild({ b_step = 16 }) rendered 50% immediately")

    local tx, ty, tw = b_track.dimen.x, b_track.dimen.y, b_track.dimen.w
    local r = b_track.knob_outer_r
    card:onPan(nil, { pos = { x = tx + r + 10, y = ty + 10 }, start_pos = { x = tx + r + 10, y = ty + 10 } })
    card:onPan(nil, { pos = { x = tx + tw - r, y = ty + 10 } })
    card:onPanRelease(nil, { pos = { x = tx + tw - r, y = ty + 10 } })
    eq(ch[7], 32, "Pan/PanRelease committed right end (step 32)")

    card:paintTo(newBB(), 0, 0)
    b_track = card.tracks.brightness
    tx, ty, tw = b_track.dimen.x, b_track.dimen.y, b_track.dimen.w
    r = b_track.knob_outer_r
    OrbitFrontlight.setBrightnessStep(ui, plugin, 0)
    local handled = card:onSwipe(nil, {
        pos = { x = tx + r, y = ty + 10 },
        direction = "east",
        distance = tw - 2 * r,
    })
    eq(handled, true, "Swipe consumed on track")
    eq(ch[7], 32, "Fast east Swipe committed end X (step 32, not start 0)")
    truthy(OrbitFrontlight.current(ui) ~= nil, "Card stayed open after slider Swipe")
    card:close()

    OrbitFrontlight._hidden_api_probe = nil
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod
    eq(gsettings_writes, 0)
end)

test("v1.3.9: Boox 32(100%)->Off->On CTM reload override, warmth preservation & 80ms async restore/cancel", function()
    reset()
    OrbitFrontlight._clearCache()
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = function() return true end
    local orig_is_android = Device.isAndroid
    local orig_has_nat = Device.hasNaturalLight
    local orig_android_mod = package.loaded["android"]
    Device.isAndroid = function() return true end
    Device.hasNaturalLight = function() return false end

    local ch = { [6] = 14, [7] = 20 } -- start at raw 20 (63%), warmth 14
    local gate_on = true
    local open_reloaded = false
    local dc_methods = {
        { name = "checkCTM", params = {}, ret = "boolean", mods = 8 },
        { name = "getLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "setLightValue", params = { "int", "int" }, ret = "boolean", mods = 8 },
        { name = "getMaxLightValue", params = { "int" }, ret = "int", mods = 8 },
        { name = "openFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "closeFrontLight", params = { "int" }, ret = "boolean", mods = 8 },
        { name = "isLightOn", params = { "Context", "int" }, ret = "boolean", mods = 8 },
    }
    local fake_env = {
        ExceptionCheck = function() return 0 end,
        ExceptionClear = function() end,
        PushLocalFrame = function() return 0 end,
        PopLocalFrame = function() return nil end,
        DeleteLocalRef = function() end,
        NewGlobalRef = function(_, r) return { _global = true, payload = r.payload } end,
        DeleteGlobalRef = function() end,
        NewStringUTF = function(_, s) return { payload = { jstr = s } } end,
        GetStringUTFChars = function(_, j) return j.payload.jstr end,
        ReleaseStringUTFChars = function() end,
        GetArrayLength = function(_, arr) return #arr.payload end,
        GetObjectArrayElement = function(_, arr, i) return { payload = arr.payload[i + 1] } end,
        GetObjectClass = function(_, obj) return { payload = { cls_of = obj.payload } } end,
        GetMethodID = function(_, _cls, name) return { m = name, is_static = false } end,
        GetStaticMethodID = function(_, _cls, name) return { m = "static_" .. name, is_static = true } end,
        FromReflectedMethod = function(_, m_obj)
            local p = m_obj.payload
            local is_st = (math.floor((p.mods or 0) / 8) % 2) == 1
            return { m = "ref_" .. p.name, is_static = is_st }
        end,
        GetIntArrayRegion = function() error("GetIntArrayRegion forbidden!") end,
        CallObjectMethodA = function(_, target, mid, jargs)
            local p = target.payload
            if mid.m == "getClassLoader" then return { payload = { loader = true } } end
            if mid.m == "loadClass" then return { payload = { java_class = jargs[0].l.payload.jstr } } end
            if mid.m == "getMethods" then return { payload = dc_methods } end
            if mid.m == "getDeclaredMethods" then return { payload = {} } end
            if mid.m == "getName" then return { payload = { jstr = (type(p) == "string") and p or p.name } } end
            if mid.m == "getParameterTypes" then return { payload = p.params } end
            if mid.m == "getReturnType" then return { payload = { name = p.ret } } end
            return nil
        end,
        CallIntMethodA = function(_, target, mid)
            if mid.m == "getModifiers" then return target.payload.mods or 0 end
            return 0
        end,
        CallStaticIntMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_getMaxLightValue" then
                return (jargs[0].i == 6 or jargs[0].i == 7) and 32 or 0
            elseif mid.m == "ref_getLightValue" then
                return ch[jargs[0].i] or 0
            end
            return 0
        end,
        CallStaticBooleanMethodA = function(_, _cls, mid, jargs)
            if mid.m == "ref_checkCTM" then return 1
            elseif mid.m == "ref_isLightOn" then return gate_on and 1 or 0
            elseif mid.m == "ref_openFrontLight" then
                -- Simulate Boox firmware reloading Settings.System.screen_ctm_brightness = 30 -> raw 20 (63%)!
                gate_on = true
                ch[7] = 20
                ch[6] = 0
                open_reloaded = true
                return 1
            elseif mid.m == "ref_closeFrontLight" then
                gate_on = false
                return 1
            elseif mid.m == "ref_setLightValue" then
                ch[jargs[0].i] = jargs[1].i
                return 1
            end
            return 0
        end,
    }
    package.loaded["android"] = {
        app = { activity = { vm = {}, clazz = { payload = { activity = true } } } },
        prop = { manufacturer = "Onyx", model = "Tab Mini C" },
        jni = { context = function(_, _vm, fn) return fn({ env = { [0] = fake_env } }) end },
    }

    -- Capture scheduled 0.08s callbacks cleanly.
    local scheduled = {}
    local orig_sched = UIManager.scheduleIn
    local orig_unsched = UIManager.unschedule
    UIManager.scheduleIn = function(_self, delay, fn)
        table.insert(scheduled, { delay = delay, fn = fn, cancelled = false })
    end
    UIManager.unschedule = function(_self, fn)
        for _, s in ipairs(scheduled) do
            if s.fn == fn then s.cancelled = true end
        end
    end

    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("frontlight_driver", "auto")
    OrbitFrontlight._hidden_api_probe = function()
        return { policy = 1, dc_unlocked = true, can_write_settings = false }
    end

    -- 1. Move brightness from 20 (63%) to 32 (100%), open LightCard, tap [On] -> Off, tap [Off] -> On.
    eq(OrbitFrontlight.setBrightnessStep(ui, plugin, 32), true)
    eq(ch[7], 32)
    eq(ch[6], 14)

    local card = OrbitFrontlight.open(ui, plugin)
    card:paintTo(newBB(), 0, 0)
    local function findToggleCenter()
        return hitCenter(card, "fl_toggle")
    end

    -- Tap [On] -> Off.
    card:onTap(nil, { pos = findToggleCenter() })
    eq(gate_on, false, "toggle turned light OFF")
    eq(ch[7], 0)
    eq(plugin._fl_last_b_step, 32, "pre-off captured exact step 32")
    eq(plugin._fl_last_w_step, 14, "pre-off captured exact warmth step 14")

    -- Tap [Off] -> On (openFrontLight reloads 20/0, turnOn MUST unconditionally restore 32/14!).
    open_reloaded = false
    scheduled = {}
    card:paintTo(newBB(), 0, 0)
    card:onTap(nil, { pos = findToggleCenter() })
    truthy(open_reloaded, "openFrontLight(4) ran and reloaded stale 20")
    eq(gate_on, true)
    eq(ch[7], 32, "turnOn restored exact step 32 (NOT stale 20 / 63%!)")
    eq(ch[6], 14, "turnOn preserved exact warmth step 14")
    local st_on = OrbitFrontlight.getState(ui, plugin)
    eq(st_on.is_on, true)
    eq(st_on.b_step, 32)
    eq(st_on.brightness_pct, 100)

    -- 2. Async wake overwrite: simulate firmware resetting channel 7 to 20 AFTER turnOn returns.
    eq(#scheduled, 1, "single 80ms restore scheduled")
    eq(scheduled[1].delay, 0.08)
    ch[7] = 20
    ch[6] = 0
    scheduled[1].fn()
    eq(ch[7], 32, "80ms restore re-asserted step 32 after async overwrite")
    eq(ch[6], 14, "80ms restore re-asserted warmth step 14")

    -- 3. Stale 80ms callback cancelled if user manually sets step 12 before it fires.
    OrbitFrontlight.turnOff(ui, plugin)
    scheduled = {}
    OrbitFrontlight.turnOn(ui, plugin)
    eq(#scheduled, 1)
    local stale_cb = scheduled[1].fn
    OrbitFrontlight.setBrightnessStep(ui, plugin, 12)
    eq(ch[7], 12)
    stale_cb() -- even if invoked directly after unschedule, _op_seq guards it!
    eq(ch[7], 12, "stale 80ms callback did NOT overwrite user step 12")

    -- 4. Stale 80ms callback cancelled if user turns light OFF before it fires.
    scheduled = {}
    OrbitFrontlight.turnOff(ui, plugin)
    OrbitFrontlight.turnOn(ui, plugin)
    local stale_off_cb = scheduled[1].fn
    OrbitFrontlight.turnOff(ui, plugin)
    eq(gate_on, false)
    stale_off_cb()
    eq(gate_on, false, "stale 80ms callback did NOT re-enable turned-off light")
    eq(ch[7], 0)

    card:close()
    UIManager.scheduleIn = orig_sched
    UIManager.unschedule = orig_unsched
    OrbitFrontlight._hidden_api_probe = nil
    OrbitFrontlight._jni_bridge = nil
    OrbitFrontlight._is_onyx_fn = nil
    OrbitFrontlight._clearCache()
    Device.isAndroid = orig_is_android
    Device.hasNaturalLight = orig_has_nat
    package.loaded["android"] = orig_android_mod
    eq(gsettings_writes, 0)
end)

-- ------------------------------------------------------------- lifecycle
test("Lifecycle: close document tears everything down", function()
    reset()
    local ui = makeUI()
    local plugin = newPlugin(ui)
    plugin:setSetting("custom_footer", true)
    plugin:onReaderReady()
    local ov = openOverlay(ui, plugin)
    plugin:onCloseDocument()
    truthy(not UIManager:isWidgetShown(ov))
    plugin:onCloseWidget()
    eq(rawget(ui.config, "onShowConfigMenu"), nil)
    for _, m in ipairs(MENU_METHODS) do eq(rawget(ui.menu, m), nil, "menu restored " .. m) end
    eq(rawget(ui.devicelistener, "onShowFlDialog"), nil)
    eq(rawget(ui.status, "openFileBrowser"), nil)
    eq(rawget(ui.highlight, "onShowHighlightMenu"), nil)
    eq(rawget(ui.dictionary, "showDict"), nil)
    eq(rawget(ui.wikipedia, "showDict"), nil)
    eq(rawget(ui.toc, "onShowToc"), nil)
    eq(rawget(ui.bookmark, "onShowBookmark"), nil)
    eq(rawget(ui.search, "onShowFindAllResults"), nil)
    eq(rawget(ui.search, "gotoResultsItem"), nil)
    eq(rawget(ui.search, "onShowSearchDialog"), nil)
    eq(rawget(ui.search, "searchText"), nil)
    truthy(not Footer.isEnabled(ui))
    eq(plugin.active, false)
end)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
