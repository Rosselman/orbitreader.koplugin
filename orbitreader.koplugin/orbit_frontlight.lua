--[[--
orbit_frontlight: BookOrbit-styled Brightness & Warmth sliders + Display card
and arm64-safe Onyx Android JNI frontlight bridge.

Key invariants (v1.3.4):
  * ZERO variadic JNI calls (`CallVoidMethod`, `CallIntMethod`, etc.)! On
    arm64-v8a LuaJIT 2.1, variadic Lua numbers pass in SIMD registers (d0..),
    leaving integer registers (w3/w4) = 0. Every JNI invocation goes through
    `jniCallA()` using `Call*MethodA` / `CallStatic*MethodA` and a typed
    `jvalue[]` array (with `FromReflectedMethod` for exact overload matching).
  * Loads APK classes through `android.app.activity.clazz`'s ClassLoader with
    dot-separated names, `NewGlobalRef`, `DeleteLocalRef`, and exception checks.
  * Supports Boox CTM dual Cold+Warm channel mixing (`onyx_direct`): reads
    (cold=32, warm=223, max=255) -> (Brightness=100%, Warmth=87%) and writes
    additive constant-power mixes (plus 0..32 discrete scale handling when a
    controller reports max == 32).
  * Includes 1-tap `Frontlight diagnostics…` for inspecting live driver state,
    `hidden_api_policy`, `LIGHT_TYPE_*` constants, and `Settings.System` values.
  * Keeps `Full E Ink Refresh` + `Screen Rotation` display actions inside the
    center popover (and `display_only` mode when frontlight is off).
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
    onyx_sdk = "org.koreader.launcher.device.lights.OnyxSdkLightsController",
    onyx_warmth = "org.koreader.launcher.device.lights.OnyxWarmthController",
    onyx_adb = "org.koreader.launcher.device.lights.OnyxAdbLightsController",
    onyx_color = "org.koreader.launcher.device.lights.OnyxColorController", -- legacy Nova 3 Color cold-only sysfs
}
-- Upstream Onyx SDK / DeviceController constants (OnyxSdkLightsController.kt:11-16).
local LIGHT_TYPE_FL = 1
local LIGHT_TYPE_CTM_WARM = 2
local LIGHT_TYPE_CTM_COLD = 3
local LIGHT_TYPE_CTM_ALL = 4
local LIGHT_TYPE_TEMP = 6       -- CTM color temperature (warmth) on Tab Mini C & modern CTM
local LIGHT_TYPE_CTM_BR = 7     -- CTM brightness on Tab Mini C & modern CTM

-- Legacy cold-only OnyxColorController is excluded from auto probing.
-- Non-existent OnyxCtmController removed; onyx_direct implements DeviceController directly.
local ONYX_AUTO_ORDER = { "onyx_direct", "onyx_sdk", "onyx_warmth", "onyx_adb" }
local ONYX_DEVICE_CONTROLLER = "android.onyx.hardware.DeviceController"

local HIDDEN_API_HINT = _('Run "adb shell settings put global hidden_api_policy 1" via USB to unlock Boox frontlight.')

local states = setmetatable({}, { __mode = "k" })
local open_cards = setmetatable({}, { __mode = "k" })
local last_nonzero_pct = setmetatable({}, { __mode = "k" }) -- ui -> 1..100
local optimistic_state = setmetatable({}, { __mode = "k" }) -- ui -> { expires_at, ... }
local jni_cache = {} -- class_key -> { ctrl = table, err = string }

local OPTIMISTIC_TTL = 0.25

local function nowSec()
    if UIManager and type(UIManager.getTime) == "function" then
        local ok, t = pcall(UIManager.getTime, UIManager)
        if ok and type(t) == "number" then return t end
    end
    return os.clock()
end

local function setOptimistic(ui, patch)
    if not ui then return end
    local cur = optimistic_state[ui]
    local now = nowSec()
    if not cur or (cur.expires_at or 0) <= now then
        cur = {}
        optimistic_state[ui] = cur
    end
    for k, v in pairs(patch) do
        cur[k] = v
    end
    cur.expires_at = now + OPTIMISTIC_TTL
end

local function getOptimistic(ui)
    local cur = ui and optimistic_state[ui]
    if not cur then return nil end
    if nowSec() >= (cur.expires_at or 0) then
        optimistic_state[ui] = nil
        return nil
    end
    return cur
end

local function clearOptimistic(ui)
    if ui then optimistic_state[ui] = nil end
end

-- Ensure `jvalue` union is defined for LuaJIT FFI `Call*MethodA`.
local has_ffi, ffi = pcall(require, "ffi")
if has_ffi and ffi then
    pcall(require, "ffi/jni_h")
    if not pcall(ffi.typeof, "jvalue") then
        pcall(ffi.cdef, [[
            typedef union jvalue {
                uint8_t z;
                int8_t b;
                uint16_t c;
                int16_t s;
                int32_t i;
                int64_t j;
                float f;
                double d;
                void *l;
            } jvalue;
        ]])
    end
end

local function round(n)
    return math.floor(n + 0.5)
end

local function clampPct(v)
    return Theme.clamp(round(tonumber(v) or 0), 0, 100)
end

local function clamp01(v)
    if type(v) ~= "number" or v ~= v then return 0 end
    return Theme.clamp(v, 0, 1)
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

-- ------------------------------------------ CTM dual-channel mixing helpers
--- Converts raw (cold, warm) LED values in [0..channel_max] to user-facing
--- (brightness_pct, warmth_pct) in [0..100]. Uses additive constant-power
--- mixing matching Boox Control Center (e.g. cold=32, warm=223 -> 100%, 87%).
function OrbitFrontlight.ctmMixToPct(cold_raw, warm_raw, channel_max)
    local max_v = math.max(1, tonumber(channel_max) or 255)
    local c = math.max(0, tonumber(cold_raw) or 0)
    local w = math.max(0, tonumber(warm_raw) or 0)
    local sum = c + w
    if sum <= 0 then return 0, 0 end
    if sum <= max_v * 1.08 then
        local b = clamp01(sum / max_v)
        local warm = clamp01(w / sum)
        return clampPct(b * 100), clampPct(warm * 100)
    end
    local b = clamp01(math.max(c, w) / max_v)
    local warm = clamp01(w / sum)
    return clampPct(b * 100), clampPct(warm * 100)
end

--- Converts user-facing (brightness_pct, warmth_pct) in [0..100] to additive
--- constant-power physical (cold_raw, warm_raw) in [0..channel_max].
function OrbitFrontlight.pctToCtmMix(brightness_pct, warmth_pct, channel_max)
    local max_v = math.max(1, tonumber(channel_max) or 255)
    local b = clamp01((tonumber(brightness_pct) or 0) / 100)
    local w = clamp01((tonumber(warmth_pct) or 0) / 100)
    local warm_raw = Theme.clamp(round(b * w * max_v), 0, max_v)
    local cold_raw = Theme.clamp(round(b * (1 - w) * max_v), 0, max_v)
    return cold_raw, warm_raw
end

-- ------------------------------------------- non-variadic JNI (*A + jvalue)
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

local function isNullRef(ref)
    if ref == nil or ref == false then return true end
    if has_ffi and ffi and type(ref) == "cdata" then
        local ok, addr = pcall(function() return tonumber(ffi.cast("uintptr_t", ref)) end)
        if ok and addr == 0 then return true end
    end
    return false
end

local function deleteLocalRef(jni, ref)
    local env = jni and jni.env and jni.env[0]
    if env and env.DeleteLocalRef and not isNullRef(ref) then
        pcall(env.DeleteLocalRef, jni.env, ref)
    end
end

local function deleteGlobalRef(jni, ref)
    local env = jni and jni.env and jni.env[0]
    if env and env.DeleteGlobalRef and not isNullRef(ref) then
        pcall(env.DeleteGlobalRef, jni.env, ref)
    end
end

local function jstringToLua(jni, jstr)
    if isNullRef(jstr) then return nil end
    local env = jni and jni.env and jni.env[0]
    if not (env and env.GetStringUTFChars) then return nil end
    clearPendingException(jni)
    local ptr = env.GetStringUTFChars(jni.env, jstr, nil)
    if clearPendingException(jni) or isNullRef(ptr) then return nil end
    local out = nil
    if type(ptr) == "string" then
        out = ptr
    elseif has_ffi and ffi and ffi.string then
        out = ffi.string(ptr)
    end
    if env.ReleaseStringUTFChars then
        pcall(env.ReleaseStringUTFChars, jni.env, jstr, ptr)
    end
    return out
end

--- Builds a typed `jvalue[n]` array for non-variadic `Call*MethodA` calls.
--- Each entry in `typed_args` is `{ kind = "obj"|"int"|"bool", value = v }`.
local function packJValues(typed_args)
    local n = typed_args and #typed_args or 0
    if n == 0 then return nil end
    if has_ffi and ffi and pcall(ffi.typeof, "jvalue") then
        local has_lua_obj = false
        for i = 1, n do
            local a = typed_args[i]
            if a.kind == "obj" and type(a.value) == "table" then
                has_lua_obj = true
                break
            end
        end
        if not has_lua_obj then
            local ok, arr = pcall(function()
                local c_arr = ffi.new("jvalue[?]", n)
                for i = 1, n do
                    local a = typed_args[i]
                    local slot = c_arr[i - 1]
                    if a.kind == "int" then
                        slot.i = math.floor(tonumber(a.value) or 0)
                    elseif a.kind == "bool" then
                        slot.z = (a.value and a.value ~= 0) and 1 or 0
                    else
                        slot.l = (not isNullRef(a.value)) and a.value or nil
                    end
                end
                return c_arr
            end)
            if ok and arr then return arr end
        end
    end
    -- Pure-Lua table fallback for stubbed smoke-test environments without C jvalue pointers.
    local tbl = {}
    for i = 1, n do
        local a = typed_args[i]
        if a.kind == "int" then
            tbl[i - 1] = { i = math.floor(tonumber(a.value) or 0) }
        elseif a.kind == "bool" then
            tbl[i - 1] = { z = (a.value and a.value ~= 0) and 1 or 0 }
        else
            tbl[i - 1] = { l = a.value }
        end
    end
    return tbl
end

--- Centralized non-variadic JNI invoker (`Call*MethodA` / `CallStatic*MethodA`).
--- NEVER calls variadic `Call*Method` / `CallStatic*Method` (broken on arm64).
local function jniCallA(jni, target, method_id, ret_kind, is_static, typed_args)
    local env = jni and jni.env and jni.env[0]
    if not env or isNullRef(target) or method_id == nil then return nil, true end
    -- Never invoke any JNI method while a pending Java exception is uncleared (ART CheckJNI abort).
    clearPendingException(jni)
    local jargs = packJValues(typed_args)
    local fn_name
    if is_static then
        if ret_kind == "void" then fn_name = "CallStaticVoidMethodA"
        elseif ret_kind == "int" then fn_name = "CallStaticIntMethodA"
        elseif ret_kind == "bool" then fn_name = "CallStaticBooleanMethodA"
        else fn_name = "CallStaticObjectMethodA" end
    else
        if ret_kind == "void" then fn_name = "CallVoidMethodA"
        elseif ret_kind == "int" then fn_name = "CallIntMethodA"
        elseif ret_kind == "bool" then fn_name = "CallBooleanMethodA"
        else fn_name = "CallObjectMethodA" end
    end
    local fn = env[fn_name]
    if not fn then return nil, true end
    local ok, res = pcall(fn, jni.env, target, method_id, jargs)
    local had_ex = clearPendingException(jni)
    if not ok or had_ex then return nil, true end
    if ret_kind == "int" then return tonumber(res), false end
    if ret_kind == "bool" then return (res == 1 or res == true), false end
    return res, false
end

local function loadClassWithActivityLoader(jni, activity_clazz, dot_class_name)
    local env = jni and jni.env and jni.env[0]
    if not (env and activity_clazz) then return nil, "jni env unavailable" end
    local loader = nil
    local act_cls = env.GetObjectClass and env.GetObjectClass(jni.env, activity_clazz) or nil
    local mid_gl = act_cls and env.GetMethodID
        and env.GetMethodID(jni.env, act_cls, "getClassLoader", "()Ljava/lang/ClassLoader;")
        or nil
    if not clearPendingException(jni) and mid_gl then
        loader = jniCallA(jni, activity_clazz, mid_gl, "obj", false, nil)
    end
    deleteLocalRef(jni, act_cls)
    if not loader and type(jni.callObjectMethod) == "function" then
        local ok_l, res = pcall(jni.callObjectMethod, jni, activity_clazz, "getClassLoader", "()Ljava/lang/ClassLoader;")
        if ok_l then loader = res end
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
    local loaded_cls = jniCallA(jni, loader, mid_load, "obj", false, { { kind = "obj", value = jstr } })
    deleteLocalRef(jni, jstr)
    deleteLocalRef(jni, loader)
    if not loaded_cls then
        return nil, "ClassNotFound: " .. dot_class_name
    end
    local global_cls = loaded_cls
    if env.NewGlobalRef and not isNullRef(loaded_cls) then
        clearPendingException(jni)
        local gref = env.NewGlobalRef(jni.env, loaded_cls)
        deleteLocalRef(jni, loaded_cls)
        if clearPendingException(jni) or isNullRef(gref) then
            return nil, "NewGlobalRef failed"
        end
        global_cls = gref
    end
    return global_cls, nil
end

local function safeGetMethodID(jni, cls, name, sig, is_static)
    local env = jni and jni.env and jni.env[0]
    if not env or isNullRef(cls) then return nil end
    clearPendingException(jni)
    local fn = is_static and env.GetStaticMethodID or env.GetMethodID
    if not fn then return nil end
    local mid = fn(jni.env, cls, name, sig)
    if clearPendingException(jni) or not mid then return nil end
    return mid
end

local function safeGetObjectClass(jni, obj)
    local env = jni and jni.env and jni.env[0]
    if not (env and env.GetObjectClass) or isNullRef(obj) then return nil end
    clearPendingException(jni)
    local cls = env.GetObjectClass(jni.env, obj)
    if clearPendingException(jni) or isNullRef(cls) then return nil end
    return cls
end

local function withLocalFrame(jni, capacity, fn)
    local env = jni and jni.env and jni.env[0]
    local pushed = false
    if env and env.PushLocalFrame and env.PopLocalFrame then
        clearPendingException(jni)
        local ok_p, res_p = pcall(env.PushLocalFrame, jni.env, capacity or 32)
        if ok_p and (tonumber(res_p) or -1) == 0 then pushed = true end
    end
    local ok, err = pcall(fn)
    clearPendingException(jni)
    if pushed then
        pcall(env.PopLocalFrame, jni.env, nil)
    end
    if not ok then logger.warn("orbitreader: jni local frame error:", err) end
    return ok, err
end

--- Inspects Java class methods via `getMethods()` / `getDeclaredMethods()`
--- returning entries keyed by name with exact `param_types`, `ret_kind`,
--- `is_static`, and `method_id` (via `FromReflectedMethod` when supported).
--- Uses PushLocalFrame/PopLocalFrame + per-ref DeleteLocalRef to prevent
--- ART's 512-entry JNI local-reference table overflow on DeviceController.
local function inspectClassMethods(jni, cls, include_declared)
    local env = jni and jni.env and jni.env[0]
    local methods = {}
    if not (env and env.GetObjectClass and env.GetMethodID and env.GetArrayLength and env.GetObjectArrayElement) then
        return methods
    end
    if isNullRef(cls) then return methods end

    local function scanList(getter_name)
        withLocalFrame(jni, 64, function()
            local cls_cls = safeGetObjectClass(jni, cls)
            local mid_gm = safeGetMethodID(jni, cls_cls, getter_name, "()[Ljava/lang/reflect/Method;", false)
            deleteLocalRef(jni, cls_cls)
            if not mid_gm then return end
            local arr = jniCallA(jni, cls, mid_gm, "obj", false, nil)
            if isNullRef(arr) then return end
            clearPendingException(jni)
            local count = tonumber(env.GetArrayLength(jni.env, arr)) or 0
            if clearPendingException(jni) or count <= 0 then
                deleteLocalRef(jni, arr)
                return
            end
            for i = 0, count - 1 do
                withLocalFrame(jni, 32, function()
                    clearPendingException(jni)
                    local m_obj = env.GetObjectArrayElement(jni.env, arr, i)
                    if clearPendingException(jni) or isNullRef(m_obj) then return end
                    local m_cls = safeGetObjectClass(jni, m_obj)
                    local mid_name = safeGetMethodID(jni, m_cls, "getName", "()Ljava/lang/String;", false)
                    local mid_params = safeGetMethodID(jni, m_cls, "getParameterTypes", "()[Ljava/lang/Class;", false)
                    local mid_ret = safeGetMethodID(jni, m_cls, "getReturnType", "()Ljava/lang/Class;", false)
                    local mid_mods = safeGetMethodID(jni, m_cls, "getModifiers", "()I", false)
                    deleteLocalRef(jni, m_cls)
                    if not (mid_name and mid_params) then
                        deleteLocalRef(jni, m_obj)
                        return
                    end
                    local jname = jniCallA(jni, m_obj, mid_name, "obj", false, nil)
                    local mname = jstringToLua(jni, jname)
                    deleteLocalRef(jni, jname)

                    local params_arr = jniCallA(jni, m_obj, mid_params, "obj", false, nil)
                    local param_types = {}
                    if not isNullRef(params_arr) then
                        clearPendingException(jni)
                        local pc = tonumber(env.GetArrayLength(jni.env, params_arr)) or 0
                        if not clearPendingException(jni) then
                            for p_i = 0, pc - 1 do
                                clearPendingException(jni)
                                local p_cls = env.GetObjectArrayElement(jni.env, params_arr, p_i)
                                if not clearPendingException(jni) and not isNullRef(p_cls) then
                                    local pc_cls = safeGetObjectClass(jni, p_cls)
                                    local mid_pn = safeGetMethodID(jni, pc_cls, "getName", "()Ljava/lang/String;", false)
                                    deleteLocalRef(jni, pc_cls)
                                    local jp = mid_pn and jniCallA(jni, p_cls, mid_pn, "obj", false, nil) or nil
                                    local pname = jstringToLua(jni, jp) or "object"
                                    deleteLocalRef(jni, jp)
                                    deleteLocalRef(jni, p_cls)
                                    table.insert(param_types, pname)
                                end
                            end
                        end
                        deleteLocalRef(jni, params_arr)
                    end

                    local ret_kind = nil
                    if mid_ret then
                        local r_cls = jniCallA(jni, m_obj, mid_ret, "obj", false, nil)
                        if not isNullRef(r_cls) then
                            local rc_cls = safeGetObjectClass(jni, r_cls)
                            local mid_rn = safeGetMethodID(jni, rc_cls, "getName", "()Ljava/lang/String;", false)
                            deleteLocalRef(jni, rc_cls)
                            local jr = mid_rn and jniCallA(jni, r_cls, mid_rn, "obj", false, nil) or nil
                            local rname = jstringToLua(jni, jr)
                            deleteLocalRef(jni, jr)
                            deleteLocalRef(jni, r_cls)
                            if rname == "void" then ret_kind = "void"
                            elseif rname == "int" then ret_kind = "int"
                            elseif rname == "boolean" then ret_kind = "bool"
                            elseif rname then ret_kind = "obj" end
                        end
                    end

                    local is_static = false
                    if mid_mods then
                        local mods = jniCallA(jni, m_obj, mid_mods, "int", false, nil)
                        if type(mods) == "number" then
                            -- java.lang.reflect.Modifier.STATIC == 8
                            is_static = (math.floor(mods / 8) % 2) == 1
                        end
                    end

                    local method_id = nil
                    if env.FromReflectedMethod and not isNullRef(m_obj) then
                        clearPendingException(jni)
                        local ok_frm, mid_frm = pcall(env.FromReflectedMethod, jni.env, m_obj)
                        if ok_frm and not clearPendingException(jni) then method_id = mid_frm end
                    end

                    if mname then
                        methods[mname] = methods[mname] or {}
                        table.insert(methods[mname], {
                            name = mname,
                            param_types = param_types,
                            param_count = #param_types,
                            ret_kind = ret_kind,
                            is_static = is_static,
                            method_id = method_id,
                        })
                    end
                    deleteLocalRef(jni, m_obj)
                end)
            end
            deleteLocalRef(jni, arr)
        end)
    end
    scanList("getMethods")
    if include_declared then scanList("getDeclaredMethods") end
    return methods
end

local function findMethodEntry(methods, name, want_count, want_static)
    local list = methods and methods[name]
    if not list then return nil end
    for _i, entry in ipairs(list) do
        if (want_count == nil or entry.param_count == want_count)
            and (want_static == nil or entry.is_static == want_static) then
            return entry
        end
    end
    return nil
end

--- Reads `static final int LIGHT_TYPE_*` constants on `DeviceController`.
local function inspectLightTypeFields(jni, cls)
    local env = jni and jni.env and jni.env[0]
    local fields = {}
    if not (env and env.GetObjectClass and env.GetMethodID and env.GetArrayLength
        and env.GetObjectArrayElement and env.GetStaticFieldID and env.GetStaticIntField) then
        return fields
    end
    if isNullRef(cls) then return fields end
    withLocalFrame(jni, 64, function()
        local cls_cls = safeGetObjectClass(jni, cls)
        local mid_gf = safeGetMethodID(jni, cls_cls, "getDeclaredFields", "()[Ljava/lang/reflect/Field;", false)
        deleteLocalRef(jni, cls_cls)
        if not mid_gf then return end
        local arr = jniCallA(jni, cls, mid_gf, "obj", false, nil)
        if isNullRef(arr) then return end
        clearPendingException(jni)
        local count = tonumber(env.GetArrayLength(jni.env, arr)) or 0
        if clearPendingException(jni) or count <= 0 then
            deleteLocalRef(jni, arr)
            return
        end
        for i = 0, count - 1 do
            withLocalFrame(jni, 16, function()
                clearPendingException(jni)
                local f_obj = env.GetObjectArrayElement(jni.env, arr, i)
                if clearPendingException(jni) or isNullRef(f_obj) then return end
                local f_cls = safeGetObjectClass(jni, f_obj)
                local mid_name = safeGetMethodID(jni, f_cls, "getName", "()Ljava/lang/String;", false)
                deleteLocalRef(jni, f_cls)
                local jname = mid_name and jniCallA(jni, f_obj, mid_name, "obj", false, nil) or nil
                local fname = jstringToLua(jni, jname)
                deleteLocalRef(jni, jname)
                if fname and fname:find("LIGHT_TYPE", 1, true) then
                    clearPendingException(jni)
                    local fid = env.GetStaticFieldID(jni.env, cls, fname, "I")
                    if not clearPendingException(jni) and fid then
                        local v = tonumber(env.GetStaticIntField(jni.env, cls, fid))
                        if not clearPendingException(jni) and type(v) == "number" then
                            fields[fname] = v
                        end
                    end
                end
                deleteLocalRef(jni, f_obj)
            end)
        end
        deleteLocalRef(jni, arr)
    end)
    return fields
end

local function readSettingsSystemInt(jni, activity_clazz, key, default)
    local env = jni and jni.env and jni.env[0]
    if not (env and not isNullRef(activity_clazz) and env.GetStaticMethodID and env.NewStringUTF) then return default end
    local val = default
    local ss_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$System")
    if isNullRef(ss_cls) then return default end
    local act_cls = safeGetObjectClass(jni, activity_clazz)
    local mid_cr = safeGetMethodID(jni, act_cls, "getContentResolver", "()Landroid/content/ContentResolver;", false)
    deleteLocalRef(jni, act_cls)
    local cr = mid_cr and jniCallA(jni, activity_clazz, mid_cr, "obj", false, nil) or nil
    local mid_get = safeGetMethodID(jni, ss_cls, "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I", true)
    clearPendingException(jni)
    local jkey = env.NewStringUTF(jni.env, key)
    if clearPendingException(jni) then jkey = nil end
    if not isNullRef(cr) and mid_get and not isNullRef(jkey) then
        local v, err = jniCallA(jni, ss_cls, mid_get, "int", true, {
            { kind = "obj", value = cr },
            { kind = "obj", value = jkey },
            { kind = "int", value = default or -1 },
        })
        if not err and type(v) == "number" then val = v end
    end
    deleteLocalRef(jni, jkey)
    deleteLocalRef(jni, cr)
    deleteGlobalRef(jni, ss_cls)
    return val
end

local function writeSettingsSystemInt(jni, activity_clazz, key, value)
    local env = jni and jni.env and jni.env[0]
    if not (env and activity_clazz and env.GetStaticMethodID and env.NewStringUTF) then return false end
    local ok = false
    local ss_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$System")
    if not ss_cls then return false end
    local mid_cw = env.GetStaticMethodID(jni.env, ss_cls, "canWrite", "(Landroid/content/Context;)Z")
    local can_write = mid_cw and jniCallA(jni, ss_cls, mid_cw, "bool", true, {
        { kind = "obj", value = activity_clazz },
    }) or false
    if can_write then
        local act_cls = env.GetObjectClass(jni.env, activity_clazz)
        local mid_cr = act_cls and env.GetMethodID(jni.env, act_cls, "getContentResolver", "()Landroid/content/ContentResolver;")
        deleteLocalRef(jni, act_cls)
        local cr = mid_cr and jniCallA(jni, activity_clazz, mid_cr, "obj", false, nil) or nil
        local mid_put = env.GetStaticMethodID(jni.env, ss_cls, "putInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)Z")
        local jkey = env.NewStringUTF(jni.env, key)
        if cr and mid_put and jkey then
            local res, err = jniCallA(jni, ss_cls, mid_put, "bool", true, {
                { kind = "obj", value = cr },
                { kind = "obj", value = jkey },
                { kind = "int", value = round(value) },
            })
            ok = (not err) and res == true
        end
        deleteLocalRef(jni, jkey)
        deleteLocalRef(jni, cr)
    end
    deleteGlobalRef(jni, ss_cls)
    return ok
end

--- Pure-Lua perceptual brightness lookup helpers (0..L-1 step index).
function OrbitFrontlight.rawToStep(raw, tbl, tie_hint)
    if type(tbl) ~= "table" or #tbl < 2 then return nil end
    local r = tonumber(raw) or 0
    local best_idx = 1
    local best_dist = math.abs(r - (tonumber(tbl[1]) or 0))
    for i = 2, #tbl do
        local v = tonumber(tbl[i]) or 0
        local d = math.abs(r - v)
        if d < best_dist then
            best_dist = d
            best_idx = i
        elseif d == best_dist then
            if type(tie_hint) == "number" and tie_hint >= 0 and tie_hint <= (#tbl - 1) then
                if math.abs((i - 1) - tie_hint) < math.abs((best_idx - 1) - tie_hint) then
                    best_idx = i
                end
            else
                -- Prefer highest matching index on tie (0 -> 0, max -> #tbl - 1).
                best_idx = i
            end
        end
    end
    return best_idx - 1
end

function OrbitFrontlight.stepToRaw(step, tbl)
    if type(tbl) ~= "table" or #tbl < 2 then return math.floor(tonumber(step) or 0) end
    local s = Theme.clamp(round(tonumber(step) or 0), 0, #tbl - 1)
    return tonumber(tbl[s + 1]) or 0
end

local function isMonotonicBrightnessTable(t)
    if type(t) ~= "table" or #t < 2 or #t > 256 then return false end
    local first = tonumber(t[1])
    local last = tonumber(t[#t])
    if not (first and last and last > first) then return false end
    for i = 2, #t do
        local prev = tonumber(t[i - 1])
        local cur = tonumber(t[i])
        if not (prev and cur and cur >= prev) then return false end
    end
    return true
end

--- Reads a Java array (`getCTMBrightnessValues`) using 100% pure-Java reflection
--- (`java.lang.reflect.Array.getLength/get` + `Number.intValue`).
--- NEVER calls native C `GetIntArrayRegion` (banned by ART CheckJNI on Onyx).
local function readArrayViaReflection(jni, activity_clazz, jarr)
    local env = jni and jni.env and jni.env[0]
    if not env or isNullRef(jarr) then return nil end
    local result = nil
    withLocalFrame(jni, 64, function()
        -- Confirm jarr is a Java array via Class.isArray().
        local arr_cls = safeGetObjectClass(jni, jarr)
        local cls_of_cls = safeGetObjectClass(jni, arr_cls)
        local mid_is_arr = safeGetMethodID(jni, cls_of_cls, "isArray", "()Z", false)
        deleteLocalRef(jni, cls_of_cls)
        if not mid_is_arr then
            deleteLocalRef(jni, arr_cls)
            return
        end
        local is_arr, e_ia = jniCallA(jni, arr_cls, mid_is_arr, "bool", false, nil)
        deleteLocalRef(jni, arr_cls)
        if e_ia or is_arr ~= true then return end

        local refl_arr_cls = loadClassWithActivityLoader(jni, activity_clazz, "java.lang.reflect.Array")
        local num_cls = loadClassWithActivityLoader(jni, activity_clazz, "java.lang.Number")
        if isNullRef(refl_arr_cls) or isNullRef(num_cls) then
            deleteGlobalRef(jni, refl_arr_cls)
            deleteGlobalRef(jni, num_cls)
            return
        end
        local mid_len = safeGetMethodID(jni, refl_arr_cls, "getLength", "(Ljava/lang/Object;)I", true)
        local mid_get = safeGetMethodID(jni, refl_arr_cls, "get", "(Ljava/lang/Object;I)Ljava/lang/Object;", true)
        local mid_iv = safeGetMethodID(jni, num_cls, "intValue", "()I", false)
        if mid_len and mid_get and mid_iv then
            local len, e_l = jniCallA(jni, refl_arr_cls, mid_len, "int", true, {
                { kind = "obj", value = jarr },
            })
            if not e_l and type(len) == "number" and len >= 2 and len <= 256 then
                local vals = {}
                local ok_all = true
                for i = 0, len - 1 do
                    local elem, e_g = jniCallA(jni, refl_arr_cls, mid_get, "obj", true, {
                        { kind = "obj", value = jarr },
                        { kind = "int", value = i },
                    })
                    if e_g or isNullRef(elem) then
                        ok_all = false
                        break
                    end
                    local v, e_iv = jniCallA(jni, elem, mid_iv, "int", false, nil)
                    deleteLocalRef(jni, elem)
                    if e_iv or type(v) ~= "number" then
                        ok_all = false
                        break
                    end
                    vals[i + 1] = math.floor(v)
                end
                if ok_all and isMonotonicBrightnessTable(vals) then
                    result = vals
                end
            end
        end
        deleteGlobalRef(jni, refl_arr_cls)
        deleteGlobalRef(jni, num_cls)
    end)
    return result
end

-- ------------------------------------------- direct DeviceController (scalar + pure-Java reflection table)
local function createOnyxDirectController()
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if not (ok_a and is_android) then return nil, "not android" end
    local ok_req, android = pcall(require, "android")
    if not (ok_req and type(android) == "table" and android.jni and android.app and android.app.activity) then
        return nil, "android jni unavailable"
    end
    local vm = android.app.activity.vm
    local activity_clazz = android.app.activity.clazz
    local ctrl, out_err = nil, nil
    pcall(function()
        android.jni:context(vm, function(jni)
            local env = jni.env[0]
            local dc_cls, err = loadClassWithActivityLoader(jni, activity_clazz, ONYX_DEVICE_CONTROLLER)
            if not dc_cls then out_err = err; return end
            local methods = inspectClassMethods(jni, dc_cls, true)

            local function resolveStatic(name, param_count, sig, ret_kind)
                local e = findMethodEntry(methods, name, param_count, true)
                local mid = e and e.method_id or nil
                if not mid and env.GetStaticMethodID then
                    mid = env.GetStaticMethodID(jni.env, dc_cls, name, sig)
                    if clearPendingException(jni) then mid = nil end
                end
                if not mid then return nil, ret_kind end
                return mid, (e and e.ret_kind) or ret_kind
            end

            local get_mid, get_rk = resolveStatic("getLightValue", 1, "(I)I", "int")
            if not get_mid then get_mid, get_rk = resolveStatic("getLightValues", 1, "(I)I", "int") end
            local max_mid, max_rk = resolveStatic("getMaxLightValue", 1, "(I)I", "int")
            if not max_mid then max_mid, max_rk = resolveStatic("getMaxLightValues", 1, "(I)I", "int") end
            local set_mid, set_rk = resolveStatic("setLightValue", 2, "(II)Z", "bool")
            if not set_mid then set_mid, set_rk = resolveStatic("setLightValues", 2, "(II)Z", "bool") end
            if not (get_mid and set_mid) then
                deleteGlobalRef(jni, dc_cls)
                out_err = "DeviceController getLightValue/setLightValue unavailable"
                return
            end

            local open_mid, open_rk = resolveStatic("openFrontLight", 1, "(I)Z", "bool")
            local close_mid, close_rk = resolveStatic("closeFrontLight", 1, "(I)Z", "bool")
            local is_on_mid, is_on_rk = resolveStatic("isLightOn", 2, "(Landroid/content/Context;I)Z", "bool")
            local is_on_ctx = (is_on_mid ~= nil)
            if not is_on_mid then
                is_on_mid, is_on_rk = resolveStatic("isLightOn", 1, "(I)Z", "bool")
            end
            local check_ctm_mid, check_ctm_rk = resolveStatic("checkCTM", 0, "()Z", "bool")
            local has_fl_mid, has_fl_rk = resolveStatic("hasFLBrightness", 1, "(Landroid/content/Context;)Z", "bool")
            local has_ctm_mid, has_ctm_rk = resolveStatic("hasCTMBrightness", 1, "(Landroid/content/Context;)Z", "bool")

            local function getMaxRaw(t)
                if not max_mid then return nil end
                local v, e = jniCallA(jni, dc_cls, max_mid, max_rk or "int", true, { { kind = "int", value = t } })
                if not e and type(v) == "number" and v > 0 then return v end
                return nil
            end

            -- Exact BrightnessDetector priority (OnyxSdkLightsController.kt:127-148):
            --   1. checkCTM() or max(TEMP=6) > 0     -> CTM (BR=7, TEMP=6, switch=4)
            --   2. hasFLBrightness(ctx)               -> FL  (FL=1, switch=1)
            --   3. hasCTMBrightness(ctx) or max(2)>0  -> WARM_AND_COLD (COLD=3, WARM=2, switch=3)
            local is_ctm = false
            if check_ctm_mid then
                local r, e = jniCallA(jni, dc_cls, check_ctm_mid, check_ctm_rk or "bool", true, nil)
                is_ctm = (not e) and (r == true)
            end
            local has_fl = false
            if has_fl_mid then
                local r, e = jniCallA(jni, dc_cls, has_fl_mid, has_fl_rk or "bool", true, { { kind = "obj", value = activity_clazz } })
                has_fl = (not e) and (r == true)
            end
            local has_ctm_br = false
            if has_ctm_mid then
                local r, e = jniCallA(jni, dc_cls, has_ctm_mid, has_ctm_rk or "bool", true, { { kind = "obj", value = activity_clazz } })
                has_ctm_br = (not e) and (r == true)
            end

            local max_temp = getMaxRaw(LIGHT_TYPE_TEMP)
            local max_ctm_br = getMaxRaw(LIGHT_TYPE_CTM_BR)
            local max_warm = getMaxRaw(LIGHT_TYPE_CTM_WARM)
            local max_cold = getMaxRaw(LIGHT_TYPE_CTM_COLD)
            local max_fl = getMaxRaw(LIGHT_TYPE_FL)

            local onyx_mode, b_type, w_type, switch_ch, has_w
            local b_max, w_max
            if is_ctm or (max_temp and max_temp > 0) or (max_ctm_br and max_ctm_br > 0) then
                onyx_mode = "CTM"
                b_type = LIGHT_TYPE_CTM_BR    -- 7
                w_type = LIGHT_TYPE_TEMP      -- 6
                switch_ch = LIGHT_TYPE_CTM_ALL -- 4
                has_w = true
                b_max = max_ctm_br
                w_max = max_temp
            elseif has_fl then
                onyx_mode = "FL"
                b_type = LIGHT_TYPE_FL        -- 1
                w_type = nil
                switch_ch = LIGHT_TYPE_FL     -- 1
                has_w = false
                b_max = max_fl
                w_max = 0
            elseif has_ctm_br or (max_warm and max_warm > 0) or (max_cold and max_cold > 0) then
                onyx_mode = "WARM_AND_COLD"
                b_type = LIGHT_TYPE_CTM_COLD  -- 3
                w_type = LIGHT_TYPE_CTM_WARM  -- 2
                switch_ch = LIGHT_TYPE_CTM_COLD -- 3
                has_w = true
                b_max = max_cold
                w_max = max_warm
            else
                deleteGlobalRef(jni, dc_cls)
                out_err = "DeviceController reported no supported light channels"
                return
            end

            -- Scalar-only ranges (matches upstream OnyxSdkLightsController.kt: no GetIntArrayRegion!).
            if not b_max then b_max = 255 end
            if has_w and not w_max then w_max = b_max end

            -- Optional pure-Java reflection read of getCTMBrightnessValues(Context) for
            -- non-linear Boox perceptual curves (e.g. step 30 -> 20, step 31 -> 30, step 32 -> 32).
            local ctm_table = nil
            local cfg_mid, cfg_rk = resolveStatic("getFrontLightConfigValue", 1, "(Landroid/content/Context;)I", "int")
            if onyx_mode == "CTM" then
                local tbl_mid = resolveStatic("getCTMBrightnessValues", 1, "(Landroid/content/Context;)[I", "obj")
                if not tbl_mid then
                    tbl_mid = findMethodEntry(methods, "getCTMBrightnessValues", 1, true)
                    tbl_mid = tbl_mid and tbl_mid.method_id or nil
                end
                if tbl_mid then
                    local jarr, e_t = jniCallA(jni, dc_cls, tbl_mid, "obj", true, {
                        { kind = "obj", value = activity_clazz },
                    })
                    if not e_t and not isNullRef(jarr) then
                        ctm_table = readArrayViaReflection(jni, activity_clazz, jarr)
                        deleteLocalRef(jni, jarr)
                    end
                end
            end

            local function readConfigHint()
                if not cfg_mid then return nil end
                local hint = nil
                android.jni:context(vm, function(j)
                    local v, e = jniCallA(j, dc_cls, cfg_mid, cfg_rk or "int", true, {
                        { kind = "obj", value = activity_clazz },
                    })
                    if not e and type(v) == "number" and v >= 0 then hint = v end
                end)
                return hint
            end

            local b_steps = ctm_table and (#ctm_table - 1) or b_max
            local w_steps = has_w and w_max or 0

            local function readChannel(t)
                local v = 0
                android.jni:context(vm, function(j)
                    local r, e = jniCallA(j, dc_cls, get_mid, get_rk or "int", true, { { kind = "int", value = t } })
                    if not e and type(r) == "number" then v = r end
                end)
                return v
            end

            local function isChannelOn(ch)
                if not is_on_mid then return nil end
                local on = nil
                android.jni:context(vm, function(j)
                    local args = is_on_ctx
                        and { { kind = "obj", value = activity_clazz }, { kind = "int", value = ch } }
                        or { { kind = "int", value = ch } }
                    local r, e = jniCallA(j, dc_cls, is_on_mid, is_on_rk or "bool", true, args)
                    if not e then on = (r == true) end
                end)
                return on
            end

            local function ensureOpen(ch)
                if not open_mid then return end
                local on = isChannelOn(ch)
                if on == true then return end
                android.jni:context(vm, function(j)
                    jniCallA(j, dc_cls, open_mid, open_rk or "bool", true, { { kind = "int", value = ch } })
                end)
            end

            local function closeChannel(ch)
                if not close_mid then return end
                android.jni:context(vm, function(j)
                    jniCallA(j, dc_cls, close_mid, close_rk or "bool", true, { { kind = "int", value = ch } })
                end)
            end

            local function writeChannel(t, val)
                val = math.floor(tonumber(val) or 0)
                android.jni:context(vm, function(j)
                    jniCallA(j, dc_cls, set_mid, set_rk or "bool", true, {
                        { kind = "int", value = t },
                        { kind = "int", value = val },
                    })
                end)
            end

            ctrl = {
                name = "onyx_direct",
                onyx_mode = onyx_mode,
                b_type = b_type,
                w_type = w_type,
                switch_ch = switch_ch,
                ctm_table = ctm_table,
                b_steps = b_steps,
                w_steps = w_steps,
                readConfigHint = readConfigHint,
                min_brightness = 0,
                max_brightness = b_max,
                min_warmth = 0,
                max_warmth = has_w and w_max or 0,
                hasWarmth = function() return has_w end,
                getBrightnessStep = function()
                    local raw = readChannel(b_type)
                    if ctm_table then
                        local tie = readConfigHint()
                        return OrbitFrontlight.rawToStep(raw, ctm_table, tie) or 0
                    end
                    return Theme.clamp(round(raw), 0, b_steps)
                end,
                setBrightnessStep = function(_self, step)
                    local s = Theme.clamp(round(tonumber(step) or 0), 0, b_steps)
                    if s <= 0 then
                        closeChannel(switch_ch)
                        writeChannel(b_type, 0)
                    else
                        ensureOpen(switch_ch)
                        local raw = ctm_table and OrbitFrontlight.stepToRaw(s, ctm_table) or s
                        writeChannel(b_type, raw)
                    end
                end,
                getWarmthStep = function()
                    if not (has_w and w_type) then return 0 end
                    return Theme.clamp(round(readChannel(w_type)), 0, w_steps)
                end,
                setWarmthStep = function(_self, step)
                    if not (has_w and w_type) then return end
                    local s = Theme.clamp(round(tonumber(step) or 0), 0, w_steps)
                    writeChannel(w_type, s)
                end,
                isOn = function()
                    local gate = isChannelOn(switch_ch)
                    if gate == false then return false end
                    return readChannel(b_type) > 0
                end,
                openGate = function()
                    ensureOpen(switch_ch)
                end,
                closeGate = function()
                    closeChannel(switch_ch)
                end,
                getBrightness = function()
                    return readChannel(b_type)
                end,
                setBrightness = function(_self, hw_val)
                    local v = Theme.clamp(round(tonumber(hw_val) or 0), 0, b_max)
                    if v <= 0 then
                        closeChannel(switch_ch)
                        writeChannel(b_type, 0)
                    else
                        ensureOpen(switch_ch)
                        writeChannel(b_type, v)
                    end
                end,
                getWarmth = function()
                    if not (has_w and w_type) then return 0 end
                    return readChannel(w_type)
                end,
                setWarmth = function(_self, hw_val)
                    if not (has_w and w_type) then return end
                    -- Never call closeFrontLight when setting warmth/temperature to 0!
                    local v = Theme.clamp(round(tonumber(hw_val) or 0), 0, w_max)
                    writeChannel(w_type, v)
                end,
            }
        end)
    end)
    return ctrl, out_err
end

-- ------------------------------------------ Onyx*Controller JNI loader (*A)
local function createAndroidJniController(class_key)
    if class_key == "onyx_direct" then
        return createOnyxDirectController()
    end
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
            if not cls then result_err = cls_err; return end
            local ctor = env.GetMethodID and env.GetMethodID(jni.env, cls, "<init>", "()V")
            if clearPendingException(jni) or not ctor then
                deleteGlobalRef(jni, cls)
                result_err = "NoSuchMethod: <init>()V"
                return
            end
            local obj = env.NewObject and env.NewObject(jni.env, cls, ctor)
            if clearPendingException(jni) or obj == nil then
                deleteGlobalRef(jni, cls)
                result_err = "Failed to instantiate " .. class_name
                return
            end
            local gref = obj
            if env.NewGlobalRef then
                gref = env.NewGlobalRef(jni.env, obj)
                deleteLocalRef(jni, obj)
                if clearPendingException(jni) or gref == nil then
                    deleteGlobalRef(jni, cls)
                    result_err = "NewGlobalRef failed for controller"
                    return
                end
            end

            local methods = inspectClassMethods(jni, cls, true)

            local function resolveGetter(name, ret_kind)
                local e1 = findMethodEntry(methods, name, 1, false)
                if e1 then
                    local mid = e1.method_id or (env.GetMethodID and env.GetMethodID(jni.env, cls, name, "(Landroid/app/Activity;)" .. (ret_kind == "bool" and "Z" or "I")))
                    clearPendingException(jni)
                    if mid then return mid, true, e1.ret_kind or ret_kind end
                end
                local e0 = findMethodEntry(methods, name, 0, false)
                if e0 then
                    local mid = e0.method_id or (env.GetMethodID and env.GetMethodID(jni.env, cls, name, "()" .. (ret_kind == "bool" and "Z" or "I")))
                    clearPendingException(jni)
                    if mid then return mid, false, e0.ret_kind or ret_kind end
                end
                if env.GetMethodID then
                    local m0 = env.GetMethodID(jni.env, cls, name, "()" .. (ret_kind == "bool" and "Z" or "I"))
                    if not clearPendingException(jni) and m0 then return m0, false, ret_kind end
                    local m1 = env.GetMethodID(jni.env, cls, name, "(Landroid/app/Activity;)" .. (ret_kind == "bool" and "Z" or "I"))
                    if not clearPendingException(jni) and m1 then return m1, true, ret_kind end
                end
                return nil, false, ret_kind
            end

            local function resolveSetter(name)
                local e2 = findMethodEntry(methods, name, 2, false)
                if e2 then
                    local mid = e2.method_id or (env.GetMethodID and env.GetMethodID(jni.env, cls, name, "(Landroid/app/Activity;I)V"))
                    clearPendingException(jni)
                    if mid then return mid, true, e2.ret_kind or "void" end
                end
                local e1 = findMethodEntry(methods, name, 1, false)
                if e1 then
                    local mid = e1.method_id or (env.GetMethodID and env.GetMethodID(jni.env, cls, name, "(I)V"))
                    clearPendingException(jni)
                    if mid then return mid, false, e1.ret_kind or "void" end
                end
                if env.GetMethodID then
                    local m2 = env.GetMethodID(jni.env, cls, name, "(Landroid/app/Activity;I)V")
                    if not clearPendingException(jni) and m2 then return m2, true, "void" end
                    local m1 = env.GetMethodID(jni.env, cls, name, "(I)V")
                    if not clearPendingException(jni) and m1 then return m1, false, "void" end
                end
                return nil, false, "void"
            end

            local function callIntOnce(name, default)
                local mid, pass_act, rk = resolveGetter(name, "int")
                if not mid then return default end
                local args = pass_act and { { kind = "obj", value = activity_clazz } } or nil
                local v, err = jniCallA(jni, gref, mid, rk, false, args)
                if err or type(v) ~= "number" then return default end
                return v
            end

            local function callBoolOnce(name, default)
                local mid, pass_act = resolveGetter(name, "bool")
                if not mid then return default end
                local args = pass_act and { { kind = "obj", value = activity_clazz } } or nil
                local v, err = jniCallA(jni, gref, mid, "bool", false, args)
                if err then return default end
                return v == true
            end

            local get_b_mid, get_b_act, get_b_rk = resolveGetter("getBrightness", "int")
            local set_b_mid, set_b_act, set_b_rk = resolveSetter("setBrightness")
            local get_w_mid, get_w_act, get_w_rk = resolveGetter("getWarmth", "int")
            local set_w_mid, set_w_act, set_w_rk = resolveSetter("setWarmth")
            local en_sw_mid, en_sw_act, en_sw_rk = resolveGetter("enableFrontlightSwitch", "int")

            local min_b = callIntOnce("getMinBrightness", 0)
            local max_b = callIntOnce("getMaxBrightness", 255)
            local min_w = callIntOnce("getMinWarmth", 0)
            local max_w = callIntOnce("getMaxWarmth", 255)
            local has_w = callBoolOnce("hasWarmth", class_key ~= "onyx_sdk" or max_w > min_w)

            result_ctrl = {
                name = class_key,
                min_brightness = min_b,
                max_brightness = (max_b > min_b) and max_b or 255,
                min_warmth = min_w,
                max_warmth = (max_w > min_w) and max_w or 255,
                methods = methods,
                hasWarmth = function() return has_w end,
                getBrightness = function()
                    if not get_b_mid then return 0 end
                    local val = 0
                    android.jni:context(vm, function(j)
                        local args = get_b_act and { { kind = "obj", value = activity_clazz } } or nil
                        local v, e = jniCallA(j, gref, get_b_mid, get_b_rk, false, args)
                        if not e and type(v) == "number" then val = v end
                    end)
                    return val
                end,
                setBrightness = function(_self, hw_val)
                    if not set_b_mid then error("NoSuchMethod: setBrightness", 0) end
                    local v = round(hw_val)
                    android.jni:context(vm, function(j)
                        if v > 0 and en_sw_mid then
                            local eargs = en_sw_act and { { kind = "obj", value = activity_clazz } } or nil
                            jniCallA(j, gref, en_sw_mid, en_sw_rk, false, eargs)
                        end
                        local args = set_b_act
                            and { { kind = "obj", value = activity_clazz }, { kind = "int", value = v } }
                            or { { kind = "int", value = v } }
                        local _, e = jniCallA(j, gref, set_b_mid, set_b_rk, false, args)
                        if e then error("JNI exception in setBrightness", 0) end
                    end)
                end,
                getWarmth = function()
                    if not get_w_mid then return 0 end
                    local val = 0
                    android.jni:context(vm, function(j)
                        local args = get_w_act and { { kind = "obj", value = activity_clazz } } or nil
                        local v, e = jniCallA(j, gref, get_w_mid, get_w_rk, false, args)
                        if not e and type(v) == "number" then val = v end
                    end)
                    return val
                end,
                setWarmth = function(_self, hw_val)
                    if not set_w_mid then error("NoSuchMethod: setWarmth", 0) end
                    android.jni:context(vm, function(j)
                        local args = set_w_act
                            and { { kind = "obj", value = activity_clazz }, { kind = "int", value = round(hw_val) } }
                            or { { kind = "int", value = round(hw_val) } }
                        local _, e = jniCallA(j, gref, set_w_mid, set_w_rk, false, args)
                        if e then error("JNI exception in setWarmth", 0) end
                    end)
                end,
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
    if not ctrl and isHiddenApiError(err) then
        ui_hint = HIDDEN_API_HINT
    end
    jni_cache[class_key] = { ctrl = ctrl, err = ui_hint }
    return ctrl, ui_hint
end

function OrbitFrontlight._clearCache()
    jni_cache = {}
    optimistic_state = setmetatable({}, { __mode = "k" })
end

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
            local sg_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$Global")
            if sg_cls and env.GetStaticMethodID then
                local act_cls = env.GetObjectClass(jni.env, activity_clazz)
                local mid_cr = act_cls and env.GetMethodID(jni.env, act_cls, "getContentResolver", "()Landroid/content/ContentResolver;")
                deleteLocalRef(jni, act_cls)
                local cr = mid_cr and jniCallA(jni, activity_clazz, mid_cr, "obj", false, nil) or nil
                local mid = cr and env.GetStaticMethodID(jni.env, sg_cls, "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I") or nil
                local key = mid and env.NewStringUTF and env.NewStringUTF(jni.env, "hidden_api_policy") or nil
                if cr and mid and key then
                    local v, err = jniCallA(jni, sg_cls, mid, "int", true, {
                        { kind = "obj", value = cr },
                        { kind = "obj", value = key },
                        { kind = "int", value = -1 },
                    })
                    if not err and type(v) == "number" then info.policy = v end
                end
                deleteLocalRef(jni, key)
                deleteLocalRef(jni, cr)
                deleteGlobalRef(jni, sg_cls)
            end

            local dc_cls = loadClassWithActivityLoader(jni, activity_clazz, ONYX_DEVICE_CONTROLLER)
            if dc_cls then
                local methods = inspectClassMethods(jni, dc_cls, true)
                if methods.setLightValue or methods.setFrontLightBrightnessValue
                    or methods.setColdLightValue or methods.setWarmLightValue then
                    info.dc_unlocked = true
                end
                deleteGlobalRef(jni, dc_cls)
            end

            local ss_cls = loadClassWithActivityLoader(jni, activity_clazz, "android.provider.Settings$System")
            if ss_cls and env.GetStaticMethodID then
                local mid = env.GetStaticMethodID(jni.env, ss_cls, "canWrite", "(Landroid/content/Context;)Z")
                if not clearPendingException(jni) and mid then
                    local cw, err = jniCallA(jni, ss_cls, mid, "bool", true, {
                        { kind = "obj", value = activity_clazz },
                    })
                    if not err then info.can_write_settings = (cw == true) end
                end
                deleteGlobalRef(jni, ss_cls)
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

    if mode == "onyx_ctm" then mode = "onyx_direct" end
    if mode == "onyx_direct" or mode == "onyx_sdk"
        or mode == "onyx_warmth" or mode == "onyx_adb" or mode == "onyx_color" then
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

    -- "auto": prefer native PowerD when BOTH frontlight and warmth are supported.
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
        local policy_unlocked = (api_info.policy == 1 or api_info.policy == 2)
        for _i, key in ipairs(ONYX_AUTO_ORDER) do
            if not policy_unlocked then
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
    end

    if onyx_ctrl and onyx_w then
        return {
            mode = onyx_ctrl.name or "onyx_direct",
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

local function getStateInner(ui, plugin)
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
    local has_w, w_pct = false, 0
    local b_step, b_steps, w_step, w_steps = nil, nil, nil, nil
    local opt = getOptimistic(ui)

    if drv.b_kind == "powerd" then
        is_on = powerdIsOn(drv.powerd)
        b_pct = powerdBrightnessPct(drv.powerd)
    elseif drv.b_kind == "onyx" and drv.onyx then
        local c = drv.onyx
        local span_b = math.max(1, (c.max_brightness or 255) - (c.min_brightness or 0))
        if type(c.b_steps) == "number" and c.b_steps >= 1 and c.b_steps <= 64 then
            b_steps = c.b_steps
        elseif span_b >= 1 and span_b <= 64 then
            b_steps = span_b
        end
        if opt and opt.b_pct ~= nil then
            b_pct = opt.b_pct
            b_step = opt.b_step
            is_on = (opt.is_on ~= nil) and opt.is_on or (b_pct > 0)
        elseif type(c.getBrightnessStep) == "function" and b_steps then
            local ok_s, s = pcall(c.getBrightnessStep, c)
            if ok_s and type(s) == "number" then
                b_step = Theme.clamp(round(s), 0, b_steps)
                b_pct = clampPct(b_step / b_steps * 100)
                if type(c.isOn) == "function" then
                    local ok_on, gate_on = pcall(c.isOn, c)
                    is_on = ok_on and gate_on == true
                else
                    is_on = b_step > 0
                end
            end
        elseif c.is_ctm_mixed and type(c.getMixedState) == "function" then
            local ok_m, mb, mw = pcall(c.getMixedState, c)
            if ok_m and type(mb) == "number" then
                b_pct = clampPct(mb)
                w_pct = clampPct(mw or 0)
                is_on = b_pct > 0
                has_w = true
            end
        else
            local ok_b, hw = pcall(c.getBrightness, c)
            if ok_b and type(hw) == "number" then
                b_pct = ctrlToPct(hw, c.min_brightness, c.max_brightness)
                if b_steps then b_step = Theme.clamp(round(hw - (c.min_brightness or 0)), 0, b_steps) end
                if type(c.isOn) == "function" then
                    local ok_on, gate_on = pcall(c.isOn, c)
                    is_on = ok_on and gate_on == true
                else
                    is_on = b_pct > 0
                end
            end
        end
    end
    if is_on and b_pct > 0 then cacheLastNonzero(ui, plugin, b_pct) end

    if drv.w_kind == "powerd" then
        has_w = true
        w_pct = powerdWarmthPct(drv.powerd)
    elseif drv.w_kind == "onyx" and drv.onyx and not drv.onyx.is_ctm_mixed then
        local c = drv.onyx
        local span_w = math.max(1, (c.max_warmth or 255) - (c.min_warmth or 0))
        if type(c.w_steps) == "number" and c.w_steps >= 1 and c.w_steps <= 64 then
            w_steps = c.w_steps
        elseif span_w >= 1 and span_w <= 64 then
            w_steps = span_w
        end
        if opt and opt.w_pct ~= nil then
            has_w = true
            w_pct = opt.w_pct
            w_step = opt.w_step
        elseif type(c.getWarmthStep) == "function" and w_steps then
            local ok_ws, ws = pcall(c.getWarmthStep, c)
            if ok_ws and type(ws) == "number" then
                has_w = true
                w_step = Theme.clamp(round(ws), 0, w_steps)
                w_pct = clampPct(w_step / w_steps * 100)
            end
        else
            local ok_w, hw = pcall(c.getWarmth, c)
            if ok_w and type(hw) == "number" then
                has_w = true
                w_pct = ctrlToPct(hw, c.min_warmth, c.max_warmth)
                if w_steps then w_step = Theme.clamp(round(hw - (c.min_warmth or 0)), 0, w_steps) end
            end
        end
    end
    return {
        available = true,
        driver = drv.mode,
        is_on = is_on,
        brightness_pct = b_pct,
        b_step = b_step,
        b_steps = b_steps,
        has_warmth = has_w,
        warmth_pct = w_pct,
        w_step = w_step,
        w_steps = w_steps,
        warmth_blocked = drv.warmth_blocked == true,
        hint = drv.hint,
    }
end

function OrbitFrontlight.getState(ui, plugin)
    local ok, res = pcall(getStateInner, ui, plugin)
    if ok and type(res) == "table" then return res end
    logger.warn("orbitreader: getState failed:", res)
    return {
        available = false,
        driver = "error",
        is_on = false,
        brightness_pct = 0,
        has_warmth = false,
        warmth_pct = 0,
        warmth_blocked = false,
        hint = nil,
    }
end

function OrbitFrontlight.setBrightnessStep(ui, plugin, step)
    local ok, res = pcall(function()
        local drv = resolveDriver(plugin)
        if drv.b_kind ~= "onyx" or not drv.onyx then
            return OrbitFrontlight.setBrightnessPct(ui, plugin, step)
        end
        local c = drv.onyx
        local steps = c.b_steps or math.max(1, (c.max_brightness or 255) - (c.min_brightness or 0))
        local s = Theme.clamp(round(tonumber(step) or 0), 0, steps)
        local pct = clampPct(s / steps * 100)
        if s > 0 then cacheLastNonzero(ui, plugin, pct) end
        if type(c.setBrightnessStep) == "function" then
            c:setBrightnessStep(s)
        else
            local raw = c.ctm_table and OrbitFrontlight.stepToRaw(s, c.ctm_table) or ((c.min_brightness or 0) + s)
            c:setBrightness(raw)
        end
        setOptimistic(ui, { b_step = s, b_pct = pct, is_on = s > 0 })
        broadcastFlChanged()
        return true
    end)
    if not ok then logger.warn("orbitreader: setBrightnessStep failed:", res); return false end
    return res == true
end

function OrbitFrontlight.setWarmthStep(ui, plugin, step)
    local ok, res = pcall(function()
        local drv = resolveDriver(plugin)
        if drv.w_kind ~= "onyx" or not drv.onyx then
            return OrbitFrontlight.setWarmthPct(ui, plugin, step)
        end
        local c = drv.onyx
        local steps = c.w_steps or math.max(1, (c.max_warmth or 255) - (c.min_warmth or 0))
        local s = Theme.clamp(round(tonumber(step) or 0), 0, steps)
        local pct = clampPct(s / steps * 100)
        if type(c.setWarmthStep) == "function" then
            c:setWarmthStep(s)
        else
            c:setWarmth((c.min_warmth or 0) + s)
        end
        setOptimistic(ui, { w_step = s, w_pct = pct })
        broadcastFlChanged()
        return true
    end)
    if not ok then logger.warn("orbitreader: setWarmthStep failed:", res); return false end
    return res == true
end

function OrbitFrontlight.stepFromTrackPos(track_wgt, x)
    local d = track_wgt and track_wgt.dimen
    local steps = track_wgt and tonumber(track_wgt.steps)
    if not (d and d.w and d.w > 0 and type(x) == "number" and steps and steps >= 1) then return nil end
    local r = tonumber(track_wgt.knob_outer_r) or 0
    local frac
    if r > 0 and d.w > 2 * r then
        frac = Theme.clamp((x - (d.x + r)) / (d.w - 2 * r), 0, 1)
    else
        frac = Theme.clamp((x - d.x) / d.w, 0, 1)
    end
    return Theme.clamp(round(frac * steps), 0, steps)
end

local function setBrightnessPctInner(ui, plugin, pct)
    local drv = resolveDriver(plugin)
    pct = clampPct(pct)
    if drv.b_kind == "powerd" then
        local ok, err = pcall(powerdSetBrightnessPct, drv.powerd, pct, ui, plugin)
        if not ok then logger.warn("orbitreader: powerd setBrightness failed:", err) end
        return ok
    elseif drv.b_kind == "onyx" and drv.onyx then
        local c = drv.onyx
        if type(c.b_steps) == "number" and c.b_steps >= 1 and c.b_steps <= 64 and not c.is_ctm_mixed then
            return OrbitFrontlight.setBrightnessStep(ui, plugin, round(pct / 100 * c.b_steps))
        end
        local ok, err = pcall(function()
            if pct > 0 then cacheLastNonzero(ui, plugin, pct) end
            if c.is_ctm_mixed and type(c.setMixedState) == "function" then
                local _b, cur_w = c:getMixedState()
                c:setMixedState(pct, cur_w)
            else
                local hw = pctToCtrl(pct, c.min_brightness, c.max_brightness)
                c:setBrightness(hw)
            end
            setOptimistic(ui, { b_pct = pct, is_on = pct > 0 })
            broadcastFlChanged()
        end)
        if not ok then logger.warn("orbitreader: onyx setBrightness failed:", err) end
        return ok
    end
    return false
end

function OrbitFrontlight.setBrightnessPct(ui, plugin, pct)
    local ok, res = pcall(setBrightnessPctInner, ui, plugin, pct)
    if not ok then logger.warn("orbitreader: setBrightnessPct failed:", res); return false end
    return res == true
end

local function setWarmthPctInner(ui, plugin, pct)
    local _ = ui
    local drv = resolveDriver(plugin)
    pct = clampPct(pct)
    if drv.w_kind == "powerd" then
        local ok, err = pcall(powerdSetWarmthPct, drv.powerd, pct)
        if not ok then logger.warn("orbitreader: powerd setWarmth failed:", err) end
        return ok
    elseif drv.w_kind == "onyx" and drv.onyx then
        local c = drv.onyx
        if type(c.w_steps) == "number" and c.w_steps >= 1 and c.w_steps <= 64 and not c.is_ctm_mixed then
            return OrbitFrontlight.setWarmthStep(ui, plugin, round(pct / 100 * c.w_steps))
        end
        local ok, err = pcall(function()
            if c.is_ctm_mixed and type(c.setMixedState) == "function" then
                local cur_b = c:getMixedState()
                if cur_b <= 0 then cur_b = readLastNonzero(ui, plugin) end
                c:setMixedState(cur_b, pct)
            else
                local hw = pctToCtrl(pct, c.min_warmth, c.max_warmth)
                c:setWarmth(hw)
            end
            setOptimistic(ui, { w_pct = pct })
            broadcastFlChanged()
        end)
        if not ok then logger.warn("orbitreader: onyx setWarmth failed:", err) end
        return ok
    end
    return false
end

function OrbitFrontlight.setWarmthPct(ui, plugin, pct)
    local ok, res = pcall(setWarmthPctInner, ui, plugin, pct)
    if not ok then logger.warn("orbitreader: setWarmthPct failed:", res); return false end
    return res == true
end

function OrbitFrontlight.turnOff(ui, plugin)
    local ok, res = pcall(function()
        local st = OrbitFrontlight.getState(ui, plugin)
        if st.is_on and st.brightness_pct > 0 then
            cacheLastNonzero(ui, plugin, st.brightness_pct)
        end
        return OrbitFrontlight.setBrightnessPct(ui, plugin, 0)
    end)
    if not ok then logger.warn("orbitreader: turnOff failed:", res); return false end
    return res == true
end

local function turnOnInner(ui, plugin)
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
    elseif drv.b_kind == "onyx" and drv.onyx then
        local c = drv.onyx
        local ok, err = pcall(function()
            local target = readLastNonzero(ui, plugin)
            if type(c.openGate) == "function" then
                pcall(c.openGate, c)
            end
            if type(c.b_steps) == "number" and c.b_steps >= 1 and c.b_steps <= 64 and type(c.setBrightnessStep) == "function" then
                local s = math.max(1, round(target / 100 * c.b_steps))
                c:setBrightnessStep(s)
                setOptimistic(ui, { b_step = s, b_pct = clampPct(s / c.b_steps * 100), is_on = true })
            else
                local hw = pctToCtrl(target, c.min_brightness, c.max_brightness)
                c:setBrightness(hw)
                setOptimistic(ui, { b_pct = target, is_on = true })
            end
            broadcastFlChanged()
        end)
        if not ok then logger.warn("orbitreader: onyx turnOn failed:", err) end
        return ok
    end
    return false
end

function OrbitFrontlight.turnOn(ui, plugin)
    local ok, res = pcall(turnOnInner, ui, plugin)
    if not ok then logger.warn("orbitreader: turnOn failed:", res); return false end
    return res == true
end

function OrbitFrontlight.toggle(ui, plugin)
    local ok, res = pcall(function()
        local st = OrbitFrontlight.getState(ui, plugin)
        if not st.available then return false end
        if st.is_on then
            return OrbitFrontlight.turnOff(ui, plugin)
        end
        return OrbitFrontlight.turnOn(ui, plugin)
    end)
    if not ok then logger.warn("orbitreader: toggle failed:", res); return false end
    return res == true
end

function OrbitFrontlight.stepBrightness(ui, plugin, delta)
    local st = OrbitFrontlight.getState(ui, plugin)
    if not st.available then return false end
    if st.b_steps and st.b_steps >= 1 then
        local cur = st.is_on and (st.b_step or round(st.brightness_pct / 100 * st.b_steps)) or 0
        local ds = (delta > 0) and 1 or -1
        if math.abs(delta) > 1 and math.abs(delta) ~= 5 then ds = delta end
        return OrbitFrontlight.setBrightnessStep(ui, plugin, cur + ds)
    end
    if delta > 0 and not st.is_on then
        return OrbitFrontlight.setBrightnessPct(ui, plugin, math.max(5, delta))
    end
    return OrbitFrontlight.setBrightnessPct(ui, plugin, st.brightness_pct + delta)
end

function OrbitFrontlight.stepWarmth(ui, plugin, delta)
    local st = OrbitFrontlight.getState(ui, plugin)
    if not (st.available and st.has_warmth) then return false end
    if st.w_steps and st.w_steps >= 1 then
        local cur = st.w_step or round(st.warmth_pct / 100 * st.w_steps)
        local ds = (delta > 0) and 1 or -1
        if math.abs(delta) > 1 and math.abs(delta) ~= 5 then ds = delta end
        return OrbitFrontlight.setWarmthStep(ui, plugin, cur + ds)
    end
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

local function showDiagnosticsInner(ui, plugin)
    local st = OrbitFrontlight.getState(ui, plugin)
    local api = isOnyxAndroid() and probeHiddenApiAndDeviceController() or { policy = -1, dc_unlocked = false, can_write_settings = false }
    local lines = {
        "OrbitReader Frontlight Diagnostics",
        string.format("driver: %s (setting=%s)", tostring(st.driver), tostring(getDriverSetting(plugin))),
        string.format("available: %s | on: %s", tostring(st.available), tostring(st.is_on)),
        string.format("brightness: %d%% | warmth: %d%% (has_warmth=%s)", st.brightness_pct or 0, st.warmth_pct or 0, tostring(st.has_warmth)),
        string.format("onyx: %s | hidden_api_policy=%d | dc_unlocked=%s | canWrite=%s",
            tostring(isOnyxAndroid()), tonumber(api.policy) or -1, tostring(api.dc_unlocked), tostring(api.can_write_settings)),
    }
    local drv = resolveDriver(plugin)
    if drv.b_kind == "onyx" and drv.onyx then
        local c = drv.onyx
        table.insert(lines, string.format("onyx_mode: %s | b_type=%s w_type=%s switch_ch=%s",
            tostring(c.onyx_mode or c.name), tostring(c.b_type), tostring(c.w_type), tostring(c.switch_ch)))
        local cur_b = type(c.getBrightness) == "function" and select(2, pcall(c.getBrightness, c)) or "?"
        local cur_w = (c.hasWarmth and c:hasWarmth() and type(c.getWarmth) == "function") and select(2, pcall(c.getWarmth, c)) or "?"
        table.insert(lines, string.format("onyx_range: b=[%s..%s cur=%s] w=[%s..%s cur=%s]",
            tostring(c.min_brightness), tostring(c.max_brightness), tostring(cur_b),
            tostring(c.min_warmth), tostring(c.max_warmth), tostring(cur_w)))
        if type(c.isOn) == "function" then
            local ok_o, on_v = pcall(c.isOn, c)
            table.insert(lines, string.format("isOn: %s", tostring(ok_o and on_v or "err")))
        end
        if type(c.ctm_table) == "table" and #c.ctm_table >= 2 then
            local t = c.ctm_table
            local tail = {}
            for i = math.max(1, #t - 3), #t do table.insert(tail, tostring(t[i])) end
            table.insert(lines, string.format("ctm_table: len=%d [%s, ..., %s]", #t, tostring(t[1]), table.concat(tail, ", ")))
        end
        if type(c.readConfigHint) == "function" then
            local ok_cfg, cfg_v = pcall(c.readConfigHint, c)
            table.insert(lines, string.format("getFrontLightConfigValue = %s", tostring(ok_cfg and cfg_v or "nil")))
        end
    end
    local ok_a, is_android = pcall(function() return Device.isAndroid and Device:isAndroid() == true end)
    if ok_a and is_android then
        pcall(function()
            local android = require("android")
            android.jni:context(android.app.activity.vm, function(jni)
                local act = android.app.activity.clazz
                for _i, key in ipairs({ "screen_brightness", "screen_cold_brightness", "screen_warm_brightness",
                    "screen_ctm_brightness", "screen_ctm_temperature" }) do
                    local v = readSettingsSystemInt(jni, act, key, -999)
                    table.insert(lines, string.format("Settings.System.%s = %s", key, tostring(v)))
                end
                local dc_cls = loadClassWithActivityLoader(jni, act, ONYX_DEVICE_CONTROLLER)
                if dc_cls then
                    local methods = inspectClassMethods(jni, dc_cls, true)
                    local fields = inspectLightTypeFields(jni, dc_cls)
                    local get_lv = findMethodEntry(methods, "getLightValue", 1, true)
                    local max_lv = findMethodEntry(methods, "getMaxLightValue", 1, true)
                    local get_mid = get_lv and (get_lv.method_id or jni.env[0].GetStaticMethodID(jni.env, dc_cls, "getLightValue", "(I)I")) or nil
                    local max_mid = max_lv and (max_lv.method_id or jni.env[0].GetStaticMethodID(jni.env, dc_cls, "getMaxLightValue", "(I)I")) or nil
                    local seen_t = {}
                    for fname, fid in pairs(fields) do
                        seen_t[fid] = true
                        local lv = get_mid and jniCallA(jni, dc_cls, get_mid, "int", true, { { kind = "int", value = fid } }) or "?"
                        local mv = max_mid and jniCallA(jni, dc_cls, max_mid, "int", true, { { kind = "int", value = fid } }) or "?"
                        table.insert(lines, string.format("%s (%d) = %s / max=%s", fname, fid, tostring(lv), tostring(mv)))
                    end
                    for _, std_t in ipairs({
                        { "FL", LIGHT_TYPE_FL }, { "CTM_WARM", LIGHT_TYPE_CTM_WARM },
                        { "CTM_COLD", LIGHT_TYPE_CTM_COLD }, { "CTM_ALL", LIGHT_TYPE_CTM_ALL },
                        { "TEMP", LIGHT_TYPE_TEMP }, { "CTM_BR", LIGHT_TYPE_CTM_BR },
                    }) do
                        if not seen_t[std_t[2]] then
                            local lv = get_mid and jniCallA(jni, dc_cls, get_mid, "int", true, { { kind = "int", value = std_t[2] } }) or "?"
                            local mv = max_mid and jniCallA(jni, dc_cls, max_mid, "int", true, { { kind = "int", value = std_t[2] } }) or "?"
                            table.insert(lines, string.format("LIGHT_TYPE_%s (%d) = %s / max=%s", std_t[1], std_t[2], tostring(lv), tostring(mv)))
                        end
                    end
                    local m_names = {}
                    for mname, list in pairs(methods) do
                        local low = mname:lower()
                        if low:find("light", 1, true) or low:find("ctm", 1, true)
                            or low:find("open", 1, true) or low:find("close", 1, true) then
                            for _, e in ipairs(list) do
                                table.insert(m_names, string.format("%s(%s)", mname, table.concat(e.param_types or {}, ",")))
                            end
                        end
                    end
                    table.sort(m_names)
                    if #m_names > 0 then
                        table.insert(lines, "methods: " .. table.concat(m_names, ", "))
                    end
                    deleteGlobalRef(jni, dc_cls)
                end
            end)
        end)
    end
    local text = table.concat(lines, "\n")
    UIManager:show(InfoMessage:new{ text = text })
    return text
end

function OrbitFrontlight.showDiagnostics(ui, plugin)
    local ok, res = pcall(showDiagnosticsInner, ui, plugin)
    if ok then return res end
    logger.warn("orbitreader: showDiagnostics failed:", res)
    local fallback = "OrbitReader Frontlight Diagnostics\nError: " .. tostring(res)
    pcall(function() UIManager:show(InfoMessage:new{ text = fallback }) end)
    return fallback
end

-- ---------------------------------------------------------- display helpers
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
        local b_delta = st.b_steps and 1 or 5
        table.insert(rows, VerticalSpan:new{ width = px(10) })
        table.insert(rows, Theme.sliderRow{
            w = inner,
            label = _("Brightness"),
            value_text = b_on and (tostring(b_pct) .. "%") or _("Off"),
            frac = b_on and (b_pct / 100) or 0,
            steps = st.b_steps,
            step = b_on and st.b_step or 0,
            palette = p,
            hits = hits,
            tracks = tracks,
            kind = "brightness",
            minus_enabled = b_on and b_pct > 0,
            plus_enabled = b_pct < 100,
            on_minus = { kind = "fl_step", target = "brightness", delta = -b_delta, edge = 0 },
            on_plus = { kind = "fl_step", target = "brightness", delta = b_delta, edge = 100 },
            on_track = { kind = "fl_track", target = "brightness" },
        })
        if st.has_warmth then
            local w_pct = opts.preview_warmth or st.warmth_pct
            local w_delta = st.w_steps and 1 or 5
            table.insert(rows, VerticalSpan:new{ width = px(10) })
            table.insert(rows, Theme.sliderRow{
                w = inner,
                label = _("Warmth"),
                value_text = tostring(w_pct) .. "%",
                frac = w_pct / 100,
                steps = st.w_steps,
                step = st.w_step,
                palette = p,
                hits = hits,
                tracks = tracks,
                kind = "warmth",
                minus_enabled = w_pct > 0,
                plus_enabled = w_pct < 100,
                on_minus = { kind = "fl_step", target = "warmth", delta = -w_delta, edge = 0 },
                on_plus = { kind = "fl_step", target = "warmth", delta = w_delta, edge = 100 },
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
    display_only = false,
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
        HoldPan = { GestureRange:new{ ges = "hold_pan", range = self.dimen } },
        HoldRelease = { GestureRange:new{ ges = "hold_release", range = self.dimen } },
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
    local wgt = self.tracks[target]
    if wgt and wgt.steps and wgt.steps >= 1 then
        local step = OrbitFrontlight.stepFromTrackPos(wgt, pos_x)
        if step == nil then return false end
        if target == "brightness" then
            return OrbitFrontlight.setBrightnessStep(self.ui, self.plugin, step)
        elseif target == "warmth" then
            return OrbitFrontlight.setWarmthStep(self.ui, self.plugin, step)
        end
    end
    local pct = OrbitFrontlight.pctFromTrackPos(wgt, pos_x)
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
    for target, wgt in pairs(self.tracks) do
        if inside(wgt.dimen, pos) then
            self._scrub_target = target
            self._last_x = pos.x
            return true
        end
    end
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

function LightCard:onHoldPan(_args, ges)
    if self._scrub_target and ges and ges.pos then
        self._last_x = ges.pos.x
    end
    return true
end

function LightCard:onHoldRelease(_args, ges)
    if self._scrub_target then
        local target = self._scrub_target
        local end_x = (ges and ges.pos and ges.pos.x) or self._last_x
        self._scrub_target = nil
        self._last_x = nil
        if end_x then
            self:_applyTrack(target, end_x)
            self:refresh()
        end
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
    if self._scrub_target then
        -- Consume Pan silently without flooding E Ink repaints; commit on PanRelease/Swipe.
        self._last_x = pos.x
    end
    return true
end

function LightCard:onPanRelease(_args, ges)
    if self._scrub_target then
        local target = self._scrub_target
        local end_x = (ges and ges.pos and ges.pos.x) or self._last_x
        self._scrub_target = nil
        self._last_x = nil
        self._preview_brightness = nil
        self._preview_warmth = nil
        if end_x then
            self:_applyTrack(target, end_x)
            self:refresh()
        end
    end
    return true
end

function LightCard:onSwipe(_args, ges)
    if not ges then return true end
    local pos = ges.pos
    -- Check if swipe started on (or continued a pan over) a slider track.
    -- KOReader sets Swipe `ges.pos` to the START of the swipe, not the release X!
    local target = self._scrub_target
    if not target and pos then
        for t, wgt in pairs(self.tracks) do
            if inside(wgt.dimen, pos) then
                target = t
                break
            end
        end
    end
    if target then
        local end_x = self._last_x
        if not end_x and pos then
            local dist = tonumber(ges.distance) or 0
            if ges.direction == "east" then
                end_x = pos.x + dist
            elseif ges.direction == "west" then
                end_x = pos.x - dist
            else
                end_x = pos.x
            end
        end
        self._scrub_target = nil
        self._last_x = nil
        self._preview_brightness = nil
        self._preview_warmth = nil
        if end_x then
            self:_applyTrack(target, end_x)
            self:refresh()
        end
        return true
    end
    if ges.direction == "north" and inside(self.card_rect, pos) then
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
    clearOptimistic(ui)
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
