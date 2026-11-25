-----------------------------------------------------------------------
-- LeatrixPlusExt 模块：自动开箱
-- 移植自 Open Sesame（作者 Gogo1951）的 Auto-Opening 功能，按 LeatrixPlusExt 的模块体系精简：
-- 只保留背包里自动打开蚌壳 / 钱袋 / 箱子 / 已解锁的锁箱，带安全检查、拒绝计数和默认忽略列表；
-- 未移植 Speedy Loot、拾取音效、锁箱提示、小地图按钮、Ace 配置页和诊断。
-----------------------------------------------------------------------

local addonName, NS = ...

local DB = NS.DB
local Data = NS.AutoOpenData

local ALLOWED_ITEMS = Data.ALLOWED_ITEMS
local DEFAULT_IGNORE_ITEMS = Data.DEFAULT_IGNORE_ITEMS
local SHADOWMELD = Data.SHADOWMELD
local PICK_LOCK = Data.PICK_LOCK

local DEFAULT = true

local MIN_FREE_SLOTS = 4
local SCAN_DEBOUNCE = 0.5
local OPEN_TICK_INTERVAL = 0.25
local OPEN_RECHECK_DELAY = 0.25
local OPEN_ANSWER_TIMEOUT = 1
local OPEN_REFUSAL_LIMIT = 3
local PICK_LOCK_RESCAN_DELAY = 0.5

local Print = NS.Print

local function IsEnabled()
    local value = DB.autoOpen
    if value == nil then
        return DEFAULT
    end
    return value and true or false
end

-- 模块自己的数据放在 LeatrixPlusExtDB 的子表里，避免和开关字段混在一起
local function GetStore()
    local store = DB.autoOpenData
    if type(store) ~= "table" then
        store = {}
        DB.autoOpenData = store
    end
    return store
end

-- ---------------------------------------------------------------------------
-- 忽略列表（账号共享，存进模块自己的子表；首启用默认忽略列表填充）
-- ---------------------------------------------------------------------------

local function GetIgnoreList()
    local store = GetStore()
    if type(store.ignoreList) ~= "table" then
        store.ignoreList = {}
    end
    return store.ignoreList
end

local function IsIgnored(itemId)
    return itemId ~= nil and GetIgnoreList()[itemId] ~= nil
end

local function SeedIgnoreList()
    local list = GetIgnoreList()
    if next(list) then
        return
    end
    for itemId in pairs(DEFAULT_IGNORE_ITEMS) do
        list[itemId] = true
    end
end

-- ---------------------------------------------------------------------------
-- 容器 API（Forever 客户端带 C_Container；旧全局做兜底）
-- ---------------------------------------------------------------------------

local GetContainerNumSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
local UseContainerItem = (C_Container and C_Container.UseContainerItem) or UseContainerItem
local GetContainerItemLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink
local GetContainerItemID = (C_Container and C_Container.GetContainerItemID) or GetContainerItemID
local GetContainerNumFreeSlots = (C_Container and C_Container.GetContainerNumFreeSlots) or GetContainerNumFreeSlots
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local function GetFreeSlots()
    local free = 0
    for bag = 0, 4 do
        local slotCount, family = GetContainerNumFreeSlots(bag)
        if (family == nil or family == 0) and slotCount then
            free = free + slotCount
        end
    end
    return free
end

-- ---------------------------------------------------------------------------
-- 锁箱判定：读物品提示里有没有整行「锁定」，有就是还没解锁
-- ---------------------------------------------------------------------------

local scanTooltip = CreateFrame("GameTooltip", "LeatrixPlusExtAutoOpenScanTooltip", nil, "GameTooltipTemplate")
scanTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")

local function TooltipHasLine(tooltip, needle)
    local name = tooltip:GetName()
    if not name or not needle then
        return false
    end
    for i = 1, tooltip:NumLines() do
        local line = _G[name .. "TextLeft" .. i]
        local text = line and line:GetText()
        if text and text == needle then
            return true
        end
    end
    return false
end

local function IsItemLocked(bag, slot)
    scanTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
    scanTooltip:ClearLines()
    scanTooltip:SetBagItem(bag, slot)
    local locked = TooltipHasLine(scanTooltip, LOCKED)
    scanTooltip:Hide()
    return locked
end

-- ---------------------------------------------------------------------------
-- 安全检查
-- ---------------------------------------------------------------------------

local function IsPlayerStealthed()
    if IsStealthed() then
        return true
    end
    if not C_UnitAuras or not C_UnitAuras.GetBuffDataByIndex then
        return false
    end
    for i = 1, 40 do
        local data = C_UnitAuras.GetBuffDataByIndex("player", i)
        if not data then
            break
        end
        if data.spellId == SHADOWMELD then
            return true
        end
    end
    return false
end

local function IsPlayerCasting()
    return UnitCastingInfo("player") or UnitChannelInfo("player")
end

local function IsInteractionActive()
    return (MerchantFrame and MerchantFrame:IsShown())
        or (MailFrame and MailFrame:IsShown())
        or (TradeFrame and TradeFrame:IsShown())
        or (BankFrame and BankFrame:IsShown())
        or (GuildBankFrame and GuildBankFrame:IsShown())
        or (AuctionFrame and AuctionFrame:IsShown())
        or (AuctionHouseFrame and AuctionHouseFrame:IsShown())
        or (GossipFrame and GossipFrame:IsShown())
        or (QuestFrame and QuestFrame:IsShown())
        or (LootFrame and LootFrame:IsShown())
end

-- 玩家正盯着确认弹窗或拿起物品；打开会移动光标下的物品，等它自己结束
local function IsWaitingOnPlayer()
    if StaticPopup1 and StaticPopup1:IsShown() then
        return true
    end
    if GameTooltip and GameTooltip:IsShown() then
        local hasItem, itemLink = GameTooltip:GetItem()
        if hasItem or itemLink then
            return true
        end
    end
    return false
end

local state = {
    lastFreeSlots = 0,
    isPaused = false,
    openTimerLive = false,
    scanPending = false,
    scanTimerAt = 0,
}

local function IsSafeToOpen()
    if not IsEnabled() or state.isPaused then
        return false
    end
    if UnitAffectingCombat("player") or IsInteractionActive() or IsPlayerStealthed() then
        return false
    end
    if IsPlayerCasting() then
        return false
    end
    state.lastFreeSlots = GetFreeSlots()
    return state.lastFreeSlots >= MIN_FREE_SLOTS
end

local function ShouldPause(free)
    return free < MIN_FREE_SLOTS
end

-- ---------------------------------------------------------------------------
-- 队列与打开节拍
-- ---------------------------------------------------------------------------

local queue, queueHead, queueTail = {}, 1, 0

local function QueuePush(bag, slot, itemId)
    queueTail = queueTail + 3
    queue[queueTail - 2], queue[queueTail - 1], queue[queueTail] = bag, slot, itemId
end

local function QueuePop()
    if queueHead > queueTail then
        return nil
    end
    local bag, slot, itemId = queue[queueHead], queue[queueHead + 1], queue[queueHead + 2]
    queueHead = queueHead + 3
    if queueHead > queueTail then
        wipe(queue)
        queueHead, queueTail = 1, 0
    end
    return bag, slot, itemId
end

local function SafeFastItemID(bag, slot)
    local itemId = GetContainerItemID(bag, slot)
    if itemId then
        return itemId
    end
    local link = GetContainerItemLink(bag, slot)
    return link and tonumber(link:match("item:(%d+)"))
end

-- 上一次打开超时没有回应，计入拒绝；连续多次后把该物品暂时放一边
local pendingOpenItem, pendingOpenAt = nil, 0
local refusedOpenCounts = {}
local refusedItems = {}

local function ShouldOpen(bag, slot, itemId)
    if IsIgnored(itemId) or refusedItems[itemId] then
        return false
    end
    local allowed = ALLOWED_ITEMS[itemId]
    if allowed == nil then
        return false
    end
    -- 未缓存的物品读回 nil，先试着开，游戏拒绝时由拒绝计数兜底
    local requiredLevel = select(5, GetItemInfo(itemId))
    if type(requiredLevel) == "number" and requiredLevel > UnitLevel("player") then
        return false
    end
    return allowed == true or not IsItemLocked(bag, slot)
end

local function CountRefusedOpen()
    if not pendingOpenItem then
        return
    end
    local count = (refusedOpenCounts[pendingOpenItem] or 0) + 1
    refusedOpenCounts[pendingOpenItem] = count
    if count >= OPEN_REFUSAL_LIMIT then
        refusedItems[pendingOpenItem] = true
    end
    pendingOpenItem = nil
end

local function BuildQueue()
    wipe(queue)
    queueHead, queueTail = 1, 0
    for bag = 0, 4 do
        local slots = GetContainerNumSlots(bag)
        for slot = 1, slots or 0 do
            local itemId = SafeFastItemID(bag, slot)
            if itemId and ShouldOpen(bag, slot, itemId) then
                QueuePush(bag, slot, itemId)
            end
        end
    end
end

local function OpenTick()
    state.openTimerLive = false
    if UnitAffectingCombat("player") then
        return
    end
    if IsPlayerCasting() then
        state.openTimerLive = true
        C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
        return
    end
    if not IsSafeToOpen() or queueHead > queueTail then
        return
    end
    if IsWaitingOnPlayer() then
        state.openTimerLive = true
        C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
        return
    end
    if pendingOpenItem and GetTime() - pendingOpenAt < OPEN_ANSWER_TIMEOUT then
        state.openTimerLive = true
        C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
        return
    end
    CountRefusedOpen()

    local bag, slot, cachedId = QueuePop()

    if SafeFastItemID(bag, slot) == cachedId and not refusedItems[cachedId] then
        pendingOpenItem, pendingOpenAt = cachedId, GetTime()
        UseContainerItem(bag, slot)
        C_Timer.After(OPEN_RECHECK_DELAY, function()
            local still = SafeFastItemID(bag, slot)
            if still == cachedId and ShouldOpen(bag, slot, still) then
                QueuePush(bag, slot, still)
            end
            if IsSafeToOpen() and not state.openTimerLive and queueHead <= queueTail then
                state.openTimerLive = true
                C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
            end
        end)
    end
    if queueHead <= queueTail then
        state.openTimerLive = true
        C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
    end
end

-- ---------------------------------------------------------------------------
-- 扫描与事件
-- ---------------------------------------------------------------------------

local function RunScan()
    state.scanPending = false
    state.lastFreeSlots = GetFreeSlots()
    if IsEnabled() then
        local shouldPause = ShouldPause(state.lastFreeSlots)
        state.isPaused = shouldPause
        if shouldPause then
            state.openTimerLive = false
        end
    end
    if not IsEnabled() or UnitAffectingCombat("player") then
        return
    end
    BuildQueue()
    if IsSafeToOpen() and not state.openTimerLive and queueHead <= queueTail then
        state.openTimerLive = true
        C_Timer.After(OPEN_TICK_INTERVAL, OpenTick)
    end
end

local function OnScanDebounceElapsed()
    if GetTime() >= state.scanTimerAt then
        RunScan()
    end
end

local function ScheduleScan(force)
    if force then
        RunScan()
        return
    end
    local wantAt = GetTime() + SCAN_DEBOUNCE
    if state.scanPending and wantAt >= state.scanTimerAt then
        return
    end
    state.scanPending, state.scanTimerAt = true, wantAt
    C_Timer.After(SCAN_DEBOUNCE, OnScanDebounceElapsed)
end

local function OnOpenAnswered()
    if pendingOpenItem then
        refusedOpenCounts[pendingOpenItem] = nil
        pendingOpenItem = nil
    end
end

local function OnLevelUp()
    wipe(refusedItems)
    wipe(refusedOpenCounts)
    if IsEnabled() then
        ScheduleScan()
    end
end

local function OnCombatEnded()
    if IsEnabled() then
        ScheduleScan(true)
    end
end

local function OnStealthChanged()
    if UnitAffectingCombat("player") then
        return
    end
    if not IsPlayerStealthed() and IsEnabled() then
        ScheduleScan(true)
    end
end

local function RescanAfterUnlock()
    C_Timer.After(PICK_LOCK_RESCAN_DELAY, function()
        ScheduleScan(true)
    end)
end

local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("PLAYER_LOGIN")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
eventFrame:RegisterEvent("PLAYER_LEVEL_UP")
eventFrame:RegisterEvent("UPDATE_STEALTH")
eventFrame:RegisterEvent("LOOT_OPENED")
eventFrame:RegisterEvent("LOOT_CLOSED")
eventFrame:RegisterEvent("MERCHANT_CLOSED")
eventFrame:RegisterEvent("BANKFRAME_CLOSED")
eventFrame:RegisterEvent("MAIL_CLOSED")
eventFrame:RegisterEvent("TRADE_CLOSED")
eventFrame:RegisterEvent("GOSSIP_CLOSED")
eventFrame:RegisterEvent("QUEST_FINISHED")
eventFrame:RegisterEvent("AUCTION_HOUSE_CLOSED")
eventFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")

eventFrame:SetScript("OnEvent", function(self, event, arg1, arg2, arg3)
    if event == "PLAYER_LOGIN" then
        SeedIgnoreList()
        eventFrame:UnregisterEvent("PLAYER_LOGIN")
        if IsEnabled() then
            ScheduleScan(true)
        end
        return
    end

    if event == "PLAYER_ENTERING_WORLD" then
        -- 登录/重载后背包要一会儿才就绪，稍后强制扫一次
        C_Timer.After(8, function()
            if IsEnabled() then
                ScheduleScan(true)
            end
        end)
        return
    end

    if not IsEnabled() then
        return
    end

    if event == "BAG_UPDATE_DELAYED" then
        ScheduleScan()
    elseif event == "PLAYER_REGEN_ENABLED" then
        OnCombatEnded()
    elseif event == "PLAYER_LEVEL_UP" then
        OnLevelUp()
    elseif event == "UPDATE_STEALTH" then
        OnStealthChanged()
    elseif event == "LOOT_OPENED" then
        OnOpenAnswered()
    elseif event == "LOOT_CLOSED"
        or event == "MERCHANT_CLOSED"
        or event == "BANKFRAME_CLOSED"
        or event == "MAIL_CLOSED"
        or event == "TRADE_CLOSED"
        or event == "GOSSIP_CLOSED"
        or event == "QUEST_FINISHED"
        or event == "AUCTION_HOUSE_CLOSED" then
        ScheduleScan(true)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if arg1 == "player" and arg3 == PICK_LOCK then
            RescanAfterUnlock()
        end
    end
end)

-- ---------------------------------------------------------------------------
-- 模块注册
-- ---------------------------------------------------------------------------

local function SetModuleEnabled(enabled)
    enabled = enabled and true or false
    if enabled then
        SeedIgnoreList()
        ScheduleScan(true)
    else
        state.openTimerLive = false
        state.isPaused = false
        wipe(queue)
        queueHead, queueTail = 1, 0
        pendingOpenItem = nil
    end
end

NS.RegisterModule({
    key = "autoOpen",
    section = "拾取与物品",
    label = "自动开箱",
    tip = "自动打开背包里的蚌壳、钱袋、箱子等容器，以及已解锁的锁箱，无需点击。"
        .. "\n\n战斗、施法、潜行、背包空间不足（少于 4 格）或与商人 / 银行 / 邮箱 / 拍卖行等交互时自动暂停；"
        .. "默认忽略列表里的容器（团队宝石袋、拾取绑定物品、节日礼物等）不会自动打开。",
    default = DEFAULT,
    onToggle = SetModuleEnabled,
})

-- ---------------------------------------------------------------------------
-- 命令行：/lpext autoopen [status|ignore|unignore|list|resetignore]
-- ---------------------------------------------------------------------------

local function ParseItemID(input)
    if not input or input == "" then
        return nil
    end
    input = tostring(input)
    local id = input:match("item:(%d+)") or input:match("^(%d+)$")
    return id and tonumber(id)
end

local function ItemName(itemId)
    return select(4, GetItemInfo(itemId))
end

local function AutoOpenCommand(argument)
    local sub, rest = (argument or ""):match("^(%S*)%s*(.-)$")
    sub = (sub or ""):lower()

    if sub == "" or sub == "status" then
        local ignored = 0
        for _ in pairs(GetIgnoreList()) do
            ignored = ignored + 1
        end
        Print(("自动开箱：%s（空闲 %d 格%s，忽略列表 %d 项）"):format(
            IsEnabled() and "开启" or "关闭",
            state.lastFreeSlots or 0,
            state.isPaused and "，已暂停" or "",
            ignored))
        return
    end

    if sub == "ignore" or sub == "unignore" then
        local itemId = ParseItemID(rest)
        if not itemId then
            Print("用法：/lpext autoopen " .. sub .. " <物品ID>（或在游戏里 Shift+点击物品链接）")
            return
        end
        if sub == "ignore" then
            GetIgnoreList()[itemId] = true
            Print("已忽略物品：" .. (ItemName(itemId) or tostring(itemId)))
        else
            GetIgnoreList()[itemId] = nil
            Print("已从忽略列表移除：" .. (ItemName(itemId) or tostring(itemId)))
        end
        ScheduleScan(true)
        return
    end

    if sub == "list" then
        local list = GetIgnoreList()
        local ids = {}
        for id in pairs(list) do
            ids[#ids + 1] = id
        end
        table.sort(ids, function(a, b) return a < b end)
        if #ids == 0 then
            Print("忽略列表为空。")
        else
            Print("忽略列表（" .. #ids .. " 项）：")
            for _, id in ipairs(ids) do
                Print("  " .. (ItemName(id) or tostring(id)) .. " [" .. id .. "]")
            end
        end
        return
    end

    if sub == "resetignore" then
        local list = GetIgnoreList()
        wipe(list)
        for itemId in pairs(DEFAULT_IGNORE_ITEMS) do
            list[itemId] = true
        end
        ScheduleScan(true)
        Print("已恢复默认忽略列表。")
        return
    end

    Print("未知参数：" .. tostring(sub) .. "（可用：status / ignore / unignore / list / resetignore）")
end

NS.AutoOpenCommand = AutoOpenCommand
