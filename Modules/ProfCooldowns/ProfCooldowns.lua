-- LeatrixPlusExt 模块：专业冷却监控（账号级）
-- 精简移植自独立插件 CraftCD / ProfCooldowns，只保留固定五条冷却：
--   奥金转化、元素转化（多条合并成一行）、月布、筛盐器、钻研（Dedicated Study）。
-- 列表内嵌在齿轮配置页里；冷却到点时弹出一个汇总提醒窗口（可拖动），
-- 点右上角 × 可以选择处理方式（已经用了 / 稍后再提醒 / 不再提醒这一项），
-- 选中后窗口自动关闭。
-- 没有小地图按钮、提前预警和未知配方发现。
--
-- 冷却读取分三级，精度从高到低：
--   auth  专业窗口的精确剩余时间（本客户端确认会报告冷却时，冷却结束也按精确处理）
--   api   法术 / 物品冷却 API
--   est   施放后没读到任何计时，先按标准时长记一笔（列表里显示 ~）
-- 时间按真实日期保存，角色离线后继续计时。
local ADDON, NS = ...

local DB = NS.DB
local Utils = NS.Utils
local MakeHeading = Utils.MakeHeading

local H = 3600
local MIN_CD = 60          -- 比这个短的读数是公共冷却，不算真实冷却
local TICK = 30            -- 就绪提醒和列表刷新间隔（秒）
local DATA_KEY = "profCooldownsData"

------------------------------------------------------------------------------
-- 监控的五条冷却
------------------------------------------------------------------------------
local SLOTS = {
    {
        key = "arcanite",
        name = "奥金转化",
        spells = { 17187 },
        dur = 47 * H,
        names = { "transmute: arcanite", "转化：奥金", "转化: 奥金" },
    },
    {
        key = "essence",
        name = "元素转化",
        spells = { 17559, 17560, 17561, 17562, 17563, 17564, 17565, 17566, 25146 },
        dur = 23 * H,
        names = {
            "transmute: air to fire", "transmute: fire to earth",
            "transmute: earth to water", "transmute: water to air",
            "transmute: undeath to water", "transmute: water to undeath",
            "transmute: life to earth", "transmute: earth to life",
            "transmute: elemental fire",
            "转化：空气到火焰", "转化：火焰到大地", "转化：大地到水",
            "转化：水到空气", "转化：亡灵到水", "转化：水到亡灵",
            "转化：生命到大地", "转化：大地到生命", "转化：元素火焰",
        },
    },
    {
        key = "mooncloth",
        name = "月布",
        spells = { 18560 },
        dur = 95 * H,
        names = { "mooncloth", "月布" },
    },
    -- 盐罐的计时在角色身上，不在物品上；物品冷却只是读取来源。
    -- 工程也能做一个同名配方，所以只有精确法术 ID 才能触发估算（见 OnTrackedCast）。
    {
        key = "salt",
        name = "筛盐器",
        item = 15846,
        spells = { 19566 },
        dur = 71 * H,
        names = { "salt shaker", "refined deeprock salt", "筛盐器", "盐罐",
                  "精炼的深岩之盐", "精炼深岩之盐" },
    },
    {
        -- 显示名优先用客户端里的法术名（见 ResolveNames），这里只是中文兜底
        -- Dedicated Study 的官方中文名是「钻研」（繁体客户端写作「鑽研」）
        key = "study",
        name = "钻研",
        spells = { 1225469 },
        dur = 23 * H,
        names = { "dedicated study", "钻研", "鑽研", "专注研习" },
    },
}

local SPELL_SLOT = {}   -- 法术 ID -> 冷却条目
local NAME_SLOT = {}    -- 配方名（小写）-> 冷却条目

for index, slot in ipairs(SLOTS) do
    slot.order = index
    for _, id in ipairs(slot.spells) do
        SPELL_SLOT[id] = slot
    end
    for _, name in ipairs(slot.names or {}) do
        NAME_SLOT[name:lower()] = slot
    end
end

------------------------------------------------------------------------------
-- 通用小工具
------------------------------------------------------------------------------
local function pack(...) return { n = select("#", ...), ... } end

-- 调用可能不存在、或者在这个客户端会报错的 API
local function Try(fn, ...)
    if type(fn) ~= "function" then return end
    local r = pack(pcall(fn, ...))
    if not r[1] then return end
    return unpack(r, 2, r.n)
end

local function IsSecret(value)
    if issecretvalue then
        local ok, secret = pcall(issecretvalue, value)
        return ok and secret and true or false
    end
    return false
end

local function Now()
    return (GetServerTime and GetServerTime()) or time()
end

local Print = NS.Print

-- 2天23小时 / 5小时12分 / 45分钟 / 不到1分钟
local function FormatTime(sec)
    sec = math.max(0, math.floor(sec or 0))
    local d = math.floor(sec / 86400)
    local h = math.floor((sec % 86400) / 3600)
    local m = math.floor((sec % 3600) / 60)
    if d > 0 then
        return h > 0 and (d .. "天" .. h .. "小时") or (d .. "天")
    end
    if h > 0 then
        return m > 0 and (h .. "小时" .. m .. "分") or (h .. "小时")
    end
    if m > 0 then return m .. "分钟" end
    return "不到1分钟"
end

local function ClassHex(class)
    local colors = CUSTOM_CLASS_COLORS or RAID_CLASS_COLORS
    local color = class and colors and colors[class]
    if color then
        if type(color.colorStr) == "string" then return color.colorStr end
        return string.format("ff%02x%02x%02x",
            (color.r or 1) * 255, (color.g or 1) * 255, (color.b or 1) * 255)
    end
    return "ffffffff"
end

------------------------------------------------------------------------------
-- 保存数据
------------------------------------------------------------------------------
local PCD              -- DB.profCooldownsData
local me, meKey        -- 当前角色的记录
local started = false
local sessionStart
local alerted = {}
local muted = {}           -- 「稍后再提醒」：本次登录不再提醒的条目
local reportedLogin = false
local scanAfterCombat = false
local dirty = false

local panelRefresh
local Start, Stop
local ResolveNames        -- 定义在 SpellName 之后

local function Enabled()
    return DB.profCooldowns ~= false
end

-- 三个提醒开关，都是默认开启
local function AlertWindowOn()
    return DB.profCooldownsAlertWindow ~= false
end

local function ChatAlertOn()
    return DB.profCooldownsChatAlert ~= false
end

local function AskReasonOn()
    return DB.profCooldownsAskReason ~= false
end

local function Data()
    local data = DB[DATA_KEY]
    if type(data) ~= "table" then
        data = {}
        DB[DATA_KEY] = data
    end
    if type(data.chars) ~= "table" then data.chars = {} end
    if type(data.show) ~= "table" then data.show = {} end
    if type(data.learnedIDs) ~= "table" then data.learnedIDs = {} end
    if type(data.apiSeen) ~= "table" then data.apiSeen = {} end
    PCD = data
    if ResolveNames then ResolveNames() end
    return data
end

-- 勾选只控制提醒（弹窗和聊天）；记录和列表始终包含全部五项
local function SlotShown(slot)
    if not PCD then return true end
    local value = PCD.show[slot.key]
    if value == nil then return true end
    return value and true or false
end

local function MarkDirty()
    dirty = true
end

-- 一次扫描里会改很多条，攒到扫描结束再刷新面板
local function Flush()
    if not dirty then return end
    dirty = false
    if panelRefresh then pcall(panelRefresh) end
end

local function InitCharacter()
    local name = UnitName("player") or "Unknown"
    local realm = (GetRealmName and GetRealmName()) or ""
    meKey = name .. "-" .. realm
    local c = PCD.chars[meKey]
    if type(c) ~= "table" then c = {} end
    c.cds = type(c.cds) == "table" and c.cds or {}
    c.name, c.realm = name, realm
    local _, class = UnitClass("player")
    c.class = class or c.class
    local level = UnitLevel("player")
    if type(level) == "number" and level > 0 then c.level = level end
    c.lastSeen = Now()
    PCD.chars[meKey] = c
    me = c
    return c
end

------------------------------------------------------------------------------
-- 从游戏读取冷却
------------------------------------------------------------------------------
local WRAP = 2 ^ 32 / 1000

-- 起止时间（GetTime 基准）-> 剩余秒数；nil 表示没有可用读数
local function RemainingFrom(start, duration)
    if IsSecret(start) or IsSecret(duration) then return nil end
    if type(start) ~= "number" or type(duration) ~= "number" then return nil end
    if duration <= 0 or start <= 0 then return 0 end
    if duration < MIN_CD then return nil end
    local t = GetTime()
    if start > t + 1 then start = start - WRAP end
    return math.max(0, start + duration - t)
end

local function SpellRemaining(spellID)
    if not spellID then return nil end
    if C_Spell and C_Spell.GetSpellCooldown then
        local info = Try(C_Spell.GetSpellCooldown, spellID)
        if type(info) == "table" then
            return RemainingFrom(info.startTime, info.duration)
        end
    end
    if GetSpellCooldown then
        local start, duration = Try(GetSpellCooldown, spellID)
        return RemainingFrom(start, duration)
    end
end

local function ItemRemaining(itemID)
    local fns = {}
    if C_Container and C_Container.GetItemCooldown then fns[#fns + 1] = C_Container.GetItemCooldown end
    if C_Item and C_Item.GetItemCooldown then fns[#fns + 1] = C_Item.GetItemCooldown end
    if GetItemCooldown then fns[#fns + 1] = GetItemCooldown end
    for _, fn in ipairs(fns) do
        local start, duration = Try(fn, itemID)
        if type(start) == "table" then start, duration = start.startTime, start.duration end
        if start ~= nil then return RemainingFrom(start, duration) end
    end
end

local function ItemCount(itemID, includeBank)
    local count
    if C_Item and C_Item.GetItemCount then count = Try(C_Item.GetItemCount, itemID, includeBank) end
    if count == nil and GetItemCount then count = Try(GetItemCount, itemID, includeBank) end
    if IsSecret(count) or type(count) ~= "number" then return 0 end
    return count
end

-- 这个角色是否学过某个法术（专业配方也会通过配方 API 回答）
local function QueryKnown(spellID)
    if not spellID then return false end
    if IsPlayerSpell and Try(IsPlayerSpell, spellID) then return true end
    if C_SpellBook and C_SpellBook.IsSpellKnown and Try(C_SpellBook.IsSpellKnown, spellID) then
        return true
    end
    if IsSpellKnown and Try(IsSpellKnown, spellID) then return true end
    if C_TradeSkillUI and C_TradeSkillUI.GetRecipeInfo then
        local info = Try(C_TradeSkillUI.GetRecipeInfo, spellID)
        if type(info) == "table" and info.learned then return true end
    end
    return false
end

local function SpellName(spellID)
    if C_Spell and C_Spell.GetSpellName then
        local name = Try(C_Spell.GetSpellName, spellID)
        if type(name) == "string" and not IsSecret(name) then return name end
    end
    if C_Spell and C_Spell.GetSpellInfo then
        local info = Try(C_Spell.GetSpellInfo, spellID)
        if type(info) == "table" and type(info.name) == "string" then return info.name end
    end
    if GetSpellInfo then
        local name = Try(GetSpellInfo, spellID)
        if type(name) == "string" then return name end
    end
end

-- 「Dedicated Study」的显示名：优先用客户端里的法术名（中文），
-- 客户端给不出中文时保留 SLOTS 里的中文兜底名。
local namesResolved = false
ResolveNames = function()
    if namesResolved then return end
    local slot = SPELL_SLOT[1225469]
    if not slot then return end
    local name = SpellName(1225469)
    if type(name) ~= "string" or name == "" then return end
    -- 去掉法术链接的颜色代码
    local plain = name:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
    plain = plain:gsub("^%s+", "")
    plain = plain:gsub("%s+$", "")
    if plain == "" then return end
    if plain:find("[\128-\255]") then
        slot.name = plain
    end
    namesResolved = true
end

-- 记住按名字匹配到的新法术 ID（Forever 如果改过 ID，下次直接按 ID 匹配）
local function LearnID(slot, spellID)
    if not spellID or slot.item then return end
    for _, id in ipairs(slot.spells) do
        if id == spellID then return end
    end
    if PCD.learnedIDs[slot.key] ~= spellID then
        PCD.learnedIDs[slot.key] = spellID
        SPELL_SLOT[spellID] = slot
    end
end

local function SpellIDsFor(slot)
    local ids = {}
    for _, id in ipairs(slot.spells) do ids[#ids + 1] = id end
    local learned = PCD.learnedIDs[slot.key]
    if learned then
        local found = false
        for _, id in ipairs(ids) do
            if id == learned then found = true; break end
        end
        if not found then ids[#ids + 1] = learned end
    end
    return ids
end

--[[ 记录一条读数。
     how:  "auth" 精确（专业窗口），"api" 冷却 API，est 标准时长估算，"known" 只会没有读数
     strong: 刚施放 / 专业窗口列表里看到，可信度更高 ]]
local function Store(slot, remaining, how, strong)
    if not me then return end
    me.cds = type(me.cds) == "table" and me.cds or {}
    local e = me.cds[slot.key]
    if not e then
        e = {}
        me.cds[slot.key] = e
    end
    e.known = true

    local now = Now()
    local hasFuture = e.expires and e.expires > now
    if how == "known" then
        if not e.expires then e.expires = 0 end
    elseif remaining and remaining > 0 then
        e.expires = now + math.floor(remaining + 0.5)
        e.est = (how == "est") or nil
    elseif how == "auth" or not hasFuture then
        -- 「就绪」。单纯一次 API 读到的 0 不覆盖已保存的未来时间，
        -- 以防这个客户端的 API 根本不报告该冷却。
        e.expires = 0
        e.est = nil
    end
    me.lastSeen = now
    MarkDirty()
end

-- 角色能不能用这件物品（盐罐需要制皮 250；工程做的盐罐不该计时）
local function CanUseItem(itemID)
    local fn = (C_Item and C_Item.IsUsableItem) or IsUsableItem
    if not fn then return true end
    local usable = Try(fn, itemID)
    if IsSecret(usable) then return true end
    return usable ~= false and usable ~= nil
end

-- 返回物品冷却读数（nil 表示没有可用读数），让「刚使用」能区分「没有冷却」和「没读到」
local function ScanItemSlot(slot)
    local e = me.cds and me.cds[slot.key]
    local inBags = ItemCount(slot.item, false)
    local usable = inBags > 0 and CanUseItem(slot.item)
    if not (e and e.known) and not usable then return end
    local rem = ItemRemaining(slot.item)
    if rem and rem > 0 then
        PCD.apiSeen[slot.key] = true
        Store(slot, rem, "api")
    elseif rem == 0 and usable then
        Store(slot, 0, PCD.apiSeen[slot.key] and "auth" or "api")
    elseif usable then
        Store(slot, nil, "known")
    end
    return rem
end

local function ScanSpellSlot(slot)
    local e = me.cds and me.cds[slot.key]
    local knownBefore = e and e.known
    local known = false
    local best, sawZero, anyReading
    local multi = #slot.spells > 1

    for _, id in ipairs(SpellIDsFor(slot)) do
        local knownSpell = QueryKnown(id)
        if knownSpell then known = true end
        if knownSpell or knownBefore then
            local rem = SpellRemaining(id)
            if rem ~= nil then
                if rem > 0 then
                    -- 合并条目里，没学过的法术也可能读到自己那份共享计时，
                    -- 正数照收（取最大值）；负数（0）只信学过的法术。
                    anyReading = true
                    if not best or rem > best then best = rem end
                elseif knownSpell or not multi then
                    anyReading = true
                    sawZero = true
                end
            end
        end
    end

    if not (known or knownBefore) then return end
    if best then
        PCD.apiSeen[slot.key] = true
        Store(slot, best, "api")
    elseif anyReading and sawZero then
        Store(slot, 0, PCD.apiSeen[slot.key] and "auth" or "api")
    elseif known then
        Store(slot, nil, "known")
    end
end

local function ScanMe()
    if not PCD then Data() end
    if InCombatLockdown and InCombatLockdown() then
        scanAfterCombat = true
        return
    end
    if not me then return end
    for _, slot in ipairs(SLOTS) do
        if slot.item then
            ScanItemSlot(slot)
        else
            ScanSpellSlot(slot)
        end
    end
    me.lastSeen = Now()
    local _, class = UnitClass("player")
    me.class = class or me.class
    local level = UnitLevel("player")
    if type(level) == "number" and level > 0 then me.level = level end
    MarkDirty()
    Flush()
end

------------------------------------------------------------------------------
-- 专业窗口
------------------------------------------------------------------------------
local function ViewingOtherProfession()
    local T = C_TradeSkillUI
    if T then
        for _, fn in ipairs({ "IsTradeSkillLinked", "IsTradeSkillGuild",
                              "IsTradeSkillGuildMember", "IsNPCCrafting" }) do
            if T[fn] and Try(T[fn]) then return true end
        end
    end
    if IsTradeSkillLinked and Try(IsTradeSkillLinked) then return true end
    return false
end

local professionFrameOpen = false

local function ProfessionOpen()
    local T = C_TradeSkillUI
    if T and T.IsTradeSkillReady and not Try(T.IsTradeSkillReady) then return false end
    if professionFrameOpen then return true end
    for _, name in ipairs({ "ProfessionsFrame", "TradeSkillFrame" }) do
        local frame = _G[name]
        if type(frame) == "table" and frame.IsShown and frame:IsShown() then
            return true
        end
    end
    return false
end

local function RecipeRemaining(recipeID)
    local T = C_TradeSkillUI
    if not (T and T.GetRecipeCooldown) then return nil end
    local ok, cd = pcall(T.GetRecipeCooldown, recipeID)
    if not ok or IsSecret(cd) then return nil end
    if cd == nil then return 0 end
    if type(cd) ~= "number" then return nil end
    return math.max(0, cd)
end

-- 同一轮扫描里，同一冷却的多条配方先汇总再写一次
local function ScanProfession()
    if not me then return end
    if InCombatLockdown and InCombatLockdown() then return end
    if not ProfessionOpen() or ViewingOtherProfession() then return end

    local found = {}
    local function Mark(slot)
        local f = found[slot.key]
        if not f then
            f = { slot = slot, learned = true }
            found[slot.key] = f
        end
        return f
    end

    local function Consider(slot, rem)
        local f = Mark(slot)
        if rem and rem > 0 then
            PCD.recipeApiWorks = true
            if not f.best or rem > f.best then f.best = rem end
        elseif rem == 0 then
            f.sawZero = true
        end
    end

    local function Apply()
        local readyHow = PCD.recipeApiWorks and "auth" or "api"
        for _, f in pairs(found) do
            if f.best then
                Store(f.slot, f.best, "auth", true)
            elseif f.sawZero then
                Store(f.slot, 0, readyHow, true)
            else
                Store(f.slot, nil, "known", true)
            end
        end
        MarkDirty()
        Flush()
    end

    local T = C_TradeSkillUI
    if T and T.GetAllRecipeIDs and T.GetRecipeInfo then
        local ids = Try(T.GetAllRecipeIDs)
        if type(ids) ~= "table" or #ids == 0 then return end
        for _, id in ipairs(ids) do
            local info = Try(T.GetRecipeInfo, id)
            if type(info) == "table" and type(info.name) == "string" and info.learned then
                local slot = SPELL_SLOT[id]
                if not slot then
                    slot = NAME_SLOT[info.name:lower()]
                    if slot and not slot.item then
                        LearnID(slot, id)
                    end
                end
                -- 专业窗口里的「盐罐」是工程配方，不能当成制皮的实际使用
                if slot and slot.item then slot = nil end
                if slot then
                    Consider(slot, RecipeRemaining(id))
                end
            end
        end
        Apply()
        return
    end

    -- 旧版（Classic 风格）专业窗口 API
    if GetNumTradeSkills and GetTradeSkillInfo then
        local count = Try(GetNumTradeSkills) or 0
        for i = 1, count do
            local name, kind = Try(GetTradeSkillInfo, i)
            if type(name) == "string" and kind ~= "header" and kind ~= "subheader" then
                local slot = NAME_SLOT[name:lower()]
                if slot and not slot.item then
                    local cd = GetTradeSkillCooldown and Try(GetTradeSkillCooldown, i)
                    if IsSecret(cd) then cd = nil end
                    if type(cd) == "number" then
                        Consider(slot, cd)
                    else
                        Mark(slot)
                    end
                end
            end
        end
        Apply()
    end
end

------------------------------------------------------------------------------
-- 施放时
------------------------------------------------------------------------------
-- byID: 只有精确法术 ID 命中才算（盐罐要区分工程配方同名）
local function OnTrackedCast(slot, byID)
    if not me then return end
    local castAt = Now()

    if slot.item then
        local function ReadItem(final)
            local rem = ScanItemSlot(slot)
            local cur = me.cds[slot.key]
            if final and byID and rem == nil
                and not (cur and cur.expires and cur.expires > castAt) then
                Store(slot, slot.dur, "est", true)
            end
            Flush()
        end
        C_Timer.After(1.5, function() ReadItem(false) end)
        C_Timer.After(4, function() ReadItem(true) end)
        return
    end

    local e = me.cds[slot.key]
    if not e then
        e = {}
        me.cds[slot.key] = e
    end
    e.known = true
    if not e.expires then e.expires = 0 end

    local function ReadSpell(final)
        ScanSpellSlot(slot)
        ScanProfession()
        local cur = me.cds[slot.key]
        if final and cur and not (cur.expires and cur.expires > castAt) then
            Store(slot, slot.dur, "est", true)
        end
        Flush()
    end
    C_Timer.After(1.5, function() ReadSpell(false) end)
    C_Timer.After(4, function() ReadSpell(true) end)
end

local function OnCast(spellID)
    if IsSecret(spellID) or type(spellID) ~= "number" then return end
    local slot = SPELL_SLOT[spellID]
    local byID = slot ~= nil
    if not slot then
        local name = SpellName(spellID)
        if name then
            slot = NAME_SLOT[name:lower()]
            if slot then LearnID(slot, spellID) end
        end
    end
    if slot then OnTrackedCast(slot, byID) end
end

------------------------------------------------------------------------------
-- 列表（面板、聊天、命令共用）
------------------------------------------------------------------------------
local function CharLabel(c, withRealm)
    local name = (c and c.name) or "?"
    if withRealm and c and c.realm and c.realm ~= "" then
        name = name .. "-" .. c.realm
    end
    return "|c" .. ClassHex(c and c.class) .. name .. "|r"
end

local function LastSeenText(c)
    if c == me then return "当前角色" end
    local seen = c and c.lastSeen
    if type(seen) ~= "number" or seen <= 0 then return "上次在线未知" end
    local ago = Now() - seen
    if ago < 60 then return "刚刚在线" end
    return "上次在线 " .. FormatTime(ago) .. "前"
end

-- ignoreShow = true 时连取消勾选的条目一起返回（列表、/lpext cd 用）；
-- 默认只返回勾选了提醒的条目（弹窗、聊天用）
local function BuildRows(now, ignoreShow)
    now = now or Now()
    local rows = {}
    if not PCD then return rows end
    for key, c in pairs(PCD.chars) do
        if type(c) == "table" and type(c.cds) == "table" then
            for _, slot in ipairs(SLOTS) do
                if ignoreShow or SlotShown(slot) then
                    local e = c.cds[slot.key]
                    if type(e) == "table" and e.known then
                        local exp = tonumber(e.expires) or 0
                        local rem = exp > now and (exp - now) or 0
                        rows[#rows + 1] = {
                            charKey = key,
                            c = c,
                            slot = slot,
                            e = e,
                            exp = exp,
                            rem = rem,
                        }
                    end
                end
            end
        end
    end
    table.sort(rows, function(a, b)
        -- 剩余时间升序，就绪（0）自然排在最前
        if a.rem ~= b.rem then return a.rem < b.rem end
        if a.charKey ~= b.charKey then return a.charKey < b.charKey end
        return a.slot.order < b.slot.order
    end)
    return rows
end

local function RemText(row)
    if row.rem <= 0 then return "|cff33ff99就绪|r" end
    local text = FormatTime(row.rem)
    if row.e.est then text = "~" .. text end
    return text
end

local function FindChar(text)
    text = tostring(text or ""):lower()
    if text == "" then return end
    for key, c in pairs(PCD.chars) do
        if key:lower() == text then return key, c end
        local full = ((c.name or "") .. "-" .. (c.realm or "")):lower()
        if full == text then return key, c end
        if c.name and c.name:lower() == text then return key, c end
    end
end

------------------------------------------------------------------------------
-- 删除角色
------------------------------------------------------------------------------
local FORGET_POPUP = "LEATRIXPLUSEXT_PROFCOOLDOWNS_FORGET"

local function ForgetChar(charKey)
    if type(charKey) ~= "string" or not PCD then return end
    local c = PCD.chars[charKey]
    if not c then return end
    PCD.chars[charKey] = nil
    if charKey == meKey then
        -- 当前角色会被下一次扫描重新记录
        me = nil
        InitCharacter()
        C_Timer.After(0.5, ScanMe)
    end
    Print("已删除角色 " .. tostring(c.name or charKey) .. " 的专业冷却记录。")
    MarkDirty()
    Flush()
end

local function ShowForgetConfirm(charKey, label)
    if Utils.Confirm(FORGET_POPUP, "删除 %s 的专业冷却记录？", ForgetChar,
        { arg1 = label or charKey, data = charKey,
          button1 = YES or "确定", button2 = NO or "取消" }) then
        return
    end
    -- 极少数客户端没有 StaticPopup：退回命令
    Print("游戏不支持确认弹窗。输入 /lpext cd forget "
        .. tostring(label or charKey) .. " 删除。")
end

------------------------------------------------------------------------------
-- 配置页
------------------------------------------------------------------------------
local ROW_HEIGHT = 34
local LIST_WIDTH = 236
local panelFrame

local function CreateRow(parent)
    local row = CreateFrame("Frame", nil, parent)
    row:SetSize(LIST_WIDTH, ROW_HEIGHT)

    row.nameText = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    row.nameText:SetPoint("TOPLEFT", 2, -1)
    row.nameText:SetJustifyH("LEFT")

    row.seenText = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    row.seenText:SetPoint("TOPRIGHT", -2, -2)
    row.seenText:SetJustifyH("RIGHT")

    row.cdText = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    row.cdText:SetPoint("TOPLEFT", 2, -17)
    row.cdText:SetJustifyH("LEFT")

    row.remText = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    row.remText:SetPoint("TOPRIGHT", -2, -16)
    row.remText:SetJustifyH("RIGHT")

    -- 角色名上的透明按钮：点击删除该角色的记录
    row.delete = CreateFrame("Button", nil, row)
    row.delete:SetPoint("LEFT", row.nameText, "LEFT", 0, 0)
    row.delete:SetHeight(14)
    Utils.AssignTooltip(row.delete, "点击删除这个角色的专业冷却记录。", parent)

    return row
end

local function UpdateRow(row, data)
    local c = data.c
    local name = c.name or data.charKey
    local text = "|c" .. ClassHex(c.class) .. name .. "|r"
    if type(c.level) == "number" and c.level > 0 then
        text = text .. "  |cff888888Lv " .. c.level .. "|r"
    end
    row.nameText:SetText(text)
    row.seenText:SetText(LastSeenText(c))
    row.cdText:SetText(data.slot.name)
    row.remText:SetText(RemText(data))
    row.delete:SetWidth(math.max(24, row.nameText:GetStringWidth()))
    row.delete:SetScript("OnClick", function()
        ShowForgetConfirm(data.charKey, name)
    end)
end

-- 页面顶部的三个提醒开关（都默认开启）
local REMINDER_OPTIONS = {
    {
        key = "profCooldownsAlertWindow",
        label = "就绪时弹出提醒窗口",
        tip = "有冷却完成时弹出汇总窗口，登录时也会整理出已经完成的项。"
            .. "\n\n关掉后只在聊天框提醒。",
    },
    {
        key = "profCooldownsChatAlert",
        label = "同时在聊天框提醒",
        tip = "冷却完成时和登录时在聊天框发一条消息。"
            .. "\n\n可以和弹窗同时开启，也可以只开其中一个。",
    },
    {
        key = "profCooldownsAskReason",
        label = "关闭时选择处理方式",
        tip = "点提醒窗口右上角的 × 时，每条冷却下方会出现处理方式；"
            .. "选中后窗口立即关闭。"
            .. "\n\n关掉后点 × 直接关闭。",
    },
}

-- 和官方 MakeCB 一样：不要改复选框本身的宽高，否则模板贴图会被拉伸、
-- 和旁边的文字糊在一起。宽度只用点击区域（SetHitRectInsets）扩展。
local CHECK_ROW_STEP = 26

local function MakeCheckbox(parent, text, tooltip, tooltipRef)
    local checkbox = CreateFrame("CheckButton", nil, parent, "ChatConfigCheckButtonTemplate")
    local label = checkbox:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    label:SetPoint("LEFT", 20, 0)
    label:SetJustifyH("LEFT")
    label:SetWordWrap(false)
    label:SetText(text)
    checkbox.f = label

    -- 这里只决定点击范围；刚创建时中文可能量出 0，给个兜底值
    local width = label:GetStringWidth()
    if not width or width <= 0 then width = 120 end
    checkbox:SetHitRectInsets(0, -width + 4, 0, 0)

    Utils.AssignTooltip(checkbox, tooltip, tooltipRef)
    return checkbox
end

local function BuildPanel(parent, configPanel)
    Data()
    panelFrame = configPanel

    -- 左列：提醒开关 + 监控项（固定坐标，不按文字宽度排版）
    local left = CreateFrame("Frame", nil, parent)
    left:SetPoint("TOPLEFT", 0, 0)
    left:SetSize(250, 200)

    -- 右列：全部角色列表
    local right = CreateFrame("Frame", nil, parent)
    right:SetPoint("TOPLEFT", 260, 0)
    right:SetPoint("BOTTOMRIGHT", 0, 0)

    MakeHeading(left, "提醒", 0, 0)

    local settingsBoxes = {}
    local y = -18
    for _, option in ipairs(REMINDER_OPTIONS) do
        local box = MakeCheckbox(left, option.label, option.tip, configPanel)
        box:SetPoint("TOPLEFT", 0, y)
        box.optionKey = option.key
        box:SetChecked(DB[option.key] ~= false)
        box:SetScript("OnClick", function(self)
            DB[self.optionKey] = self:GetChecked() and true or false
        end)
        settingsBoxes[option.key] = box
        y = y - CHECK_ROW_STEP
    end

    MakeHeading(left, "监控项", 0, -102)

    -- 五个监控项排两列，坐标固定：左列三项，右列两项
    local columns = { 0, 120 }
    local rowOf = { 1, 1, 2, 2, 3 }   -- 每个条目在第几行
    local colOf = { 1, 2, 1, 2, 1 }   -- 每个条目在第几列
    local monitorY = -124

    local checkboxes = {}
    for index, slot in ipairs(SLOTS) do
        local checkbox = MakeCheckbox(left, slot.name,
            "取消勾选后，这一项不再弹窗或在聊天框提醒；"
            .. "列表里仍会显示，冷却照常记录。", configPanel)
        checkbox:SetPoint("TOPLEFT", columns[colOf[index]] or 0,
            monitorY - ((rowOf[index] or 1) - 1) * CHECK_ROW_STEP)
        checkbox.slot = slot
        checkbox:SetChecked(SlotShown(slot))
        checkbox:SetScript("OnClick", function(self)
            PCD.show[self.slot.key] = self:GetChecked() and true or false
            if panelRefresh then panelRefresh() end
        end)
        checkboxes[slot.key] = checkbox
    end

    MakeHeading(right, "全部角色", 0, 0)
    local hint = right:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    hint:SetPoint("TOPRIGHT", 0, -2)
    hint:SetJustifyH("RIGHT")
    hint:SetText("点击角色名可删除记录")

    local _, scroll = Utils.CreateScrollArea(right, 0, -22, 0, 0)
    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(LIST_WIDTH, 1)
    scroll:SetScrollChild(child)

    local empty = child:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    empty:SetPoint("TOPLEFT", 4, -4)
    empty:SetWidth(LIST_WIDTH - 16)
    empty:SetJustifyH("LEFT")
    empty:SetText("还没有记录。\n打开专业窗口浏览一次，或使用一次冷却技能，这里就会自动记录。")

    local rows = {}

    panelRefresh = function()
        -- 列表始终显示全部五项，勾选只影响提醒
        local list = BuildRows(nil, true)
        for index, data in ipairs(list) do
            local row = rows[index]
            if not row then
                row = CreateRow(child)
                rows[index] = row
            end
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
            UpdateRow(row, data)
            row:Show()
        end
        for index = #list + 1, #rows do
            rows[index]:Hide()
        end
        child:SetSize(LIST_WIDTH, math.max(40, #list * ROW_HEIGHT))
        empty:SetShown(#list == 0)
        for _, checkbox in pairs(checkboxes) do
            checkbox:SetChecked(SlotShown(checkbox.slot))
            -- 显示名可能在登录后才从客户端解析出来
            if checkbox.f then checkbox.f:SetText(checkbox.slot.name) end
        end
        for key, box in pairs(settingsBoxes) do
            box:SetChecked(DB[key] ~= false)
        end
    end

    panelRefresh()
end

------------------------------------------------------------------------------
-- 提醒窗口
------------------------------------------------------------------------------
local ALERT_FRAME_NAME = "LeatrixPlusExtProfCooldownsAlert"
local ALERT_ROW_HEIGHT = 24
local ALERT_ROW_HEIGHT_REASON = 50
local ALERT_MAX_HEIGHT = 460
local ALERT_SCROLL_WIDTH = 372

-- 关闭提醒时的处理方式；选中后窗口直接关闭
local REASONS = {
    {
        key = "used",
        label = "已经用了",
        tip = "已经用了：按这个配方的标准冷却时间重新计时。"
            .. "当前角色会先读取实际剩余时间，读不到才使用标准时长。",
    },
    {
        key = "later",
        label = "稍后再提醒",
        tip = "稍后再提醒：本次登录不再提醒这一项，冷却记录保持不变。",
    },
    {
        key = "never",
        label = "不再提醒",
        tip = "不再提醒：以后不再提醒这一项，所有角色都生效；列表里仍会显示。",
    },
}

local alertFrame, alertTitle, alertScroll, alertChild, alertHint
local alertRows = {}
local inReasonMode = false

local ApplyAlertChoices, LayoutAlertWindow, EnterReasonMode

-- 冷却项的图标：物品优先取物品图标，法术取法术图标；取不到就只显示文字
local function SlotIcon(slot)
    if slot.item then
        if C_Item and C_Item.GetItemIconByID then
            local icon = Try(C_Item.GetItemIconByID, slot.item)
            if icon then return icon end
        end
        if GetItemIcon then return Try(GetItemIcon, slot.item) end
        return nil
    end
    local spellID = slot.spells and slot.spells[1]
    if not spellID then return nil end
    if C_Spell and C_Spell.GetSpellTexture then
        local icon = Try(C_Spell.GetSpellTexture, spellID)
        if icon then return icon end
    end
    if GetSpellTexture then return Try(GetSpellTexture, spellID) end
end

local function EnsureAlertFrame()
    if alertFrame then return alertFrame end

    local f = CreateFrame("Frame", ALERT_FRAME_NAME, UIParent, "BackdropTemplate")
    f:SetSize(420, 200)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self) self:StartMoving() end)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local x, y = self:GetCenter()
        if not x or not y then return end
        local parentX, parentY = UIParent:GetCenter()
        if not parentX or not parentY then return end
        PCD.windowPoint = { x = x - parentX, y = y - parentY }
    end)
    f:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Buttons\\WHITE8X8",
        edgeSize = 1,
    })
    f:SetBackdropColor(0, 0, 0, 0.96)
    f:SetBackdropBorderColor(0.4, 0.8, 1, 0.9)

    local title = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    title:SetPoint("TOPLEFT", 12, -9)
    title:SetText("专业冷却提醒")

    local close = CreateFrame("Button", nil, f)
    close:SetSize(24, 24)
    close:SetPoint("TOPRIGHT", -4, -4)
    close:SetNormalTexture("Interface\\Buttons\\UI-Panel-MinimizeButton-Up")
    close:SetHighlightTexture("Interface\\Buttons\\UI-Panel-MinimizeButton-Highlight")
    close:SetPushedTexture("Interface\\Buttons\\UI-Panel-MinimizeButton-Down")
    Utils.AssignTooltip(close,
        "关闭提醒窗口。开启「关闭时选择处理方式」时，会先显示处理方式。", f)
    close:SetScript("OnClick", function()
        if AskReasonOn() and not inReasonMode then
            EnterReasonMode()
        else
            f:Hide()
        end
    end)

    local ok, scroll = pcall(CreateFrame, "ScrollFrame", ALERT_FRAME_NAME .. "Scroll", f,
        "UIPanelScrollFrameTemplate")
    if not ok or not scroll then
        scroll = CreateFrame("ScrollFrame", ALERT_FRAME_NAME .. "Scroll", f)
    end
    scroll:SetPoint("TOPLEFT", 12, -30)
    scroll:SetPoint("BOTTOMRIGHT", -30, -42)
    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(ALERT_SCROLL_WIDTH, 1)
    scroll:SetScrollChild(child)

    local hint = f:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    hint:SetPoint("BOTTOMLEFT", 12, 14)
    hint:SetJustifyH("LEFT")
    hint:SetText("点右上角 × 选择处理方式；再点一次直接关闭")

    -- 所有关闭路径（× / 选中处理方式）都会走这里，每条记录只结算一次
    f:SetScript("OnHide", function()
        if ApplyAlertChoices then ApplyAlertChoices() end
    end)

    -- 不注册 UISpecialFrames：提醒窗口不会被 ESC 误关，避免漏掉处理
    alertFrame, alertTitle, alertScroll, alertChild = f, title, scroll, child
    alertHint = hint

    local point = PCD and PCD.windowPoint
    if type(point) == "table" and type(point.x) == "number" and type(point.y) == "number" then
        f:SetPoint("CENTER", UIParent, "CENTER", point.x, point.y)
    else
        f:SetPoint("CENTER", UIParent, "CENTER", 0, 80)
    end
    return f
end

local function BuildAlertRow(item, offset, rowHeight)
    local row = CreateFrame("Frame", nil, alertChild)
    row:SetHeight(rowHeight)
    row:SetPoint("TOPLEFT", 0, -offset)
    row:SetPoint("RIGHT", 0, 0)
    item.row = row

    -- 文字都从行顶部排，展开处理方式按钮时不会被挤到按钮上
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(16, 16)
    icon:SetPoint("TOPLEFT", 0, -4)
    local texture = SlotIcon(item.slot)
    if texture and not IsSecret(texture) then
        icon:SetTexture(texture)
    else
        texture = nil
        icon:Hide()
    end

    local name = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    name:SetPoint("TOPLEFT", texture and 22 or 2, -4)
    name:SetJustifyH("LEFT")
    name:SetText(item.slot.name)

    local status = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    status:SetPoint("TOPRIGHT", 0, -6)
    status:SetJustifyH("RIGHT")
    status:SetText("|cff33ff99已就绪|r")

    local who = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    who:SetPoint("TOPRIGHT", -54, -6)
    who:SetJustifyH("RIGHT")
    who:SetText(CharLabel(item.c, false))

    if inReasonMode then
        local x = 0
        for _, reason in ipairs(REASONS) do
            local button = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
            button:SetSize(86, 18)
            button:SetPoint("TOPLEFT", x, -26)
            button:SetText(reason.label)
            Utils.AssignTooltip(button, reason.tip, alertFrame)
            button:SetScript("OnClick", function()
                item.choice = reason.key
                -- 选中即结算并关闭；OnHide 会统一应用所有行的选择
                alertFrame:Hide()
            end)
            x = x + 92
        end
    end
end

LayoutAlertWindow = function()
    if not alertFrame then return end

    -- 每次重排都重建行（行数很少），旧行隐藏后挂到 UIParent 外，
    -- 避免 SetParent(nil) 在不同客户端上的差异
    local children = { alertChild:GetChildren() }
    for _, child in ipairs(children) do
        child:Hide()
        child:ClearAllPoints()
        child:SetParent(UIParent)
    end

    local rowHeight = inReasonMode and ALERT_ROW_HEIGHT_REASON or ALERT_ROW_HEIGHT
    local offset = 0
    for _, item in ipairs(alertRows) do
        BuildAlertRow(item, offset, rowHeight)
        offset = offset + rowHeight
    end

    local contentHeight = math.max(1, offset)
    alertChild:SetSize(ALERT_SCROLL_WIDTH, contentHeight)

    -- 高度跟内容走，太高时用滚动条
    alertFrame:SetHeight(math.min(ALERT_MAX_HEIGHT,
        math.max(120, 30 + contentHeight + 42)))

    alertTitle:SetText("专业冷却提醒（" .. #alertRows .. "）")
    alertHint:SetText(inReasonMode
        and "选择一项后窗口自动关闭；再点 × 可跳过选择"
        or "点右上角 × 选择处理方式；再点一次直接关闭")
    if alertScroll then alertScroll:SetVerticalScroll(0) end
end

EnterReasonMode = function()
    if not alertFrame or inReasonMode then return end
    inReasonMode = true
    LayoutAlertWindow()
end

-- 「已经用了」的结算：当前角色重扫，读不到按标准时长；其他角色直接按标准时长
local function ApplyUsed(item)
    local slot = item.slot
    if item.charKey == meKey and me then
        if slot.item then
            pcall(ScanItemSlot, slot)
        else
            pcall(ScanSpellSlot, slot)
        end
        local e = me.cds and me.cds[slot.key]
        if not (type(e) == "table" and type(e.expires) == "number" and e.expires > Now()) then
            Store(slot, slot.dur, "est", true)
        end
    else
        local c = PCD.chars[item.charKey]
        if type(c) == "table" then
            if type(c.cds) ~= "table" then c.cds = {} end
            local e = c.cds[slot.key]
            if type(e) ~= "table" then
                e = {}
                c.cds[slot.key] = e
            end
            e.known = true
            e.expires = Now() + slot.dur
            e.est = true
        end
    end
    MarkDirty()
end

ApplyAlertChoices = function()
    local rows = alertRows
    alertRows = {}
    inReasonMode = false
    if #rows == 0 then return end

    local showChanged = false
    for _, item in ipairs(rows) do
        local choice = item.choice
        if choice == "used" then
            ApplyUsed(item)
        elseif choice == "later" then
            -- 本次登录不再提醒这一条
            muted[item.charKey .. "|" .. item.slot.key] = true
        elseif choice == "never" then
            -- 全局不再提醒这一项（列表里仍然显示）
            PCD.show[item.slot.key] = false
            showChanged = true
        end
    end

    MarkDirty()
    if showChanged and panelRefresh then pcall(panelRefresh) end
    Flush()
end

-- 把就绪的条目并进窗口；窗口已经开着就直接追加
local function ShowAlerts(rows)
    if not AlertWindowOn() or not PCD then return end
    if type(rows) ~= "table" or #rows == 0 then return end
    local frame = EnsureAlertFrame()

    local existing = {}
    for _, item in ipairs(alertRows) do
        existing[item.charKey .. "|" .. item.slot.key] = true
    end

    local added = false
    for _, row in ipairs(rows) do
        local key = row.charKey .. "|" .. row.slot.key
        if not existing[key] and not muted[key] then
            existing[key] = true
            alertRows[#alertRows + 1] = {
                charKey = row.charKey,
                c = row.c,
                slot = row.slot,
                e = row.e,
                exp = row.exp,
            }
            added = true
        end
    end

    if added then
        -- 不分组：先按冷却项（奥金 → 元素 → 月布 → 筛盐器 → 钻研），再按角色名
        table.sort(alertRows, function(a, b)
            local ao = a.slot.order or 0
            local bo = b.slot.order or 0
            if ao ~= bo then return ao < bo end
            local an = (a.c and a.c.name) or a.charKey
            local bn = (b.c and b.c.name) or b.charKey
            return an < bn
        end)
    end

    if not added and frame:IsShown() then return end
    if #alertRows == 0 then return end

    LayoutAlertWindow()
    frame:Show()
    frame:Raise()
end

-- 登录后把已经就绪的条目汇总弹一次
local function ShowLoginAlerts()
    if not AlertWindowOn() or not PCD then return end
    local now = Now()
    local ready = {}
    for _, row in ipairs(BuildRows(now)) do
        if row.rem <= 0 then ready[#ready + 1] = row end
    end
    if #ready > 0 then ShowAlerts(ready) end
end

------------------------------------------------------------------------------
-- 聊天提醒
------------------------------------------------------------------------------
-- 登录汇总：一行
local function ReportLogin()
    if not Enabled() or not PCD then return end
    if not ChatAlertOn() then return end
    local rows = BuildRows()
    if #rows == 0 then
        Print("专业冷却：还没有记录。打开专业窗口浏览一次，或使用一次冷却技能，就会自动记录。")
        return
    end

    local ready, upcoming = {}, {}
    for _, row in ipairs(rows) do
        local label = row.slot.name .. "（" .. tostring(row.c.name or row.charKey) .. "）"
        if row.rem <= 0 then
            ready[#ready + 1] = label
        else
            upcoming[#upcoming + 1] = label .. " "
                .. (row.e.est and "~" or "") .. FormatTime(row.rem)
        end
    end

    local parts = {}
    if #ready > 0 then
        local text = "就绪 " .. ready[1]
        if #ready > 1 then text = text .. " 等 " .. #ready .. " 项" end
        parts[#parts + 1] = text
    end
    if #upcoming > 0 then
        local text = "最近 " .. upcoming[1]
        if #upcoming > 1 then text = text .. "（共 " .. #upcoming .. " 项）" end
        parts[#parts + 1] = text
    end
    Print("专业冷却：" .. table.concat(parts, "；") .. "。")
end

-- 本次登录后到点的冷却，每一条只提醒一次（弹窗和聊天各自受开关控制）
local function CheckReady()
    if not Enabled() or not PCD or not sessionStart then return end
    local now = Now()
    local hits = {}
    for _, row in ipairs(BuildRows(now)) do
        local exp = row.exp
        local key = row.charKey .. "|" .. row.slot.key
        if not muted[key] and exp > sessionStart and exp <= now then
            local id = key .. "|" .. exp
            if not alerted[id] then
                alerted[id] = true
                hits[#hits + 1] = row
            end
        end
    end
    if #hits == 0 then return end

    pcall(ShowAlerts, hits)

    if ChatAlertOn() then
        local labels = {}
        for _, row in ipairs(hits) do
            labels[#labels + 1] = row.slot.name
                .. "（" .. tostring(row.c.name or row.charKey) .. "）"
        end
        Print("|cff33ff99冷却就绪：|r" .. table.concat(labels, "，"))
    end
end

------------------------------------------------------------------------------
-- 事件
------------------------------------------------------------------------------
local pending = {}
local function Schedule(name, delay, fn)
    if pending[name] then return end
    pending[name] = true
    C_Timer.After(delay, function()
        pending[name] = nil
        fn()
    end)
end

local function QueueScan() Schedule("scan", 1.5, ScanMe) end
local function QueueProf() Schedule("prof", 0.5, ScanProfession) end

local driver = CreateFrame("Frame")
local events = {}

function events.ADDON_LOADED(name)
    if name ~= ADDON then return end
    -- 只准备数据；角色信息要到 PLAYER_LOGIN 之后才完整
    Data()
end

function events.PLAYER_LOGIN()
    Data()
    if Enabled() then Start() end
end

function events.PLAYER_ENTERING_WORLD()
    Schedule("pew1", 3, ScanMe)
    Schedule("pew2", 10, function()
        ScanMe()
        if not reportedLogin then
            reportedLogin = true
            ReportLogin()
            ShowLoginAlerts()
        end
    end)
end

events.SPELL_UPDATE_COOLDOWN = QueueScan
events.BAG_UPDATE_COOLDOWN = QueueScan
events.SPELLS_CHANGED = QueueScan
events.LEARNED_SPELL_IN_TAB = QueueScan
events.SKILL_LINES_CHANGED = QueueScan
events.BAG_UPDATE_DELAYED = QueueScan

events.NEW_RECIPE_LEARNED = function() QueueScan(); QueueProf() end
events.TRADE_SKILL_SHOW = function() professionFrameOpen = true; QueueProf() end
events.TRADE_SKILL_CLOSE = function() professionFrameOpen = false end
events.TRADE_SKILL_LIST_UPDATE = QueueProf
events.TRADE_SKILL_DATA_SOURCE_CHANGED = QueueProf
events.TRADE_SKILL_UPDATE = QueueProf

events.PLAYER_REGEN_ENABLED = function()
    if scanAfterCombat then
        scanAfterCombat = false
        QueueScan()
    end
end

events.PLAYER_LEVEL_UP = function(level)
    if me and type(level) == "number" and not IsSecret(level) then
        me.level = level
        MarkDirty()
    end
end

events.PLAYER_LOGOUT = function()
    if me then me.lastSeen = Now() end
end

events.UNIT_SPELLCAST_SUCCEEDED = function(unit, _, spellID)
    if unit == "player" then OnCast(spellID) end
end

local function RegisterEvents()
    for event in pairs(events) do
        if event == "UNIT_SPELLCAST_SUCCEEDED" and driver.RegisterUnitEvent then
            if not pcall(driver.RegisterUnitEvent, driver, event, "player") then
                pcall(driver.RegisterEvent, driver, event)
            end
        else
            pcall(driver.RegisterEvent, driver, event)  -- 客户端没有的事件直接跳过
        end
    end
end

driver:SetScript("OnEvent", function(_, event, ...)
    local handler = events[event]
    if handler and (started or event == "ADDON_LOADED" or event == "PLAYER_LOGIN") then
        handler(...)
    end
end)

-- 这两个事件在模块还没启动时也要接，用来决定是否启动
pcall(driver.RegisterEvent, driver, "ADDON_LOADED")
pcall(driver.RegisterEvent, driver, "PLAYER_LOGIN")

local tickGeneration = 0

Start = function()
    if started then return end
    -- 页面可能在 ADDON_LOADED 阶段就建好，那时 UnitName 还不可用；
    -- PLAYER_LOGIN 会再调用一次 Start，所以这时先不启动。
    if not UnitName("player") then return end
    started = true
    Data()
    InitCharacter()
    sessionStart = sessionStart or Now()
    reportedLogin = false
    muted = {}
    RegisterEvents()

    tickGeneration = tickGeneration + 1
    local generation = tickGeneration
    local function Tick()
        if not started or generation ~= tickGeneration then return end
        CheckReady()
        -- 剩余时间本身也在变，面板开着时每个周期重画一次
        if panelFrame and panelFrame:IsShown() and panelRefresh then
            pcall(panelRefresh)
        end
        Flush()
        C_Timer.After(TICK, Tick)
    end
    C_Timer.After(TICK, Tick)

    QueueScan()
end

Stop = function()
    if not started then return end
    started = false
    tickGeneration = tickGeneration + 1
    driver:UnregisterAllEvents()
    sessionStart = nil
    alerted = {}
    muted = {}
    if alertFrame then alertFrame:Hide() end
end

------------------------------------------------------------------------------
-- 命令：/lpext cd [list | forget 角色]
------------------------------------------------------------------------------
NS.ProfCooldownsCommand = function(argument)
    Data()
    local command, rest = tostring(argument or ""):match("^%s*(%S*)%s*(.-)%s*$")
    command = (command or ""):lower()

    if command == "" or command == "list" then
        local rows = BuildRows(Now(), true)
        if #rows == 0 then
            Print("还没有记录。打开专业窗口浏览一次，或使用一次冷却技能，就会自动记录。")
            return
        end
        Print("专业冷却（所有角色，含未显示的项）：")
        for _, row in ipairs(rows) do
            local time
            if row.rem <= 0 then
                time = "就绪"
            else
                time = (row.e.est and "~" or "") .. FormatTime(row.rem)
            end
            DEFAULT_CHAT_FRAME:AddMessage(string.format("  %s  %s  %s",
                CharLabel(row.c, true), row.slot.name, time))
        end
        return
    end

    if command == "forget" then
        local key = FindChar(rest)
        if not key then
            Print("没有找到角色：" .. tostring(rest))
            return
        end
        ForgetChar(key)
        return
    end

    Print("用法：/lpext cd [list | forget 角色名]")
end

------------------------------------------------------------------------------
-- 注册模块
------------------------------------------------------------------------------
NS.RegisterModule({
    key = "profCooldowns",
    section = "专业",
    label = "专业冷却监控",
    tip = function()
        local names = {}
        for _, slot in ipairs(SLOTS) do names[#names + 1] = slot.name end
        return "汇总所有角色的五项专业冷却：" .. table.concat(names, "、") .. "。"
            .. "\n\n冷却时间会从专业窗口、法术或物品读取；暂时读不到时按标准时长估算，"
            .. "并在时间前标一个 ~。记录按真实时间保存，角色离线后也会继续计时。"
            .. "\n\n冷却完成时会弹出提醒窗口（可拖动），也可以在聊天框提醒。"
            .. "点窗口右上角的 × 可以选择处理方式：已经用了、稍后再提醒、不再提醒这一项；"
            .. "选中后窗口自动关闭。"
            .. "\n\n监控项的勾选只决定是否提醒；列表始终显示五项。"
            .. "点击列表里的角色名可以删除该角色的记录。"
    end,
    default = true,
    page = "B",
    panelTitle = "专业冷却监控",
    panelDesc = "左列设置提醒：勾选只决定是否提醒，列表始终显示全部五项，冷却照常记录。"
        .. "右列汇总所有角色的冷却，点击角色名可以删除该角色的记录。",
    buildPanel = BuildPanel,
    reset = function()
        Data()
        PCD.show = {}
        DB.profCooldownsAlertWindow = nil
        DB.profCooldownsChatAlert = nil
        DB.profCooldownsAskReason = nil
        if panelRefresh then panelRefresh() end
    end,
    onToggle = function(enabled)
        if enabled then
            Start()
        else
            Stop()
        end
    end,
})
