--[[--
orbit_frontlight: BookOrbit-styled Brightness & Warmth sliders + driver bridge.

Supports:
  * "auto" (default): native KOReader PowerD when available; on Onyx Android
    devices where stock PowerD reports no frontlight/warmth (GenericController
    fallback), safely probes KOReader's bundled OnyxSdkLightsController /
    OnyxWarmthController via JNI reflection.
  * "powerd": native KOReader PowerD only.
  * "onyx_sdk": force org.koreader.launcher.device.lights.OnyxSdkLightsController.
  * "onyx_warmth": force org.koreader.launcher.device.lights.OnyxWarmthController.
  * "off": hide frontlight controls from OrbitOverlay and OrbitSysMenu.

Shadows `ui.devicelistener.onShowFlDialog` strictly at the instance level
(never patches the process-wide `Device.showLightDialog` singleton).
Provides a compact top-anchored floating card (`OrbitFrontlight.open`) AND a
reusable inline card builder (`OrbitFrontlight.buildInlineCard`) embedded at
the top of `OrbitSysMenu` -> `Device`.
]]

local Device = require("device")
local Event = require("ui/event")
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
local INK = Theme.INK
local px = Theme.px
local hgroup = OrbitList.hgroup
local vgroup = OrbitList.vgroup
local inside = OrbitList.inside

local OrbitFrontlight = {}

-- Optional injectable hooks for deterministic offline tests.
OrbitFrontlight._jni_bridge = nil -- function(class_key) -> controller table | nil, err
OrbitFrontlight._is_onyx_fn = nil -- function() -> boolean

local ONYX_CLASSES = {
    onyx_sdk = "org.koreader.launcher.device.lights.OnyxSdkLightsController",
    onyx_warmth = "org.koreader.launcher.device.lights.OnyxWarmthController",
}

local HIDDEN_API_HINT = _("Boox light access blocked: run adb shell settings put global hidden_api_policy 1 and restart KOReader.")

local states = setmetatable({}, { __mode = "k" })
local open_cards = setmetatable({}, { __mode = "k" })
local last_nonzero_pct = setmetatable({}, { __mode = "k" }) -- ui -> 1..100
local jni_cache = {} -- class_key -> { ctrl = table, err = string }

local function round(n)
    return math.floor(n + 0.5)
end

local function clampPct(v)
    return Theme.clamp(round(tonumber(v) or 0), 0, 100)
end

local function getDriverSetting(plugin)
    if plugin and plugin.getSetting then
        local d = plugin:getSetting("frontlight_driver")
        if type(d) == "string" and d ~= "" then return d end
    end
    return "auto"
end

local function cacheLastNonzero(ui, plugin, pct)
    if type(pct) == "number" and pct > 0 then
        local c = clampPct(pct)
        if ui then last_nonzero_pct[ui] = c end
        if plugin then plugin._fl_last_nonzero = c end
    end
end

local function readLastNonzero(ui, plugin)
    local v = (plugin and plugin._fl_last_nonzero) or (ui and last_nonzero_pct[ui])
    if type(v) == "number" and v > 0 then return clampPct(v) end
    return 40
end

local function broadcastFlChanged()
    if UIManager.broadcastEvent then
        pcall(UIManager.broadcastEvent, UIManager, Event:new("FrontlightStateChanged"))
    end
end

local function callResumeState(powerd)
    if powerd and type(powerd.updateResumeFrontlightState) == "function" then
        pcall(powerd.updateResumeFrontlightState, powerd)
    end
end

-- ---------------------------------------------------------- PowerD helpers
local function probePowerD()
    local ok_has, has_fl = pcall(function()
        return Device.hasFrontlight and Device:hasFrontlight() == true
    end)
    if not (ok_has and has_fl) then return nil, false end
    local ok, powerd = pcall(Device.getPowerDevice, Device)
    if not ok or type(powerd) ~= "table" then return nil, false end
    if type(powerd.fl_min) ~= "number" or type(powerd.fl_max) ~= "number" or powerd.fl_min >= powerd.fl_max then
        return nil, false
    end
    if type(powerd.frontlightIntensity) ~= "function" or type(powerd.setIntensity) ~= "function" then
        return nil, false
    end
    local ok_i, cur = pcall(powerd.frontlightIntensity, powerd)
    if not ok_i or type(cur) ~= "number" then return nil, false end

    local has_warmth = false
    local ok_nat, is_nat = pcall(function()
        return (Device.isWarmthSupported and Device:isWarmthSupported() == true)
            or (Device.hasNaturalLight and Device:hasNaturalLight() == true)
    end)
    if ok_nat and is_nat then
        local ok_w = type(powerd.frontlightWarmth) == "function"
            and type(powerd.setWarmth) == "function"
        if ok_w then
            local ok_r, w = pcall(powerd.frontlightWarmth, powerd)
            has_warmth = ok_r and type(w) == "number"
        end
    end
    return powerd, has_warmth
end

local function powerdIsOn(powerd)
    if type(powerd.isFrontlightOn) == "function" then
        local ok, on = pcall(powerd.isFrontlightOn, powerd)
        if ok then return on == true end
    end
    local ok, cur = pcall(powerd.frontlightIntensity, powerd)
    return ok and type(cur) == "number" and cur > powerd.fl_min
end

local function powerdBrightnessPct(powerd)
    if not powerdIsOn(powerd) then return 0 end
    local ok, cur = pcall(powerd.frontlightIntensity, powerd)
    if not ok or type(cur) ~= "number" then return 0 end
    local span = math.max(1, powerd.fl_max - powerd.fl_min)
    return clampPct((cur - powerd.fl_min) / span * 100)
end

local function powerdSetBrightnessPct(powerd, pct, ui, plugin)
    pct = clampPct(pct)
    if pct <= 0 then
        if type(powerd.turnOffFrontlight) == "function" then
            powerd:turnOffFrontlight()
        else
            powerd:setIntensity(powerd.fl_min)
        end
        callResumeState(powerd)
        broadcastFlChanged()
        return true
    end
    cacheLastNonzero(ui, plugin, pct)
    local span = math.max(1, powerd.fl_max - powerd.fl_min)
    local hw = Theme.clamp(round(powerd.fl_min + (pct / 100) * span), powerd.fl_min + 1, powerd.fl_max)
    if type(powerd.turnOnFrontlight) == "function" and not powerdIsOn(powerd) then
        pcall(powerd.turnOnFrontlight, powerd)
    end
    powerd:setIntensity(hw)
    callResumeState(powerd)
    broadcastFlChanged()
    return true
end

local function powerdWarmthPct(powerd)
    local ok, cur = pcall(powerd.frontlightWarmth, powerd)
    if not ok or type(cur) ~= "number" then return 0 end
    return clampPct(cur)
end

local function powerdSetWarmthPct(powerd, pct)
    pct = clampPct(pct)
    if type(powerd.toNativeWarmth) == "function" and type(powerd.fromNativeWarmth) == "function"
        and type(powerd.fl_warmth_min) == "number" and type(powerd.fl_warmth_max) == "number" then
        local cur_ko = powerd:frontlightWarmth()
        local nxt = Theme.clamp(powerd:toNativeWarmth(pct), powerd.fl_warmth_min, powerd.fl_warmth_max)
        local nxt_ko = powerd:fromNativeWarmth(nxt)
        -- Wide-range (e.g. Android 0..255) rounding-stall guard for 1% steps.
        if nxt_ko == cur_ko and pct ~= cur_ko then
            local sign = pct > cur_ko and 1 or -1
            local stepped = Theme.clamp(nxt + sign, powerd.fl_warmth_min, powerd.fl_warmth_max)
            nxt_ko = powerd:fromNativeWarmth(stepped)
        end
        powerd:setWarmth(nxt_ko)
    else
        powerd:setWarmth(pct)
    end
    callResumeState(powerd)
    broadcastFlChanged()
    return true
end

-- ------------------------------------------------------- Onyx JNI bridge
local function isOnyxAndroid()
    if OrbitFrontlight._is_onyx_fn then
        local ok, res = pcall(OrbitFrontlight._is_onyx_fn)
        return ok and res == true
    end
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if not (ok_a and is_android) then return false end
    local ok_p, android = pcall(require, "android")
    if not (ok_p and type(android) == "table" and type(android.prop) == "table") then return false end
    local mfg = tostring(android.prop.manufacturer or android.prop.brand or ""):lower()
    local model = tostring(android.prop.model or android.prop.product or ""):lower()
    return mfg:find("onyx", 1, true) ~= nil or model:find("boox", 1, true) ~= nil
end

local function isHiddenApiError(err)
    local s = tostring(err or ""):lower()
    return s:find("hidden", 1, true) ~= nil
        or s:find("denied", 1, true) ~= nil
        or s:find("securityexception", 1, true) ~= nil
        or s:find("nosuchmethod", 1, true) ~= nil
        or s:find("illegalaccess", 1, true) ~= nil
        or s:find("reflect", 1, true) ~= nil
        or s:find("classnotfound", 1, true) ~= nil
end

--- Reflectively binds KOReader's bundled Android LightsInterface implementation
--- (`OnyxSdkLightsController` / `OnyxWarmthController`) so signatures always match
--- the installed APK. Never raises uncaught errors.
local function createAndroidJniController(class_key)
    local class_name = ONYX_CLASSES[class_key]
    if not class_name then return nil, "unknown onyx driver" end
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if not (ok_a and is_android) then return nil, "not android" end

    local ok_req, android = pcall(require, "android")
    if not (ok_req and type(android) == "table" and android.jni and android.app and android.app.activity) then
        return nil, "android jni unavailable"
    end

    local ok_ctx, ctrl_or_err, err_out = pcall(function()
        local vm = android.app.activity.vm
        local jni_cls_name = class_name:gsub("%.", "/")
        local result_ctrl, result_err
        android.jni:context(vm, function(jni)
            local cls = jni:findClass(jni_cls_name)
            if not cls then
                result_err = "ClassNotFound: " .. class_name
                return
            end
            local ctor = jni:getMethodID(cls, "<init>", "()V")
            if not ctor then
                result_err = "NoSuchMethod: <init>()V"
                return
            end
            local obj = jni.env[0].NewObject(jni.env, cls, ctor)
            if obj == nil then
                result_err = "Failed to instantiate " .. class_name
                return
            end
            local gref = jni.env[0].NewGlobalRef(jni.env, obj)

            -- Inspect LightsInterface methods reflectively.
            local function callInt(name, default)
                local ok_m, v = pcall(function()
                    local m = jni:getMethodID(cls, name, "()I")
                    if not m then error("NoSuchMethod: " .. name) end
                    return tonumber(jni.env[0].CallIntMethod(jni.env, gref, m))
                end)
                if ok_m and type(v) == "number" then return v end
                return default
            end

            local function callBool(name, default)
                local ok_m, v = pcall(function()
                    local m = jni:getMethodID(cls, name, "()Z")
                    if not m then error("NoSuchMethod: " .. name) end
                    return jni.env[0].CallBooleanMethod(jni.env, gref, m) == 1
                end)
                if ok_m then return v end
                return default
            end

            local function makeIntSetter(name)
                return function(activity_arg, val)
                    local ok_m, set_err = pcall(function()
                        android.jni:context(vm, function(j)
                            local m = j:getMethodID(cls, name, "(Landroid/app/Activity;I)V")
                            if m then
                                j.env[0].CallVoidMethod(j.env, gref, m, activity_arg, val)
                                return
                            end
                            local m1 = j:getMethodID(cls, name, "(I)V")
                            if m1 then
                                j.env[0].CallVoidMethod(j.env, gref, m1, val)
                                return
                            end
                            error("NoSuchMethod: " .. name)
                        end)
                    end)
                    if not ok_m then error(set_err, 0) end
                end
            end

            local min_b = callInt("getMinBrightness", 0)
            local max_b = callInt("getMaxBrightness", 255)
            local min_w = callInt("getMinWarmth", 0)
            local max_w = callInt("getMaxWarmth", 255)
            local has_w = callBool("hasWarmth", class_key == "onyx_warmth" or max_w > min_w)
            local set_b = makeIntSetter("setBrightness")
            local set_w = makeIntSetter("setWarmth")
            local activity = android.app.activity

            result_ctrl = {
                name = class_key,
                min_brightness = min_b,
                max_brightness = (max_b > min_b) and max_b or 255,
                min_warmth = min_w,
                max_warmth = (max_w > min_w) and max_w or 255,
                hasWarmth = function() return has_w end,
                getBrightness = function()
                    local v = nil
                    android.jni:context(vm, function(j)
                        local m = j:getMethodID(cls, "getBrightness", "(Landroid/app/Activity;)I")
                        if m then
                            v = tonumber(j.env[0].CallIntMethod(j.env, gref, m, activity))
                            return
                        end
                        local m0 = j:getMethodID(cls, "getBrightness", "()I")
                        if m0 then
                            v = tonumber(j.env[0].CallIntMethod(j.env, gref, m0))
                        end
                    end)
                    return v or 0
                end,
                setBrightness = function(_self, hw_val)
                    set_b(activity, round(hw_val))
                end,
                getWarmth = function()
                    local v = nil
                    android.jni:context(vm, function(j)
                        local m = j:getMethodID(cls, "getWarmth", "(Landroid/app/Activity;)I")
                        if m then
                            v = tonumber(j.env[0].CallIntMethod(j.env, gref, m, activity))
                            return
                        end
                        local m0 = j:getMethodID(cls, "getWarmth", "()I")
                        if m0 then
                            v = tonumber(j.env[0].CallIntMethod(j.env, gref, m0))
                        end
                    end)
                    return v or 0
                end,
                setWarmth = function(_self, hw_val)
                    set_w(activity, round(hw_val))
                end,
            }
        end)
        return result_ctrl, result_err
    end)

    if not ok_ctx then
        return nil, tostring(ctrl_or_err)
    end
    if not ctrl_or_err then
        return nil, tostring(err_out or "onyx jni probe failed")
    end
    return ctrl_or_err, nil
end

local function probeOnyxController(class_key)
    if OrbitFrontlight._jni_bridge then
        local ok, ctrl, err = pcall(OrbitFrontlight._jni_bridge, class_key)
        if ok and type(ctrl) == "table" then return ctrl, nil end
        local msg = tostring(ok and err or ctrl or "jni error")
        return nil, isHiddenApiError(msg) and HIDDEN_API_HINT or msg
    end
    if jni_cache[class_key] then
        return jni_cache[class_key].ctrl, jni_cache[class_key].err
    end
    local ctrl, err = createAndroidJniController(class_key)
    if not ctrl and isHiddenApiError(err) then
        err = HIDDEN_API_HINT
    end
    jni_cache[class_key] = { ctrl = ctrl, err = err }
    return ctrl, err
end

function OrbitFrontlight._clearCache()
    jni_cache = {}
end

local function ctrlToPct(val, min_v, max_v)
    min_v = tonumber(min_v) or 0
    max_v = tonumber(max_v) or 255
    local span = math.max(1, max_v - min_v)
    return clampPct(((tonumber(val) or min_v) - min_v) / span * 100)
end

local function pctToCtrl(pct, min_v, max_v)
    min_v = tonumber(min_v) or 0
    max_v = tonumber(max_v) or 255
    local span = math.max(1, max_v - min_v)
    return Theme.clamp(round(min_v + (clampPct(pct) / 100) * span), min_v, max_v)
end

-- Resolves active brightness & warmth backends according to `frontlight_driver`.
local function resolveDriver(plugin)
    local mode = getDriverSetting(plugin)
    if mode == "off" then
        return { mode = "off" }
    end

    if mode == "powerd" then
        local pd, pd_w = probePowerD()
        if not pd then return { mode = "none" } end
        return { mode = "powerd", b_kind = "powerd", powerd = pd, w_kind = pd_w and "powerd" or nil }
    end

    if mode == "onyx_sdk" or mode == "onyx_warmth" then
        local ctrl, err = probeOnyxController(mode)
        if not ctrl then return { mode = mode, hint = err } end
        local has_w = false
        if type(ctrl.hasWarmth) == "function" then
            local ok_w, hw = pcall(ctrl.hasWarmth, ctrl)
            has_w = ok_w and hw == true
        else
            has_w = (ctrl.max_warmth or 255) > (ctrl.min_warmth or 0)
        end
        return { mode = mode, b_kind = "onyx", onyx = ctrl, w_kind = has_w and "onyx" or nil }
    end

    -- "auto": prefer native PowerD; on Onyx Android fall back safely via JNI.
    local pd, pd_w = probePowerD()
    local hint = nil
    local onyx_ctrl = nil
    local onyx_w = false
    if (not pd or not pd_w) and isOnyxAndroid() then
        local c, err = probeOnyxController("onyx_sdk")
        if not c then
            local c2, err2 = probeOnyxController("onyx_warmth")
            c, err = c2, err2 or err
        end
        if c then
            onyx_ctrl = c
            if type(c.hasWarmth) == "function" then
                local ok_w, hw = pcall(c.hasWarmth, c)
                onyx_w = ok_w and hw == true
            else
                onyx_w = (c.max_warmth or 255) > (c.min_warmth or 0)
            end
        else
            hint = err
        end
    end

    local b_kind = pd and "powerd" or (onyx_ctrl and "onyx" or nil)
    local w_kind = pd_w and "powerd" or (onyx_w and "onyx" or nil)
    if not b_kind then
        return { mode = "auto", hint = hint }
    end
    return {
        mode = (b_kind == "onyx" and onyx_ctrl and onyx_ctrl.name) or "powerd",
        b_kind = b_kind,
        powerd = pd,
        onyx = onyx_ctrl,
        w_kind = w_kind,
        hint = (not w_kind) and hint or nil,
    }
end

-- -------------------------------------------------------------- public API
function OrbitFrontlight.isAvailable(ui, plugin)
    local _ = ui
    local drv = resolveDriver(plugin)
    return drv.b_kind ~= nil or drv.hint ~= nil
end

function OrbitFrontlight.getState(ui, plugin)
    local drv = resolveDriver(plugin)
    if not drv.b_kind then
        return {
            available = false,
            driver = drv.mode,
            is_on = false,
            brightness_pct = 0,
            has_warmth = false,
            warmth_pct = 0,
            hint = drv.hint,
        }
    end
    local is_on, b_pct = false, 0
    if drv.b_kind == "powerd" then
        is_on = powerdIsOn(drv.powerd)
        b_pct = powerdBrightnessPct(drv.powerd)
    elseif drv.b_kind == "onyx" then
        local ok_b, hw = pcall(drv.onyx.getBrightness, drv.onyx)
        if ok_b and type(hw) == "number" then
            b_pct = ctrlToPct(hw, drv.onyx.min_brightness, drv.onyx.max_brightness)
            is_on = b_pct > 0
        end
    end
    if is_on and b_pct > 0 then cacheLastNonzero(ui, plugin, b_pct) end

    local has_w, w_pct = false, 0
    if drv.w_kind == "powerd" then
        has_w = true
        w_pct = powerdWarmthPct(drv.powerd)
    elseif drv.w_kind == "onyx" and drv.onyx then
        local ok_w, hw = pcall(drv.onyx.getWarmth, drv.onyx)
        if ok_w and type(hw) == "number" then
            has_w = true
            w_pct = ctrlToPct(hw, drv.onyx.min_warmth, drv.onyx.max_warmth)
        end
    end
    return {
        available = true,
        driver = drv.mode,
        is_on = is_on,
        brightness_pct = b_pct,
        has_warmth = has_w,
        warmth_pct = w_pct,
        hint = drv.hint,
    }
end

function OrbitFrontlight.setBrightnessPct(ui, plugin, pct)
    local drv = resolveDriver(plugin)
    pct = clampPct(pct)
    if drv.b_kind == "powerd" then
        local ok, err = pcall(powerdSetBrightnessPct, drv.powerd, pct, ui, plugin)
        if not ok then logger.warn("orbitreader: powerd setBrightness failed:", err) end
        return ok
    elseif drv.b_kind == "onyx" then
        local ok, err = pcall(function()
            if pct > 0 then cacheLastNonzero(ui, plugin, pct) end
            local hw = pctToCtrl(pct, drv.onyx.min_brightness, drv.onyx.max_brightness)
            drv.onyx:setBrightness(hw)
            broadcastFlChanged()
        end)
        if not ok then logger.warn("orbitreader: onyx setBrightness failed:", err) end
        return ok
    end
    return false
end

function OrbitFrontlight.setWarmthPct(ui, plugin, pct)
    local _ = ui
    local drv = resolveDriver(plugin)
    pct = clampPct(pct)
    if drv.w_kind == "powerd" then
        local ok, err = pcall(powerdSetWarmthPct, drv.powerd, pct)
        if not ok then logger.warn("orbitreader: powerd setWarmth failed:", err) end
        return ok
    elseif drv.w_kind == "onyx" and drv.onyx then
        local ok, err = pcall(function()
            local hw = pctToCtrl(pct, drv.onyx.min_warmth, drv.onyx.max_warmth)
            drv.onyx:setWarmth(hw)
            broadcastFlChanged()
        end)
        if not ok then logger.warn("orbitreader: onyx setWarmth failed:", err) end
        return ok
    end
    return false
end

function OrbitFrontlight.turnOff(ui, plugin)
    local st = OrbitFrontlight.getState(ui, plugin)
    if st.is_on and st.brightness_pct > 0 then
        cacheLastNonzero(ui, plugin, st.brightness_pct)
    end
    return OrbitFrontlight.setBrightnessPct(ui, plugin, 0)
end

function OrbitFrontlight.turnOn(ui, plugin)
    local drv = resolveDriver(plugin)
    if drv.b_kind == "powerd" then
        local ok, err = pcall(function()
            if type(drv.powerd.turnOnFrontlight) == "function" then
                drv.powerd:turnOnFrontlight()
            end
            if not powerdIsOn(drv.powerd) then
                powerdSetBrightnessPct(drv.powerd, readLastNonzero(ui, plugin), ui, plugin)
            else
                callResumeState(drv.powerd)
                broadcastFlChanged()
            end
        end)
        if not ok then logger.warn("orbitreader: powerd turnOn failed:", err) end
        return ok
    elseif drv.b_kind == "onyx" then
        return OrbitFrontlight.setBrightnessPct(ui, plugin, readLastNonzero(ui, plugin))
    end
    return false
end

function OrbitFrontlight.toggle(ui, plugin)
    local st = OrbitFrontlight.getState(ui, plugin)
    if not st.available then return false end
    if st.is_on then
        return OrbitFrontlight.turnOff(ui, plugin)
    end
    return OrbitFrontlight.turnOn(ui, plugin)
end

function OrbitFrontlight.stepBrightness(ui, plugin, delta)
    local st = OrbitFrontlight.getState(ui, plugin)
    if not st.available then return false end
    if delta > 0 and not st.is_on then
        return OrbitFrontlight.setBrightnessPct(ui, plugin, math.max(5, delta))
    end
    return OrbitFrontlight.setBrightnessPct(ui, plugin, st.brightness_pct + delta)
end

function OrbitFrontlight.stepWarmth(ui, plugin, delta)
    local st = OrbitFrontlight.getState(ui, plugin)
    if not (st.available and st.has_warmth) then return false end
    return OrbitFrontlight.setWarmthPct(ui, plugin, st.warmth_pct + delta)
end

function OrbitFrontlight.pctFromTrackPos(track_wgt, x)
    local d = track_wgt and track_wgt.dimen
    if not (d and d.w and d.w > 0 and type(x) == "number") then return nil end
    return clampPct((x - d.x) / d.w * 100)
end

--- Builds a compact BookOrbit frontlight card (`[On / Off]` + interactive
--- Brightness & Warmth sliders + optional hidden_api_policy hint). Shared by
--- both `OrbitFrontlight` top floating popover and `OrbitSysMenu` -> `Device`.
function OrbitFrontlight.buildInlineCard(ui, plugin, width, p, hits, tracks, opts)
    opts = opts or {}
    local st = opts.state or OrbitFrontlight.getState(ui, plugin)
    if not st.available and not st.hint then return nil end
    local border = (p.style == "soft") and 0 or Theme.line()
    local pad_h, pad_v = px(14), px(12)
    local inner = width - 2 * (pad_h + border)
    local rows = {}

    local title_grp = hgroup({
        Theme.icon("orbit.sun", px(18)),
        HorizontalSpan:new{ width = px(7) },
        Theme.text(_("Frontlight"), { s = opts.title_size or 15, b = true, col = p.fg }),
    }, "center")
    local right_items = {}
    if st.available then
        table.insert(right_items, Theme.pill{
            palette = p, hits = hits, h = 30, s = 12, pad_x = 12,
            label = st.is_on and _("On") or _("Off"),
            active = st.is_on,
            action = { kind = "fl_toggle" },
        })
    end
    if opts.show_close then
        if #right_items > 0 then table.insert(right_items, HorizontalSpan:new{ width = px(6) }) end
        table.insert(right_items, Theme.pill{
            palette = p, hits = hits, h = 32, w = px(32), kind = "ghost",
            icon = "orbit.close", icon_size = 18,
            action = { kind = "fl_close" },
        })
    end
    local right_grp = hgroup(right_items, "center")
    local sp = math.max(px(6), inner - title_grp:getSize().w - right_grp:getSize().w)
    table.insert(rows, hgroup({ title_grp, HorizontalSpan:new{ width = sp }, right_grp }, "center"))

    if st.available then
        local b_pct = opts.preview_brightness or st.brightness_pct
        local b_on = (opts.preview_brightness ~= nil and opts.preview_brightness > 0) or st.is_on
        table.insert(rows, VerticalSpan:new{ width = px(10) })
        table.insert(rows, Theme.sliderRow{
            w = inner,
            label = _("Brightness"),
            value_text = b_on and (tostring(b_pct) .. "%") or _("Off"),
            frac = b_on and (b_pct / 100) or 0,
            palette = p,
            hits = hits,
            tracks = tracks,
            kind = "brightness",
            minus_enabled = b_on and b_pct > 0,
            plus_enabled = b_pct < 100,
            on_minus = { kind = "fl_step", target = "brightness", delta = -5, edge = 0 },
            on_plus = { kind = "fl_step", target = "brightness", delta = 5, edge = 100 },
            on_track = { kind = "fl_track", target = "brightness" },
        })
        if st.has_warmth then
            local w_pct = opts.preview_warmth or st.warmth_pct
            table.insert(rows, VerticalSpan:new{ width = px(10) })
            table.insert(rows, Theme.sliderRow{
                w = inner,
                label = _("Warmth"),
                value_text = tostring(w_pct) .. "%",
                frac = w_pct / 100,
                palette = p,
                hits = hits,
                tracks = tracks,
                kind = "warmth",
                minus_enabled = w_pct > 0,
                plus_enabled = w_pct < 100,
                on_minus = { kind = "fl_step", target = "warmth", delta = -5, edge = 0 },
                on_plus = { kind = "fl_step", target = "warmth", delta = 5, edge = 100 },
                on_track = { kind = "fl_track", target = "warmth" },
            })
        end
    end

    if st.hint and st.hint ~= "" then
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        table.insert(rows, Theme.text(st.hint, { s = 11, col = p.muted, max_w = inner }))
    end

    return Theme.RoundedBox:new{
        width = width,
        radius = px(12),
        bg = (p.style == "soft") and INK.ge or p.card_bg,
        border = border,
        border_col = INK.g8,
        padding_h = pad_h,
        padding_v = pad_v,
        align = "left",
        valign = "top",
        vgroup(rows, "left"),
    }
end

-- --------------------------------------------------- top floating popover
local LightCard = InputContainer:extend{
    covers_fullscreen = false,
    ui = nil,
    plugin = nil,
    palette = nil,
    card = nil,
    card_rect = nil,
    hits = nil,
    tracks = nil,
    _closed = false,
    _scrub_target = nil,
    _preview_brightness = nil,
    _preview_warmth = nil,
}

function LightCard:init()
    self.palette = self.palette or Theme.palette()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self.hits = {}
    self.tracks = {}

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        Pan = { GestureRange:new{ ges = "pan", range = self.dimen } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back }, doc = "close" },
        }
    end
    self:build()
end

function LightCard:freeCard()
    if self.card and self.card.free then self.card:free() end
    self.card = nil
end

function LightCard:build()
    local prev_rect = self.card_rect and self.card_rect:copy() or nil
    self:freeCard()
    self.hits = {}
    self.tracks = {}

    local p = self.palette
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen.w, self.dimen.h = sw, sh
    local m = Theme.margin()
    local card_w = math.min(sw - 2 * m, px(520))
    local sx = math.floor((sw - card_w) / 2)
    local sy = math.max(m, px(12))

    local inner_card = OrbitFrontlight.buildInlineCard(self.ui, self.plugin, card_w, p, self.hits, self.tracks, {
        title_size = 17,
        show_close = true,
        preview_brightness = self._preview_brightness,
        preview_warmth = self._preview_warmth,
    })
    if not inner_card then
        self.card_rect = Geom:new{ x = sx, y = sy, w = card_w, h = 0 }
        return prev_rect, self.card_rect
    end
    -- Upgrade outer popover radius to match BookOrbit floating cards.
    inner_card.radius = p.sheet_radius
    inner_card.border = p.card_border
    inner_card.border_col = p.card_border_col
    inner_card.bg = p.card_bg
    self.card = inner_card
    local ch = self.card:getSize().h
    self.card_rect = Geom:new{ x = sx, y = sy, w = card_w, h = ch }
    return prev_rect, self.card_rect
end

function LightCard:refresh(mode)
    if self._closed then return end
    local prev_rect, new_rect = self:build()
    if prev_rect and new_rect and prev_rect.x == new_rect.x and prev_rect.y == new_rect.y
        and prev_rect.w == new_rect.w and prev_rect.h == new_rect.h then
        UIManager:setDirty(self, mode or "partial", new_rect, Theme.dither())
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

function LightCard:_applyTrack(target, pos_x)
    local pct = OrbitFrontlight.pctFromTrackPos(self.tracks[target], pos_x)
    if pct == nil then return false end
    if target == "brightness" then
        return OrbitFrontlight.setBrightnessPct(self.ui, self.plugin, pct)
    elseif target == "warmth" then
        return OrbitFrontlight.setWarmthPct(self.ui, self.plugin, pct)
    end
    return false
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
    if a.kind == "fl_close" then
        self:close()
    elseif a.kind == "fl_toggle" then
        OrbitFrontlight.toggle(self.ui, self.plugin)
        self:refresh()
    elseif a.kind == "fl_step" then
        if a.target == "brightness" then
            OrbitFrontlight.stepBrightness(self.ui, self.plugin, a.delta)
        elseif a.target == "warmth" then
            OrbitFrontlight.stepWarmth(self.ui, self.plugin, a.delta)
        end
        self:refresh()
    elseif a.kind == "fl_track" then
        self:_applyTrack(a.target, pos.x)
        self:refresh()
    end
    return true
end

function LightCard:onHold(_args, ges)
    local pos = ges and ges.pos
    if not (pos and inside(self.card_rect, pos)) then return true end
    local hit = Theme.findHit(self.hits, pos)
    if not (hit and hit.action) then return true end
    local a = hit.action
    if a.kind == "fl_step" and a.edge ~= nil then
        if a.target == "brightness" then
            OrbitFrontlight.setBrightnessPct(self.ui, self.plugin, a.edge)
        elseif a.target == "warmth" then
            OrbitFrontlight.setWarmthPct(self.ui, self.plugin, a.edge)
        end
        self:refresh()
    end
    return true
end

function LightCard:onPan(_args, ges)
    local pos = ges and ges.pos
    if not pos then return true end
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
    local pct = OrbitFrontlight.pctFromTrackPos(self.tracks[self._scrub_target], pos.x)
    if pct ~= nil then
        if self._scrub_target == "brightness" and pct ~= self._preview_brightness then
            self._preview_brightness = pct
            self:refresh("fast")
        elseif self._scrub_target == "warmth" and pct ~= self._preview_warmth then
            self._preview_warmth = pct
            self:refresh("fast")
        end
    end
    return true
end

function LightCard:onPanRelease(_args, ges)
    if self._scrub_target then
        local target = self._scrub_target
        self._scrub_target = nil
        local pos_x = ges and ges.pos and ges.pos.x
        local pct = (target == "brightness" and self._preview_brightness) or (target == "warmth" and self._preview_warmth)
        self._preview_brightness = nil
        self._preview_warmth = nil
        if pct ~= nil then
            if target == "brightness" then
                OrbitFrontlight.setBrightnessPct(self.ui, self.plugin, pct)
            else
                OrbitFrontlight.setWarmthPct(self.ui, self.plugin, pct)
            end
        elseif pos_x then
            self:_applyTrack(target, pos_x)
        end
        self:refresh()
    end
    return true
end

function LightCard:onSwipe(_args, ges)
    if ges and ges.direction == "north" and inside(self.card_rect, ges.pos) then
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

-- ------------------------------------------------------- public lifecycle
function OrbitFrontlight.open(ui, plugin)
    if not OrbitFrontlight.isAvailable(ui, plugin) then return nil end
    if plugin and plugin.closeAllSurfaces then
        pcall(plugin.closeAllSurfaces, plugin, "frontlight")
    else
        OrbitFrontlight.close(ui)
    end
    OrbitFrontlight.close(ui)

    local card = LightCard:new{
        ui = ui,
        plugin = plugin,
        palette = plugin and plugin:palette() or Theme.palette(),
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
            and OrbitFrontlight.isAvailable(ui, plugin) then
            local ok2, card = pcall(OrbitFrontlight.open, ui, plugin)
            if ok2 and card then return true end
            if not ok2 then logger.warn("orbitreader: frontlight card failed, using fallback:", card) end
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
