--[[--
orbit_frontlight: BookOrbit-styled Brightness & Warmth sliders + driver bridge.

Supports:
  * "auto" (default): native KOReader PowerD when available; on Onyx Android
    devices where stock PowerD reports no frontlight/warmth (GenericController
    fallback), safely probes KOReader's bundled OnyxColorController ->
    OnyxWarmthController -> OnyxSdkLightsController (plus direct
    android.onyx.hardware.DeviceController fallback) via Activity ClassLoader
    JNI reflection.
  * "powerd": native KOReader PowerD only.
  * "onyx_color": force org.koreader.launcher.device.lights.OnyxColorController.
  * "onyx_warmth": force org.koreader.launcher.device.lights.OnyxWarmthController.
  * "onyx_sdk": force org.koreader.launcher.device.lights.OnyxSdkLightsController.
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
OrbitFrontlight._hidden_api_probe = nil -- function() -> { policy = int, dc_unlocked = bool, can_write_settings = bool }

local ONYX_CLASSES = {
    onyx_ctm = "org.koreader.launcher.device.lights.OnyxCtmController",
    onyx_sdk = "org.koreader.launcher.device.lights.OnyxSdkLightsController",
    onyx_warmth = "org.koreader.launcher.device.lights.OnyxWarmthController",
    onyx_adb = "org.koreader.launcher.device.lights.OnyxAdbLightsController",
    onyx_color = "org.koreader.launcher.device.lights.OnyxColorController", -- legacy Nova 3 Color cold-only sysfs
}
-- Legacy cold-only OnyxColorController is intentionally excluded from auto probing.
local ONYX_AUTO_ORDER = { "onyx_ctm", "onyx_sdk", "onyx_warmth", "onyx_adb" }
local ONYX_DEVICE_CONTROLLER = "android.onyx.hardware.DeviceController"

local HIDDEN_API_HINT = _('Run "adb shell settings put global hidden_api_policy 1" via USB to unlock Boox frontlight.')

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

local function clearPendingException(jni)
    local env = jni and jni.env and jni.env[0]
    if env and env.ExceptionCheck and env.ExceptionClear then
        local ok, has_ex = pcall(env.ExceptionCheck, jni.env)
        if ok and has_ex and has_ex ~= 0 then
            pcall(env.ExceptionClear, jni.env)
            return true
        end
    end
    return false
end

local function deleteLocalRef(jni, ref)
    local env = jni and jni.env and jni.env[0]
    if env and env.DeleteLocalRef and ref ~= nil then
        pcall(env.DeleteLocalRef, jni.env, ref)
    end
end

local function loadClassWithActivityLoader(jni, activity_clazz, dot_class_name)
    local env = jni and jni.env and jni.env[0]
    if not (env and activity_clazz) then return nil, "jni env unavailable" end
    local loader = nil
    if type(jni.callObjectMethod) == "function" then
        local ok_l, res = pcall(jni.callObjectMethod, jni, activity_clazz, "getClassLoader", "()Ljava/lang/ClassLoader;")
        if ok_l then loader = res end
    elseif env.GetObjectClass and env.GetMethodID and env.CallObjectMethod then
        local act_cls = env.GetObjectClass(jni.env, activity_clazz)
        local mid_gl = act_cls and env.GetMethodID(jni.env, act_cls, "getClassLoader", "()Ljava/lang/ClassLoader;")
        if mid_gl then loader = env.CallObjectMethod(jni.env, activity_clazz, mid_gl) end
        deleteLocalRef(jni, act_cls)
    end
    if clearPendingException(jni) or not loader then
        deleteLocalRef(jni, loader)
        return nil, "getClassLoader failed"
    end
    local loader_cls = env.GetObjectClass and env.GetObjectClass(jni.env, loader) or nil
    local mid_load = loader_cls and env.GetMethodID
        and env.GetMethodID(jni.env, loader_cls, "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;")
        or nil
    deleteLocalRef(jni, loader_cls)
    if clearPendingException(jni) or not mid_load then
        deleteLocalRef(jni, loader)
        return nil, "loadClass method unavailable"
    end
    local jstr = env.NewStringUTF and env.NewStringUTF(jni.env, dot_class_name) or nil
    if clearPendingException(jni) or not jstr then
        deleteLocalRef(jni, loader)
        return nil, "NewStringUTF failed"
    end
    local loaded_cls = env.CallObjectMethod(jni.env, loader, mid_load, jstr)
    deleteLocalRef(jni, jstr)
    deleteLocalRef(jni, loader)
    if clearPendingException(jni) or not loaded_cls then
        deleteLocalRef(jni, loaded_cls)
        return nil, "ClassNotFound: " .. dot_class_name
    end
    local global_cls = loaded_cls
    if env.NewGlobalRef then
        local gref = env.NewGlobalRef(jni.env, loaded_cls)
        deleteLocalRef(jni, loaded_cls)
        if clearPendingException(jni) or not gref then
            return nil, "NewGlobalRef failed"
        end
        global_cls = gref
    end
    return global_cls, nil
end

--- Reflectively reads method name -> { param_count = N, is_static = bool }
--- from a Java Class via `Class.getMethods()`, avoiding blind JNI signature guesses.
local function inspectClassMethods(jni, cls)
    local env = jni and jni.env and jni.env[0]
    local methods = {}
    if not (env and env.GetObjectClass and env.GetMethodID and env.CallObjectMethod
        and env.GetArrayLength and env.GetObjectArrayElement) then
        return methods
    end
    local ok = pcall(function()
        local cls_cls = env.GetObjectClass(jni.env, cls)
        local mid_gm = cls_cls and env.GetMethodID(jni.env, cls_cls, "getMethods", "()[Ljava/lang/reflect/Method;")
        deleteLocalRef(jni, cls_cls)
        if clearPendingException(jni) or not mid_gm then return end
        local arr = env.CallObjectMethod(jni.env, cls, mid_gm)
        if clearPendingException(jni) or not arr then return end
        local count = tonumber(env.GetArrayLength(jni.env, arr)) or 0
        for i = 0, count - 1 do
            local m_obj = env.GetObjectArrayElement(jni.env, arr, i)
            if clearPendingException(jni) then break end
            if m_obj then
                local m_cls = env.GetObjectClass(jni.env, m_obj)
                local mid_name = m_cls and env.GetMethodID(jni.env, m_cls, "getName", "()Ljava/lang/String;")
                local mid_params = m_cls and env.GetMethodID(jni.env, m_cls, "getParameterTypes", "()[Ljava/lang/Class;")
                deleteLocalRef(jni, m_cls)
                if not clearPendingException(jni) and mid_name and mid_params then
                    local jname = env.CallObjectMethod(jni.env, m_obj, mid_name)
                    local params_arr = env.CallObjectMethod(jni.env, m_obj, mid_params)
                    if not clearPendingException(jni) and jname and params_arr then
                        local cname_ptr = env.GetStringUTFChars and env.GetStringUTFChars(jni.env, jname, nil)
                        local mname = nil
                        if cname_ptr then
                            if type(cname_ptr) == "string" then
                                mname = cname_ptr
                            else
                                local ok_f, ffi = pcall(require, "ffi")
                                if ok_f and ffi and ffi.string then mname = ffi.string(cname_ptr) end
                            end
                            if env.ReleaseStringUTFChars then
                                pcall(env.ReleaseStringUTFChars, jni.env, jname, cname_ptr)
                            end
                        end
                        local pcount = tonumber(env.GetArrayLength(jni.env, params_arr)) or 0
                        if mname then
                            methods[mname] = methods[mname] or {}
                            methods[mname][pcount] = true
                        end
                    end
                    deleteLocalRef(jni, jname)
                    deleteLocalRef(jni, params_arr)
                else
                    clearPendingException(jni)
                end
                deleteLocalRef(jni, m_obj)
            end
        end
        deleteLocalRef(jni, arr)
    end)
    if not ok then clearPendingException(jni) end
    return methods
end

local function createDeviceControllerFallback(jni, vm, android)
    local cls, cls_err = loadClassWithActivityLoader(jni, android.app.activity.clazz, ONYX_DEVICE_CONTROLLER)
    if not cls then return nil, cls_err end
    local env = jni.env[0]
    local methods = inspectClassMethods(jni, cls)
    local has_get_fl = methods.getFrontLightBrightnessValue ~= nil or methods.getColdLightValue ~= nil
    local has_set_fl = methods.setFrontLightBrightnessValue ~= nil or methods.setColdLightValue ~= nil
    if not (has_get_fl and has_set_fl) then
        if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, cls) end
        return nil, "DeviceController reflection methods unavailable"
    end
    local activity = android.app.activity.clazz
    local get_b_name = methods.getFrontLightBrightnessValue and "getFrontLightBrightnessValue" or "getColdLightValue"
    local set_b_name = methods.setFrontLightBrightnessValue and "setFrontLightBrightnessValue" or "setColdLightValue"
    local get_w_name = methods.getWarmLightValue and "getWarmLightValue" or nil
    local set_w_name = methods.setWarmLightValue and "setWarmLightValue" or nil

    local function callStaticInt(mname)
        local val = 0
        android.jni:context(vm, function(j)
            local e = j.env[0]
            local sig = (methods[mname] and methods[mname][1]) and "(Landroid/content/Context;)I" or "()I"
            local mid = e.GetStaticMethodID and e.GetStaticMethodID(j.env, cls, mname, sig)
            if not clearPendingException(j) and mid then
                if sig == "()I" then
                    val = tonumber(e.CallStaticIntMethod(j.env, cls, mid)) or 0
                else
                    val = tonumber(e.CallStaticIntMethod(j.env, cls, mid, activity)) or 0
                end
                if clearPendingException(j) then val = 0 end
            end
        end)
        return val
    end

    local function callStaticSetInt(mname, hw_val)
        android.jni:context(vm, function(j)
            local e = j.env[0]
            local sig = (methods[mname] and methods[mname][2]) and "(Landroid/content/Context;I)Z" or "(I)Z"
            local mid = e.GetStaticMethodID and e.GetStaticMethodID(j.env, cls, mname, sig)
            if not clearPendingException(j) and mid then
                if sig == "(I)Z" then
                    e.CallStaticBooleanMethod(j.env, cls, mid, round(hw_val))
                else
                    e.CallStaticBooleanMethod(j.env, cls, mid, activity, round(hw_val))
                end
                clearPendingException(j)
            end
        end)
    end

    return {
        name = "onyx_device_controller",
        min_brightness = 0,
        max_brightness = 255,
        min_warmth = 0,
        max_warmth = 255,
        hasWarmth = function() return get_w_name ~= nil and set_w_name ~= nil end,
        getBrightness = function() return callStaticInt(get_b_name) end,
        setBrightness = function(_s, hw) callStaticSetInt(set_b_name, hw) end,
        getWarmth = function() return get_w_name and callStaticInt(get_w_name) or 0 end,
        setWarmth = function(_s, hw) if set_w_name then callStaticSetInt(set_w_name, hw) end end,
    }, nil
end

--- Loads KOReader's bundled Android LightsInterface implementation through
--- `android.app.activity.clazz`'s ClassLoader (never bootstrap FindClass or
--- nonexistent `jni:findClass`), promotes refs via `NewGlobalRef`, clears
--- pending JNI exceptions, and discovers method signatures dynamically.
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
        local activity_clazz = android.app.activity.clazz
        local result_ctrl, result_err
        android.jni:context(vm, function(jni)
            local env = jni.env[0]
            local cls, cls_err = loadClassWithActivityLoader(jni, activity_clazz, class_name)
            if not cls then
                result_err = cls_err
                return
            end
            local ctor = env.GetMethodID and env.GetMethodID(jni.env, cls, "<init>", "()V")
            if clearPendingException(jni) or not ctor then
                if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, cls) end
                result_err = "NoSuchMethod: <init>()V"
                return
            end
            local obj = env.NewObject and env.NewObject(jni.env, cls, ctor)
            if clearPendingException(jni) or obj == nil then
                if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, cls) end
                result_err = "Failed to instantiate " .. class_name
                return
            end
            local gref = obj
            if env.NewGlobalRef then
                gref = env.NewGlobalRef(jni.env, obj)
                deleteLocalRef(jni, obj)
                if clearPendingException(jni) or gref == nil then
                    if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, cls) end
                    result_err = "NewGlobalRef failed for controller"
                    return
                end
            end

            -- Dynamically inspect available methods and parameter counts.
            local methods = inspectClassMethods(jni, cls)

            local function pickIntGetter(name)
                local sigs = methods[name]
                if sigs and sigs[1] then return "(Landroid/app/Activity;)I", true end
                if sigs and sigs[0] then return "()I", false end
                return nil, nil
            end

            local function pickIntSetter(name)
                local sigs = methods[name]
                if sigs and sigs[2] then return "(Landroid/app/Activity;I)V", true end
                if sigs and sigs[1] then return "(I)V", false end
                return nil, nil
            end

            local function callInt(name, default)
                local sig, pass_act = pickIntGetter(name)
                if not sig then
                    -- Probe 0-arg then 1-arg directly if getMethods() returned empty.
                    sig, pass_act = "()I", false
                end
                local m = env.GetMethodID and env.GetMethodID(jni.env, cls, name, sig)
                if clearPendingException(jni) or not m then
                    if not pass_act then
                        m = env.GetMethodID and env.GetMethodID(jni.env, cls, name, "(Landroid/app/Activity;)I")
                        if not clearPendingException(jni) and m then
                            pass_act = true
                        end
                    end
                end
                if not m then return default end
                local v
                if pass_act then
                    v = tonumber(env.CallIntMethod(jni.env, gref, m, activity_clazz))
                else
                    v = tonumber(env.CallIntMethod(jni.env, gref, m))
                end
                if clearPendingException(jni) or type(v) ~= "number" then return default end
                return v
            end

            local function callBool(name, default)
                local m = env.GetMethodID and env.GetMethodID(jni.env, cls, name, "()Z")
                if clearPendingException(jni) or not m then return default end
                local v = env.CallBooleanMethod(jni.env, gref, m)
                if clearPendingException(jni) then return default end
                return v == 1 or v == true
            end

            local function makeIntSetter(name)
                local sig, pass_act = pickIntSetter(name)
                return function(hw_val)
                    android.jni:context(vm, function(j)
                        local e = j.env[0]
                        local use_sig, use_act = sig, pass_act
                        local m = use_sig and e.GetMethodID and e.GetMethodID(j.env, cls, name, use_sig) or nil
                        if clearPendingException(j) then m = nil end
                        if not m and e.GetMethodID then
                            m = e.GetMethodID(j.env, cls, name, "(Landroid/app/Activity;I)V")
                            if not clearPendingException(j) and m then
                                use_act = true
                            else
                                m = e.GetMethodID(j.env, cls, name, "(I)V")
                                if not clearPendingException(j) and m then use_act = false else m = nil end
                            end
                        end
                        if not m then error("NoSuchMethod: " .. name, 0) end
                        if use_act then
                            e.CallVoidMethod(j.env, gref, m, activity_clazz, round(hw_val))
                        else
                            e.CallVoidMethod(j.env, gref, m, round(hw_val))
                        end
                        if clearPendingException(j) then error("JNI exception in " .. name, 0) end
                    end)
                end
            end

            local function makeIntGetter(name)
                local sig, pass_act = pickIntGetter(name)
                return function()
                    local val = 0
                    android.jni:context(vm, function(j)
                        local e = j.env[0]
                        local use_sig, use_act = sig, pass_act
                        local m = use_sig and e.GetMethodID and e.GetMethodID(j.env, cls, name, use_sig) or nil
                        if clearPendingException(j) then m = nil end
                        if not m and e.GetMethodID then
                            m = e.GetMethodID(j.env, cls, name, "(Landroid/app/Activity;)I")
                            if not clearPendingException(j) and m then
                                use_act = true
                            else
                                m = e.GetMethodID(j.env, cls, name, "()I")
                                if not clearPendingException(j) and m then use_act = false else m = nil end
                            end
                        end
                        if m then
                            if use_act then
                                val = tonumber(e.CallIntMethod(j.env, gref, m, activity_clazz)) or 0
                            else
                                val = tonumber(e.CallIntMethod(j.env, gref, m)) or 0
                            end
                            if clearPendingException(j) then val = 0 end
                        end
                    end)
                    return val
                end
            end

            local min_b = callInt("getMinBrightness", 0)
            local max_b = callInt("getMaxBrightness", 255)
            local min_w = callInt("getMinWarmth", 0)
            local max_w = callInt("getMaxWarmth", 255)
            local has_w = callBool("hasWarmth", class_key ~= "onyx_sdk" or max_w > min_w)
            local get_b = makeIntGetter("getBrightness")
            local set_b = makeIntSetter("setBrightness")
            local get_w = makeIntGetter("getWarmth")
            local set_w = makeIntSetter("setWarmth")

            result_ctrl = {
                name = class_key,
                min_brightness = min_b,
                max_brightness = (max_b > min_b) and max_b or 255,
                min_warmth = min_w,
                max_warmth = (max_w > min_w) and max_w or 255,
                hasWarmth = function() return has_w end,
                getBrightness = function() return get_b() end,
                setBrightness = function(_self, hw_val) set_b(hw_val) end,
                getWarmth = function() return get_w() end,
                setWarmth = function(_self, hw_val) set_w(hw_val) end,
            }
        end)
        return result_ctrl, result_err
    end)

    if not ok_ctx then
        logger.warn("orbitreader: onyx jni error for", class_key, ":", ctrl_or_err)
        return nil, tostring(ctrl_or_err)
    end
    if not ctrl_or_err then
        logger.warn("orbitreader: onyx jni probe failed for", class_key, ":", err_out)
        return nil, tostring(err_out or "onyx jni probe failed")
    end
    return ctrl_or_err, nil
end

local function probeDeviceControllerFallback()
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if not (ok_a and is_android) then return nil, "not android" end
    local ok_req, android = pcall(require, "android")
    if not (ok_req and type(android) == "table" and android.jni and android.app and android.app.activity) then
        return nil, "android jni unavailable"
    end
    local ctrl, err
    local ok_ctx = pcall(function()
        android.jni:context(android.app.activity.vm, function(jni)
            ctrl, err = createDeviceControllerFallback(jni, android.app.activity.vm, android)
        end)
    end)
    if not ok_ctx then return nil, "device controller fallback failed" end
    return ctrl, err
end

local function probeOnyxController(class_key)
    if OrbitFrontlight._jni_bridge then
        local ok, ctrl, err = pcall(OrbitFrontlight._jni_bridge, class_key)
        if ok and type(ctrl) == "table" then return ctrl, nil end
        local raw_msg = tostring(ok and err or ctrl or "jni error")
        logger.warn("orbitreader: onyx jni bridge failed for", class_key, ":", raw_msg)
        return nil, isHiddenApiError(raw_msg) and HIDDEN_API_HINT or nil
    end
    if jni_cache[class_key] then
        return jni_cache[class_key].ctrl, jni_cache[class_key].err
    end
    local ctrl, err = createAndroidJniController(class_key)
    local ui_hint = nil
    if not ctrl then
        if isHiddenApiError(err) then ui_hint = HIDDEN_API_HINT end
    end
    jni_cache[class_key] = { ctrl = ctrl, err = ui_hint }
    return ctrl, ui_hint
end

function OrbitFrontlight._clearCache()
    jni_cache = {}
end

--- Probes Android `Settings$Global.hidden_api_policy`, direct
--- `android.onyx.hardware.DeviceController` accessibility, and
--- `Settings$System.canWrite(activity)` to detect silent Kotlin `*OrNull`
--- reflection denials on Android 11+ Boox devices.
local function probeHiddenApiAndDeviceController()
    if OrbitFrontlight._hidden_api_probe then
        local ok, res = pcall(OrbitFrontlight._hidden_api_probe)
        if ok and type(res) == "table" then return res end
    end
    local info = { policy = -1, dc_unlocked = false, can_write_settings = false }
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if not (ok_a and is_android) then return info end
    local ok_req, android = pcall(require, "android")
    if not (ok_req and type(android) == "table" and android.jni and android.app and android.app.activity) then
        return info
    end
    pcall(function()
        local vm = android.app.activity.vm
        local activity_clazz = android.app.activity.clazz
        android.jni:context(vm, function(jni)
            local env = jni.env[0]
            -- 1. Settings$Global.getInt(contentResolver, "hidden_api_policy", -1)
            local sg_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$Global")
            if sg_cls and env.GetStaticMethodID and env.CallStaticIntMethod then
                local cr = nil
                if type(jni.callObjectMethod) == "function" then
                    local ok_cr, res_cr = pcall(jni.callObjectMethod, jni, activity_clazz, "getContentResolver", "()Landroid/content/ContentResolver;")
                    if ok_cr then cr = res_cr end
                end
                if not clearPendingException(jni) and cr then
                    local mid = env.GetStaticMethodID(jni.env, sg_cls, "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I")
                    if not clearPendingException(jni) and mid then
                        local key = env.NewStringUTF and env.NewStringUTF(jni.env, "hidden_api_policy") or nil
                        if key then
                            local v = tonumber(env.CallStaticIntMethod(jni.env, sg_cls, mid, cr, key, -1))
                            if not clearPendingException(jni) and type(v) == "number" then
                                info.policy = v
                            end
                            deleteLocalRef(jni, key)
                        end
                    end
                    deleteLocalRef(jni, cr)
                end
                if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, sg_cls) end
            end

            -- 2. Direct probe of android.onyx.hardware.DeviceController methods.
            local dc_cls = loadClassWithActivityLoader(jni, activity_clazz, ONYX_DEVICE_CONTROLLER)
            if dc_cls then
                local methods = inspectClassMethods(jni, dc_cls)
                if methods.setLightValue or methods.setFrontLightBrightnessValue
                    or methods.setColdLightValue or methods.setWarmLightValue then
                    info.dc_unlocked = true
                end
                if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, dc_cls) end
            end

            -- 3. Settings$System.canWrite(activity) for OnyxAdbLightsController fallback.
            local ss_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$System")
            if ss_cls and env.GetStaticMethodID and env.CallStaticBooleanMethod then
                local mid = env.GetStaticMethodID(jni.env, ss_cls, "canWrite", "(Landroid/content/Context;)Z")
                if not clearPendingException(jni) and mid then
                    local cw = env.CallStaticBooleanMethod(jni.env, ss_cls, mid, activity_clazz)
                    if not clearPendingException(jni) then
                        info.can_write_settings = (cw == 1 or cw == true)
                    end
                end
                if env.DeleteGlobalRef then pcall(env.DeleteGlobalRef, jni.env, ss_cls) end
            end
        end)
    end)
    return info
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

    if mode == "onyx_ctm" or mode == "onyx_sdk" or mode == "onyx_warmth" or mode == "onyx_adb" or mode == "onyx_color" then
        local ctrl, hint = probeOnyxController(mode)
        if not ctrl then return { mode = mode, hint = hint } end
        local has_w = false
        if type(ctrl.hasWarmth) == "function" then
            local ok_w, hw = pcall(ctrl.hasWarmth, ctrl)
            has_w = ok_w and hw == true
        else
            has_w = (ctrl.max_warmth or 255) > (ctrl.min_warmth or 0)
        end
        return { mode = mode, b_kind = "onyx", onyx = ctrl, w_kind = has_w and "onyx" or nil }
    end

    -- "auto":
    -- 1. If native PowerD supports BOTH frontlight and warmth, use native PowerD.
    -- 2. Otherwise, on Onyx Android check hidden_api_policy / DeviceController
    --    accessibility and probe warmth-capable Onyx controllers in order:
    --    OnyxCtmController -> OnyxSdkLightsController -> OnyxWarmthController -> OnyxAdbLightsController.
    --    (Legacy cold-only OnyxColorController is never auto-selected.)
    local pd, pd_w = probePowerD()
    if pd and pd_w then
        return { mode = "powerd", b_kind = "powerd", powerd = pd, w_kind = "powerd" }
    end

    local hint = nil
    local warmth_blocked = false
    local onyx_ctrl = nil
    local onyx_w = false
    if isOnyxAndroid() then
        local api_info = probeHiddenApiAndDeviceController()
        -- Native C/JNI Class.forName has no DEX caller on the stack, so it succeeds
        -- even when Android ART blocks KOReader's Kotlin Onyx*Controller DEX reflection.
        -- Only trust hidden_api_policy == 1 or 2 for Kotlin Onyx*Controller probing.
        local policy_unlocked = (api_info.policy == 1 or api_info.policy == 2)
        for _i, key in ipairs(ONYX_AUTO_ORDER) do
            if key == "onyx_adb" and not api_info.can_write_settings then
                -- Skip ADB lights controller when WRITE_SETTINGS is unavailable.
            elseif key ~= "onyx_adb" and not policy_unlocked then
                warmth_blocked = true
                hint = HIDDEN_API_HINT
            else
                local c, h = probeOnyxController(key)
                if c then
                    local cw = false
                    if type(c.hasWarmth) == "function" then
                        local ok_w, hw = pcall(c.hasWarmth, c)
                        cw = ok_w and hw == true
                    else
                        cw = (c.max_warmth or 255) > (c.min_warmth or 0)
                    end
                    if cw then
                        onyx_ctrl = c
                        onyx_w = true
                        break
                    end
                elseif h then
                    hint = h
                end
            end
        end
        if not onyx_ctrl and policy_unlocked and not OrbitFrontlight._jni_bridge then
            local fb = probeDeviceControllerFallback()
            if fb and fb.hasWarmth() then
                onyx_ctrl = fb
                onyx_w = true
            end
        end
    end

    if onyx_ctrl and onyx_w then
        return {
            mode = onyx_ctrl.name or "onyx_ctm",
            b_kind = "onyx",
            onyx = onyx_ctrl,
            w_kind = "onyx",
        }
    end

    local b_kind = pd and "powerd" or nil
    local w_kind = pd_w and "powerd" or nil
    if not b_kind then
        return { mode = "auto", hint = hint, warmth_blocked = warmth_blocked }
    end
    return {
        mode = "powerd",
        b_kind = b_kind,
        powerd = pd,
        w_kind = w_kind,
        hint = (not w_kind) and hint or nil,
        warmth_blocked = warmth_blocked and (not w_kind),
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
            warmth_blocked = drv.warmth_blocked == true,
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
        warmth_blocked = drv.warmth_blocked == true,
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
    local r = tonumber(track_wgt.knob_outer_r) or 0
    if r > 0 and d.w > 2 * r then
        return clampPct((x - (d.x + r)) / (d.w - 2 * r) * 100)
    end
    return clampPct((x - d.x) / d.w * 100)
end

local function findRotationMenuItem(ui)
    local tabs = ui and ui.menu and ui.menu.tab_item_table
    if type(tabs) ~= "table" then return nil end
    local function walk(list, depth)
        if type(list) ~= "table" or depth > 5 then return nil end
        for _i, it in ipairs(list) do
            if type(it) == "table" then
                if it.id == "screen_rotation" then return it end
                if type(it.sub_item_table) == "table" then
                    local hit = walk(it.sub_item_table, depth + 1)
                    if hit then return hit end
                end
            end
        end
        return nil
    end
    return walk(tabs, 0)
end

local function canRotateScreen(ui)
    if Screen.setRotationMode then return true end
    return findRotationMenuItem(ui) ~= nil
end

--- Builds a compact BookOrbit frontlight & display card (`[On / Off]`,
--- Brightness & Warmth sliders, optional hidden_api_policy hint, and
--- `Full E Ink Refresh` / `Screen Rotation` pills).
function OrbitFrontlight.buildInlineCard(ui, plugin, width, p, hits, tracks, opts)
    opts = opts or {}
    local display_only = opts.display_only == true
    local st = display_only
        and { available = false, has_warmth = false, warmth_blocked = false }
        or (opts.state or OrbitFrontlight.getState(ui, plugin))
    if not display_only and not st.available and not st.hint and not opts.show_display_actions then return nil end
    local border = (p.style == "soft") and 0 or Theme.line()
    local pad_h, pad_v = px(14), px(12)
    local inner = width - 2 * (pad_h + border)
    local rows = {}

    local title_grp = hgroup({
        Theme.icon(display_only and "orbit.refresh" or "orbit.sun", px(18)),
        HorizontalSpan:new{ width = px(7) },
        Theme.text(display_only and _("Display") or _("Frontlight"), { s = opts.title_size or 15, b = true, col = p.fg }),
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
        elseif st.warmth_blocked then
            table.insert(rows, VerticalSpan:new{ width = px(10) })
            table.insert(rows, Theme.sliderRow{
                w = inner,
                label = _("Warmth"),
                value_text = _("Locked"),
                frac = 0,
                palette = p,
                hits = {},
                tracks = nil,
                kind = "warmth_locked",
                minus_enabled = false,
                plus_enabled = false,
            })
        end
    elseif st.warmth_blocked then
        table.insert(rows, VerticalSpan:new{ width = px(10) })
        table.insert(rows, Theme.sliderRow{
            w = inner,
            label = _("Warmth"),
            value_text = _("Locked"),
            frac = 0,
            palette = p,
            hits = {},
            tracks = nil,
            kind = "warmth_locked",
            minus_enabled = false,
            plus_enabled = false,
        })
    end

    if st.hint and st.hint ~= "" and not tostring(st.hint):find("%.lua:", 1, false) then
        table.insert(rows, VerticalSpan:new{ width = px(8) })
        table.insert(rows, Theme.text(st.hint, { s = 11, col = p.muted, max_w = inner }))
    end

    if opts.show_display_actions then
        local d_gap = px(8)
        local has_rot = canRotateScreen(ui)
        table.insert(rows, VerticalSpan:new{ width = px(12) })
        if has_rot then
            local col_w = math.floor((inner - d_gap) / 2)
            table.insert(rows, hgroup({
                Theme.pill{
                    palette = p, hits = hits, h = 38, w = col_w, s = 12, pad_x = 10,
                    icon = "orbit.refresh", icon_size = 16, label = _("Full E Ink Refresh"),
                    action = { kind = "fl_refresh_screen" },
                },
                HorizontalSpan:new{ width = d_gap },
                Theme.pill{
                    palette = p, hits = hits, h = 38, w = inner - col_w - d_gap, s = 12, pad_x = 10,
                    icon = "orbit.sliders", icon_size = 16, label = _("Screen Rotation"),
                    action = { kind = "fl_rotate_screen" },
                },
            }, "center"))
        else
            table.insert(rows, Theme.pill{
                palette = p, hits = hits, h = 38, w = inner, s = 12, pad_x = 10,
                icon = "orbit.refresh", icon_size = 16, label = _("Full E Ink Refresh"),
                action = { kind = "fl_refresh_screen" },
            })
        end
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
        show_display_actions = true,
        display_only = self.display_only == true,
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
    elseif a.kind == "fl_refresh_screen" then
        self:close()
        if UIManager.setDirty then
            UIManager:setDirty("all", "full")
        elseif Screen.refreshFull then
            pcall(Screen.refreshFull, Screen, 0, 0, Screen:getWidth(), Screen:getHeight())
        end
    elseif a.kind == "fl_rotate_screen" then
        local rot = findRotationMenuItem(self.ui)
        self:close()
        if rot and type(rot.callback) == "function" then
            pcall(rot.callback, self.ui.menu)
        elseif Screen.setRotationMode and Screen.getRotationMode then
            local cur = Screen:getRotationMode() or 0
            pcall(Screen.setRotationMode, Screen, (cur + 1) % 4)
        elseif self.ui and self.ui.handleEvent then
            pcall(self.ui.handleEvent, self.ui, Event:new("SetRotationMode", ((Screen.getRotationMode and Screen:getRotationMode() or 0) + 1) % 4))
        end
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
function OrbitFrontlight.open(ui, plugin, opts)
    opts = opts or {}
    local display_only = opts.display_only == true
    if not display_only and not OrbitFrontlight.isAvailable(ui, plugin) then return nil end
    if plugin and plugin.closeAllSurfaces then
        pcall(plugin.closeAllSurfaces, plugin, "frontlight")
    else
        OrbitFrontlight.close(ui)
    end
    OrbitFrontlight.close(ui)

    local card = LightCard:new{
        ui = ui,
        plugin = plugin,
        display_only = display_only,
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
