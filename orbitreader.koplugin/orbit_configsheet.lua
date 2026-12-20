--[[--
orbit_configsheet: a BookOrbit-styled, schema-driven replacement for
KOReader's bottom ConfigDialog.

The sheet renders whatever `ui.config.options` holds (CreOptions for
reflowable documents, KoptOptions for PDFs and comics) and never mutates those
shared tables. Dispatch, current-value matching and visibility rules mirror
ConfigDialog exactly (ARCHITECTURE.md §4):

  * ConfigChange(name, values[pos]) then Event(event, args[pos])
    (configdialog.lua:986-1032)
  * nearest-match current index, exact match wins, else the last nearest,
    table values compared on [1] (configdialog.lua:339-426)
  * show / show_func / enabled_func re-evaluated after every change
  * the "⋯" pickers are ConfigDialog's own onConfigMoreChoose, borrowed with
    this sheet standing in for the dialog (configdialog.lua:1124-1394)

Controls by shape:
  * empty `values` (font_fine_tune): stateless action pills, event only
  * item_icons / item_icons_func: segmented icon pills
  * 1 to 5 values: segmented pills
  * 6+ values: [−] value [+] stepper with a progress track, debounced
]]

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local Theme = require("orbit_theme")

local Screen = Device.screen
local px = Theme.px

local DEBOUNCE = 0.35

local ConfigSheet = InputContainer:extend{
    name = "orbitreader_configsheet",
    covers_fullscreen = false,
    ui = nil,
    options = nil,
    configurable = nil,
    plugin = nil,
    tab = 1,
    page = 1,
}

-- One sheet per ReaderUI.
local open_sheets = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local t = {}
    for k, x in pairs(v) do t[k] = deepCopy(x) end
    return t
end
ConfigSheet.deepCopy = deepCopy

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, ...)
    if ok then return res end
    logger.warn("orbitreader: option callback failed:", res)
    return nil
end

local function fmtNumber(n)
    if n == math.floor(n) then return string.format("%d", n) end
    local s = string.format("%.2f", n):gsub("0+$", ""):gsub("%.$", "")
    return s
end

local function fmt(v)
    local t = type(v)
    if t == "number" then return fmtNumber(v) end
    if t == "table" then
        local parts = {}
        for _i, x in ipairs(v) do table.insert(parts, fmt(x)) end
        return table.concat(parts, " · ")
    end
    if t == "boolean" then return v and _("on") or _("off") end
    if v == nil then return "–" end
    return tostring(v)
end
ConfigSheet.fmt = fmt

local function valuesEqual(a, b)
    if type(a) == "number" and type(b) == "number" then return math.abs(a - b) < 1e-9 end
    if type(a) == "table" and type(b) == "table" then
        if #a ~= #b then return false end
        for i = 1, #a do
            if not valuesEqual(a[i], b[i]) then return false end
        end
        return true
    end
    return a == b
end

--- The option's current value, as ConfigDialog reads it (configdialog.lua:357).
function ConfigSheet.currentValue(opt, configurable)
    local val = opt.current_func and call(opt.current_func)
    if not val then val = configurable and configurable[opt.name] end
    return val
end

--- ConfigDialog's highlighted index (configdialog.lua:339-397): exact match
--- wins, otherwise the *last* nearest value; tables compare on [1].
--- Returns index, exact.
function ConfigSheet.currentIndex(opt, configurable)
    if not opt.name then return nil, false end
    local values = opt.values
    if values and #values > 0 then
        local val = ConfigSheet.currentValue(opt, configurable)
        local function diff(a, b)
            if type(a) == "number" and type(b) == "number" then return math.abs(a - b) end
            if type(a) == "string" then return a == b and 0 or 1 end
            if a == nil then return 1 end
            return a == b and 0 or 1 -- booleans / mixed types (stock would error)
        end
        local function first(v)
            if type(v) == "table" then return v[1] end
            return v
        end
        local is_table = type(val) == "table"
        local min_diff = is_table and diff(val[1], first(values[1])) or diff(val, values[1])
        local current
        for index, v in ipairs(values) do
            local d = is_table and diff(val[1], first(v)) or diff(val, v)
            if val == v then
                return index, true
            end
            if d <= min_diff then
                min_diff = d
                current = index
            end
        end
        return current, current ~= nil and valuesEqual(val, values[current])
    elseif opt.args then
        local arg = ConfigSheet.currentValue(opt, configurable)
        for index, a in ipairs(opt.args) do
            if a == arg then return index, true end
        end
    end
    return nil, false
end

--- Text shown for position i.
function ConfigSheet.labelFor(opt, i)
    local l = (opt.toggle and opt.toggle[i]) or (opt.item_text and opt.item_text[i])
        or (opt.labels and opt.labels[i])
    if l ~= nil then return fmt(l) end
    local v = opt.values and opt.values[i]
    if v == nil then v = opt.args and opt.args[i] end
    return fmt(v)
end

--- How the option is drawn. Returns kind, extra (icons list).
function ConfigSheet.kindOf(opt, configurable, document)
    local icons = opt.item_icons_func and call(opt.item_icons_func, configurable, document) or opt.item_icons
    if type(icons) == "table" and #icons > 0 then return "icons", icons end
    local n = opt.values and #opt.values or 0
    if n == 0 then
        local count = (opt.toggle and #opt.toggle) or (opt.item_text and #opt.item_text) or (opt.args and #opt.args) or 0
        if opt.event and opt.args and count > 0 then return "action" end
        return "none"
    end
    if n <= 5 then return "segmented" end
    return "stepper"
end

local function nameText(opt, configurable, document)
    local t = opt.name_text_func and call(opt.name_text_func, configurable, document)
    return t or opt.name_text or opt.alt_name_text or opt.name or ""
end

-- --------------------------------------------------------- open / close
--- Opens the sheet for `ui`. Returns the widget, or nil when it cannot.
function ConfigSheet.open(ui, options, configurable, plugin, state)
    if not (ui and ui.document and type(options) == "table") then return nil end
    local prev = open_sheets[ui]
    if prev then prev:dismiss() end
    state = state or {}
    local sheet = ConfigSheet:new{
        ui = ui,
        options = options,
        configurable = configurable or ui.document.configurable or {},
        plugin = plugin,
        tab = state.tab or (plugin and plugin.last_config_tab) or 1,
        page = state.page or 1,
    }
    open_sheets[ui] = sheet
    -- ReaderConfig:onShowConfigMenu parity (readerconfig.lua:143-148).
    if ui.keyselection and ui.keyselection.stopHighlightIndicator then
        pcall(ui.keyselection.stopHighlightIndicator, ui.keyselection, true)
    end
    ui:handleEvent(Event:new("DisableHinting"))
    UIManager:show(sheet)
    return sheet
end

function ConfigSheet.close(ui)
    local sheet = ui and open_sheets[ui]
    if sheet then sheet:dismiss() end
end

function ConfigSheet.current(ui)
    return ui and open_sheets[ui] or nil
end

-- ------------------------------------------------------------------- init
function ConfigSheet:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.document = self.ui.document
    self.config_options = self.options
    self.palette = self.plugin and self.plugin.palette and self.plugin:palette() or Theme.palette()
    self._flush_fn = function() self:flushPending() end
    self:borrowConfigDialog()
    if Device:isTouchDevice() then
        local function range() return Geom:new{ x = 0, y = 0, w = sw, h = sh } end
        self.ges_events = {
            SheetTap = { GestureRange:new{ ges = "tap", range = range } },
            SheetHold = { GestureRange:new{ ges = "hold", range = range } },
            SheetHoldRelease = { GestureRange:new{ ges = "hold_release", range = range } },
            SheetSwipe = { GestureRange:new{ ges = "swipe", range = range } },
            SheetPan = { GestureRange:new{ ges = "pan", range = range } },
            SheetPanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
            SheetDoubleTap = { GestureRange:new{ ges = "double_tap", range = range } },
        }
    end
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    local n = #self.options
    self.tab = math.max(1, math.min(n, self.tab or 1))
    self:build()
end

--- ConfigDialog's pickers and "set as default" work on `self.ui`,
--- `self.configurable`, `self.config_options`, `self.dialog_frame.dimen`,
--- `self.skip_paint` and `self:update()`. The sheet provides all of them, so
--- the stock functions can run against it unchanged.
function ConfigSheet:borrowConfigDialog()
    local ok, CD = pcall(require, "ui/widget/configdialog")
    if ok and type(CD) == "table" then
        self.onConfigMoreChoose = CD.onConfigMoreChoose
        self.onMakeDefault = CD.onMakeDefault
        self.findOptionByName = CD.findOptionByName or self.findOptionByName
        self.onConfigChoice = CD.onConfigChoice or self.onConfigChoice
        self.onConfigEvent = CD.onConfigEvent or self.onConfigEvent
    end
end

function ConfigSheet:onConfigChoice(name, value)
    self.ui:handleEvent(Event:new("ConfigChange", name, value))
    return true
end

function ConfigSheet:onConfigEvent(event, arg, when_applied_callback)
    self.ui:handleEvent(Event:new(event, arg, when_applied_callback))
    return true
end

function ConfigSheet:findOptionByName(name)
    for _i, tab in ipairs(self.config_options or {}) do
        for _j, opt in ipairs(tab.options or {}) do
            if opt.name == name then return opt end
        end
    end
end

-- -------------------------------------------------------------- dispatch
--- Commits position `pos` exactly as ConfigDialog:onConfigChoose does.
function ConfigSheet:choose(opt, pos)
    if self.pending and self.pending.opt ~= opt then self:flushPending() end
    local values, args, event, hide = opt.values, opt.args, opt.event, opt.hide_on_apply
    local ui = self.ui
    local when_applied
    if hide then
        -- Get out of the way while the change is applied, then come back.
        local options, configurable, plugin = self.options, self.configurable, self.plugin
        local state = { tab = self.tab, page = self.page }
        local reopened = false
        local function reopen()
            if reopened then return end
            reopened = true
            if not open_sheets[ui] and ui.document then
                ConfigSheet.open(ui, options, configurable, plugin, state)
            end
        end
        self:dismiss()
        if type(hide) == "number" then
            UIManager:scheduleIn(hide, reopen)
        else
            when_applied = reopen
        end
    end
    UIManager:tickAfterNext(function()
        if values and #values > 0 and values[pos] ~= nil then
            ui:handleEvent(Event:new("ConfigChange", opt.name, deepCopy(values[pos])))
        end
        if event then
            local arg = args and args[pos]
            ui:handleEvent(Event:new(event, deepCopy(arg), when_applied))
        end
        if not self.closed then self:update() end
    end)
end

--- Stateless rows (font_fine_tune): the event only, never ConfigChange(nil).
function ConfigSheet:fire(opt, pos)
    if self.pending then self:flushPending() end
    local ui = self.ui
    UIManager:tickAfterNext(function()
        if opt.event then
            ui:handleEvent(Event:new(opt.event, deepCopy(opt.args and opt.args[pos])))
        end
        if not self.closed then self:update() end
    end)
end

--- Stepper: move one preset, commit after a short pause so several taps
--- cost a single re-layout.
function ConfigSheet:step(opt, delta)
    local n = opt.values and #opt.values or 0
    if n == 0 then return end
    if self.pending and self.pending.opt ~= opt then self:flushPending() end
    local base
    if self.pending and self.pending.opt == opt then
        base = self.pending.pos
    else
        base = ConfigSheet.currentIndex(opt, self.configurable) or 1
    end
    local pos = math.max(1, math.min(n, base + delta))
    if pos == base and not (self.pending and self.pending.opt == opt) then return end
    self.pending = { opt = opt, pos = pos }
    UIManager:unschedule(self._flush_fn)
    UIManager:scheduleIn(DEBOUNCE, self._flush_fn)
    self:refresh("fast")
end

function ConfigSheet:flushPending()
    local pend = self.pending
    if not pend then return end
    self.pending = nil
    UIManager:unschedule(self._flush_fn)
    self:choose(pend.opt, pend.pos)
end

--- "⋯": ConfigDialog's own SpinWidget / DoubleSpinWidget flow.
function ConfigSheet:more(opt)
    self:flushPending()
    if not self.onConfigMoreChoose then return end
    local param = opt.more_options_param or {}
    if opt.show_true_value_func and not param.show_true_value_func then
        -- Copy first: stock code writes this onto the shared schema table.
        local copy = {}
        for k, v in pairs(param) do copy[k] = v end
        copy.show_true_value_func = opt.show_true_value_func
        param = copy
    end
    local default_orig
    if param.names then
        local o1 = self:findOptionByName(param.names[1])
        local o2 = self:findOptionByName(param.names[2])
        default_orig = { o1 and o1.default_value, o2 and o2.default_value }
    else
        default_orig = opt.default_value
    end
    self:onConfigMoreChoose(opt.values, default_orig, opt.name, opt.event, nil,
        nameText(opt, self.configurable, self.document), param)
end

function ConfigSheet:makeDefault(opt, pos)
    if not (self.onMakeDefault and opt.values and #opt.values > 0) then return end
    if opt.name == "font_fine_tune" then return end
    local labels = opt.labels or opt.toggle or opt.item_text or opt.args or opt.values
    self:onMakeDefault(opt.name, nameText(opt, self.configurable, self.document), opt.values, labels, pos)
end

function ConfigSheet:labelHold(opt)
    if opt.name_text_hold_callback then
        call(opt.name_text_hold_callback, self.configurable, opt, self.options.prefix, self.document)
        return
    end
    local help = opt.help_text_func and call(opt.help_text_func, self.configurable, self.document) or opt.help_text
    if help then
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{ text = help })
    end
end

function ConfigSheet:showStock()
    self:dismiss()
    local ui, plugin = self.ui, self.plugin
    UIManager:nextTick(function()
        if plugin and plugin.showStockConfig then
            plugin:showStockConfig()
        elseif ui.config then
            local ok, RC = pcall(require, "apps/reader/modules/readerconfig")
            if ok then RC.onShowConfigMenu(ui.config) end
        end
    end)
end

-- --------------------------------------------------------------- font row
function ConfigSheet:wantsFontRow(tab)
    return self.ui.font ~= nil and self.options.prefix == "copt"
        and tab and tab.icon == "appbar.textsize"
end

function ConfigSheet:fontItems()
    local font = self.ui.font
    if not font then return {} end
    if not font.face_table and font.setupFaceMenuTable then pcall(font.setupFaceMenuTable, font) end
    local ft = font.face_table
    if ft and ft.needs_refresh and ft.refresh_func then
        local ok, res = pcall(ft.refresh_func)
        if ok and type(res) == "table" then ft = res end
    end
    local items = {}
    for _i, it in ipairs(ft or {}) do
        if it.menu_item_id and it.callback then
            local text = it.text or (it.text_func and call(it.text_func)) or it.menu_item_id
            table.insert(items, {
                text = text,
                callback = it.callback,
                mandatory = it.menu_item_id == font.font_face and "✓" or nil,
                face = it.menu_item_id,
            })
        end
    end
    return items
end

function ConfigSheet:showFontMenu()
    self:flushPending()
    local items = self:fontItems()
    if #items == 0 then return end
    local Menu = require("ui/widget/menu")
    local menu
    menu = Menu:new{
        title = _("Font"),
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        close_callback = function()
            UIManager:close(menu)
            self:update()
        end,
    }
    UIManager:show(menu)
end

-- ------------------------------------------------------------------ build
function ConfigSheet:visibleRows(tab)
    local rows = {}
    if self:wantsFontRow(tab) then table.insert(rows, { font = true }) end
    for _i, opt in ipairs(tab and tab.options or {}) do
        local show = opt.show
        if opt.show_func then show = call(opt.show_func, self.configurable, self.document) end
        if show ~= false then
            local kind = ConfigSheet.kindOf(opt, self.configurable, self.document)
            if kind ~= "none" then table.insert(rows, { opt = opt, kind = kind }) end
        end
    end
    return rows
end

function ConfigSheet:isEnabled(opt)
    if not opt.enabled_func then return true end
    return call(opt.enabled_func, self.configurable, self.document) ~= false
end

function ConfigSheet:canMore(opt)
    return self.onConfigMoreChoose ~= nil and opt.more_options and opt.more_options_param ~= nil
        and opt.event ~= nil and opt.values ~= nil
end

function ConfigSheet:buildControl(row, w, enabled, sink)
    local p = self.palette
    local opt = row.opt
    if row.kind == "icons" then
        local icons = select(2, ConfigSheet.kindOf(opt, self.configurable, self.document))
        local cur = ConfigSheet.currentIndex(opt, self.configurable)
        local items = {}
        for i, icon in ipairs(icons) do items[i] = { icon = icon, enabled = enabled } end
        return Theme.segmented{ palette = p, w = w, h = 40, items = items, selected = cur, hits = sink,
            icon_size = 26, action_for = function(i) return { kind = "choose", opt = opt, pos = i } end }
    elseif row.kind == "segmented" then
        local cur = ConfigSheet.currentIndex(opt, self.configurable)
        local items = {}
        for i = 1, #opt.values do items[i] = { label = ConfigSheet.labelFor(opt, i), enabled = enabled } end
        return Theme.segmented{ palette = p, w = w, h = 40, items = items, selected = cur, hits = sink,
            s = 13, action_for = function(i) return { kind = "choose", opt = opt, pos = i } end }
    elseif row.kind == "action" then
        local count = (opt.toggle and #opt.toggle) or (opt.item_text and #opt.item_text) or #opt.args
        local items = {}
        for i = 1, count do
            local l = (opt.toggle and opt.toggle[i]) or (opt.item_text and opt.item_text[i]) or fmt(opt.args[i])
            items[i] = { label = (i == 1 and "− " or "+ ") .. tostring(l), enabled = enabled }
        end
        return Theme.segmented{ palette = p, w = w, h = 40, items = items, selected = nil, hits = sink,
            s = 13, action_for = function(i) return { kind = "fire", opt = opt, pos = i } end }
    end
    -- stepper
    local n = #opt.values
    local cur, exact = ConfigSheet.currentIndex(opt, self.configurable)
    local pos = cur or 1
    local pending = self.pending and self.pending.opt == opt
    if pending then pos = self.pending.pos end
    local label = ConfigSheet.labelFor(opt, pos)
    if not pending and not exact then label = "≈ " .. label end
    local btn = px(44)
    local value_w = math.max(px(56), w - 2 * btn - 2 * Theme.hair() - 2 * Theme.line())
    return Theme.stepper{
        palette = p, hits = sink, h = 40, value_w = value_w, s = 15,
        value = label,
        progress = n > 1 and (pos - 1) / (n - 1) or 1,
        on_minus = { kind = "step", opt = opt, d = -1 },
        on_plus = { kind = "step", opt = opt, d = 1 },
        minus_enabled = enabled and pos > 1,
        plus_enabled = enabled and pos < n,
    }
end

function ConfigSheet:buildRow(row, inner, sink)
    local p = self.palette
    local gap = px(8)
    local side = inner >= px(460)
    local label_w = side and math.floor(inner * 0.34) or inner
    local control_w = side and (inner - label_w - gap) or inner
    local ctrl_h = px(40)

    local label_text, enabled, control, more
    if row.font then
        enabled = true
        label_text = _("Font")
        local face = self.ui.font and self.ui.font.font_face or "?"
        control = Theme.pill{ palette = p, hits = sink, h = 40, w = control_w, s = 14,
            icon = "orbit.font", icon_size = 18, label = face, action = { kind = "font" } }
    else
        local opt = row.opt
        enabled = self:isEnabled(opt)
        label_text = nameText(opt, self.configurable, self.document)
        local cw = control_w
        if self:canMore(opt) then
            cw = control_w - ctrl_h - gap
            more = Theme.pill{ palette = p, hits = sink, h = 40, w = ctrl_h, icon = "orbit.more",
                icon_size = 18, enabled = enabled, action = { kind = "more", opt = opt } }
        end
        control = self:buildControl(row, cw, enabled, sink)
    end

    local label = Theme.text(label_text, { s = 14, col = enabled and p.fg or p.disabled, max_w = label_w })
    local label_hit = Theme.hit(label, { kind = "label", opt = row.opt }, sink)
    local controls = HorizontalGroup:new{ align = "center", control }
    if more then
        table.insert(controls, HorizontalSpan:new{ width = gap })
        table.insert(controls, more)
    end
    if side then
        return HorizontalGroup:new{ align = "center",
            LeftContainer:new{ dimen = Geom:new{ w = label_w, h = ctrl_h }, label_hit },
            HorizontalSpan:new{ width = gap },
            controls,
        }
    end
    return VerticalGroup:new{ align = "left",
        label_hit,
        VerticalSpan:new{ width = px(6) },
        controls,
    }
end

function ConfigSheet:buildHeader(inner)
    local p, hits = self.palette, self.hits
    local gap = px(8)
    local close = Theme.pill{ palette = p, hits = hits, h = 40, w = px(40), kind = "ghost",
        icon = "orbit.close", icon_size = 20, action = { kind = "close" } }
    local n = #self.options
    local stock = Theme.pill{ palette = p, hits = hits, h = 40, s = 12, pad_x = 10,
        icon = "orbit.sliders", icon_size = 16, label = _("Stock"), action = { kind = "stock" } }
    local tabs_w = inner - close:getSize().w - stock:getSize().w - 2 * gap
    if tabs_w < n * px(40) then
        stock:free()
        stock = Theme.pill{ palette = p, hits = hits, h = 40, w = px(40),
            icon = "orbit.sliders", icon_size = 16, action = { kind = "stock" } }
        tabs_w = inner - close:getSize().w - stock:getSize().w - 2 * gap
    end
    local items = {}
    for i, tab in ipairs(self.options) do items[i] = { icon = tab.icon or "appbar.settings" } end
    local tabs = Theme.segmented{ palette = p, w = tabs_w, h = 40, items = items, selected = self.tab,
        hits = hits, icon_size = 24, action_for = function(i) return { kind = "tab", i = i } end }
    return HorizontalGroup:new{ align = "center",
        tabs, HorizontalSpan:new{ width = gap }, stock, HorizontalSpan:new{ width = gap }, close,
    }
end

function ConfigSheet:freeCard()
    if self.card and self.card.free then pcall(self.card.free, self.card) end
    self.card = nil
end

function ConfigSheet:build()
    self:freeCard()
    self.hits = {}
    local p = self.palette
    local sw, sh = self.dimen.w, self.dimen.h
    local wide = Theme.metrics().LW >= 700
    local sheet_w, sx, bottom_gap
    if wide then
        sheet_w = math.min(px(540), sw - 2 * Theme.margin())
        sx = math.floor((sw - sheet_w) / 2)
        bottom_gap = px(24)
    else
        sheet_w, sx, bottom_gap = sw, 0, 0
    end
    local border = p.card_border
    local pad, pad_v = p.pad, px(12)
    local inner = sheet_w - 2 * (pad + border)
    local row_gap = px(10)

    local header = self:buildHeader(inner)
    local header_h = header:getSize().h

    -- Rows of the active tab, each with its own hit sink so only the rows
    -- on the visible page can be tapped.
    local tab = self.options[self.tab]
    local rows = self:visibleRows(tab)
    local built = {}
    for i, row in ipairs(rows) do
        local sink = {}
        built[i] = { widget = self:buildRow(row, inner, sink), sink = sink }
    end

    -- Paginate within ~60 % of the screen height.
    local max_h = math.floor(sh * 0.6)
    local pager_h = px(40) + row_gap
    local body_max = max_h - header_h - 2 * (pad_v + border) - px(12)
    local function paginate(limit)
        local pages, cur, used = {}, {}, 0
        for i, b in ipairs(built) do
            local h = b.widget:getSize().h + (#cur > 0 and (row_gap + Theme.hair()) or 0)
            if #cur > 0 and used + h > limit then
                table.insert(pages, cur)
                cur, used = {}, 0
                h = b.widget:getSize().h
            end
            table.insert(cur, i)
            used = used + h
        end
        if #cur > 0 then table.insert(pages, cur) end
        return pages
    end
    local pages = paginate(body_max)
    if #pages > 1 then pages = paginate(body_max - pager_h) end
    if #pages == 0 then pages = { {} } end
    self.page_count = #pages
    self.page = math.max(1, math.min(#pages, self.page or 1))

    local body = VerticalGroup:new{ align = "left" }
    for k, idx in ipairs(pages[self.page]) do
        if k > 1 then
            table.insert(body, VerticalSpan:new{ width = math.floor(row_gap / 2) })
            table.insert(body, Theme.divider(inner, p.divider))
            table.insert(body, VerticalSpan:new{ width = row_gap - math.floor(row_gap / 2) })
        end
        table.insert(body, built[idx].widget)
        for _j, h in ipairs(built[idx].sink) do table.insert(self.hits, h) end
    end
    if #pages[self.page] == 0 then
        table.insert(body, Theme.text(_("Nothing to adjust here."), { s = 13, col = p.muted }))
    end

    local content = VerticalGroup:new{ align = "left",
        header,
        VerticalSpan:new{ width = px(12) },
        body,
    }
    if #pages > 1 then
        local prev = Theme.pill{ palette = p, hits = self.hits, h = 36, w = px(44), icon = "orbit.chevron-left",
            icon_size = 18, enabled = self.page > 1, action = { kind = "page", d = -1 } }
        local nxt = Theme.pill{ palette = p, hits = self.hits, h = 36, w = px(44), icon = "orbit.chevron-right",
            icon_size = 18, enabled = self.page < #pages, action = { kind = "page", d = 1 } }
        local label = Theme.text(string.format("%d / %d", self.page, #pages), { s = 13, b = true, col = p.muted })
        local mid = px(72)
        local pager = HorizontalGroup:new{ align = "center",
            prev,
            Theme.span(math.floor((mid - label:getSize().w) / 2)), label,
            Theme.span(mid - label:getSize().w - math.floor((mid - label:getSize().w) / 2)),
            nxt,
        }
        local pw = pager:getSize().w
        table.insert(content, VerticalSpan:new{ width = row_gap })
        table.insert(content, HorizontalGroup:new{ Theme.span(math.floor((inner - pw) / 2)), pager })
    end

    self.card = Theme.RoundedBox:new{
        width = sheet_w,
        radius = p.sheet_radius,
        bg = p.card_bg,
        border = border, border_col = p.card_border_col,
        padding_h = pad, padding_v = pad_v,
        align = "left", valign = "top",
        top_only = not wide,
        content,
    }
    local h = self.card:getSize().h
    self.sheet_rect = Geom:new{ x = sx, y = sh - bottom_gap - h, w = sheet_w, h = h }
    -- ConfigDialog's borrowed functions refresh `self.dialog_frame.dimen`.
    self.dialog_frame = { dimen = self.sheet_rect }
end

-- ------------------------------------------------------------------ paint
function ConfigSheet:getSize()
    return self.dimen
end

function ConfigSheet:paintTo(bb, x, y)
    if self.skip_paint or not self.card then return end
    self.card:paintTo(bb, x + self.sheet_rect.x, y + self.sheet_rect.y)
end

function ConfigSheet:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.sheet_rect, Theme.dither()
    end)
    return true
end

function ConfigSheet:refresh(mode)
    if self.closed then return end
    local old = self.sheet_rect
    -- A layout bug must never take the reader down: close the sheet instead.
    local ok, err = pcall(self.build, self)
    if not ok then
        logger.warn("orbitreader: config sheet rebuild failed:", err)
        self:dismiss()
        return
    end
    local new = self.sheet_rect
    if self.skip_paint then
        Theme.dirtyUnder(self.ui, old and old:combine(new) or new, mode)
        return
    end
    if old and (old.y ~= new.y or old.h ~= new.h or old.x ~= new.x or old.w ~= new.w) then
        -- The sheet changed size: repaint the page under the old outline.
        Theme.dirtyUnder(self.ui, old:combine(new), mode)
    end
    UIManager:setDirty(self, function()
        return mode or "ui", new, Theme.dither()
    end)
end

--- ConfigDialog API: rebuild after a change (show/enabled re-evaluated).
function ConfigSheet:update()
    self:refresh()
end

function ConfigSheet:cleanup()
    if open_sheets[self.ui] == self then open_sheets[self.ui] = nil end
    if self.plugin then self.plugin.last_config_tab = self.tab end
    -- ReaderConfig:onCloseCallback parity (readerconfig.lua:175-179).
    pcall(function() self.ui:handleEvent(Event:new("RestoreHinting")) end)
end

function ConfigSheet:dismiss()
    if self.closed then return end
    self:flushPending()
    -- A flushed hide_on_apply commit may already have dismissed us.
    if self.closed then return end
    self.closed = true
    local region = self.sheet_rect
    UIManager:close(self)
    Theme.dirtyUnder(self.ui, region)
    self:cleanup()
end

function ConfigSheet:onClose()
    self:dismiss()
    return true
end

function ConfigSheet:onCloseWidget()
    if not self.closed then
        self.closed = true
        self:flushPending()
        Theme.dirtyUnder(self.ui, self.sheet_rect)
        self:cleanup()
    end
    UIManager:unschedule(self._flush_fn)
    self:freeCard()
end

-- --------------------------------------------------------------- gestures
local function inside(rect, pos)
    return rect and pos and pos.x >= rect.x and pos.x < rect.x + rect.w
        and pos.y >= rect.y and pos.y < rect.y + rect.h
end

function ConfigSheet:setTab(i)
    self:flushPending()
    local n = #self.options
    if n == 0 then return end
    i = ((i - 1) % n) + 1
    if i == self.tab then return end
    self.tab = i
    self.page = 1
    if self.plugin then self.plugin.last_config_tab = i end
    self:refresh()
end

function ConfigSheet:setPage(p)
    self:flushPending()
    p = math.max(1, math.min(self.page_count or 1, p))
    if p == self.page then return end
    self.page = p
    self:refresh()
end

function ConfigSheet:onAction(action)
    local kind = action.kind
    if kind == "close" then
        self:dismiss()
    elseif kind == "stock" then
        self:showStock()
    elseif kind == "tab" then
        self:setTab(action.i)
    elseif kind == "page" then
        self:setPage(self.page + action.d)
    elseif kind == "choose" then
        self:choose(action.opt, action.pos)
    elseif kind == "fire" then
        self:fire(action.opt, action.pos)
    elseif kind == "step" then
        self:step(action.opt, action.d)
    elseif kind == "more" then
        self:more(action.opt)
    elseif kind == "font" then
        self:showFontMenu()
    end
end

function ConfigSheet:onSheetTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if self.skip_paint then return true end
    if not inside(self.sheet_rect, pos) then
        self:dismiss()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if hit and hit.action then self:onAction(hit.action) end
    return true
end

function ConfigSheet:onSheetHold(_args, ges)
    local pos = ges and ges.pos
    if not (pos and inside(self.sheet_rect, pos)) or self.skip_paint then return true end
    -- Hold works on disabled rows too (stock allow_hold_when_disabled).
    local best
    for _i, area in ipairs(self.hits) do
        local d = area.dimen
        if d and pos.x >= d.x and pos.x < d.x + d.w and pos.y >= d.y and pos.y < d.y + d.h then
            if not best or d.w * d.h < best.dimen.w * best.dimen.h then best = area end
        end
    end
    local a = best and best.action
    if not a then return true end
    if a.kind == "label" and a.opt then
        self:labelHold(a.opt)
    elseif a.kind == "choose" then
        self:makeDefault(a.opt, a.pos)
    end
    return true
end

function ConfigSheet:onSheetSwipe(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    local dir = ges.direction
    if inside(self.sheet_rect, pos) then
        if dir == "north" then
            self:setPage(self.page + 1)
        elseif dir == "south" then
            if self.page > 1 then self:setPage(self.page - 1) else self:dismiss() end
        elseif dir == "west" then
            self:setTab(self.tab + 1)
        elseif dir == "east" then
            self:setTab(self.tab - 1)
        end
        return true
    end
    self:dismiss()
    local ui = self.ui
    pcall(function() ui:handleEvent(Event:new("Gesture", ges)) end)
    return true
end

function ConfigSheet:onSheetHoldRelease() return true end
function ConfigSheet:onSheetPan() return true end
function ConfigSheet:onSheetPanRelease() return true end
function ConfigSheet:onSheetDoubleTap() return true end

return ConfigSheet
