--[[--
orbit_frontlight: BookOrbit-styled frontlight & warmth card.

Shadows `ui.devicelistener.onShowFlDialog` strictly at the instance level
(never patches the process-wide `Device.showLightDialog` singleton).

Handles real `AndroidPowerD` / `BasePowerD` quirks (ARCHITECTURE.md §10.4):
  * "Off" calls `turnOffFrontlight()` (preserving `fl_intensity`), never
    `setIntensity(fl_min)`.
  * Turning "On" re-reads `isFrontlightOn()` after `turnOnFrontlight()`
    (AndroidPowerD:turnOnFrontlightHW() always returns `false`), falling back
    to `last_nonzero` or a safe level > `fl_min` when `fl_intensity <= fl_min`.
  * Warmth steps in native units with a wide-range rounding-stall guard
    (e.g., Android `0..255` mapped to `0..100`).
  * Calls `updateResumeFrontlightState()` after every interactive change.
  * Keeps a 1-tap `Stock…` pill and `pcall` fallback to stock
    `FrontLightWidget` / Android native Java `LightDialog`.
]]

local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")

local OrbitList = require("orbit_list_ui")
local Theme = require("orbit_theme")

local Screen = Device.screen
local px = Theme.px
local hgroup = OrbitList.hgroup
local vgroup = OrbitList.vgroup
local inside = OrbitList.inside

local OrbitFrontlight = {}

local states = setmetatable({}, { __mode = "k" })
local open_cards = setmetatable({}, { __mode = "k" })

-- ----------------------------------------------------------------- helpers
local function round(n)
    return math.floor(n + 0.5)
end

local function probePowerD()
    if not (Device.hasFrontlight and Device:hasFrontlight()) then return nil end
    local ok, powerd = pcall(Device.getPowerDevice, Device)
    if not ok or type(powerd) ~= "table" then return nil end
    if type(powerd.fl_min) ~= "number" or type(powerd.fl_max) ~= "number" or powerd.fl_min >= powerd.fl_max then
        return nil
    end
    if type(powerd.frontlightIntensity) ~= "function" or type(powerd.setIntensity) ~= "function" then
        return nil
    end
    local ok_i, cur = pcall(powerd.frontlightIntensity, powerd)
    if not ok_i or type(cur) ~= "number" then return nil end

    local has_warmth = false
    if Device.hasNaturalLight and Device:hasNaturalLight() then
        local ok_w = type(powerd.fl_warmth_min) == "number"
            and type(powerd.fl_warmth_max) == "number"
            and powerd.fl_warmth_min < powerd.fl_warmth_max
            and type(powerd.frontlightWarmth) == "function"
            and type(powerd.setWarmth) == "function"
            and type(powerd.toNativeWarmth) == "function"
            and type(powerd.fromNativeWarmth) == "function"
        if ok_w then
            local ok_r, w = pcall(powerd.frontlightWarmth, powerd)
            has_warmth = ok_r and type(w) == "number"
        end
    end
    return powerd, has_warmth
end

local function callResumeState(powerd)
    if type(powerd.updateResumeFrontlightState) == "function" then
        pcall(powerd.updateResumeFrontlightState, powerd)
    end
end

local function readIsOn(powerd)
    if type(powerd.isFrontlightOn) == "function" then
        local ok, on = pcall(powerd.isFrontlightOn, powerd)
        if ok then return on == true end
    end
    local ok, cur = pcall(powerd.frontlightIntensity, powerd)
    return ok and type(cur) == "number" and cur > powerd.fl_min
end

-- ------------------------------------------------------------------- card
local LightCard = InputContainer:extend{
    covers_fullscreen = false,
    modal = true,
    ui = nil,
    plugin = nil,
    powerd = nil,
    has_warmth = false,
    palette = nil,
    stock_fn = nil,
    last_nonzero = nil,
    card = nil,
    card_rect = nil,
    hits = nil,
    _closed = false,
}

function LightCard:init()
    self.palette = self.palette or Theme.palette()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.hits = {}

    local ok, cur = pcall(self.powerd.frontlightIntensity, self.powerd)
    if ok and type(cur) == "number" and cur > self.powerd.fl_min then
        self.last_nonzero = cur
    elseif type(self.powerd.fl_intensity) == "number" and self.powerd.fl_intensity > self.powerd.fl_min then
        self.last_nonzero = self.powerd.fl_intensity
    end

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back }, doc = "close" },
        }
    end
    self:build()
end

function LightCard:_fallbackStock(err)
    if err then logger.warn("orbitreader: frontlight write failed, using stock:", err) end
    local fn = self.stock_fn
    self:close()
    UIManager:nextTick(function()
        if fn then
            pcall(fn)
        elseif Device.showLightDialog then
            pcall(Device.showLightDialog, Device)
        end
    end)
end

function LightCard:turnOff()
    local powerd = self.powerd
    local ok, err = pcall(function()
        if type(powerd.turnOffFrontlight) == "function" then
            powerd:turnOffFrontlight()
        else
            powerd:setIntensity(powerd.fl_min)
        end
        callResumeState(powerd)
    end)
    if not ok then self:_fallbackStock(err); return false end
    return true
end

function LightCard:turnOn()
    local powerd = self.powerd
    local ok, err = pcall(function()
        if type(powerd.turnOnFrontlight) == "function" then
            -- AndroidPowerD:turnOnFrontlightHW() returns false unconditionally;
            -- always re-read isFrontlightOn() rather than trusting return value.
            powerd:turnOnFrontlight()
        end
        if not readIsOn(powerd) then
            local span = powerd.fl_max - powerd.fl_min
            local target = (self.last_nonzero and self.last_nonzero > powerd.fl_min)
                and self.last_nonzero
                or math.max(powerd.fl_min + 1, round(powerd.fl_min + span * 0.25))
            target = Theme.clamp(target, powerd.fl_min + 1, powerd.fl_max)
            powerd:setIntensity(target)
        end
        callResumeState(powerd)
    end)
    if not ok then self:_fallbackStock(err); return false end
    return true
end

function LightCard:toggle()
    if readIsOn(self.powerd) then
        return self:turnOff()
    end
    return self:turnOn()
end

function LightCard:setBrightness(val)
    local powerd = self.powerd
    val = Theme.clamp(round(val), powerd.fl_min, powerd.fl_max)
    if val <= powerd.fl_min then
        return self:turnOff()
    end
    local ok, err = pcall(function()
        self.last_nonzero = val
        powerd:setIntensity(val)
        callResumeState(powerd)
    end)
    if not ok then self:_fallbackStock(err); return false end
    return true
end

function LightCard:stepBrightness(delta)
    local powerd = self.powerd
    local ok, cur = pcall(powerd.frontlightIntensity, powerd)
    if not ok or type(cur) ~= "number" then self:_fallbackStock(cur); return false end
    if delta > 0 and not readIsOn(powerd) then
        return self:turnOn()
    end
    return self:setBrightness(cur + delta)
end

function LightCard:stepWarmth(delta)
    if not self.has_warmth or delta == 0 then return false end
    local powerd = self.powerd
    local ok, err = pcall(function()
        local w_min, w_max = powerd.fl_warmth_min, powerd.fl_warmth_max
        local cur_ko = powerd:frontlightWarmth()
        local cur_nat = powerd:toNativeWarmth(cur_ko)
        local sign = delta > 0 and 1 or -1
        local nxt = Theme.clamp(cur_nat + delta, w_min, w_max)
        local nxt_ko = powerd:fromNativeWarmth(nxt)
        -- Wide-range (e.g. Android 0..255) rounding-stall guard.
        if nxt_ko == cur_ko and ((sign > 0 and cur_nat < w_max) or (sign < 0 and cur_nat > w_min)) then
            local target_ko = Theme.clamp(cur_ko + sign, 0, 100)
            nxt = Theme.clamp(powerd:toNativeWarmth(target_ko), w_min, w_max)
            nxt_ko = powerd:fromNativeWarmth(nxt)
        end
        powerd:setWarmth(nxt_ko)
        callResumeState(powerd)
    end)
    if not ok then
        logger.warn("orbitreader: warmth write failed:", err)
        self.has_warmth = false
        return false
    end
    return true
end

function LightCard:freeCard()
    if self.card and self.card.free then self.card:free() end
    self.card = nil
end

function LightCard:build()
    local prev_rect = self.card_rect and self.card_rect:copy() or nil
    self:freeCard()
    self.hits = {}

    local p = self.palette
    local powerd = self.powerd
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen.w, self.dimen.h = sw, sh
    local m = Theme.margin()
    local wide = Theme.metrics().LW >= 700
    local pad, pad_v = p.pad, px(14)
    local border = p.card_border
    local card_w, sx, bottom_gap, top_only
    if wide then
        card_w = math.min(px(500), sw - 2 * m)
        sx = math.floor((sw - card_w) / 2)
        bottom_gap = px(24)
        top_only = false
    else
        card_w, sx, bottom_gap, top_only = sw, 0, 0, true
    end
    local inner = card_w - 2 * (pad + border)
    local gap = px(10)

    local is_on = readIsOn(powerd)
    local ok_i, cur_fl = pcall(powerd.frontlightIntensity, powerd)
    cur_fl = (ok_i and type(cur_fl) == "number") and cur_fl or powerd.fl_min
    local span = math.max(1, powerd.fl_max - powerd.fl_min)
    local b_frac = is_on and Theme.clamp((cur_fl - powerd.fl_min) / span, 0, 1) or 0
    local b_step = math.max(1, math.floor(span / 20))
    local b_pct = is_on and round(b_frac * 100) or 0

    -- Header: Frontlight · On/Off · Stock… · ✕
    local title_grp = hgroup({
        Theme.icon("orbit.sun", px(20)),
        HorizontalSpan:new{ width = px(8) },
        Theme.text(_("Frontlight"), { s = 18, b = true, col = p.fg }),
    }, "center")
    local toggle_pill = Theme.pill{
        palette = p, hits = self.hits, h = 32, s = 12, pad_x = 12,
        label = is_on and _("On") or _("Off"),
        active = is_on,
        action = { kind = "toggle" },
    }
    local stock_pill = Theme.pill{
        palette = p, hits = self.hits, h = 32, s = 12, pad_x = 10,
        label = _("Stock…"), kind = "soft",
        action = { kind = "stock" },
    }
    local close_pill = Theme.pill{
        palette = p, hits = self.hits, h = 34, w = px(34), kind = "ghost",
        icon = "orbit.close", icon_size = 18,
        action = { kind = "close" },
    }
    local right_grp = hgroup({
        toggle_pill, HorizontalSpan:new{ width = px(6) },
        stock_pill, HorizontalSpan:new{ width = px(6) },
        close_pill,
    }, "center")
    local h_sp = math.max(gap, inner - title_grp:getSize().w - right_grp:getSize().w)
    local rows = {
        hgroup({ title_grp, HorizontalSpan:new{ width = h_sp }, right_grp }, "center"),
        VerticalSpan:new{ width = gap },
        Theme.divider(inner, p.divider),
        VerticalSpan:new{ width = gap },
    }

    -- Brightness row.
    local b_label = Theme.text(_("Brightness"), { s = 14, b = true, col = p.fg })
    local b_stepper = Theme.stepper{
        palette = p, hits = self.hits, h = 42, value_w = px(84), s = 14,
        value = is_on and (tostring(b_pct) .. "%") or _("Off"),
        progress = b_frac,
        minus_enabled = is_on and cur_fl > powerd.fl_min,
        plus_enabled = cur_fl < powerd.fl_max,
        on_minus = { kind = "brightness", delta = -b_step },
        on_plus = { kind = "brightness", delta = b_step },
    }
    local b_sp = math.max(gap, inner - b_label:getSize().w - b_stepper:getSize().w)
    table.insert(rows, hgroup({ b_label, HorizontalSpan:new{ width = b_sp }, b_stepper }, "center"))

    -- Warmth row (optional).
    if self.has_warmth then
        local ok_w, cur_ko = pcall(powerd.frontlightWarmth, powerd)
        if ok_w and type(cur_ko) == "number" then
            local w_span = math.max(1, powerd.fl_warmth_max - powerd.fl_warmth_min)
            local w_step = math.max(1, math.floor(w_span / 20))
            local w_frac = Theme.clamp(cur_ko / 100, 0, 1)
            local w_label = Theme.text(_("Warmth"), { s = 14, b = true, col = p.fg })
            local w_stepper = Theme.stepper{
                palette = p, hits = self.hits, h = 42, value_w = px(84), s = 14,
                value = tostring(round(cur_ko)) .. "%",
                progress = w_frac,
                minus_enabled = cur_ko > 0,
                plus_enabled = cur_ko < 100,
                on_minus = { kind = "warmth", delta = -w_step },
                on_plus = { kind = "warmth", delta = w_step },
            }
            local w_sp = math.max(gap, inner - w_label:getSize().w - w_stepper:getSize().w)
            table.insert(rows, VerticalSpan:new{ width = gap })
            table.insert(rows, hgroup({ w_label, HorizontalSpan:new{ width = w_sp }, w_stepper }, "center"))
        end
    end

    -- Presets row: Off · Dim · Reading · Bright.
    local presets = {
        { label = _("Off"), value = powerd.fl_min, active = not is_on },
        { label = _("Dim"), value = math.max(powerd.fl_min + 1, round(powerd.fl_min + span * 0.15)) },
        { label = _("Reading"), value = math.max(powerd.fl_min + 1, round(powerd.fl_min + span * 0.45)) },
        { label = _("Bright"), value = math.max(powerd.fl_min + 1, round(powerd.fl_min + span * 0.85)) },
    }
    local p_gap = px(6)
    local p_w = math.floor((inner - p_gap * (#presets - 1)) / #presets)
    local p_row = {}
    for i, pr in ipairs(presets) do
        if i > 1 then table.insert(p_row, HorizontalSpan:new{ width = p_gap }) end
        local is_active = pr.active or (is_on and i > 1 and math.abs(cur_fl - pr.value) <= math.max(1, math.floor(span * 0.05)))
        table.insert(p_row, Theme.pill{
            palette = p, hits = self.hits, h = 38, w = (i == #presets) and (inner - p_w * (#presets - 1) - p_gap * (#presets - 1)) or p_w,
            s = 12, pad_x = 6,
            label = pr.label,
            active = is_active == true,
            action = { kind = "preset", value = pr.value },
        })
    end
    table.insert(rows, VerticalSpan:new{ width = px(12) })
    table.insert(rows, hgroup(p_row, "center"))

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
        top_only = top_only,
        vgroup(rows, "left"),
    }
    local ch = self.card:getSize().h
    local sy = sh - ch - bottom_gap
    self.card_rect = Geom:new{ x = sx, y = sy, w = card_w, h = ch }
    return prev_rect, self.card_rect
end

function LightCard:refresh()
    if self._closed then return end
    local prev_rect, new_rect = self:build()
    if prev_rect and new_rect and prev_rect.x == new_rect.x and prev_rect.y == new_rect.y
        and prev_rect.w == new_rect.w and prev_rect.h == new_rect.h then
        UIManager:setDirty(self, "partial", new_rect, Theme.dither())
    else
        Theme.dirtyUnder(self.ui, prev_rect and prev_rect:combine(new_rect) or new_rect)
    end
end

function LightCard:paintTo(bb, x, y)
    x, y = x or 0, y or 0
    self.dimen = Geom:new{ x = x, y = y, w = Screen:getWidth(), h = Screen:getHeight() }
    if self.card and self.card_rect then
        self.card:paintTo(bb, x + self.card_rect.x, y + self.card_rect.y)
    end
end

function LightCard:onTap(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if not inside(self.card_rect, pos) then
        self:close()
        return true
    end
    local hit = Theme.findHit(self.hits, pos)
    if not (hit and hit.action) then return true end
    local a = hit.action
    if a.kind == "close" then
        self:close()
    elseif a.kind == "stock" then
        self:_fallbackStock(nil)
    elseif a.kind == "toggle" then
        if self:toggle() then self:refresh() end
    elseif a.kind == "brightness" then
        if self:stepBrightness(a.delta) then self:refresh() end
    elseif a.kind == "warmth" then
        self:stepWarmth(a.delta)
        self:refresh()
    elseif a.kind == "preset" then
        if self:setBrightness(a.value) then self:refresh() end
    end
    return true
end

function LightCard:onSwipe(_args, ges)
    if ges and ges.direction == "south" and inside(self.card_rect, ges.pos) then
        self:close()
    end
    return true
end

function LightCard:onClose()
    self:close()
    return true
end

function LightCard:close()
    if self._closed then return end
    self._closed = true
    local rect = self.card_rect and self.card_rect:copy() or nil
    if open_cards[self.ui] == self then open_cards[self.ui] = nil end
    UIManager:close(self)
    if self.ui then Theme.dirtyUnder(self.ui, rect) end
end

function LightCard:onCloseWidget()
    self:freeCard()
    if open_cards[self.ui] == self then open_cards[self.ui] = nil end
end

-- -------------------------------------------------------------- public API
function OrbitFrontlight.open(ui, plugin, stock_fn)
    local powerd, has_warmth = probePowerD()
    if not powerd then return nil end

    if plugin and plugin.closeAllSurfaces then
        pcall(plugin.closeAllSurfaces, plugin, "frontlight")
    else
        OrbitFrontlight.close(ui)
    end
    OrbitFrontlight.close(ui)

    local card = LightCard:new{
        ui = ui,
        plugin = plugin,
        powerd = powerd,
        has_warmth = has_warmth,
        palette = plugin and plugin:palette() or Theme.palette(),
        stock_fn = stock_fn,
    }
    open_cards[ui] = card
    UIManager:show(card)
    return card
end

function OrbitFrontlight.enable(ui, plugin)
    local dl = ui and ui.devicelistener
    if not dl or states[ui] then return end
    local ok, DeviceListener = pcall(require, "device/devicelistener")
    local cls_fn = ok and type(DeviceListener) == "table" and DeviceListener.onShowFlDialog or nil

    local st = {
        dl = dl,
        prev = rawget(dl, "onShowFlDialog"),
    }
    local function stockShow(this, ...)
        local fn = st.prev or cls_fn
        if type(fn) == "function" then return fn(this, ...) end
        if Device.showLightDialog then return Device:showLightDialog() end
    end
    st.shadow = function(this, ...)
        if plugin and plugin.active and plugin:getSetting("frontlight_card")
            and Device.hasFrontlight and Device:hasFrontlight() then
            local ok2, card = pcall(OrbitFrontlight.open, ui, plugin, function()
                return stockShow(this)
            end)
            if ok2 and card then return true end
            if not ok2 then logger.warn("orbitreader: frontlight card failed, using stock:", card) end
        end
        return stockShow(this, ...)
    end
    dl.onShowFlDialog = st.shadow
    states[ui] = st
end

function OrbitFrontlight.disable(ui)
    local st = states[ui]
    if not st then return end
    states[ui] = nil
    OrbitFrontlight.close(ui)
    if rawget(st.dl, "onShowFlDialog") == st.shadow then
        st.dl.onShowFlDialog = st.prev
    end
end

function OrbitFrontlight.isEnabled(ui)
    return states[ui] ~= nil
end

function OrbitFrontlight.close(ui)
    local c = open_cards[ui]
    if c then
        open_cards[ui] = nil
        c:close()
    end
end

function OrbitFrontlight.current(ui)
    return open_cards[ui]
end

return OrbitFrontlight
