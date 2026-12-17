-----------------------------------------------------------------------
-- LeatrixPlusExt 模块：自动出售不可用绑定装备
-- 在商人处自动卖掉已经灵魂绑定、本职业以后也无法装备的白/绿/蓝/紫装备。
-- 绑定装备不能交易，留着也用不上，卖掉腾出背包空间。
-- 「永远无法装备」沿用 ItemMarks 的职业基线判定：职业不符、护甲/武器类型
-- 学不了、圣物归属不符等；等级不够或以后能学会的（暂）不会卖。
--
-- 借鉴 Dejunk 的几点安全设计：
--   * 只点商人真的会收购的物品（售价 > 0），避免「商人不要」中断整轮；
--   * 跳过锁定中的格子（邮寄/交易/客户端未解锁）；
--   * 同一格同一件本轮只点一次，点不动就跳过，不再空转；
--   * 点击间隔按网络延迟放宽，给背包状态留出刷新时间；
--   * 出售结束后在聊天框给出件数和总价。
-----------------------------------------------------------------------

local addonName, NS = ...

local DB = NS.DB

local DEFAULT = false

-- 品质勾选：默认绿色开启，蓝色/紫色关闭；白色装备容易被误卖，不提供选项
local GREEN_KEY = "autoSellBoundGreen"
local BLUE_KEY = "autoSellBoundBlue"
local PURPLE_KEY = "autoSellBoundPurple"
-- 聊天框逐件明细
local DETAIL_KEY = "autoSellBoundDetail"

local ITEM_CLASS_ARMOR = (Enum and Enum.ItemClass and Enum.ItemClass.Armor) or 4
local ITEM_CLASS_WEAPON = (Enum and Enum.ItemClass and Enum.ItemClass.Weapon) or 2

-- 两次点击的最短间隔（秒）；实际会按网络延迟放宽
local SELL_INTERVAL = 0.2
-- 单次运行最多检查次数，防止意外循环
local MAX_TICKS = 100
-- 点击后等待背包确认出售的最长时间（秒）
local CONFIRM_TIMEOUT = 5

local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemInfoInstant = (C_Item and C_Item.GetItemInfoInstant)
    or GetItemInfoInstant
local GetContainerNumSlots = (C_Container and C_Container.GetContainerNumSlots)
    or GetContainerNumSlots
local GetContainerItemLink = (C_Container and C_Container.GetContainerItemLink)
    or GetContainerItemLink
local GetContainerItemID = (C_Container and C_Container.GetContainerItemID)
    or GetContainerItemID
local GetContainerItemInfo = C_Container
    and C_Container.GetContainerItemInfo
local GetContainerItemDurability = C_Container
    and C_Container.GetContainerItemDurability
local UseContainerItem = (C_Container and C_Container.UseContainerItem)
    or UseContainerItem
local GetCoinTextureString = (C_CurrencyInfo
    and C_CurrencyInfo.GetCoinTextureString) or GetCoinTextureString

local function IsEnabled()
    return DB.autoSellBound and true or false
end

local function GetQualityOption(key)
    local value = DB[key]
    if value == nil then
        return key == GREEN_KEY
    end
    return value and true or false
end

local function GetDetailOption()
    return DB[DETAIL_KEY] and true or false
end

local function GetOptionValue(key)
    if key == DETAIL_KEY then return GetDetailOption() end
    return GetQualityOption(key)
end

local function QualityWanted(rarity)
    if rarity == 2 then return GetQualityOption(GREEN_KEY) end
    if rarity == 3 then return GetQualityOption(BLUE_KEY) end
    if rarity == 4 then return GetQualityOption(PURPLE_KEY) end
    return false
end

local function FormatMoney(copper)
    copper = math.max(0, math.floor(tonumber(copper) or 0))
    if type(GetCoinTextureString) == "function" then
        local ok, text = pcall(GetCoinTextureString, copper)
        if ok and text then return text end
    end
    return ("%d金%d银%d铜"):format(
        math.floor(copper / 10000),
        math.floor((copper % 10000) / 100),
        copper % 100)
end

-- 已经灵魂绑定、且本职业以后也无法装备的装备，并且商人愿意收购
local function ShouldSell(bag, slot)
    local link = GetContainerItemLink(bag, slot)
    if not link then return false end

    -- 现代 C_Item.GetItemInfo 的第 11 个返回值是单个物品售价
    local _, _, rarity, _, _, _, _, _, _, _, sellPrice = GetItemInfo(link)
    if not QualityWanted(rarity) then return false end

    sellPrice = tonumber(sellPrice)
    if not sellPrice or sellPrice <= 0 then
        -- 商人不会买没有售价的物品；点了会触发「商人不要这个物品」，
        -- 进而中断整轮自动出售，所以直接跳过
        return false
    end

    local _, _, _, _, _, classId = GetItemInfoInstant(link)
    if classId ~= ITEM_CLASS_ARMOR and classId ~= ITEM_CLASS_WEAPON then
        return false
    end

    -- 只卖已绑定的（未绑定还能交易，不应该卖）
    if not (C_Item and type(C_Item.IsBound) == "function"
        and ItemLocation and ItemLocation.CreateFromBagAndSlot) then
        return false
    end
    -- CreateFromBagAndSlot 是带 self 的方法（Leatrix、Auctionator 都用冒号调用），
    -- 用点号调用会把背包号当成 self 传进去、格子号变成背包号、格子号成了 nil，
    -- 拿到的位置无效，绑定判断必然失败，所有物品都会被跳过。
    local okLoc, location = pcall(
        ItemLocation.CreateFromBagAndSlot, ItemLocation, bag, slot)
    if not okLoc or not location then return false end

    local ok, bound = pcall(C_Item.IsBound, location)
    if not ok or not bound then return false end

    -- 正在邮寄/交易、或客户端尚未解锁的格子，点了也不会成功。
    -- 个别客户端没有这个接口或调用会报错，读不到时不能当成「锁定」，
    -- 否则会安静地跳过所有物品；点不动的格子有 sellAttempted 兜底。
    if type(C_Item.IsLocked) == "function" then
        local okLock, locked = pcall(C_Item.IsLocked, location)
        if okLock and locked then return false end
    end

    -- 商人不会买耐久耗尽的装备，别反复尝试
    if type(GetContainerItemDurability) == "function" then
        local durability, maxDurability =
            GetContainerItemDurability(bag, slot)
        if maxDurability and maxDurability > 0 and durability == 0 then
            return false
        end
    end

    -- 借用 ItemMarks 的职业判定：permanent 才是永远用不了；
    -- temporary（等级不够、以后能学）不卖
    local kind = type(NS.ItemMarksUnusableKind) == "function"
        and NS.ItemMarksUnusableKind(link)
    return kind == "permanent"
end

-- ---------------------------------------------------------------------------
-- 运行状态
-- ---------------------------------------------------------------------------
local sellToken = 0
local sellTicks = 0

-- 本轮点过的格子：slot key -> 物品 ID（或链接），避免同一件反复点
local sellAttempted = {}
-- 已点击、等待背包确认出售的物品
local pendingSales = {}
local soldCount = 0
local soldCopper = 0
local unsoldCount = 0
local summaryPrinted = false

local function ResetRunState()
    sellAttempted = {}
    pendingSales = {}
    soldCount = 0
    soldCopper = 0
    unsoldCount = 0
    summaryPrinted = false
end

local function ReportSummary()
    if summaryPrinted then return end
    summaryPrinted = true

    if soldCount > 0 then
        local text = ("已自动出售 %d 件，共 %s")
            :format(soldCount, FormatMoney(soldCopper))
        if unsoldCount > 0 then
            text = text .. ("；另有 %d 件未能确认售出"):format(unsoldCount)
        end
        NS.Print(text)
    elseif unsoldCount > 0 then
        NS.Print(("%d 件装备未能确认售出，可能仍留在背包里。")
            :format(unsoldCount))
    end
end

local function CancelSelling()
    -- 还没确认的点击按未售出统计，摘要里如实体现
    if #pendingSales > 0 then
        unsoldCount = unsoldCount + #pendingSales
        pendingSales = {}
    end

    ReportSummary()
    sellToken = sellToken + 1
    sellTicks = 0
    ResetRunState()
end

local function GetSlotItemIdentity(bag, slot)
    if type(GetContainerItemID) == "function" then
        local itemId = GetContainerItemID(bag, slot)
        if itemId then return itemId end
    end
    return GetContainerItemLink(bag, slot)
end

-- 检查已点击的物品是否真的离开了背包
local function ConfirmPendingSales()
    if #pendingSales == 0 then return end
    local now = GetTime()

    for i = #pendingSales, 1, -1 do
        local sale = pendingSales[i]
        local current = GetSlotItemIdentity(sale.bag, sale.slot)

        if current ~= sale.itemId then
            -- 物品已离开原格，确认售出
            local total = (sale.price or 0) * (sale.quantity or 1)
            soldCount = soldCount + 1
            soldCopper = soldCopper + total
            if GetDetailOption() then
                NS.Print(("已出售 %s ×%d，%s"):format(
                    sale.link or "?", sale.quantity or 1,
                    FormatMoney(total)))
            end
            table.remove(pendingSales, i)
        elseif now - sale.time >= CONFIRM_TIMEOUT then
            unsoldCount = unsoldCount + 1
            if GetDetailOption() then
                NS.Print(("未能出售 %s，可能被锁定。"):format(
                    sale.link or "?"))
            end
            table.remove(pendingSales, i)
        end
    end
end

local function BeginSale(bag, slot, itemId)
    local link = GetContainerItemLink(bag, slot)
    if not link then return nil end

    local _, _, _, _, _, _, _, stackCount, _, _, sellPrice =
        GetItemInfo(link)
    local quantity = tonumber(stackCount) or 1

    if type(GetContainerItemInfo) == "function" then
        local info = GetContainerItemInfo(bag, slot)
        if info and info.stackCount then
            quantity = tonumber(info.stackCount) or quantity
        end
    end

    return {
        bag = bag,
        slot = slot,
        itemId = itemId,
        link = link,
        price = tonumber(sellPrice) or 0,
        quantity = quantity,
        time = GetTime(),
    }
end

-- ---------------------------------------------------------------------------
-- 售卖节拍：每次卖一件，卖完重新扫描，避免背包格变动导致漏卖
-- ---------------------------------------------------------------------------
local SellTick

local function GetSellInterval()
    if type(GetNetStats) == "function" then
        local ok, _, _, home, world = pcall(GetNetStats)
        if ok then
            local latency = math.max(
                tonumber(home) or 0, tonumber(world) or 0) * 0.001
            if latency > SELL_INTERVAL then return latency end
        end
    end
    return SELL_INTERVAL
end

local function ScheduleTick()
    local token = sellToken
    C_Timer.After(GetSellInterval(), function()
        if token == sellToken then SellTick() end
    end)
end

SellTick = function()
    sellTicks = sellTicks + 1

    if not IsEnabled() or not (MerchantFrame and MerchantFrame:IsShown()) then
        CancelSelling()
        return
    end

    ConfirmPendingSales()

    if sellTicks > MAX_TICKS then
        CancelSelling()
        return
    end

    for bag = 0, 5 do
        local slots = GetContainerNumSlots(bag)
        for slot = 1, slots or 0 do
            local key = bag * 1000 + slot
            local itemId = GetSlotItemIdentity(bag, slot)
            if itemId and sellAttempted[key] ~= itemId
                and ShouldSell(bag, slot) then
                sellAttempted[key] = itemId
                local sale = BeginSale(bag, slot, itemId)
                if sale then
                    pendingSales[#pendingSales + 1] = sale
                end
                UseContainerItem(bag, slot)
                ScheduleTick()
                return
            end
        end
    end

    -- 背包里没有可卖的了；等最后几件确认售出后再收尾
    if #pendingSales > 0 then
        ScheduleTick()
        return
    end

    CancelSelling()
end

local function StartSelling()
    CancelSelling()
    if not IsEnabled() then return end
    if not (MerchantFrame and MerchantFrame:IsShown()) then return end
    if type(IsShiftKeyDown) == "function" and IsShiftKeyDown() then return end
    if not (C_Timer and type(C_Timer.After) == "function") then return end
    ScheduleTick()
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("MERCHANT_SHOW")
frame:RegisterEvent("MERCHANT_CLOSED")
frame:RegisterEvent("UI_ERROR_MESSAGE")
frame:SetScript("OnEvent", function(_, event, _, arg2)
    if event == "MERCHANT_SHOW" then
        StartSelling()
    elseif event == "MERCHANT_CLOSED" then
        CancelSelling()
    elseif event == "UI_ERROR_MESSAGE" then
        -- 商人拒收或金币已满：停下，避免同一件物品反复重试
        if arg2 == ERR_VENDOR_DOESNT_BUY or arg2 == ERR_TOO_MUCH_GOLD then
            CancelSelling()
        end
    end
end)

-- ---------------------------------------------------------------------------
-- 二级设置页：品质勾选 + 出售明细
-- ---------------------------------------------------------------------------
local panelCheckboxes = {}

local function UpdatePanelCheckboxes()
    for key, checkbox in pairs(panelCheckboxes) do
        checkbox:SetChecked(GetOptionValue(key))
    end
end

local function BuildPanel(parent, configPanel)
    local AssignTooltip = NS.Utils.AssignTooltip

    local function AddOption(key, y, labelText, tip)
        local checkbox = CreateFrame("CheckButton", nil, parent,
            "ChatConfigCheckButtonTemplate")
        checkbox:SetPoint("TOPLEFT", 0, y)

        local label = checkbox:CreateFontString(nil, "ARTWORK",
            "GameFontHighlight")
        label:SetPoint("LEFT", 20, 0)
        label:SetJustifyH("LEFT")
        label:SetWordWrap(false)
        label:SetText(labelText)
        checkbox.f = label

        -- 和主面板一致：点文字也能切换
        local width = label:GetStringWidth()
        if not width or width <= 0 then width = 120 end
        checkbox:SetHitRectInsets(0, -width + 4, 0, 0)

        checkbox:SetChecked(GetOptionValue(key))
        AssignTooltip(checkbox, tip, configPanel)
        checkbox:SetScript("OnClick", function(self)
            DB[key] = self:GetChecked() and true or false
        end)

        panelCheckboxes[key] = checkbox
    end

    AddOption(GREEN_KEY, 0, "|cff1eff00绿色装备|r（品质 2）",
        "自动出售已经绑定、本职业无法装备的绿色装备。")
    AddOption(BLUE_KEY, -26, "|cff0070dd蓝色装备|r（品质 3）",
        "自动出售已经绑定、本职业无法装备的蓝色装备。")
    AddOption(PURPLE_KEY, -52, "|cffa335ee紫色装备|r（品质 4）",
        "自动出售已经绑定、本职业无法装备的紫色装备。")
    AddOption(DETAIL_KEY, -78, "在聊天框显示每件出售明细",
        "自动出售结束后，在聊天框列出每一件卖出的装备和价格。"
            .. "关闭时只在出售结束时显示件数和总价。")
end

local function ResetOptions()
    DB[GREEN_KEY] = true
    DB[BLUE_KEY] = false
    DB[PURPLE_KEY] = false
    DB[DETAIL_KEY] = false
    UpdatePanelCheckboxes()
end

NS.RegisterModule({
    key = "autoSellBound",
    section = "拾取与物品",
    label = "自动出售不可用绑定装备",
    tip = "在商人处自动卖掉已经灵魂绑定、本职业以后也无法装备的绿/蓝/紫装备。"
        .. "\n\n只卖「永远用不了」的装备：职业不符、护甲/武器类型学不了、圣物归属不符等。"
        .. "等级不够、武器技能还没学但以后能学的不会卖；未绑定装备可以交易，也不会卖。"
        .. "\n\n打开商人时按住 Shift 可以跳过本次自动出售。点右侧齿轮选择出售的品质（默认只选绿色），"
        .. "也可以打开每件出售的聊天框明细。",
    default = DEFAULT,
    panelTitle = "自动出售不可用绑定装备",
    panelDesc = "选择要自动出售的品质。只有已经绑定、本职业以后也无法装备的装备会被卖掉。",
    buildPanel = BuildPanel,
    onShow = UpdatePanelCheckboxes,
    reset = ResetOptions,
    onToggle = function(enabled)
        if not enabled then CancelSelling() end
    end,
})
