-- LeatrixPlusExt 模块：在背包栏的弹药包（箭袋 / 弹药包）上显示剩余弹药数量
local _, NS = ...

local DB = NS.DB
local Number = NS.Utils.PlainNumber
local Text = NS.Utils.PlainString

local DEFAULT = true
local TEXT_SIZE = 12
local REFRESH_DELAY = 0.2

-- 弹药和弹药袋的物品类型
local PROJECTILE_CLASS = (Enum and Enum.ItemClass and Enum.ItemClass.Projectile) or 6
local ARROW_SUBCLASS = (Enum and Enum.ItemProjectileSubclass
    and Enum.ItemProjectileSubclass.Arrow) or 2
local BULLET_SUBCLASS = (Enum and Enum.ItemProjectileSubclass
    and Enum.ItemProjectileSubclass.Bullet) or 3
local QUIVER_CLASS = (Enum and Enum.ItemClass and Enum.ItemClass.Quiver) or 11
local QUIVER_SUBCLASS = (Enum and Enum.ItemQuiverSubclass
    and Enum.ItemQuiverSubclass.Quiver) or 2
local AMMO_POUCH_SUBCLASS = (Enum and Enum.ItemQuiverSubclass
    and (Enum.ItemQuiverSubclass.Ammopouch
        or Enum.ItemQuiverSubclass.AmmoPouch)) or 3

-- 背包栏里的四个普通背包按钮，依次对应背包 ID 1..4
local BAG_BUTTONS = {
    { button = "CharacterBag0Slot", bag = 1 },
    { button = "CharacterBag1Slot", bag = 2 },
    { button = "CharacterBag2Slot", bag = 3 },
    { button = "CharacterBag3Slot", bag = 4 },
}

local enabled = false
local queued = false
local eventFrame = CreateFrame("Frame")
local overlays = setmetatable({}, { __mode = "k" })
local FONT_BASE = rawget(_G, "NumberFont_Outline_Med") or rawget(_G, "NumberFontNormal")

local function Call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c, d, e, f, g = pcall(fn, ...)
    if ok then return a, b, c, d, e, f, g end
end

local function Field(t, key)
    if type(t) ~= "table" then return nil end
    local ok, value = pcall(function() return t[key] end)
    if ok then return value end
    return nil
end

local function GetContainerNumSlots(bag)
    local api = rawget(_G, "C_Container")
    local getter = (api and api.GetContainerNumSlots) or rawget(_G, "GetContainerNumSlots")
    return Number(Call(getter, bag))
end

local function GetBagFamily(bag)
    local api = rawget(_G, "C_Container")
    local getter = (api and api.GetContainerNumFreeSlots) or rawget(_G, "GetContainerNumFreeSlots")
    if type(getter) ~= "function" then return nil end
    local ok, _, family = pcall(getter, bag)
    if not ok then return nil end
    return Number(family)
end

local function EquippedBagItemID(bag)
    local api = rawget(_G, "C_Container")
    local toInventory = (api and api.ContainerIDToInventoryID)
        or rawget(_G, "ContainerIDToInventoryID")
    if type(toInventory) ~= "function" then return nil end

    local ok, invSlot = pcall(toInventory, bag)
    invSlot = ok and Number(invSlot) or nil
    if not invSlot or invSlot <= 0 then return nil end

    local getItemID = rawget(_G, "GetInventoryItemID")
    if type(getItemID) == "function" then
        local okID, itemID = pcall(getItemID, "player", invSlot)
        itemID = okID and Number(itemID) or nil
        if itemID and itemID > 0 then return itemID end
    end

    local getLink = rawget(_G, "GetInventoryItemLink")
    if type(getLink) == "function" then
        local okLink, link = pcall(getLink, "player", invSlot)
        link = okLink and Text(link) or nil
        if link then
            local id = link:match("item:(%d+)")
            if id then return tonumber(id) end
        end
    end
end

local function ItemClassSubclass(itemID)
    itemID = Number(itemID)
    if not itemID then return nil end

    local api = rawget(_G, "C_Item")
    local getter = (api and api.GetItemInfoInstant) or rawget(_G, "GetItemInfoInstant")
    if type(getter) ~= "function" then return nil end

    local ok, _, _, _, _, _, classID, subclassID = pcall(getter, itemID)
    if not ok then return nil end
    classID, subclassID = Number(classID), Number(subclassID)
    if not classID then return nil end
    return classID, subclassID
end

-- 物品是箭还是子弹
local function AmmoKind(itemID)
    local classID, subclassID = ItemClassSubclass(itemID)
    if classID ~= PROJECTILE_CLASS then return nil end
    if subclassID == ARROW_SUBCLASS then return "arrow" end
    if subclassID == BULLET_SUBCLASS then return "bullet" end
end

-- 背包是箭袋还是弹药包；普通背包、专业包返回 nil
local function BagKind(bag)
    local family = GetBagFamily(bag)
    if family and family ~= 0 then
        if family % 2 == 1 then return "arrow" end
        if math.floor(family / 2) % 2 == 1 then return "bullet" end
        return nil
    end

    -- 背包类型掩码读不到（或为 0）时，按背包物品自身的类型判断
    local itemID = EquippedBagItemID(bag)
    if not itemID then return nil end
    local classID, subclassID = ItemClassSubclass(itemID)
    if classID == QUIVER_CLASS then
        if subclassID == QUIVER_SUBCLASS then return "arrow" end
        if subclassID == AMMO_POUCH_SUBCLASS then return "bullet" end
    end
end

local function ItemIDFromLink(link)
    link = Text(link)
    if not link then return nil end
    local ok, id = pcall(string.match, link, "item:(%d+)")
    if ok and id then return tonumber(id) end
end

-- 返回某个背包格里的物品 ID 和堆叠数量
local function SlotItem(bag, slot)
    local api = rawget(_G, "C_Container")
    if api and type(api.GetContainerItemInfo) == "function" then
        local ok, info = pcall(api.GetContainerItemInfo, bag, slot)
        if ok and type(info) == "table" then
            local itemID = Number(Field(info, "itemID"))
            if itemID and itemID > 0 then
                local count = Number(Field(info, "stackCount"))
                    or Number(Field(info, "quantity"))
                    or Number(Field(info, "count"))
                    or 1
                return itemID, count
            end
        end
    end

    local getter = rawget(_G, "GetContainerItemInfo")
    if type(getter) ~= "function" then return nil end
    local ok, _, count, _, _, _, _, link = pcall(getter, bag, slot)
    if not ok or not link then return nil end
    local itemID = ItemIDFromLink(link)
    if not itemID then return nil end
    return itemID, Number(count) or 1
end

-- 弹药槽里的已装填数量；它引用的是背包里同一堆弹药的计数，所以只取较大值，不重复相加
local function EquippedAmmo()
    local invSlot = 0
    local getSlot = rawget(_G, "GetInventorySlotInfo")
    if type(getSlot) == "function" then
        local ok, id = pcall(getSlot, "AmmoSlot")
        id = ok and Number(id) or nil
        if id then invSlot = id end
    end

    local getItemID = rawget(_G, "GetInventoryItemID")
    if type(getItemID) ~= "function" then return nil end
    local ok, itemID = pcall(getItemID, "player", invSlot)
    if not ok then return nil end

    local kind = AmmoKind(Number(itemID))
    if not kind then return nil end

    local count = 0
    local getCount = rawget(_G, "GetInventoryItemCount")
    if type(getCount) == "function" then
        local okCount, value = pcall(getCount, "player", invSlot)
        if okCount then count = Number(value) or 0 end
    end
    return kind, count
end

-- 统计随身背包里所有箭矢和子弹的数量（0 是主背包）
local function CountAmmo()
    local counts = { arrow = 0, bullet = 0 }
    local bagSlots = Number(rawget(_G, "NUM_BAG_SLOTS")) or 4

    for bag = 0, bagSlots do
        local slots = GetContainerNumSlots(bag)
        if slots and slots > 0 then
            for slot = 1, slots do
                local itemID, count = SlotItem(bag, slot)
                if itemID then
                    local kind = AmmoKind(itemID)
                    if kind then
                        counts[kind] = counts[kind] + (count or 1)
                    end
                end
            end
        end
    end

    local equippedKind, equippedCount = EquippedAmmo()
    if equippedKind then
        counts[equippedKind] = math.max(counts[equippedKind], equippedCount or 0)
    end

    return counts
end

-- ---------------------------------------------------------------------------
-- 数字显示
-- ---------------------------------------------------------------------------
local function FontPath()
    if FONT_BASE and type(FONT_BASE.GetFont) == "function" then
        local ok, path = pcall(FONT_BASE.GetFont, FONT_BASE)
        path = ok and Text(path) or nil
        if path then return path end
    end
    return "Fonts\\ARKai_T.ttf"
end

local function CreateOverlay(button)
    local overlay = overlays[button]
    if overlay then return overlay end

    overlay = CreateFrame("Frame", nil, button)
    overlay:SetAllPoints(button)
    overlay:EnableMouse(false)

    local frameLevel = Number(Call(button.GetFrameLevel, button))
    if frameLevel then
        pcall(overlay.SetFrameLevel, overlay, frameLevel + 4)
    end

    local text = overlay:CreateFontString(nil, "ARTWORK")
    pcall(text.SetDrawLayer, text, "ARTWORK", 1)
    text:SetPoint("BOTTOMRIGHT", -2, 2)
    text:SetJustifyH("RIGHT")
    text:SetJustifyV("BOTTOM")
    pcall(text.SetFont, text, FontPath(), TEXT_SIZE, "OUTLINE")
    text:SetShadowOffset(1, -1)
    text:SetShadowColor(0, 0, 0, 0.8)
    text:SetTextColor(1, 1, 1)
    text:Hide()

    overlay.text = text
    overlays[button] = overlay
    return overlay
end

local function ShowCount(button, count)
    if type(button) ~= "table" then return end
    local overlay = CreateOverlay(button)
    if overlay.count ~= count then
        overlay.count = count
        overlay.text:SetText(tostring(count))
    end
    if not overlay.text:IsShown() then
        overlay.text:Show()
    end
end

local function HideCount(button)
    local overlay = overlays[button]
    if not overlay then return end
    overlay.count = nil
    if overlay.text:IsShown() then
        overlay.text:Hide()
    end
end

local function HideAll()
    for button in pairs(overlays) do
        HideCount(button)
    end
end

-- ---------------------------------------------------------------------------
-- 刷新
-- ---------------------------------------------------------------------------
local function RefreshAll()
    if not enabled then return end

    local counts = CountAmmo()
    local bagSlots = Number(rawget(_G, "NUM_BAG_SLOTS")) or 4

    for _, entry in ipairs(BAG_BUTTONS) do
        local button = rawget(_G, entry.button)
        if type(button) == "table" then
            local kind = entry.bag <= bagSlots and BagKind(entry.bag) or nil
            if kind then
                ShowCount(button, counts[kind] or 0)
            else
                HideCount(button)
            end
        end
    end
end

local function QueueRefresh(delay)
    if queued then return end
    queued = true
    C_Timer.After(delay or REFRESH_DELAY, function()
        queued = false
        RefreshAll()
    end)
end

for _, eventName in ipairs({
    "PLAYER_LOGIN",
    "PLAYER_ENTERING_WORLD",
    "BAG_UPDATE_DELAYED",
    "PLAYER_EQUIPMENT_CHANGED",
    "UNIT_INVENTORY_CHANGED",
    "GET_ITEM_INFO_RECEIVED",
}) do
    pcall(eventFrame.RegisterEvent, eventFrame, eventName)
end

eventFrame:SetScript("OnEvent", function(_, event, arg1)
    if not enabled then return end

    if event == "UNIT_INVENTORY_CHANGED" and arg1 ~= "player" then
        return
    end

    if event == "PLAYER_LOGIN" or event == "PLAYER_ENTERING_WORLD" then
        QueueRefresh(0.3)
    else
        QueueRefresh(REFRESH_DELAY)
    end
end)

local function Apply(state)
    enabled = state and true or false
    if enabled then
        RefreshAll()
        QueueRefresh(0.5)
    else
        HideAll()
    end
end

NS.RegisterModule({
    key = "ammoBagCount",
    section = "拾取与物品",
    label = "弹药包显示剩余弹药",
    tip = "在背包栏的箭袋 / 弹药包图标右下角显示剩余弹药数量。"
        .. "\n\n箭袋显示随身携带的箭矢总数，弹药包显示子弹总数（包括其他背包里的同类弹药）。"
        .. "\n\n没有装备弹药袋时不显示。",
    default = DEFAULT,
    onToggle = function(state)
        Apply(state)
    end,
})
