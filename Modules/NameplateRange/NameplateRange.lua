-- LeatrixPlusExt 模块：在可攻击单位的姓名板右上角显示估算距离
local _, NS = ...

local DEFAULT = true

local UPDATE_INTERVAL = 0.3
local BASE_FONT_SIZE = 12
-- 近战的基础档位是 5 码；客户端实际挥砍范围会加上双方体积碰撞，
-- 所以技能书里的近战技能在 5 码外仍可能回答“够得到”（8 码交互距离不是攻击距离）
local MELEE_RANGE = 5
local MAX_SPELL_RANGE = 41
local FALLBACK_RANGE = 28
local INF = math.huge
local MAX_MEMORY = 500

local COLOR_GREEN = { 0.1, 1, 0.1 }
local COLOR_YELLOW_ALL = { 1, 0.9, 0.1 }     -- 所有远程手段都够得到
local COLOR_YELLOW_PARTIAL = { 1, 0.55, 0 }  -- 部分远程手段够得到
local COLOR_RED = { 1, 0.1, 0.1 }

-- 和客户端自己的交互距离判定一致（LibRangeCheck 的实测值）
local INTERACT = { [3] = 8, [4] = 28 }
local INTERACT_BY_RACE = {
    Tauren = { [3] = 6, [4] = 25 },
    Scourge = { [3] = 7, [4] = 27 },
}

local enabled = false
local ticker
-- 按距离分组的检查项：{ range = 码数, probes = { { key, test }, ... } }
local slots = {}
-- 远程来源区间：{ min = 死区下限, max = 射程上限, key, test }
local sources = {}
-- 死区来源的探针：true 回答可靠，false 分不清太近还是太远
local deadProbes = {}
-- 近战技能：从技能书收集（不要求在动作栏上），用 IsSpellInRange 判定
local meleeSpells = {}   -- { { spellID, name }, ... }
-- 所有远程来源：最短上限 A、全够下界 B、最长射程 Rmax
local sourceA, sourceB, sourceRmax

local holders = {}      -- [姓名板] = 我们的文字框
local active = {}       -- [单位 token] = 文字框
local answeredFor = {}  -- [GUID] = { [检查项] = true }
local answeredCount = 0

-- 部分客户端会把 API 返回值标记成秘密值，既不能比较也不能显示
local function Plain(value)
    if type(issecretvalue) == "function" then
        local ok, secret = pcall(issecretvalue, value)
        if ok and secret then
            return nil
        end
    end
    return value
end

-- 部分客户端返回 1/0 而不是 true/false，统一成布尔值
local function RangeAnswer(value)
    if value == true or value == false then return value end
    if value == 1 then return true end
    if value == 0 then return false end
    return nil
end

-- 调用一个范围 API，并保留失败原因：ok / nil / secret / error / missing。
-- 引擎里仍然只看 ok 的布尔结果；诊断时可以区分“没回答”和“报错/秘密值”。
local function SafeCall(fn, ...)
    if type(fn) ~= "function" then
        return "missing"
    end
    local ok, value = pcall(fn, ...)
    if not ok then
        return "error", tostring(value)
    end
    if type(issecretvalue) == "function" then
        local okSecret, secret = pcall(issecretvalue, value)
        if not okSecret or secret then
            return "secret"
        end
    end
    if value == nil then
        return "nil"
    end
    return "ok", value
end

local function SafeAnswer(fn, ...)
    local status, value = SafeCall(fn, ...)
    if status ~= "ok" then
        return status, value
    end
    local answer = RangeAnswer(value)
    if answer == nil then
        return "nil", value
    end
    return "ok", answer
end

-- 引擎只关心 true / false / nil
local function Ask(fn, ...)
    local status, answer = SafeAnswer(fn, ...)
    if status == "ok" then
        return answer
    end
    return nil
end

local function GetNameplateScale()
    local questie = _G.Questie
    local profile = questie and questie.db and questie.db.profile
    local scale = profile and profile.nameplateScale
    if type(scale) ~= "number" or scale <= 0 then
        scale = 1.1
    end
    return scale
end

-- 姓名板上的单位 token；Client 的姓名板框架自己提供 GetUnit
local function GetPlateUnit(plate)
    if plate.GetUnit then
        local unit = plate:GetUnit()
        if type(unit) == "string" then
            return unit
        end
    end
    local unit = plate.namePlateUnitToken
    if type(unit) == "string" then
        return unit
    end
end

-- 远程武器兜底：自动射击/投掷/魔杖不是技能书里的法术，按装备的远程武器补一个来源
local RANGED_SLOT = 18
local RANGED_WEAPON_RANGE = {
    [2] = 35,  -- Bow
    [3] = 35,  -- Gun
    [18] = 35, -- Crossbow
    [16] = 30, -- Thrown
    [19] = 30, -- Wand
}

local function GetRangedWeaponSource()
    if type(GetInventoryItemID) ~= "function" then return nil end
    local ok, itemID = pcall(GetInventoryItemID, "player", RANGED_SLOT)
    itemID = Plain(itemID)
    if not ok or type(itemID) ~= "number" then return nil end

    local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    if type(getInfo) ~= "function" then return nil end
    local okSub, subclassID = pcall(function()
        return select(13, getInfo(itemID))
    end)
    subclassID = Plain(subclassID)
    local reach = RANGED_WEAPON_RANGE[subclassID]
    if not reach then return nil end

    -- 射程优先取客户端给这件武器法术的真实 maxRange；静态表只在取不到时兜底，
    -- 避免阈值本身估错导致“在/不在范围”的翻转点偏移。
    local getItemSpell = (C_Item and C_Item.GetItemSpell) or GetItemSpell
    if type(getItemSpell) == "function" and C_Spell and C_Spell.GetSpellInfo then
        local okSpell, _, spellID = pcall(getItemSpell, itemID)
        spellID = Plain(spellID)
        if okSpell and type(spellID) == "number" then
            local okInfo, spell = pcall(C_Spell.GetSpellInfo, spellID)
            local maxRange = okInfo and spell and Plain(spell.maxRange)
            if type(maxRange) == "number" and maxRange > MELEE_RANGE then
                reach = maxRange
            end
        end
    end

    -- 客户端有 IsItemInRange 就顺便拿它当探针；没有时只作为射程来源参与分档
    local test
    if type(IsItemInRange) == "function" then
        test = function(unit)
            return Ask(IsItemInRange, itemID, unit)
        end
    end
    return reach, "w" .. itemID, test
end

-- 8 码交互判定说更远时，不采信“在范围内”：只改下次挥砍的技能（猛禽一击）会误报
local function NotPastInteract(unit)
    local status, answer = SafeAnswer(CheckInteractDistance, unit, 3)
    return not (status == "ok" and answer == false)
end

-- 按技能 ID 问射程；个别客户端对技能 ID 不回答时再按名字问一次
local function SpellInRange(spell, unit)
    local status, answer = SafeAnswer(C_Spell and C_Spell.IsSpellInRange, spell.spellID, unit)
    if status == "ok" then
        return answer
    end
    if spell.name then
        status, answer = SafeAnswer(IsSpellInRange, spell.name, unit)
        if status == "ok" then
            return answer
        end
    end
end

-- 近战技能直接从技能书里问，不要求放在动作栏上，因此所有姓名板都能判定。
-- 任一技能说“够不到”就是够不到；说“够得到”的只采信到 8 码交互距离以内，
-- 因为猛禽一击这类只改下次挥砍的技能在很远处也会回答“够得到”。
local function MeleeProbe(unit)
    if #meleeSpells == 0 then
        return nil
    end
    local answer
    for _, spell in ipairs(meleeSpells) do
        local inRange = SpellInRange(spell, unit)
        if inRange == false then
            return false
        end
        if inRange == true then
            answer = true
        end
    end
    if answer and not NotPastInteract(unit) then
        return nil
    end
    return answer
end

local meleeScanMode = "none"  -- 诊断用：new / none

-- 距离判定数据：零死区来源按射程分组当探针，死区来源单独存（只采信 true）
local function BuildSlots()
    local grouped = {}
    local function AddProbe(range, key, test)
        range = math.floor(range + 0.5)
        if range <= 0 or range > MAX_SPELL_RANGE then
            return
        end
        local slot = grouped[range]
        if not slot then
            slot = { range = range, probes = {} }
            grouped[range] = slot
        end
        for _, probe in ipairs(slot.probes) do
            if probe.key == key then
                return
            end
        end
        slot.probes[#slot.probes + 1] = { key = key, test = test }
    end

    local list, dead = {}, {}
    local function AddSource(minRange, maxRange, key, test)
        minRange = math.floor((minRange or 0) + 0.5)
        maxRange = math.floor((maxRange or 0) + 0.5)
        if minRange < 0 then minRange = 0 end
        if maxRange <= MELEE_RANGE or maxRange <= 0 or maxRange > MAX_SPELL_RANGE then
            return
        end
        if minRange > maxRange then
            return
        end
        list[#list + 1] = { min = minRange, max = maxRange, key = key, test = test }
        if test then
            if minRange <= 0 then
                AddProbe(maxRange, key, test)
            else
                dead[#dead + 1] = { min = minRange, max = maxRange, key = key, test = test }
            end
        end
    end

    -- 交互距离：和客户端自己的交互判定一致（LibRangeCheck 的实测值）
    local _, race = UnitRace("player")
    race = Plain(race)
    local distances = INTERACT_BY_RACE[race] or INTERACT
    for index, range in pairs(distances) do
        local interactIndex = index
        AddProbe(range, "i" .. interactIndex, function(unit)
            return Ask(CheckInteractDistance, unit, interactIndex)
        end)
    end

    -- 技能书只扫一遍：当前专精、非被动、有害技能。
    -- 近战（maxRange <= 5）单独收集；它只提供“近战可用”的绿色信号和 false 时的 5 码下界，
    -- true 不能当成 5 码上界（体积影响，6-8 码也可能 true），上界交给 8 码交互探针。
    -- 其余技能按 [minRange, maxRange] 作为远程来源。
    local bank = Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player
    local spellType = Enum and Enum.SpellBookItemType and Enum.SpellBookItemType.Spell
    local scanned = false
    local melee, seenMelee = {}, {}
    if bank and spellType and C_SpellBook and C_Spell
        and type(C_Spell.GetSpellInfo) == "function"
        and type(C_SpellBook.GetNumSpellBookSkillLines) == "function"
        and type(C_Spell.IsSpellHarmful) == "function" then
        local okLines, lineCount = pcall(C_SpellBook.GetNumSpellBookSkillLines)
        if okLines and type(lineCount) == "number" then
            scanned = true
            for line = 1, lineCount do
                local okLine, lineInfo = pcall(C_SpellBook.GetSpellBookSkillLineInfo, line)
                if okLine and lineInfo and not lineInfo.offSpecID then
                    local first = (lineInfo.itemIndexOffset or 0) + 1
                    local last = first + (lineInfo.numSpellBookItems or 0) - 1
                    for index = first, last do
                        local okItem, item = pcall(C_SpellBook.GetSpellBookItemInfo, index, bank)
                        if okItem and type(item) == "table" and item.itemType == spellType
                            and not item.isPassive and not item.isOffSpec and item.spellID then
                            local spellID = item.spellID
                            local okSpell, spell = pcall(C_Spell.GetSpellInfo, spellID)
                            local okHarmful, harmful = pcall(C_Spell.IsSpellHarmful, spellID)
                            local maxRange = okSpell and spell and Plain(spell.maxRange)
                            if okHarmful and Plain(harmful) and type(maxRange) == "number" then
                                if maxRange <= MELEE_RANGE then
                                    if not seenMelee[spellID] then
                                        seenMelee[spellID] = true
                                        melee[#melee + 1] = {
                                            spellID = spellID,
                                            name = Plain(spell.name),
                                        }
                                    end
                                elseif maxRange <= MAX_SPELL_RANGE then
                                    local minRange = Plain(spell.minRange) or 0
                                    AddSource(minRange, maxRange, "s" .. spellID, function(unit)
                                        return Ask(C_Spell.IsSpellInRange, spellID, unit)
                                    end)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    meleeSpells = melee
    meleeScanMode = scanned and "new" or "none"

    -- 远程武器兜底（盗贼投掷、低级角色、魔杖等都靠它）
    local weaponRange, weaponKey, weaponTest = GetRangedWeaponSource()
    if weaponRange then
        AddSource(0, weaponRange, weaponKey, weaponTest)
    end

    -- 客户端根本取不到技能书数据时，退回原来的 8/28 模型，避免所有目标都显示红色；
    -- 技能书能正常扫描、只是这号确实没有远程手段时，不造假来源，超出近战就按红色
    if #list == 0 and not scanned then
        AddSource(0, FALLBACK_RANGE, "fallback", nil)
    end

    local A, B, Rmax
    for _, source in ipairs(list) do
        if not A or source.max < A then A = source.max end
        if not B or source.min > B then B = source.min end
        if not Rmax or source.max > Rmax then Rmax = source.max end
    end
    sources = list
    deadProbes = dead
    sourceA, sourceB, sourceRmax = A, B, Rmax

    local sorted = {}
    for _, slot in pairs(grouped) do
        sorted[#sorted + 1] = slot
    end
    table.sort(sorted, function(a, b)
        return a.range < b.range
    end)
    slots = sorted
end

-- WoW Forever 上技能超出射程后返回 nil 而不是 false：先回答过、
-- 现在又不回答的检查项，按超出射程处理
local function GetMemory(unit)
    local guid = Plain(UnitGUID(unit))
    if type(guid) ~= "string" then
        return nil
    end
    local memory = answeredFor[guid]
    if not memory then
        if answeredCount >= MAX_MEMORY then
            answeredFor = {}
            answeredCount = 0
        end
        memory = {}
        answeredFor[guid] = memory
        answeredCount = answeredCount + 1
    end
    return memory
end

local function TestSlot(slot, unit, memory)
    local sawFalse = false
    for _, probe in ipairs(slot.probes) do
        local answer = probe.test(unit)
        if answer == nil and memory and memory[probe.key] then
            answer = false
        end
        if answer ~= nil then
            if memory then
                memory[probe.key] = true
            end
            if answer then
                return true
            end
            sawFalse = true
        end
    end
    if sawFalse then
        return false
    end
end

-- 死区来源说 out 时分不清太近还是太远：用其他已知边界迭代收窄；
-- 和已有边界矛盾就忽略这个来源。多问几轮是因为收窄一个来源后，另一个来源可能变得可判定。
local function ApplyMinRangeOuts(low, high, excluded)
    local changed = true
    while changed do
        changed = false
        for _, ex in ipairs(excluded) do
            local minRange, maxRange = ex[1], ex[2]
            -- 上界已经落在死区里：不可能是“太远”，只能是“太近”
            if high and high <= maxRange and high > minRange
                and (not low or low < minRange) then
                high = minRange
                changed = true
            -- 下界已经越过死区下限：不可能是“太近”，只能是“太远”
            elseif low and low >= minRange and low < maxRange
                and (not high or high > maxRange) then
                low = maxRange
                changed = true
            end
        end
    end
    return low, high
end

local function GetRange(unit)
    local memory = GetMemory(unit)
    local low, high, answered = 0, INF, false
    for _, slot in ipairs(slots) do
        local inRange = TestSlot(slot, unit, memory)
        if inRange then
            high, answered = slot.range, true
            break
        elseif inRange == false then
            low, answered = slot.range, true
        end
    end

    -- 近战只提供下界和颜色，不提供上界：
    -- false 说明客户端确认近战技能够不到，是可靠的 5 码下界；
    -- true 只说明近战技能可用，受体积影响实际可能到 8 码，不能据此写 high。
    local meleeUsable
    if #meleeSpells > 0 then
        local answer = MeleeProbe(unit)
        if answer == false then
            if low < MELEE_RANGE then
                low = MELEE_RANGE
            end
            answered = true
        elseif answer == true then
            meleeUsable = true
        end
    end

    -- 死区来源：true 回答可靠，同时给出下界和上界；
    -- false 先收集起来，等所有边界确定后再迭代消歧
    local excluded = {}
    for _, probe in ipairs(deadProbes) do
        local answer = probe.test(unit)
        if answer == nil and memory and memory[probe.key] then
            answer = false
        end
        if answer ~= nil and memory then
            memory[probe.key] = true
        end
        if answer == true then
            answered = true
            if probe.min > low then low = probe.min end
            if probe.max < high then high = probe.max end
        elseif answer == false then
            excluded[#excluded + 1] = { probe.min, probe.max }
        end
    end
    if #excluded > 0 then
        local narrowedLow, narrowedHigh = ApplyMinRangeOuts(low, high, excluded)
        if narrowedLow ~= low or narrowedHigh ~= high then
            answered = true
            low, high = narrowedLow, narrowedHigh
        end
    end

    if not answered then
        return nil
    end
    return low, high, meleeUsable
end

local function GetExactDistance(unit)
    local ok, distanceSquared, checked = pcall(UnitDistanceSquared, unit)
    if not ok then
        return nil
    end
    distanceSquared, checked = Plain(distanceSquared), Plain(checked)
    if checked and type(distanceSquared) == "number" then
        return math.sqrt(distanceSquared)
    end
end

local function AnyReach(distance)
    for _, source in ipairs(sources) do
        if distance >= source.min and distance <= source.max then
            return true
        end
    end
    return false
end

-- 精确距离：直接按四档分类
local function ClassifyExact(distance)
    if distance <= MELEE_RANGE then
        return COLOR_GREEN
    end
    if sourceRmax and distance > sourceRmax then
        return COLOR_RED
    end
    if sourceA and sourceB and distance >= sourceB and distance <= sourceA then
        return COLOR_YELLOW_ALL
    end
    if AnyReach(distance) then
        return COLOR_YELLOW_PARTIAL
    end
    return COLOR_RED
end

-- 区间估计：只在能确定时给绿/红/全够，其余保守显示“部分”。
-- 绿色跟“近战可用”走：客户端说近战技能够得到，即使区间显示 8- 也按绿色。
local function ClassifyBracket(low, high, meleeUsable)
    if meleeUsable or high <= MELEE_RANGE then
        return COLOR_GREEN
    end
    if #sources == 0 then
        return COLOR_RED
    end
    if sourceRmax and low >= sourceRmax then
        return COLOR_RED
    end
    if sourceA and sourceB and low >= sourceB and high <= sourceA then
        return COLOR_YELLOW_ALL
    end
    return COLOR_YELLOW_PARTIAL
end

-- 返回显示文字和颜色；算不出来时返回 nil
local function DistanceText(unit)
    local exact = GetExactDistance(unit)
    if exact then
        return tostring(math.floor(exact + 0.5)), ClassifyExact(exact)
    end

    local low, high, meleeUsable = GetRange(unit)
    if not low or low > high then
        return nil
    end
    -- 上下界重合（正好落在边界）按精确距离处理
    if low == high then
        return tostring(low), meleeUsable and COLOR_GREEN or ClassifyExact(low)
    end
    -- 两端都确定：8-30 表示 8 < 距离 <= 30
    if low > 0 and high < INF then
        return low .. "-" .. high, ClassifyBracket(low, high, meleeUsable)
    end
    -- 只有下界：35+ 表示 > 35
    if low > 0 then
        return low .. "+", ClassifyBracket(low, high, meleeUsable)
    end
    -- 只有上界：6- 表示 <= 6
    if high < INF then
        return high .. "-", ClassifyBracket(low, high, meleeUsable)
    end
end

local function GetHolder(plate)
    local holder = holders[plate]
    if holder then
        return holder
    end
    holder = CreateFrame("Frame", nil, plate)
    holder:SetSize(1, 1)
    holder:SetPoint("CENTER")
    holder.plate = plate
    holder.text = holder:CreateFontString(nil, "OVERLAY")
    holder.text:SetJustifyH("RIGHT")
    holder:Hide()
    holders[plate] = holder
    return holder
end

local function Add(unit)
    local plate = C_NamePlate.GetNamePlateForUnit(unit)
    if not plate then
        return
    end
    local holder = GetHolder(plate)
    if holder.unit and active[holder.unit] == holder then
        active[holder.unit] = nil
    end
    holder.unit = unit
    holder.anchor = nil
    holder:SetFrameLevel(math.min(plate:GetFrameLevel() + 20, 9000))
    holder:Hide()
    active[unit] = holder
end

local function Remove(unit)
    local holder = active[unit]
    if holder then
        active[unit] = nil
        holder.unit = nil
        holder.anchor = nil
        holder:Hide()
    end
end

local function Rescan()
    for unit in pairs(active) do
        active[unit] = nil
    end
    for _, holder in pairs(holders) do
        holder:Hide()
    end
    for _, plate in ipairs(C_NamePlate.GetNamePlates()) do
        local unit = GetPlateUnit(plate)
        if unit and C_NamePlate.GetNamePlateForUnit(unit) == plate then
            Add(unit)
        end
    end
end

local function UpdateHolder(holder)
    local plate, unit = holder.plate, holder.unit
    if not enabled or not unit or not plate:IsShown() then
        holder:Hide()
        return
    end
    if not Plain(UnitExists(unit)) or not Plain(UnitCanAttack("player", unit)) then
        holder:Hide()
        return
    end

    local text, color = DistanceText(unit)
    if not text then
        holder:Hide()
        return
    end

    -- 放在血条上方靠右，和左侧的任务进度图标处于同一高度
    local unitFrame = plate.UnitFrame
    local healthBars = unitFrame and unitFrame.HealthBarsContainer
    local healthBar = healthBars and healthBars.healthBar
    local anchor = healthBars or healthBar or (unitFrame and unitFrame.healthBar) or unitFrame or plate
    if holder.anchor ~= anchor then
        holder.anchor = anchor
        holder.text:ClearAllPoints()
        holder.text:SetPoint("BOTTOMRIGHT", anchor, "TOPRIGHT", 0, 1)
    end

    -- 字体和任务进度一致
    local size = math.max(8, math.floor(BASE_FONT_SIZE * GetNameplateScale() + 0.5))
    if holder.fontSize ~= size then
        holder.fontSize = size
        local font = SystemFont_NamePlate and SystemFont_NamePlate:GetFont()
        if not (font and holder.text:SetFont(font, size, "OUTLINE")) then
            holder.text:SetFontObject("GameFontNormalSmall")
        end
    end

    if holder.text:GetText() ~= text then
        holder.text:SetText(text)
    end
    holder.text:SetTextColor(color[1], color[2], color[3])
    holder:Show()
end

local function UpdateAll()
    if not enabled then
        return
    end
    for _, holder in pairs(active) do
        -- 一个单位出错不影响其他姓名板
        pcall(UpdateHolder, holder)
    end
end

local eventFrame = CreateFrame("Frame")
local EVENTS = {
    "NAME_PLATE_UNIT_ADDED",
    "NAME_PLATE_UNIT_REMOVED",
    "PLAYER_ENTERING_WORLD",
    "SPELLS_CHANGED",
    "PLAYER_EQUIPMENT_CHANGED",
}

local function RegisterEvents()
    for _, event in ipairs(EVENTS) do
        pcall(eventFrame.RegisterEvent, eventFrame, event)
    end
end

local function UnregisterEvents()
    for _, event in ipairs(EVENTS) do
        pcall(eventFrame.UnregisterEvent, eventFrame, event)
    end
end

eventFrame:SetScript("OnEvent", function(_, event, arg1)
    if not enabled then
        return
    end

    local unit = arg1
    if event == "NAME_PLATE_UNIT_ADDED" then
        Add(unit)
        local holder = active[unit]
        if holder then
            pcall(UpdateHolder, holder)
        end
    elseif event == "NAME_PLATE_UNIT_REMOVED" then
        Remove(unit)
    elseif event == "SPELLS_CHANGED" or event == "PLAYER_EQUIPMENT_CHANGED" then
        BuildSlots()
    else
        BuildSlots()
        Rescan()
        UpdateAll()
        -- 姓名板可能比进入世界稍晚出现
        C_Timer.After(0.5, function()
            if enabled then
                Rescan()
                UpdateAll()
            end
        end)
    end
end)

local function Start()
    enabled = true
    RegisterEvents()
    BuildSlots()
    Rescan()
    UpdateAll()
    if ticker then
        ticker:Cancel()
    end
    ticker = C_Timer.NewTicker(UPDATE_INTERVAL, UpdateAll)
end

local function Stop()
    enabled = false
    UnregisterEvents()
    if ticker then
        ticker:Cancel()
        ticker = nil
    end
    for unit, holder in pairs(active) do
        active[unit] = nil
        holder.unit = nil
        holder.anchor = nil
        holder:Hide()
    end
end

-- 诊断用：把探针键还原成具体 API 的状态，区分 nil / secret / error / missing
local function ProbeStatus(probe, unit)
    local key = probe.key
    if key == "melee" then
        local answer = MeleeProbe(unit)
        if answer == nil then
            return "nil"
        end
        return "ok", answer
    end
    local index = key:match("^i(%d+)$")
    if index then
        return SafeAnswer(CheckInteractDistance, unit, tonumber(index))
    end
    local spellID = key:match("^s(%d+)$")
    if spellID then
        return SafeAnswer(C_Spell and C_Spell.IsSpellInRange, tonumber(spellID), unit)
    end
    local itemID = key:match("^w(%d+)$")
    if itemID then
        return SafeAnswer(IsItemInRange, tonumber(itemID), unit)
    end
    return "missing"
end

-- 诊断用：无视记忆，把每个探针都问一遍，按“最小 in 为上界、最大 out 为下界”求区间，
-- 并找出“比上界还远却回答 out”的矛盾探针。
local function MeasureRaw(unit)
    local results = {}
    for _, slot in ipairs(slots) do
        for _, probe in ipairs(slot.probes) do
            local answer = probe.test(unit)
            if answer ~= nil then
                results[#results + 1] = { range = slot.range, inRange = answer, key = probe.key }
            end
        end
    end

    local excluded = {}
    for _, probe in ipairs(deadProbes) do
        local answer = probe.test(unit)
        if answer == true then
            results[#results + 1] = { range = probe.max, inRange = true, key = probe.key }
            results[#results + 1] = { range = probe.min, inRange = false, key = probe.key }
        elseif answer == false then
            excluded[#excluded + 1] = { probe.min, probe.max }
        end
    end

    local high
    for _, result in ipairs(results) do
        if result.inRange and (not high or result.range < high) then
            high = result.range
        end
    end

    local low, inconsistent, offender
    for _, result in ipairs(results) do
        if not result.inRange then
            if not high or result.range < high then
                if not low or result.range > low then
                    low = result.range
                end
            else
                inconsistent = true
                if not offender or result.range < offender.range then
                    offender = result
                end
            end
        end
    end

    -- 近战 false 是可靠的 5 码下界；true 不参与区间
    if #meleeSpells > 0 and MeleeProbe(unit) == false
        and (not low or low < MELEE_RANGE) then
        low = MELEE_RANGE
    end

    low, high = ApplyMinRangeOuts(low, high, excluded)
    return low, high, inconsistent, offender
end

local function StatusText(status, answer)
    if status == "ok" then
        return tostring(answer)
    end
    if status == "error" and type(answer) == "string" then
        return "error(" .. answer .. ")"
    end
    return status
end

-- /lpext diag nprange：近战判定为什么没生效
function NS.DiagnoseNameplateRange()
    local lines = {}
    local function Add(fmt, ...)
        lines[#lines + 1] = select("#", ...) > 0 and fmt:format(...) or fmt
    end
    Add("姓名板距离诊断，%s", date("%Y-%m-%d %H:%M:%S"))
    local getMetadata = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
    local version
    if type(getMetadata) == "function" then
        local ok, value = pcall(getMetadata, "LeatrixPlusExt", "Version")
        if ok then
            version = Plain(value)
        end
    end
    Add("插件版本：%s", tostring(version))
    Add("模块启用：%s", enabled and "是" or "否")
    Add("C_SpellBook：%s；技能书扫描：%s；近战技能 %d 个",
        type(C_SpellBook), meleeScanMode, #meleeSpells)
    for _, spell in ipairs(meleeSpells) do
        Add("  技能 %d %s", spell.spellID, tostring(spell.name))
    end

    local unit = "target"
    local exists = Plain(UnitExists(unit))
    Add("目标存在：%s；可攻击：%s", tostring(exists), tostring(Plain(UnitCanAttack("player", unit))))
    if exists then
        local interactStatus, interactAnswer = SafeAnswer(CheckInteractDistance, unit, 3)
        Add("8 码交互：%s", StatusText(interactStatus, interactAnswer))
        Add("近战答案：%s", tostring(MeleeProbe(unit)))
        for _, spell in ipairs(meleeSpells) do
            local idStatus, idAnswer = SafeAnswer(C_Spell and C_Spell.IsSpellInRange,
                spell.spellID, unit)
            local nameStatus, nameAnswer = SafeAnswer(IsSpellInRange, spell.name, unit)
            Add("  技能 %d：C_Spell %s；名字 %s", spell.spellID,
                StatusText(idStatus, idAnswer), StatusText(nameStatus, nameAnswer))
        end
        local weaponRange, weaponKey = GetRangedWeaponSource()
        if weaponKey then
            local itemID = tonumber(weaponKey:match("^w(%d+)$"))
            local itemStatus, itemAnswer = SafeAnswer(IsItemInRange, itemID, unit)
            Add("远程武器 %d：%d 码；IsItemInRange %s", itemID, weaponRange,
                StatusText(itemStatus, itemAnswer))
        end

        local low, high, meleeUsable = GetRange(unit)
        local text = DistanceText(unit)
        Add("当前区间：low %s，high %s；近战可用 %s；显示文本 %s",
            tostring(low), tostring(high), tostring(meleeUsable), tostring(text))

        -- 全量诊断：不看记忆，检查每个阈值，并找出矛盾探针
        local rawLow, rawHigh, inconsistent, offender = MeasureRaw(unit)
        Add("全量区间：low %s，high %s；矛盾：%s%s",
            tostring(rawLow), tostring(rawHigh),
            inconsistent and "是" or "否",
            offender and ("（" .. offender.key .. " 在 " .. offender.range .. " 码说 out）") or "")
        for _, slot in ipairs(slots) do
            local parts = {}
            for _, probe in ipairs(slot.probes) do
                local status, answer = ProbeStatus(probe, unit)
                parts[#parts + 1] = probe.key .. "=" .. StatusText(status, answer)
            end
            Add("  探针 %d 码：%s", slot.range, table.concat(parts, "，"))
        end
        for _, probe in ipairs(deadProbes) do
            local status, answer = ProbeStatus(probe, unit)
            Add("  死区 %d-%d 码：%s", probe.min, probe.max, StatusText(status, answer))
        end
    end

    local okPlates, plates = pcall(C_NamePlate.GetNamePlates)
    Add("可见姓名板：%s", okPlates and tostring(#plates) or "报错")
    return lines
end

NS.RegisterModule({
    key = "nameplateRange",
    section = "战斗与画面",
    label = "姓名板显示距离",
    tip = "在可攻击单位的姓名板右上角显示距离。"
        .. "\n\n数字为区间：6- 表示不超过 6 码，8-30 表示 8 到 30 码之间，35+ 表示超过 35 码；"
        .. "正好落在边界时只显示一个数字。"
        .. "\n\n绿色：近战范围（直接按技能书里的近战技能判定，技能不必放在动作栏上）；"
        .. "亮黄：所有远程手段都够得到；橙黄：部分远程手段够得到；红色：所有远程手段都够不到。"
        .. "\n近战判定按客户端答案，包含双方体积碰撞，可能超过 5 码：6-8 码还能挥砍时会直接显示 5- 绿色。"
        .. "只改下次挥砍的技能（猛禽一击）在 8 码内也会回答够得到，所以 5- 绿色表示客户端认为近战可用。",
    default = DEFAULT,
    onToggle = function(value)
        if value then
            Start()
        else
            Stop()
        end
    end,
})
