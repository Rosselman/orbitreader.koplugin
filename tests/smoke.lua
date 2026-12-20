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
    input = {
        group = { Back = { "Back" }, PgFwd = { "RPgFwd" }, PgBack = { "RPgBack" } },
        setClipboardText = function(t) rec("clipboard", t) end,
        inhibitInputUntil = function(_, v) rec("inhibit_input", v) end,
    },
    isTouchDevice = function() return true end,
    hasKeys = function() return false end,
    hasEinkScreen = function() return true end,
    isAndroid = function() return false end,
    hasFrontlight = function() return true end,
    hasWifiToggle = function() return true end,
    hasClipboard = function() return true end,
    canShareText = function() return true end,
    doShareText = function(_, t) rec("share", t) end,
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
    ui.menu = makeMenuClass(ui):new{}
    ui.menu.registerToMainMenu = function() rec("registermenu") end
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
        if name == "GotoPage" then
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
    UIManager._stack, UIManager._queue = {}, {}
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
    Trapper.defer = false
    Trapper._pending = {}
    bidi_depth = 0
    last_input_dialog = nil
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
    truthy(tapHit(card, "stock"))
    eq(count("stock_hl_menu"), 1)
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

    -- Stock escape hatch delegates to original showDict.
    ui.dictionary:onLookupWord("test", false)
    dp = OrbitDict.current(ui)
    dp:paintTo(newBB(), 0, 0)
    truthy(tapHit(dp, "overflow"))
    dp:paintTo(newBB(), 0, 0)
    truthy(tapHit(dp, "stock"))
    eq(count("stock_show_dict", function(e) return e[1] == "dict" end), 1)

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

    -- Stock… escape hatch survives showTocDialog/searchToc re-entry until genuine close.
    ui.toc:onShowToc()
    s = OrbitToc.current(ui); s:paintTo(newBB(), 0, 0)
    clearLog()
    truthy(tapSheetHit(s, "stock"))
    eq(count("showtoc"), 1, "opened stock ToC")
    -- Simulate internal showTocDialog rebuild: close_callback() then immediate onShowToc().
    ui.toc.toc_menu.close_callback()
    ui.toc:onShowToc()
    eq(OrbitToc.current(ui), nil, "re-entry stayed in stock")
    eq(count("showtoc"), 2)
    -- Genuine close clears stock_session after scheduled delay.
    ui.toc.toc_menu.close_callback()
    UIManager:runScheduled()
    ui.toc:onShowToc()
    truthy(OrbitToc.current(ui) ~= nil, "returned to OrbitToc after stock closed")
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
