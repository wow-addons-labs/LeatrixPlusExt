-- LeatrixPlusExt：模块公共工具（在 Core.lua 之后、模块之前加载）
-- 只做无状态的小工具，避免各模块各写一份。
-- Core.lua 已经建好 ns.Utils，本文件只做扩展；Core 内部引用一律放在运行时。

local _, ns = ...

local U = ns.Utils

-- ---------------------------------------------------------------------------
-- 机密值
-- ---------------------------------------------------------------------------
-- 12.0 客户端可能把 API 返回值标成机密值：比较、运算、tostring 都会报错。
-- 统一按「读不到」处理，返回 nil 由调用方决定回退。

local function secretFlag(value)
    if type(issecretvalue) ~= "function" then return false end
    local ok, secret = pcall(issecretvalue, value)
    if not ok then return nil end
    return secret and true or false
end

local function accessFlag(value)
    if type(canaccessvalue) ~= "function" then return true end
    local ok, allowed = pcall(canaccessvalue, value)
    if not ok then return nil end
    if allowed == false then return false end
    if allowed == true then return true end
    return nil
end

-- 保守判断：接口报错或返回不可访问都算「读不到」
function U.IsSecret(value)
    local secret = secretFlag(value)
    if secret == nil or secret then return true end
    local access = accessFlag(value)
    if access == nil or access == false then return true end
    return false
end

-- 原值或 nil；语义与 QuickMark / GroupLootCounts / Environment 原有的守卫一致
function U.Plain(value)
    if U.IsSecret(value) then return nil end
    local okNil, isNil = pcall(function() return value == nil end)
    if not okNil or isNil then return nil end
    return value
end

-- 类型化版本；语义与 ItemLevel 原有的 Number / Text 一致
function U.PlainNumber(value)
    if type(value) ~= "number" then return nil end
    if secretFlag(value) then return nil end
    if accessFlag(value) == false then return nil end
    return value
end

function U.PlainString(value)
    if type(value) ~= "string" or value == "" then return nil end
    if secretFlag(value) then return nil end
    if accessFlag(value) == false then return nil end
    return value
end

-- 任意值转文本；机密值、nil、tostring 失败都返回 nil（等价于 Core 的 SafeToString）
function U.ToText(value)
    if secretFlag(value) then return nil end
    local okNil, isNil = pcall(function() return value == nil end)
    if not okNil or isNil then return nil end
    local ok, text = pcall(tostring, value)
    if ok and text ~= nil then return text end
    return nil
end

-- ---------------------------------------------------------------------------
-- 打印
-- ---------------------------------------------------------------------------
ns.PRINT_PREFIX = "|cff66ccffLeatrixPlusExt|r "

function ns.Print(msg)
    print(ns.PRINT_PREFIX .. tostring(msg))
end

-- ---------------------------------------------------------------------------
-- 选项子表
-- ---------------------------------------------------------------------------
-- 开关值直接存 DB[key]；这里只管带默认值的子设置表。
-- 每次从 ns.DB 取子表，不缓存引用（Core 重新指向全局存档后仍然有效）。
function ns.Options(storeKey, defaults)
    defaults = type(defaults) == "table" and defaults or {}

    local function Store()
        local store = ns.DB[storeKey]
        if type(store) ~= "table" then
            store = {}
            ns.DB[storeKey] = store
        end
        return store
    end

    local function Get(key)
        local value = Store()[key]
        if value == nil then return defaults[key] end
        return value
    end

    local function Set(key, value)
        Store()[key] = value
    end

    return { Store = Store, Get = Get, Set = Set }
end

-- ---------------------------------------------------------------------------
-- 确认弹窗
-- ---------------------------------------------------------------------------
-- 按 key 注册一次并复用；没有 StaticPopup 的客户端返回 false，由调用方回退。
-- onAccept 只接收 data（与 StaticPopup OnAccept 的第二个参数对应）。
function U.Confirm(key, text, onAccept, opts)
    if type(StaticPopupDialogs) ~= "table" or type(StaticPopup_Show) ~= "function" then
        return false
    end

    opts = opts or {}
    if not StaticPopupDialogs[key] then
        StaticPopupDialogs[key] = {
            text = text,
            button1 = opts.button1 or _G.YES or "确定",
            button2 = opts.button2 or _G.NO or "取消",
            OnAccept = function(_, data)
                if onAccept then onAccept(data) end
            end,
            timeout = 0,
            whileDead = true,
            hideOnEscape = true,
            preferredIndex = 3,
        }
    end

    StaticPopup_Show(key, opts.arg1, opts.arg2, opts.data)
    return true
end
