-- LeatrixPlusExt 模块：姓名板任务图标
-- 用游戏自己的 SetUnitCursorTexture 判断单位与任务的关系：能接任务、能交任务，
-- 或者只是任务单位。绘制素材取自客户端 2x 任务标记总图
-- Interface\Cursor\Crosshair\UIQuestCrosshair2x，字形约 120px 高：
--   可接 = 金色「!」，可交 = 金色「?」，已接未完成 = 金色「?」去饱和后的灰色版。
-- 注意：SetAtlas 在本客户端里覆盖不掉 SetUnitCursorTexture 设好的贴图，
-- 所以统一用 SetTexture + SetTexCoord 直接设文件路径与图块。
--
-- 判断规则：任务关系优先，客户端光标做后备。优先级从高到低：
--   可交（QuestieDB questEnds + 任务日志确认已接且已完成）→ 金色「?」
--   可接（有没接的起始任务，且等级/种族/职业/前置都满足）→ 金色「!」
--   只有已接、未完成的任务                               → 灰色「?」
--   有任务但接不了的，当作这个任务不存在，继续按优先级匹配下一个
--   客户端光标说这个单位不是任务 NPC 时，不采用 QuestieDB 的静态任务列表
--   以上数据都没有时看光标：光标说可接/可交才画
--   其余不接管（任务物体、修理/稳定/普通交互都不画）。
local _, NS = ...

local DB = NS.DB
local MakeHeading = NS.Utils.MakeHeading
local PlainNumber = NS.Utils.PlainNumber
local IsSecret = NS.Utils.IsSecret

local DEFAULT = true
local UPDATE_INTERVAL = 0.25

-- 调试开关：true 时彻底关掉本模块的绘制（不创建图标、不改姓名板、
-- 不调用 SetUnitCursorTexture），只保留 /lpext diag npquest 诊断。
local OVERLAY_DISABLED = false
-- 图标底边与姓名板顶部的间距。双行名字会高出姓名板框架顶部，
-- 留出一行名字的高度，避免图标压在第二行上。
local ICON_GAP = 24
local ICON_LAYER = "OVERLAY"

local SIZE_DB_KEY = "nameplateQuestIconSize"
local SIZE_DEFAULT = 48
local SIZE_MIN = 16
local SIZE_MAX = 128
local SIZE_STEP = 1

-- 客户端里任务类交互光标的文件名（Forever build 70338 的 Interface\Cursor\*）
-- 每个名字都有对应的 Unable 变体：超出交互距离或暂时不可交互时使用，颜色为灰。
local QUEST_CURSOR_NAMES = {
    "Quest", "QuestRepeatable", "QuestTurnIn", "QuestInteract",
    "CampaignQuest", "CampaignQuestTurnIn",
    "LegendaryQuest", "LegendaryQuestTurnIn",
    "Important", "ImportantTurnIn",
    "Recurring", "Recurringturnin",
    "Wrapper", "Wrapperturnin",
}

-- 客户端可能返回 fileID、路径或 atlas 名，所以除了 fileID 表，再按关键字识别。
-- 值区分可接任务（感叹号）和交任务（问号），用来决定当前该画哪一类图标。
local cursorKinds = {}        -- fileID -> "available" / "turnin"

local entries = {}            -- [姓名板] = { holder, texture }
local plateByUnit = {}        -- [单位 token] = 姓名板
local enabled = false
local ticker
local sizeSlider

-- ---------------------------------------------------------------------------
-- 数值与工具
-- ---------------------------------------------------------------------------
local function ClampNumber(value, minValue, maxValue, defaultValue, step)
    if type(value) ~= "number" then return defaultValue end
    if step and step > 0 then
        value = math.floor((value - minValue) / step + 0.5) * step + minValue
    end
    if value < minValue then return minValue end
    if value > maxValue then return maxValue end
    -- 消除浮点误差
    return math.floor(value * 1000 + 0.5) / 1000
end

local function GetIconSize()
    return ClampNumber(DB[SIZE_DB_KEY], SIZE_MIN, SIZE_MAX, SIZE_DEFAULT, SIZE_STEP)
end

local function CursorKindFromName(name)
    if type(name) ~= "string" then return nil end
    local lower = name:lower()
    -- 任务物体（QuestInteract / UnableQuestInteract）不是任务 NPC：按约定不接管，
    -- 否则会把它画成金色的可接任务感叹号。
    if lower:find("interact", 1, true) then return nil end
    -- 只认任务 NPC 的光标：Quest / QuestTurnIn / QuestRepeatable /
    -- CampaignQuest / LegendaryQuest / ImportantQuest / WrapperQuest
    if not lower:find("quest", 1, true) then return nil end
    -- Unable 前缀 = 目标还没完成：客户端用它画灰色问号
    if lower:find("unable", 1, true) then return "incomplete" end
    -- QuestTurnIn / CampaignQuestTurnin 等交任务图标都是金色问号
    if lower:find("turnin", 1, true) then return "turnin" end
    return "available"
end

local function ResolveCursorFileID(name)
    if type(GetFileIDFromPath) ~= "function" then return nil end
    local path = "Interface\\Cursor\\" .. name
    for _, candidate in ipairs({ path, path .. ".blp" }) do
        local ok, id = pcall(GetFileIDFromPath, candidate)
        if ok and type(id) == "number" then return id end
    end
end

local function BuildCursorLookup()
    if type(GetFileIDFromPath) ~= "function" then return end
    for _, name in ipairs(QUEST_CURSOR_NAMES) do
        -- 不接管的光标（QuestInteract 等）不建映射，避免 fileID 形态被误认
        local kind = CursorKindFromName(name)
        if kind then
            for _, prefix in ipairs({ "", "Unable" }) do
                local id = ResolveCursorFileID(prefix .. name)
                if id then
                    cursorKinds[id] = (prefix == "Unable") and "incomplete" or kind
                end
            end
        end
    end
end
BuildCursorLookup()

-- 给纹理套上该单位此刻的原生交互图标；返回游戏是否给出了图标。
-- 参数与系统姓名板完全一致（Blizzard_NamePlates.lua 的调用）：
-- style=nil、includeLowPriority=nil、preferGamepadIcon=true。
local function ApplyCursorTexture(texture, unit)
    if type(SetUnitCursorTexture) ~= "function" then return false end
    local ok, result = pcall(SetUnitCursorTexture, texture, unit, nil, nil, true)
    if not ok or IsSecret(result) then return false end
    return result == true
end

-- 从刚设置的纹理上读出它是任务图标还是交任务图标（fileID / 路径 / atlas 名三种形态）
local function ReadQuestCursorKind(texture)
    local value = texture:GetTexture()
    local atlas = texture.GetAtlas and texture:GetAtlas()
    if IsSecret(value) then value = nil end
    if IsSecret(atlas) then atlas = nil end
    if type(value) == "number" then
        local kind = cursorKinds[value]
        if kind then return kind end
    end
    return CursorKindFromName(value) or CursorKindFromName(atlas)
end

-- 客户端是否把这个单位当成任务 NPC（Quest / QuestTurnIn 及其 Unable 变体）。
-- Speak / Pickup / Taxi / Point / Interact 这类非任务光标，说明客户端认为它没有任务可给
-- （例如事件没开放的重复任务 NPC）。返回 true / false / nil（贴图读不出来，无法判断）。
local function IsQuestCursorUnit(texture)
    local value = texture.GetTexture and texture:GetTexture()
    local atlas = texture.GetAtlas and texture:GetAtlas()
    if IsSecret(value) then value = nil end
    if IsSecret(atlas) then atlas = nil end
    if type(value) == "number" and cursorKinds[value] then return true end
    if CursorKindFromName(value) or CursorKindFromName(atlas) then return true end
    if value ~= nil or atlas ~= nil then return false end
    return nil
end

-- ---------------------------------------------------------------------------
-- 已接取、但还没完成的任务
-- ---------------------------------------------------------------------------
-- 这种 NPC 的世界悬浮图标是灰色问号（问号 = 交任务，灰色 = 目标未完成），
-- 而且它的优先级高于「可接任务」的感叹号。客户端光标只会在可用/不可用之间切换，
-- 分不清「已完成」和「未完成」：QuestieDB 记录每个 NPC 能交哪些任务，
-- 任务日志记录玩家是否已接取、是否已完成。命中这种状态时统一画灰色「?」。

local function GetCreatureID(unit)
    if type(UnitGUID) ~= "function" then return nil end
    local ok, guid = pcall(UnitGUID, unit)
    if not ok or IsSecret(guid) or type(guid) ~= "string" then return nil end
    local kind, _, _, _, _, npcID = strsplit("-", guid)
    if kind ~= "Creature" and kind ~= "Vehicle" then return nil end
    return tonumber(npcID)
end

local function IsOnQuest(questID)
    if type(C_QuestLog) ~= "table" or type(C_QuestLog.IsOnQuest) ~= "function" then
        return false
    end
    local ok, value = pcall(C_QuestLog.IsOnQuest, questID)
    return ok and value == true
end

local function IsReadyForTurnIn(questID)
    if type(C_QuestLog) ~= "table" or type(C_QuestLog.ReadyForTurnIn) ~= "function" then
        return false
    end
    local ok, value = pcall(C_QuestLog.ReadyForTurnIn, questID)
    return ok and value == true
end

local function IsQuestComplete(questID)
    if type(C_QuestLog) ~= "table" or type(C_QuestLog.IsComplete) ~= "function" then
        return false
    end
    local ok, value = pcall(C_QuestLog.IsComplete, questID)
    return ok and value == true
end

-- 「已完成」查询带缓存：任务日志一变就整表清空。
-- 客户端没有这个接口时返回 nil（未知），调用方按保守处理。
local completedCache = {}

local function IsQuestDone(questID)
    local cached = completedCache[questID]
    if cached ~= nil then return cached end
    if type(C_QuestLog) ~= "table" or type(C_QuestLog.IsQuestFlaggedCompleted) ~= "function" then
        return nil
    end
    local ok, value = pcall(C_QuestLog.IsQuestFlaggedCompleted, questID)
    if ok and not IsSecret(value) and type(value) == "boolean" then
        completedCache[questID] = value
        return value
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 这个 NPC 现在提供的任务（可接 / 有但接不了）
-- ---------------------------------------------------------------------------
-- 只判断「没接、也没完成」还不够：军官高图斯这种 NPC 确实有没接的任务，
-- 但等级、种族、职业或前置任务不满足，这种任务不算可接。
-- 这里用 QuestieDB 的公开数据（_G.QuestDB）逐项检查接取条件；
-- 判为接不了的任务直接跳过，当作不存在，继续匹配下一个任务。
-- 数据缺失的项不做拦截，宁可显示金色，避免把能接的任务误丢掉。

local acceptableCache = {}

-- 客户端能查「任务是否完成过」时才做前置判断；否则把前置当作未知，
-- 不能因为查不到完成记录就把所有带前置的任务都判成接不了。
local function CanCheckCompletion()
    return type(C_QuestLog) == "table"
        and type(C_QuestLog.IsQuestFlaggedCompleted) == "function"
end

local function MaskHasBit(mask, bitValue)
    if type(mask) ~= "number" or type(bitValue) ~= "number" then return nil end
    if mask <= 0 or bitValue <= 0 then return nil end
    -- 不用 bit.band：Skyborne 的种族位到了 2^32，32 位位运算会溢出
    return (mask % (bitValue * 2)) >= bitValue
end

local function GetPlayerLevel()
    if type(UnitLevel) ~= "function" then return nil end
    local ok, level = pcall(UnitLevel, "player")
    if ok and type(level) == "number" and level > 0 then return level end
    return nil
end

local function GetPlayerRaceMask()
    if type(UnitRace) ~= "function" then return nil end
    local ok, _, _, raceID = pcall(UnitRace, "player")
    if not ok or type(raceID) ~= "number" then return nil end
    local enum = _G.LibQuestieDB and _G.LibQuestieDB.Enum
    local masks = enum and enum.raceMaskById
    return masks and masks[raceID] or nil
end

local function GetPlayerClassMask()
    if type(UnitClass) ~= "function" then return nil end
    local ok, _, _, classID = pcall(UnitClass, "player")
    if not ok or type(classID) ~= "number" or classID <= 0 then return nil end
    return 2 ^ (classID - 1)
end

local function GetQuestField(questID, key)
    local questDB = _G.QuestDB
    if type(questDB) ~= "table" then return nil end
    local getter = questDB[key]
    if type(getter) ~= "function" then return nil end
    local ok, value = pcall(getter, questID)
    if not ok or IsSecret(value) then return nil end
    return value
end

local function IsRepeatableQuest(questID)
    local flags = GetQuestField(questID, "specialFlags")
    if type(flags) ~= "number" then return false end
    return (flags % 2) >= 1
end

-- 任务现在能不能接。true / false / nil（数据缺失）。
local function IsQuestAcceptable(questID)
    local cached = acceptableCache[questID]
    if cached ~= nil then return cached end

    local questDB = _G.QuestDB
    if type(questDB) ~= "table" then return nil end
    if type(questDB.Exists) == "function" then
        local ok, exists = pcall(questDB.Exists, questID)
        if not ok or not exists then return nil end
    end

    local function Decide(result)
        acceptableCache[questID] = result
        return result
    end

    local level = GetPlayerLevel()
    local requiredLevel = GetQuestField(questID, "requiredLevel")
    if type(requiredLevel) == "number" and requiredLevel > 0 and level and level < requiredLevel then
        return Decide(false)
    end
    local requiredMaxLevel = GetQuestField(questID, "requiredMaxLevel")
    if type(requiredMaxLevel) == "number" and requiredMaxLevel > 0 and level and level > requiredMaxLevel then
        return Decide(false)
    end

    local requiredRaces = GetQuestField(questID, "requiredRaces")
    local raceMask = GetPlayerRaceMask()
    if type(requiredRaces) == "number" and requiredRaces > 0 and raceMask then
        if MaskHasBit(requiredRaces, raceMask) == false then return Decide(false) end
    end

    local requiredClasses = GetQuestField(questID, "requiredClasses")
    local classMask = GetPlayerClassMask()
    if type(requiredClasses) == "number" and requiredClasses > 0 and classMask then
        if MaskHasBit(requiredClasses, classMask) == false then return Decide(false) end
    end

    -- 前置任务：preQuestSingle 满足其一，preQuestGroup 必须全部完成
    if CanCheckCompletion() then
        local preQuestSingle = GetQuestField(questID, "preQuestSingle")
        if type(preQuestSingle) == "table" and #preQuestSingle > 0 then
            local fulfilled = false
            for _, preID in ipairs(preQuestSingle) do
                if type(preID) == "number" and IsQuestDone(preID) == true then
                    fulfilled = true
                    break
                end
            end
            if not fulfilled then return Decide(false) end
        end
        local preQuestGroup = GetQuestField(questID, "preQuestGroup")
        if type(preQuestGroup) == "table" then
            for _, preID in ipairs(preQuestGroup) do
                if type(preID) == "number" and IsQuestDone(preID) ~= true then
                    return Decide(false)
                end
            end
        end
    end

    local parentQuest = GetQuestField(questID, "parentQuest")
    if type(parentQuest) == "number" and parentQuest > 0 and not IsOnQuest(parentQuest) then
        return Decide(false)
    end

    local nextQuest = GetQuestField(questID, "nextQuestInChain")
    if type(nextQuest) == "number" and nextQuest > 0 then
        if IsOnQuest(nextQuest) or IsQuestDone(nextQuest) == true then return Decide(false) end
    end

    local exclusiveTo = GetQuestField(questID, "exclusiveTo")
    if type(exclusiveTo) == "table" then
        for _, otherID in ipairs(exclusiveTo) do
            if type(otherID) == "number" and (IsOnQuest(otherID) or IsQuestDone(otherID) == true) then
                return Decide(false)
            end
        end
    end

    local untilCompleted = GetQuestField(questID, "availableUntilCompleted")
    if type(untilCompleted) == "number" and untilCompleted > 0 and IsQuestDone(untilCompleted) == true then
        return Decide(false)
    end

    local startingWith = GetQuestField(questID, "availableStartingWith")
    if type(startingWith) == "number" and startingWith > 0 and CanCheckCompletion() then
        if not IsOnQuest(startingWith) and IsQuestDone(startingWith) ~= true then
            return Decide(false)
        end
    end

    local breadcrumbFor = GetQuestField(questID, "breadcrumbForQuestId")
    if type(breadcrumbFor) == "number" and breadcrumbFor > 0 then
        if IsOnQuest(breadcrumbFor) or IsQuestDone(breadcrumbFor) == true then
            return Decide(false)
        end
    end

    local breadcrumbs = GetQuestField(questID, "breadcrumbs")
    if type(breadcrumbs) == "table" then
        for _, crumbID in ipairs(breadcrumbs) do
            if type(crumbID) == "number" and IsOnQuest(crumbID) then
                return Decide(false)
            end
        end
    end

    local disabledBy = GetQuestField(questID, "disabledByQuest")
    if type(disabledBy) == "number" and disabledBy > 0 and IsOnQuest(disabledBy) then
        return Decide(false)
    end

    return Decide(true)
end

-- 这个 NPC 的任务提供状态：
--   "available" = 有没接、现在也能接的任务（金色「!」）
--   false       = 没有现在能接的任务
--   nil         = 数据不可用
-- 没接但现在接不了的任务直接跳过，当作不存在，继续看列表里的下一个任务。
local function GetOfferState(unit)
    local npcID = GetCreatureID(unit)
    if not npcID then return nil end
    local npcDB = _G.NpcDB
    if type(npcDB) ~= "table" or type(npcDB.questStarts) ~= "function" then
        return nil
    end
    local ok, questIDs = pcall(npcDB.questStarts, npcID)
    if not ok or type(questIDs) ~= "table" then return nil end

    for _, questID in ipairs(questIDs) do
        if type(questID) == "number" and not IsOnQuest(questID) then
            local done = IsQuestDone(questID)
            -- 做过的任务不再提供；可重复任务例外
            if done ~= true or IsRepeatableQuest(questID) then
                if IsQuestAcceptable(questID) ~= false then
                    -- 数据缺失时按可接处理，避免把能接的任务误丢掉
                    return "available"
                end
            end
        end
    end
    return false
end

-- NPC 当前的交任务状态：
--   "ready"      = 有已完成、可以交的任务（金色「?」）
--   "incomplete" = 只有已接取、还没完成的任务（灰色「?」）
--   nil          = 没有交任务关系
local function GetTurnInState(unit)
    local npcID = GetCreatureID(unit)
    if not npcID then return nil end

    local npcDB = _G.NpcDB
    if type(npcDB) ~= "table" or type(npcDB.questEnds) ~= "function" then
        return nil
    end
    local ok, questIDs = pcall(npcDB.questEnds, npcID)
    if not ok or type(questIDs) ~= "table" then return nil end

    local incomplete = false
    for _, questID in ipairs(questIDs) do
        if type(questID) == "number" and IsOnQuest(questID) then
            if IsReadyForTurnIn(questID) or IsQuestComplete(questID) then
                return "ready"
            end
            incomplete = true
        end
    end
    return incomplete and "incomplete" or nil
end

-- 最终绘制状态：任务关系优先，光标做后备（A 方案）。
-- 返回 "available" / "turnin" / "incomplete" / nil（nil = 不接管）。
local function ResolveState(unit, kind, questCursor)
    local turnInState = GetTurnInState(unit)
    if turnInState == "ready" then return "turnin" end

    -- 任务关系优先：只有现在真能接的起始任务才算「可接」；
    -- 接不了的任务当作不存在，继续往下匹配。
    -- QuestieDB 的 questStarts 是静态数据，会列出事件未开放的任务；
    -- 客户端光标（与系统姓名板同一接口）若说这个单位根本不是任务 NPC，
    -- 就不采用它的任务列表，否则火芒这种 NPC 会被误画成金色「!」。
    local offerState
    if questCursor ~= false then
        offerState = GetOfferState(unit)
    end
    if offerState == "available" then return "available" end

    -- 已接未完成：不管光标此刻报可接还是不可用，都画灰色「?」。
    -- 客户端光标会随距离在 Quest / UnableQuest 之间切换，不能让它翻牌。
    if turnInState == "incomplete" then return "incomplete" end

    -- 没有任务关系时，光标做后备
    if kind == "available" then return "available" end
    if kind == "turnin" then return "turnin" end
    if kind == "incomplete" then
        -- 没有已接任务却给出 Unable Quest：数据明确没有可接任务时不画
        if offerState == false then return nil end
        return "available"
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 图标
-- ---------------------------------------------------------------------------
-- 素材取自客户端的 2x 任务准星总图（Interface\Cursor\Crosshair\UIQuestCrosshair2x）。
-- 系统姓名板的 64px 任务图标就是由这张图缩出来的，字形本身约 120px 高，
-- 所以图标放到 120px 以内都是缩小采样，不会像 32px 单图那样被拉糊。
--   available  = 金色「!」（47x120）
--   turnin     = 金色「?」（70x123）
--   incomplete = 同一个金色「?」降低饱和度后的灰色版本，形状与可交状态一致
-- 每个图块记录源图里的归一化裁剪范围，绘制时按原始宽高比缩放；尺寸设置控制高度。
local ICON_2X = "Interface\\Cursor\\Crosshair\\UIQuestCrosshair2x.blp"

local ICONS = {
    available = {
        asset = ICON_2X,
        left = 0.337891, right = 0.429688, top = 0.015625, bottom = 0.250000,
        aspect = 47 / 120,
        desaturated = false,
    },
    turnin = {
        asset = ICON_2X,
        left = 0.064453, right = 0.201172, top = 0.009766, bottom = 0.250000,
        aspect = 70 / 123,
        desaturated = false,
    },
    incomplete = {
        asset = ICON_2X,
        left = 0.064453, right = 0.201172, top = 0.009766, bottom = 0.250000,
        aspect = 70 / 123,
        desaturated = true,
    },
}

local function ApplyIconState(texture, state, size)
    local icon = ICONS[state] or ICONS.available
    local ok = pcall(texture.SetTexture, texture, icon.asset)
    if not ok then return false end
    pcall(texture.SetTexCoord, texture, icon.left, icon.right, icon.top, icon.bottom)
    if texture.SetSize then
        pcall(texture.SetSize, texture, size * icon.aspect, size)
    end
    if texture.SetDesaturated then
        pcall(texture.SetDesaturated, texture, icon.desaturated == true)
    end
    return true
end

-- 姓名板上的单位 token；客户端姓名板框架自己提供 GetUnit
local function GetPlateUnit(plate)
    if plate.GetUnit then
        local unit = plate:GetUnit()
        if type(unit) == "string" then return unit end
    end
    local unit = plate.namePlateUnitToken
    if type(unit) == "string" then return unit end
end

-- ---------------------------------------------------------------------------
-- 系统自带的软目标图标
-- ---------------------------------------------------------------------------
-- 开启交互按键后，Blizzard 会在姓名板上用 SoftTargetFrame.Icon 再画一个小图标。
-- 任务单位上它会和本模块的图标叠成两个，所以在本模块绘制时把它藏掉。
-- UpdateSoftTargetIconInternal 会重新 Show，再挂一个安全钩子补藏。
local nativeIconHooked = false

local function GetNativeSoftTargetFrame(plate)
    local unitFrame = plate and plate.UnitFrame
    return unitFrame and unitFrame.SoftTargetFrame
end

local function GetNativeSoftTargetIcon(plate)
    local softTarget = GetNativeSoftTargetFrame(plate)
    return softTarget and softTarget.Icon
end

-- 这个图标在客户端里可能被别的界面（例如 EllesmereUI）从 UnitFrame 里摘出来、
-- 挂到姓名板本身上（见 Lueur Glow.lua 的 Detached）。父级链走不到 UnitFrame 即为被摘出。
local function IsSoftTargetDetached(plate)
    local unitFrame = plate and plate.UnitFrame
    local softTarget = unitFrame and unitFrame.SoftTargetFrame
    if not softTarget then return false end
    local frame = softTarget
    for _ = 1, 6 do
        local ok, parent = pcall(frame.GetParent, frame)
        if not ok or IsSecret(parent) then return false end
        if parent == nil then return true end
        if parent == unitFrame then return false end
        frame = parent
    end
    return false
end

-- 记住遮罩前的透明度，撤销时按原值恢复（和 Lueur 的 Veil 一样）
local originalAlphas = setmetatable({}, { __mode = "k" })

-- 对单个区域（纹理或框架）施加 / 撤销遮罩
local function MaskRegion(region, masked)
    if not region then return end
    if masked then
        if originalAlphas[region] == nil then
            local ok, alpha = pcall(region.GetAlpha, region)
            if ok and type(alpha) == "number" and not IsSecret(alpha) and alpha > 0 then
                originalAlphas[region] = alpha
            else
                originalAlphas[region] = 1
            end
        end
        if region.Hide then pcall(region.Hide, region) end
        if region.SetAlpha then pcall(region.SetAlpha, region, 0) end
    elseif region.SetAlpha then
        pcall(region.SetAlpha, region, originalAlphas[region] or 1)
        originalAlphas[region] = nil
    end
end

-- 供 OnShow 回调用：区域 → 姓名板
local hookedNativeRegions = setmetatable({}, { __mode = "k" })
local nativeRegionPlate = setmetatable({}, { __mode = "k" })

-- SoftTargetFrame 和它里面的 Icon 都要挂 OnShow：无论哪一层被 Show 出来，
-- 只要本模块正盖着这个姓名板，就立刻再压回去。
local function HookNativeIcon(plate)
    local softTarget = GetNativeSoftTargetFrame(plate)
    if not softTarget then return end
    for _, region in ipairs({ softTarget, softTarget.Icon }) do
        if region and not hookedNativeRegions[region] then
            hookedNativeRegions[region] = true
            nativeRegionPlate[region] = plate
            if type(region.HookScript) == "function" then
                pcall(region.HookScript, region, "OnShow", function(self)
                    local p = nativeRegionPlate[self]
                    local entry = p and entries[p]
                    if entry and entry.nativeMasked then
                        MaskRegion(self, true)
                    end
                end)
            end
        end
    end
end

-- masked = true：把 SoftTargetFrame 和 Icon 都隐藏并压透明度，挂 OnShow 兜底。
-- 只压 Icon 的 alpha 不够：客户端跟其它界面会绕开贴图直接控制框架显隐，
-- 所以父框架也要一起压（Lueur 的做法）。
-- masked = false：还原本模块对原生图标做过的一切。
local function SetNativeIconMasked(plate, masked)
    local softTarget = GetNativeSoftTargetFrame(plate)
    if not softTarget then return end
    if masked then HookNativeIcon(plate) end
    MaskRegion(softTarget, masked)
    MaskRegion(softTarget.Icon, masked)
end

local function InstallNativeIconHook()
    if nativeIconHooked then return end
    -- 方法被 Mixin 复制到了 NamePlateDriverFrame 上，所以钩这个实例而不是模板表
    local driver = _G.NamePlateDriverFrame
    if type(driver) ~= "table" or type(driver.UpdateSoftTargetIconInternal) ~= "function"
        or type(hooksecurefunc) ~= "function" then
        return
    end
    local ok = pcall(hooksecurefunc, driver, "UpdateSoftTargetIconInternal", function(_, frame)
        local entry = frame and entries[frame]
        if entry and entry.holder:IsShown() then
            SetNativeIconMasked(frame, true)
        end
    end)
    nativeIconHooked = ok
end

-- 兜底：任何代码只要给某个姓名板的原生软目标图标重新套光标贴图，
-- 立刻把这块图标再压回去（包括不是走 UpdateSoftTargetIconInternal 的路径）。
-- 但只压 Lua 贴图挡不住游戏自己按 CVar 重画（交互键图标还会随距离换金色/灰色），
-- 所以真正的开关是下面的 SoftTargetIconInteract CVar（Lueur CVars.lua 同一做法）。
local cursorTextureHooked = false

local function InstallCursorTextureHook()
    if cursorTextureHooked then return end
    if type(hooksecurefunc) ~= "function" or type(SetUnitCursorTexture) ~= "function" then
        return
    end
    local ok = pcall(hooksecurefunc, "SetUnitCursorTexture", function(texture)
        for plate, entry in pairs(entries) do
            if entry.nativeMasked and GetNativeSoftTargetIcon(plate) == texture then
                MaskRegion(texture, true)
                MaskRegion(GetNativeSoftTargetFrame(plate), true)
                return
            end
        end
    end)
    cursorTextureHooked = ok
end

-- ---------------------------------------------------------------------------
-- 交互键图标 CVar
-- ---------------------------------------------------------------------------
-- 开启交互按键后，客户端由 CVar SoftTargetIconInteract 决定是否在姓名板上画
-- 那枚随距离在金色/灰色之间切换的图标。它不走 Lua 贴图遮罩，只能关 CVar。
-- 做法与 Lueur 一致：记住玩家原值，本模块启用时设为 0，停用或退出时还回去。
local SOFT_TARGET_ICON_CVAR = "SoftTargetIconInteract"
local iconCVarSaved = false
local savedIconCVar
local iconCVarSuppressed = false

local function GetCVarValue(name)
    local getter = (type(C_CVar) == "table" and C_CVar.GetCVar) or GetCVar
    if type(getter) ~= "function" then return nil end
    local ok, value = pcall(getter, name)
    if ok and type(value) == "string" then return value end
    return nil
end

local function SetCVarValue(name, value)
    local setter = (type(C_CVar) == "table" and C_CVar.SetCVar) or SetCVar
    if type(setter) ~= "function" then return false end
    local ok = pcall(setter, name, tostring(value))
    return ok
end

local function SuppressNativeInteractIcon()
    -- 客户端重置过（例如进出世界）就再关一次；没变化时只读不写
    if iconCVarSuppressed and GetCVarValue(SOFT_TARGET_ICON_CVAR) == "0" then
        return
    end
    if not iconCVarSaved then
        local value = GetCVarValue(SOFT_TARGET_ICON_CVAR)
        if value ~= nil then
            savedIconCVar = value
            iconCVarSaved = true
        end
    end
    iconCVarSuppressed = SetCVarValue(SOFT_TARGET_ICON_CVAR, 0)
end

local function RestoreNativeInteractIcon()
    if not iconCVarSaved then return end
    if savedIconCVar ~= nil then
        SetCVarValue(SOFT_TARGET_ICON_CVAR, savedIconCVar)
    end
    iconCVarSaved = false
    savedIconCVar = nil
    iconCVarSuppressed = false
end

-- ---------------------------------------------------------------------------
-- 图标框
-- ---------------------------------------------------------------------------
local function GetEntry(plate)
    local entry = entries[plate]
    if entry then return entry end

    local holder = CreateFrame("Frame", nil, plate)
    holder:SetSize(1, 1)
    holder:SetPoint("BOTTOM", plate, "TOP", 0, ICON_GAP)
    holder:Hide()

    -- 纹理按素材原始宽高比居中，不铺满方框，避免「!」「?」被横向拉宽
    local texture = holder:CreateTexture(nil, ICON_LAYER)
    texture:SetPoint("CENTER", holder, "CENTER")

    entry = { holder = holder, texture = texture }
    entries[plate] = entry

    -- 原生图标可能被客户端或别的界面每帧往回 Show / 抬 alpha，
    -- 用我们自己的框做每帧兜底，比 0.25 秒轮询更稳。
    holder:SetScript("OnUpdate", function()
        if entry.nativeMasked then
            SetNativeIconMasked(plate, true)
        end
    end)

    return entry
end

local function UpdateEntry(plate, unit)
    local entry = GetEntry(plate)

    if OVERLAY_DISABLED then
        if entry.nativeMasked then
            entry.nativeMasked = nil
            SetNativeIconMasked(plate, false)
        end
        if entry.holder:IsShown() then entry.holder:Hide() end
        return
    end

    -- 始终盖在姓名板内容之上
    local level = PlainNumber(plate.GetFrameLevel and plate:GetFrameLevel())
    if level then
        entry.holder:SetFrameLevel(math.min(level + 30, 9000))
    end

    local size = GetIconSize()
    if entry.holder:GetWidth() ~= size then
        entry.holder:SetSize(size, size)
    end

    -- 每次刷新都用客户端光标判断当前任务状态，同时它已经把原生贴图设置好了
    local kind, questCursor
    if ApplyCursorTexture(entry.texture, unit) then
        kind = ReadQuestCursorKind(entry.texture)
        questCursor = IsQuestCursorUnit(entry.texture)
    end

    -- 状态以任务关系为准，光标做后备（A 方案），规则见 ResolveState
    local state = ResolveState(unit, kind, questCursor)

    if state then
        ApplyIconState(entry.texture, state, size)
        entry.state = state
        if not entry.holder:IsShown() then entry.holder:Show() end
        -- 已有本模块图标时，不再显示系统那个小的软目标图标
        entry.nativeMasked = true
        SetNativeIconMasked(plate, true)
    else
        entry.state = nil
        if entry.nativeMasked then
            entry.nativeMasked = nil
            SetNativeIconMasked(plate, false)
        end
        if entry.holder:IsShown() then entry.holder:Hide() end
    end
end

local function ApplySize()
    local size = GetIconSize()
    for _, entry in pairs(entries) do
        entry.holder:SetSize(size, size)
        if entry.state then
            ApplyIconState(entry.texture, entry.state, size)
        end
    end
end

local function UpdateAll()
    if not enabled then return end
    -- 交互键那枚图标由 CVar 控制；客户端若把它重置回来，这里每轮补关
    SuppressNativeInteractIcon()
    -- 加载顺序不确定时（Blizzard 姓名板可能晚于本插件），在这里补装钩子
    InstallNativeIconHook()
    InstallCursorTextureHook()
    for unit, plate in pairs(plateByUnit) do
        if plate:IsShown() then
            UpdateEntry(plate, unit)
        else
            local entry = entries[plate]
            if entry then entry.holder:Hide() end
        end
    end
end

local function HideAllEntries()
    for plate, entry in pairs(entries) do
        if entry.nativeMasked then
            entry.nativeMasked = nil
            SetNativeIconMasked(plate, false)
        end
        entry.holder:Hide()
    end
end

local function Rescan()
    wipe(plateByUnit)
    HideAllEntries()
    if not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
    local plates = C_NamePlate.GetNamePlates()
    if type(plates) ~= "table" then return end
    for _, plate in ipairs(plates) do
        local unit = GetPlateUnit(plate)
        if unit then
            plateByUnit[unit] = plate
        end
    end
end

-- ---------------------------------------------------------------------------
-- 事件
-- ---------------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")
local EVENTS = {
    "NAME_PLATE_UNIT_ADDED",
    "NAME_PLATE_UNIT_REMOVED",
    "PLAYER_ENTERING_WORLD",
    "QUEST_LOG_UPDATE",
    "PLAYER_LEVEL_UP",
    "PLAYER_REGEN_ENABLED",
    "PLAYER_LOGOUT",
}

eventFrame:SetScript("OnEvent", function(_, event, unit)
    if not enabled then return end

    if event == "PLAYER_LOGOUT" then
        -- 把玩家原本的交互图标设置还给他，别把 0 留在账号配置里
        RestoreNativeInteractIcon()
        return
    elseif event == "PLAYER_REGEN_ENABLED" then
        -- 战斗结束补一次：个别客户端在战斗里会拒绝写 CVar
        SuppressNativeInteractIcon()
        UpdateAll()
        return
    elseif event == "NAME_PLATE_UNIT_ADDED" then
        local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit and C_NamePlate.GetNamePlateForUnit(unit)
        if plate then
            plateByUnit[unit] = plate
            UpdateEntry(plate, unit)
        end
    elseif event == "NAME_PLATE_UNIT_REMOVED" then
        local plate = plateByUnit[unit]
        plateByUnit[unit] = nil
        local entry = plate and entries[plate]
        if entry then entry.holder:Hide() end
    elseif event == "PLAYER_ENTERING_WORLD" then
        wipe(completedCache)
        wipe(acceptableCache)
        Rescan()
        UpdateAll()
    elseif event == "QUEST_LOG_UPDATE" then
        wipe(completedCache)
        wipe(acceptableCache)
        UpdateAll()
    elseif event == "PLAYER_LEVEL_UP" then
        wipe(acceptableCache)
        UpdateAll()
    else
        -- 其它变化后重新判断每个姓名板
        UpdateAll()
    end
end)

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

local function Start()
    if OVERLAY_DISABLED then
        HideAllEntries()
        return
    end
    enabled = true
    -- 文件加载时若客户端还没准备好文件 ID，这里再补一次
    if not next(cursorKinds) then BuildCursorLookup() end
    InstallNativeIconHook()
    InstallCursorTextureHook()
    RegisterEvents()
    Rescan()
    UpdateAll()
    if ticker then ticker:Cancel() end
    ticker = C_Timer.NewTicker(UPDATE_INTERVAL, UpdateAll)
end

local function Stop()
    enabled = false
    UnregisterEvents()
    if ticker then
        ticker:Cancel()
        ticker = nil
    end
    HideAllEntries()
    -- 本模块不再画图标了，把交互键图标还给游戏
    RestoreNativeInteractIcon()
    wipe(plateByUnit)
end

-- ---------------------------------------------------------------------------
-- 二级设置页：图标尺寸
-- ---------------------------------------------------------------------------
local SLIDER_X = 16
local SLIDER_Y = -34
local SLIDER_WIDTH = 220

local function CreateSizeSlider(parent)
    MakeHeading(parent, "图标尺寸", 0, 0)

    local slider = CreateFrame("Slider", nil, parent, "LeaPlusConfigurationPanelSliderTemplate")
    slider:SetMinMaxValues(SIZE_MIN, SIZE_MAX)
    slider:SetValueStep(SIZE_STEP)
    slider:SetWidth(SLIDER_WIDTH)
    slider:SetHeight(20)
    slider:SetHitRectInsets(0, 0, 0, 0)
    slider:SetPoint("TOPLEFT", SLIDER_X, SLIDER_Y)
    slider:EnableMouseWheel(true)
    if slider.SetObeyStepOnDrag then
        pcall(slider.SetObeyStepOnDrag, slider, true)
    end

    local valueText = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    valueText:SetPoint("LEFT", slider, "RIGHT", 12, 0)

    local hint = parent:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    hint:SetPoint("TOPLEFT", 2, SLIDER_Y - 28)
    hint:SetWidth(480)
    hint:SetJustifyH("LEFT")
    hint:SetWordWrap(true)
    hint:SetText("图标以姓名板顶部为基准向上放大。默认 " .. SIZE_DEFAULT
        .. " 像素；素材为 2x 高清图，120 像素以内都是清晰的。")
    hint:SetTextColor(0.7, 0.7, 0.7)

    local updating = false

    local function ShowValue(value)
        valueText:SetFormattedText("%d", value)
    end

    local function Round(rawValue)
        return ClampNumber(rawValue, SIZE_MIN, SIZE_MAX, SIZE_DEFAULT, SIZE_STEP)
    end

    local function Apply(self, value)
        ShowValue(value)
        if updating then return end
        updating = true
        self:SetValue(value)
        updating = false
        DB[SIZE_DB_KEY] = value
        ApplySize()
    end

    slider:SetScript("OnValueChanged", function(self, rawValue)
        Apply(self, Round(rawValue))
    end)
    slider:SetScript("OnMouseWheel", function(self, delta)
        Apply(self, Round(self:GetValue() + delta * SIZE_STEP))
    end)

    -- 初始化时只显示，不写库
    updating = true
    slider:SetValue(GetIconSize())
    updating = false
    ShowValue(slider:GetValue())

    return slider
end

-- ---------------------------------------------------------------------------
-- 模块
-- ---------------------------------------------------------------------------
NS.RegisterModule({
    key = "nameplateQuestIcon",
    page = "B",
    section = "战斗与画面",
    label = "姓名板任务图标",
    tip = "在任务相关单位的姓名板上方显示放大的任务图标，素材与客户端悬浮任务标记同款"
        .. "：可接显示金色「!」，可交显示金色「?」，已接但未完成显示灰色「?」。"
        .. "条件不满足、接不了的任务，以及客户端不认为是任务 NPC 的单位，都会被忽略。"
        .. "\n\n图标不区分距离；已接未完成的识别需要安装 QuestieDB。"
        .. "启用期间会关闭游戏自带的交互键图标（所有可交互目标），停用或退出时恢复。",
    default = DEFAULT,
    onToggle = function(value)
        if value then
            Start()
        else
            Stop()
        end
    end,
    panelTitle = "姓名板任务图标（调整大小）",
    panelDesc = "放大显示任务单位姓名板上的任务图标。",
    buildPanel = function(parent)
        sizeSlider = CreateSizeSlider(parent)
    end,
    reset = function()
        DB[SIZE_DB_KEY] = SIZE_DEFAULT
        if sizeSlider then
            sizeSlider:SetValue(SIZE_DEFAULT)
        end
        ApplySize()
        UpdateAll()
    end,
})

-- ---------------------------------------------------------------------------
-- 诊断：/lpext diag npquest 打开可复制窗口
-- ---------------------------------------------------------------------------
local probeFrame, probeTexture

local function GetProbeTexture()
    if probeTexture then return probeTexture end
    probeFrame = CreateFrame("Frame")
    probeFrame:Hide()
    probeTexture = probeFrame:CreateTexture(nil, "ARTWORK")
    return probeTexture
end

local function DiagValue(value)
    if value == nil then return "nil" end
    if IsSecret(value) then return "<secret>" end
    return tostring(value)
end

local function DiagList(value)
    if type(value) ~= "table" then return DiagValue(value) end
    local parts = {}
    for _, item in ipairs(value) do
        parts[#parts + 1] = DiagValue(item)
    end
    if #parts == 0 then return "{}" end
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function AddTextureInfo(lines, label, texture)
    lines[#lines + 1] = label
    local function add(key, getter)
        local ok, value = pcall(getter)
        if ok then
            lines[#lines + 1] = ("  %s = %s"):format(key, DiagValue(value))
        else
            lines[#lines + 1] = ("  %s = <error>"):format(key)
        end
    end
    add("atlas", function() return texture.GetAtlas and texture:GetAtlas() end)
    add("texture", function() return texture:GetTexture() end)
    add("fileID", function() return texture.GetTextureFileID and texture:GetTextureFileID() end)
    add("filePath", function() return texture.GetTextureFilePath and texture:GetTextureFilePath() end)

    local atlas = texture.GetAtlas and texture:GetAtlas()
    if type(atlas) == "string" and not IsSecret(atlas)
        and type(C_Texture) == "table" and type(C_Texture.GetAtlasInfo) == "function" then
        local ok, info = pcall(C_Texture.GetAtlasInfo, atlas)
        if ok and type(info) == "table" then
            lines[#lines + 1] = ("  atlasInfo = %s x %s"):format(DiagValue(info.width), DiagValue(info.height))
        end
    end
end

-- 在姓名板整棵子框架里找可能画出第二枚图标的「可见」贴图。
-- 关键词覆盖光标、Questie 的 Icons 资源、交互提示、软目标图标；
-- 隐藏的贴图不算数，只报 shown=true 且 alpha>0 的。引擎直接绘制的东西不会出现在这里。
local SCAN_KEYWORDS = { "quest", "cursor", "crosshair", "interact", "softtarget" }

local function MatchesScanKeywords(text)
    if type(text) ~= "string" or IsSecret(text) then return false end
    local lower = text:lower()
    for _, keyword in ipairs(SCAN_KEYWORDS) do
        if lower:find(keyword, 1, true) then return true end
    end
    return false
end

local function ScanParentLabel(region, plate)
    local ok, parent = pcall(region.GetParent, region)
    if not ok then return "?" end
    if parent == nil then return "nil" end
    if parent == plate then return "姓名板" end
    if plate.UnitFrame and parent == plate.UnitFrame then return "UnitFrame" end
    return "其他"
end

local function ScanPlateRegions(lines, plate)
    local ownTexture = entries[plate] and entries[plate].texture
    local seen = {}
    local pending = { plate }
    local visited, hits = 0, 0
    while #pending > 0 and visited < 400 and hits < 12 do
        local frame = table.remove(pending)
        if frame and not seen[frame] then
            seen[frame] = true
            visited = visited + 1

            if frame.GetRegions then
                local okRegions, regions = pcall(frame.GetRegions, frame)
                if okRegions and type(regions) == "table" then
                    for _, region in ipairs(regions) do
                        local label
                        local okTex, tex = pcall(region.GetTexture, region)
                        if okTex and MatchesScanKeywords(tex) then
                            label = tex
                        else
                            local okAtlas, atlas = pcall(region.GetAtlas, region)
                            if okAtlas and MatchesScanKeywords(atlas) then
                                label = atlas
                            end
                        end
                        if label then
                            local okShown, shown = pcall(region.IsShown, region)
                            local okAlpha, alpha = pcall(region.GetAlpha, region)
                            local visible = okShown and shown == true
                                and okAlpha and type(alpha) == "number" and alpha > 0.01
                            if visible then
                                local name = "?"
                                if region.GetDebugName then
                                    local okName, debugName = pcall(region.GetDebugName, region)
                                    if okName and type(debugName) == "string" then name = debugName end
                                end
                                if #label > 90 then label = "…" .. label:sub(-90) end
                                lines[#lines + 1] = ("    贴图 %s（%s）shown=%s alpha=%s 父级=%s%s"):format(
                                    label, name,
                                    DiagValue(shown), DiagValue(alpha),
                                    ScanParentLabel(region, plate),
                                    region == ownTexture and " ← 本模块绘制" or "")
                                hits = hits + 1
                                if hits >= 12 then break end
                            end
                        end
                    end
                end
            end

            if frame.GetChildren then
                local okChildren, children = pcall(frame.GetChildren, frame)
                if okChildren and type(children) == "table" then
                    for _, child in ipairs(children) do
                        if child then pending[#pending + 1] = child end
                    end
                end
            end
        end
    end
    if hits == 0 then
        lines[#lines + 1] = "    扫描结果：姓名板里没有可见的 quest/cursor/interact 贴图"
    end
end

-- 素材探测：解析成功的判断是 GetFileIDFromPath 返回数字，
-- 或 SetTexture 后能回读到路径/文件 ID。
local function ProbeAsset(lines, name)
    local atlasText = "<无>"
    if type(C_Texture) == "table" and type(C_Texture.GetAtlasInfo) == "function" then
        local ok, info = pcall(C_Texture.GetAtlasInfo, name)
        if ok and type(info) == "table" and not IsSecret(info.width)
            and type(info.width) == "number" and info.width > 0 then
            atlasText = ("%sx%s"):format(DiagValue(info.width), DiagValue(info.height))
        end
    end

    local idText = "<失败>"
    if type(GetFileIDFromPath) == "function" then
        local ok, fileID = pcall(GetFileIDFromPath, name)
        if ok and fileID ~= nil and not IsSecret(fileID) then
            idText = tostring(fileID)
        end
    end

    local texture = GetProbeTexture()
    local textureOk = pcall(texture.SetTexture, texture, name)
    local pathText, readIDText = "<无>", "<无>"
    if textureOk then
        local okPath, path = pcall(texture.GetTextureFilePath, texture)
        if okPath and path ~= nil and not IsSecret(path) then
            pathText = tostring(path)
        end
        local okID, readID = pcall(texture.GetTextureFileID, texture)
        if okID and readID ~= nil and not IsSecret(readID) then
            readIDText = tostring(readID)
        end
    end

    lines[#lines + 1] = ("  %s"):format(name)
    lines[#lines + 1] = ("    atlas=%s，fileID=%s，回读路径=%s，回读ID=%s"):format(
        atlasText, idText, pathText, readIDText)
end

-- 列出这个 NPC 所有「还没接」的起始任务及接取条件，方便核对接取判断。
local function AddQuestOfferDetails(lines, unit)
    local npcID = GetCreatureID(unit)
    local npcDB = _G.NpcDB
    if not npcID or type(npcDB) ~= "table" or type(npcDB.questStarts) ~= "function" then
        return
    end
    local ok, questIDs = pcall(npcDB.questStarts, npcID)
    if not ok or type(questIDs) ~= "table" then return end
    for _, questID in ipairs(questIDs) do
        if type(questID) == "number" and not IsOnQuest(questID) then
            local done = IsQuestDone(questID)
            local repeatable = IsRepeatableQuest(questID)
            if done ~= true or repeatable then
                lines[#lines + 1] = ("    起始任务 %d：完成=%s，可重复=%s，可接=%s，等级=%s/%s，specialFlags=%s，前置单=%s，前置组=%s"):format(
                    questID,
                    DiagValue(done),
                    DiagValue(repeatable),
                    DiagValue(IsQuestAcceptable(questID)),
                    DiagValue(GetPlayerLevel()),
                    DiagValue(GetQuestField(questID, "requiredLevel")),
                    DiagValue(GetQuestField(questID, "specialFlags")),
                    DiagList(GetQuestField(questID, "preQuestSingle")),
                    DiagList(GetQuestField(questID, "preQuestGroup")))
            end
        end
    end
end

local function CollectDiagnosticUnits()
    local units, seen = {}, {}
    local function add(unit)
        if type(unit) == "string" and not seen[unit] then
            seen[unit] = true
            units[#units + 1] = unit
        end
    end
    local function addExisting(unit)
        local ok, exists = pcall(UnitExists, unit)
        if ok and not IsSecret(exists) and exists then
            add(unit)
        end
    end
    addExisting("target")
    addExisting("mouseover")
    addExisting("focus")
    if C_NamePlate and C_NamePlate.GetNamePlates then
        local ok, plates = pcall(C_NamePlate.GetNamePlates)
        if ok and type(plates) == "table" then
            for _, plate in ipairs(plates) do
                add(GetPlateUnit(plate))
            end
        end
    end
    return units
end

function NS.DiagnoseNameplateQuestIcon()
    local lines = {}
    lines[#lines + 1] = "姓名板任务图标诊断"
    if OVERLAY_DISABLED then
        lines[#lines + 1] = "（本模块对姓名板的绘制当前已禁用，看到的是系统默认表现）"
    end
    lines[#lines + 1] = "系统姓名板悬浮的 !/? 由引擎绘制，Lua 读不到它的贴图；"
    lines[#lines + 1] = "下面的 Cursor 结果来自 SetUnitCursorTexture（与系统姓名板同一接口）。"
    lines[#lines + 1] = ""

    lines[#lines + 1] = ("图标高度 = %d px（素材字形约 120px，超过这个值就会开始糊）"):format(GetIconSize())
    lines[#lines + 1] = "原生软目标图标钩子 = " .. DiagValue(nativeIconHooked)
    lines[#lines + 1] = ("交互键图标 CVar（%s） = %s（保存的原值 = %s）"):format(
        SOFT_TARGET_ICON_CVAR,
        DiagValue(GetCVarValue(SOFT_TARGET_ICON_CVAR)),
        iconCVarSaved and DiagValue(savedIconCVar) or "未保存")
    lines[#lines + 1] = "本模块绘制素材"
    ProbeAsset(lines, ICON_2X)
    for _, state in ipairs({ "available", "turnin", "incomplete" }) do
        local icon = ICONS[state]
        lines[#lines + 1] = ("  %s = %.4f~%.4f / %.4f~%.4f%s"):format(
            state, icon.left, icon.right, icon.top, icon.bottom,
            icon.desaturated and "（去饱和）" or "")
    end
    lines[#lines + 1] = ""


    for _, unit in ipairs(CollectDiagnosticUnits()) do
        local name = UnitName and UnitName(unit)
        lines[#lines + 1] = ("单位 %s（%s）"):format(unit, DiagValue(name))
        if type(UnitDistanceSquared) == "function" then
            local okDist, distSq = pcall(UnitDistanceSquared, unit)
            if okDist and type(distSq) == "number" and not IsSecret(distSq) then
                lines[#lines + 1] = ("  距离 = %.1f 码"):format(math.sqrt(distSq))
            end
        end

        local texture = GetProbeTexture()
        pcall(texture.SetTexture, texture, nil)
        local ok, hasCursor = pcall(SetUnitCursorTexture, texture, unit, nil, nil, true)
        if not ok then
            lines[#lines + 1] = "  SetUnitCursorTexture = <error>"
        else
            lines[#lines + 1] = "  hasCursor = " .. DiagValue(hasCursor)
            if not IsSecret(hasCursor) and hasCursor == true then
                AddTextureInfo(lines, "  SetUnitCursorTexture 结果", texture)
                local kind = ReadQuestCursorKind(texture)
                local questCursor = IsQuestCursorUnit(texture)
                local turnInState = GetTurnInState(unit)
                lines[#lines + 1] = "  识别结果 = " .. DiagValue(kind)
                lines[#lines + 1] = "  客户端光标是任务 NPC = " .. DiagValue(questCursor)
                lines[#lines + 1] = "  交任务状态 = " .. DiagValue(turnInState)
                lines[#lines + 1] = "  任务提供状态 = " .. DiagValue(GetOfferState(unit))
                AddQuestOfferDetails(lines, unit)
                lines[#lines + 1] = "  最终绘制状态 = " .. DiagValue(ResolveState(unit, kind, questCursor))
                local okNative, native = pcall(texture.GetTexture, texture)
                if okNative and type(native) == "string" and not IsSecret(native) then
                    lines[#lines + 1] = "  原生标识探测"
                    ProbeAsset(lines, native)
                end
            end
        end

        local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit and C_NamePlate.GetNamePlateForUnit(unit)
        local icon = plate and plate.UnitFrame and plate.UnitFrame.SoftTargetFrame
            and plate.UnitFrame.SoftTargetFrame.Icon
        local softTarget = plate and plate.UnitFrame and plate.UnitFrame.SoftTargetFrame
        if softTarget then
            local okSA, softAlpha = pcall(softTarget.GetAlpha, softTarget)
            local okSS, softShown = pcall(softTarget.IsShown, softTarget)
            lines[#lines + 1] = ("  SoftTargetFrame shown=%s alpha=%s，被本模块遮罩=%s"):format(
                okSS and DiagValue(softShown) or "?",
                okSA and DiagValue(softAlpha) or "?",
                DiagValue(entries[plate] and entries[plate].nativeMasked))
            local okParent, parent = pcall(softTarget.GetParent, softTarget)
            if okParent then
                local where = "其他"
                if parent == nil then where = "nil（已被摘出）"
                elseif parent == plate then where = "姓名板"
                elseif parent == plate.UnitFrame then where = "UnitFrame" end
                lines[#lines + 1] = "  SoftTargetFrame 父级 = " .. where
            end
            lines[#lines + 1] = "  SoftTargetFrame 被摘出 = " .. DiagValue(IsSoftTargetDetached(plate))
        end
        if icon then
            AddTextureInfo(lines, "  姓名板 SoftTargetFrame.Icon", icon)
            local okShown, shown = pcall(icon.IsShown, icon)
            local okAlpha, alpha = pcall(icon.GetAlpha, icon)
            lines[#lines + 1] = ("  原生图标 shown=%s alpha=%s"):format(
                okShown and DiagValue(shown) or "?",
                okAlpha and DiagValue(alpha) or "?")
        end
        if plate then
            if type(Questie) == "table" and type(Questie.db) == "table"
                and type(Questie.db.profile) == "table" then
                lines[#lines + 1] = ("  Questie 姓名板图标开关 = %s"):format(
                    DiagValue(Questie.db.profile.nameplateEnabled))
            end
            lines[#lines + 1] = "  姓名板可见贴图扫描（quest/cursor/interact）"
            ScanPlateRegions(lines, plate)
        end
        lines[#lines + 1] = ""
    end

    return lines
end
