-- LeatrixPlusExt 模块：自动切换声望追踪
-- 获得某个阵营的声望时，把顶部状态条正在追踪的声望自动切到该阵营。
-- 12.0 起客户端直接提供 FACTION_STANDING_CHANGED 事件，事件里带着阵营 ID，
-- 所以不需要像旧插件那样解析本地化的聊天信息，再扫描整个阵营列表。
--
-- 事件只带着阵营 ID 和变化后的声望值，没有「增加了多少」的符号；
-- 所以按阵营缓存上一次的声望值，只有变大时才切换，避免声望下降（例如血帆 / 地精的
-- 双向声望）把追踪条切到掉声望的一方。登录后先扫描一遍阵营列表作为基准。
--
-- 任务或事件可能同时给多个阵营涨声望；先收集约 0.2 秒，再统一决定：
-- 正在追踪的阵营也涨了就保持不变，否则切到涨幅最大的阵营。
local _, NS = ...

local PlainNumber = NS.Utils.PlainNumber

local DEFAULT = true
-- 登录 / 重载 / 进图后，客户端可能成批刷新阵营数据；先等一会儿再响应事件
local WORLD_READY_DELAY = 2
-- 多个阵营同时涨声望时，收集一小段时间后统一决定
local BATCH_DELAY = 0.2

local enabled = false
local ready = false
local readyToken = 0
local lastStanding = {} -- [阵营 ID] = 上一次见到的声望值

local candidates = {} -- [阵营 ID] = { first = 起始值, last = 最新值, order = 收到顺序 }
local batchOrder = 0
local batchGeneration = 0
local flushScheduled = false

local function Call(func, ...)
    if type(func) ~= "function" then return nil end
    local ok, result = pcall(func, ...)
    if not ok then return nil end
    return result
end

-- 阵营数据可能被标记成机密表，字段读取统一走一次 pcall
local function ReadField(data, key)
    if type(data) ~= "table" then return nil end
    local ok, value = pcall(function() return data[key] end)
    if not ok then return nil end
    return value
end

local function GetWatchedFactionData()
    if type(C_Reputation) ~= "table" then return nil end
    return Call(C_Reputation.GetWatchedFactionData)
end

-- 记录每个阵营当前的声望值，作为判断「增加还是减少」的基准。
-- 折叠起来的阵营可能不在列表里，漏掉的阵营第一次变化会被当成增加处理。
local function SeedStandings()
    if type(C_Reputation) ~= "table" then return end
    local count = PlainNumber(Call(C_Reputation.GetNumFactions))
    if not count then return end
    for index = 1, count do
        local data = Call(C_Reputation.GetFactionDataByIndex, index)
        local factionID = PlainNumber(ReadField(data, "factionID"))
        local standing = PlainNumber(ReadField(data, "currentStanding"))
        if factionID and standing then
            lastStanding[factionID] = standing
        end
    end
end

local function IsGuildFaction(factionID)
    if type(C_Reputation) ~= "table" then return false end

    if type(C_Reputation.GetGuildFactionData) == "function" then
        local ok, guildData = pcall(C_Reputation.GetGuildFactionData)
        if ok then
            -- 读到数据就按 ID 判断；返回 nil 表示当前角色没有公会
            return type(guildData) == "table"
                and PlainNumber(ReadField(guildData, "factionID")) == factionID
        end
    end

    -- 旧接口兜底：公会声望条目在阵营列表里的名字就是本地化的「公会」
    local data = Call(C_Reputation.GetFactionDataByID, factionID)
    local name = NS.Utils.PlainString(ReadField(data, "name"))
    return name ~= nil and GUILD ~= nil and name == GUILD
end

-- 客户端自己的声望界面在设置追踪后会手动刷新状态条，
-- 这里也照做，避免要靠下一次 UPDATE_FACTION 才显示新阵营。
local function RefreshStatusBars()
    local manager = _G.StatusTrackingBarManager
    if manager and type(manager.UpdateBarsShown) == "function" then
        pcall(manager.UpdateBarsShown, manager)
    end
end

local function SetWatchedFaction(factionID)
    if type(C_Reputation) ~= "table" then return false end

    -- 12.0 的按 ID 接口：不用先找到阵营在列表里的位置
    if type(C_Reputation.SetWatchedFactionByID) == "function" then
        if pcall(C_Reputation.SetWatchedFactionByID, factionID) then
            RefreshStatusBars()
            return true
        end
    end

    -- 旧接口兜底：找到索引再设置
    local count = PlainNumber(Call(C_Reputation.GetNumFactions))
    if not count then return false end
    for index = 1, count do
        local data = Call(C_Reputation.GetFactionDataByIndex, index)
        if PlainNumber(ReadField(data, "factionID")) == factionID then
            local ok = pcall(C_Reputation.SetWatchedFactionByIndex, index)
            if ok then RefreshStatusBars() end
            return ok
        end
    end
    return false
end

-- 客户端最多同时显示两条状态条。声望条没显示、另外两条又都占着时，
-- 再设置追踪阵营会把优先级较低的条（例如经验条）顶掉，所以先不切。
-- 当前客户端用 shownBarIndices 记录正在显示的状态条。
local function ShownStatusBarCount()
    local manager = _G.StatusTrackingBarManager
    if not manager then return nil end

    local shown = manager.shownBarIndices
    if type(shown) == "table" then
        return #shown
    end

    -- 兜底：数一数容器里各自正在显示的条
    local containers = manager.barContainers
    if type(containers) ~= "table" then return nil end

    local count = 0
    for _, container in ipairs(containers) do
        if type(container.GetShownBar) == "function" then
            local ok, bar = pcall(container.GetShownBar, container)
            if ok and bar then
                count = count + 1
            end
        end
    end
    return count
end

local function ResetBatch()
    batchGeneration = batchGeneration + 1
    candidates = {}
    flushScheduled = false
end

-- 涨幅最大的阵营；都算不出增量时退回最后收到事件的那个
local function BestCandidate(batch)
    local bestID, bestDelta, bestOrder
    local lastID, lastOrder

    for factionID, info in pairs(batch) do
        if not lastOrder or info.order > lastOrder then
            lastID, lastOrder = factionID, info.order
        end

        if info.first and info.last then
            local delta = info.last - info.first
            if not bestDelta or delta > bestDelta
                or (delta == bestDelta and info.order > bestOrder) then
                bestID, bestDelta, bestOrder = factionID, delta, info.order
            end
        end
    end

    return bestID or lastID
end

local function FlushCandidates()
    flushScheduled = false
    if not enabled then
        ResetBatch()
        return
    end

    local batch = candidates
    candidates = {}
    if next(batch) == nil then return end

    local watched = GetWatchedFactionData()
    local watchedID = PlainNumber(ReadField(watched, "factionID"))

    -- 正在追踪的阵营本批也涨了声望：保持不动
    if watchedID and batch[watchedID] then return end

    local factionID = BestCandidate(batch)
    if not factionID then return end

    if watched == nil and (ShownStatusBarCount() or 0) >= 2 then
        return
    end

    SetWatchedFaction(factionID)
end

local function QueueCandidate(factionID, previous, standing)
    local info = candidates[factionID]
    if info then
        if standing then
            info.last = standing
        end
    else
        batchOrder = batchOrder + 1
        candidates[factionID] = {
            first = previous,
            last = standing,
            order = batchOrder,
        }
    end

    if not flushScheduled then
        flushScheduled = true
        local generation = batchGeneration
        C_Timer.After(BATCH_DELAY, function()
            if generation == batchGeneration then
                FlushCandidates()
            end
        end)
    end
end

local function OnFactionStandingChanged(factionID, updatedStanding)
    factionID = PlainNumber(factionID)
    if not factionID then return end
    if type(C_Reputation) ~= "table" then return end

    -- 先更新缓存，再判断方向；读不到数值时按增加处理，宁可多切也不漏切
    local standing = PlainNumber(updatedStanding)
    local previous
    if standing then
        previous = lastStanding[factionID]
        lastStanding[factionID] = standing
        if previous and standing <= previous then
            return -- 声望下降或没有变化，不切换
        end
    end

    -- 公会声望不参与自动切换
    if IsGuildFaction(factionID) then return end

    QueueCandidate(factionID, previous, standing)
end

local frame = CreateFrame("Frame")
frame:SetScript("OnEvent", function(_, event, ...)
    if event == "PLAYER_ENTERING_WORLD" then
        ResetBatch()
        local token = readyToken + 1
        readyToken = token
        ready = false
        C_Timer.After(WORLD_READY_DELAY, function()
            if token == readyToken then
                SeedStandings()
                ready = true
            end
        end)
    elseif event == "FACTION_STANDING_CHANGED" then
        if enabled and ready then
            OnFactionStandingChanged(...)
        end
    end
end)
-- 这个事件始终监听：即使模块中途才打开，也能知道现在是不是已经在世界里
frame:RegisterEvent("PLAYER_ENTERING_WORLD")

local function Start()
    if enabled then return end
    enabled = true
    pcall(frame.RegisterEvent, frame, "FACTION_STANDING_CHANGED")
    -- 中途重新打开时，先把当前声望值刷新成基准
    if ready then SeedStandings() end
end

local function Stop()
    enabled = false
    ResetBatch()
    pcall(frame.UnregisterEvent, frame, "FACTION_STANDING_CHANGED")
end

NS.RegisterModule({
    key = "autoSwitchReputation",
    page = "B",
    section = "界面",
    label = "自动切换声望追踪",
    tip = "获得某个阵营的声望时，自动把顶部状态条的声望追踪切到该阵营。只在声望增加时切换。"
        .. "\n\n同时有多个阵营涨声望时，优先保持正在追踪的阵营；否则切到涨幅最大的阵营。"
        .. "\n公会声望不会切换；声望条没有显示、另外两条状态条都占满时，也不会强行切换（避免把经验条顶掉）。",
    default = DEFAULT,
    onToggle = function(value)
        if value then
            Start()
        else
            Stop()
        end
    end,
})
