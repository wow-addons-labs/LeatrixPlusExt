-- LeatrixPlusExt 模块：标记已学会/不可用物品
-- 在商人、拍卖行和公会银行中给已学会/已收集的物品加角标/文字前缀
local addonName, NS = ...

local DB = NS.DB

local DEFAULT = true
local DEFAULT_R, DEFAULT_G, DEFAULT_B = 0, 1, 0 -- 绿色：现在就能学/能用
local KNOWN_R, KNOWN_G, KNOWN_B = 0.6, 0.6, 0.6 -- 灰色：已学会，不用再买
local TEMPORARY_R, TEMPORARY_G, TEMPORARY_B = 1, 0.9, 0 -- 黄色：等级或技能暂时不够
local PERMANENT_R, PERMANENT_G, PERMANENT_B = 1, 0.2, 0.2 -- 红色：本职业以后也不能用

local ItemClass = Enum and Enum.ItemClass
local ItemMisc = Enum and Enum.ItemMiscellaneousSubclass

-- 从全局字符串构造“宠物已收集”匹配式
local S_PET_KNOWN = ITEM_PET_KNOWN and ITEM_PET_KNOWN:match("[^%(]+")

-- 已知物品缓存（只缓存 true，避免反复扫描 tooltip）
local knownTable = {}

-- 扫描用 tooltip（与商人/拍卖行无关，只用来读取物品说明）
local scannerTip

-- ---------------------------------------------------------------------------
-- 设置读取
-- ---------------------------------------------------------------------------
local function IsEnabled()
    local value = DB.itemMarks
    if value == nil then return DEFAULT end
    return value and true or false
end

local function SafeCall(fn, ...)
    if type(fn) ~= "function" then return false end
    return (pcall(fn, ...))
end

-- 这个客户端会把部分数值标记为机密，读出来也不能比较或运算
local function Legible(value)
    if value == nil then return nil end
    if type(issecretvalue) == "function" then
        local ok, secret = pcall(issecretvalue, value)
        if not ok or secret then return nil end
    end
    return value
end

-- 物品说明里需求未满足的提示会显示为红色（等级、职业、声望等）
local function IsRedLine(line)
    if not line or type(line.GetTextColor) ~= "function" then return false end
    local ok, r, g, b = pcall(line.GetTextColor, line)
    if not ok then return false end
    r, g, b = Legible(r), Legible(g), Legible(b)
    if type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" then
        return false
    end
    return r > 0.9 and g < 0.2 and b < 0.2
end

-- ---------------------------------------------------------------------------
-- 物品数据
-- ---------------------------------------------------------------------------
-- 这些容器里的配方无法从物品本身判断是否已学会，只能逐个检查内容物
local containerItems = {
    [21740] = { 21724, 21725, 21726 }, -- Small Rocket Recipes
    [21741] = { 21730, 21731, 21732 }, -- Cluster Rocket Recipes
    [21742] = { 21727, 21728, 21729 }, -- Large Rocket Recipes
    [21743] = { 21733, 21734, 21735 }, -- Large Cluster Rocket Recipes
}

-- 术士宠物技能书：物品 ID -> 法术 ID
local spellbookItems = {
    [16302] = 7799, [16316] = 7800, [16317] = 7801, [16318] = 7802,
    [16319] = 11762, [16320] = 1176,
    [16321] = 6307, [16322] = 7804, [16323] = 7805, [16324] = 11766,
    [16325] = 1176,
    [16326] = 2947, [16327] = 8316, [16328] = 8317, [16329] = 11700,
    [16330] = 11701,
    [16331] = 4511,
    [16346] = 7809, [16347] = 7810, [16348] = 7811, [16349] = 11774,
    [16350] = 11775,
    [16351] = 7812, [16352] = 19438, [16353] = 19440, [16354] = 19441,
    [16355] = 19442, [16356] = 1944,
    [16357] = 17767, [16358] = 17850, [16359] = 17851, [16360] = 17852,
    [16361] = 17853, [16362] = 17854,
    [16363] = 17735, [16364] = 17750, [16365] = 17751, [16366] = 17752,
    [16368] = 7815, [16371] = 7816, [16372] = 11778, [16373] = 11779,
    [16374] = 11780,
    [16375] = 6360, [16376] = 7813, [16377] = 11784, [16378] = 11785,
    [16379] = 6358, [16380] = 7870,
    [16381] = 19731, [16382] = 19734, [16383] = 19736,
    [16384] = 19478, [16385] = 19655, [16386] = 19656, [16387] = 19660,
    [16388] = 19244, [16389] = 19647,
    [16390] = 19480,
}

-- ---------------------------------------------------------------------------
-- 本职业能否装备：用于区分「以后也不能用」和「暂时不能用」
-- ---------------------------------------------------------------------------
local CONSUMABLE_CLASS = (ItemClass and ItemClass.Consumable) or 0
local RECIPE_CLASS = (ItemClass and ItemClass.Recipe) or 9
local ARMOR_CLASS = (ItemClass and ItemClass.Armor) or 4
local WEAPON_CLASS = (ItemClass and ItemClass.Weapon) or 2
local CONTAINER_CLASS = (ItemClass and ItemClass.Container) or 1
local QUIVER_CLASS = (ItemClass and ItemClass.Quiver) or 11
local PROJECTILE_CLASS = (ItemClass and ItemClass.Projectile) or 6
local QUEST_CLASS = (ItemClass and ItemClass.Quest) or 12

local ArmorSubclass = Enum and Enum.ItemArmorSubclass
local WeaponSubclass = Enum and Enum.ItemWeaponSubclass
local ContainerSubclass = Enum and Enum.ItemContainerSubclass
local QuiverSubclass = Enum and Enum.ItemQuiverSubclass
local ProjectileSubclass = Enum and Enum.ItemProjectileSubclass

-- 本服枚举里灵魂袋叫 Soul（不是 SoulBag），物品数据是 1/1
local SOUL_BAG_SUBCLASS = (ContainerSubclass
    and (ContainerSubclass.Soul or ContainerSubclass.SoulBag)) or 1

-- 灵魂袋只有术士能装东西；草药袋、附魔袋等材料包不在此表里，不会做标记
local CLASS_LOCKED_CONTAINER = {
    [CONTAINER_CLASS] = {
        [SOUL_BAG_SUBCLASS] = "WARLOCK",
    },
}

-- 箭袋/弹药/弹药包都依赖对应远程武器技能：箭（含箭袋）要弓或弩，子弹（含弹药包）要枪械。
-- 不按职业写死，战士/盗贼只要学过远程武器也能用。
-- 本服物品数据：箭袋 11/2，弹药包 11/3；弹药 6/2 箭、6/3 子弹。
local QUIVER_SUBCLASS = (QuiverSubclass and QuiverSubclass.Quiver) or 2
local AMMO_POUCH_SUBCLASS = (QuiverSubclass
    and (QuiverSubclass.Ammopouch or QuiverSubclass.AmmoPouch)) or 3
local ARROW_SUBCLASS = (ProjectileSubclass and ProjectileSubclass.Arrow) or 2
local BULLET_SUBCLASS = (ProjectileSubclass and ProjectileSubclass.Bullet) or 3
local REQUIRED_WEAPONS = {
    [QUIVER_CLASS] = {
        [QUIVER_SUBCLASS] = {
            (WeaponSubclass and WeaponSubclass.Bows) or 2,
            (WeaponSubclass and WeaponSubclass.Crossbow) or 18,
        },
        [AMMO_POUCH_SUBCLASS] = {
            (WeaponSubclass and WeaponSubclass.Guns) or 3,
        },
    },
    [PROJECTILE_CLASS] = {
        [ARROW_SUBCLASS] = {
            (WeaponSubclass and WeaponSubclass.Bows) or 2,
            (WeaponSubclass and WeaponSubclass.Crossbow) or 18,
        },
        [BULLET_SUBCLASS] = {
            (WeaponSubclass and WeaponSubclass.Guns) or 3,
        },
    },
}

local function SubclassSet(enumTable, names)
    if not enumTable then return nil end
    local set = {}
    for i = 1, #names do
        local id = enumTable[names[i]]
        if type(id) == "number" then set[id] = true end
    end
    return set
end

-- 1 布甲、2 皮甲、3 锁甲、4 板甲、6 盾牌；其他子类（杂项、战袍等）不限制
local ARMOR_PROFICIENCY = {
    WARRIOR = SubclassSet(ArmorSubclass, { "Cloth", "Leather", "Mail", "Plate", "Shield" }),
    PALADIN = SubclassSet(ArmorSubclass, { "Cloth", "Leather", "Mail", "Plate", "Shield" }),
    HUNTER  = SubclassSet(ArmorSubclass, { "Cloth", "Leather", "Mail" }),
    ROGUE   = SubclassSet(ArmorSubclass, { "Cloth", "Leather" }),
    PRIEST  = SubclassSet(ArmorSubclass, { "Cloth" }),
    SHAMAN  = SubclassSet(ArmorSubclass, { "Cloth", "Leather", "Mail", "Shield" }),
    MAGE    = SubclassSet(ArmorSubclass, { "Cloth" }),
    WARLOCK = SubclassSet(ArmorSubclass, { "Cloth" }),
    DRUID   = SubclassSet(ArmorSubclass, { "Cloth", "Leather" }),
}

local WEAPON_PROFICIENCY = {
    WARRIOR = SubclassSet(WeaponSubclass, {
        "Axe1H", "Axe2H", "Mace1H", "Mace2H", "Sword1H", "Sword2H",
        "Polearm", "Staff", "Unarmed", "Dagger", "Thrown",
        "Bows", "Crossbow", "Guns", "Fishingpole", "Generic",
    }),
    PALADIN = SubclassSet(WeaponSubclass, {
        "Axe1H", "Axe2H", "Mace1H", "Mace2H", "Sword1H", "Sword2H",
        "Polearm", "Fishingpole", "Generic",
    }),
    HUNTER = SubclassSet(WeaponSubclass, {
        "Axe1H", "Axe2H", "Sword1H", "Sword2H", "Dagger", "Polearm",
        "Staff", "Unarmed", "Bows", "Crossbow", "Guns", "Thrown",
        "Fishingpole", "Generic",
    }),
    ROGUE = SubclassSet(WeaponSubclass, {
        -- 无限服按巫妖王之怒规则：盗贼可以用单手斧
        "Axe1H", "Sword1H", "Mace1H", "Dagger", "Unarmed", "Thrown",
        "Bows", "Crossbow", "Guns", "Fishingpole", "Generic",
    }),
    PRIEST = SubclassSet(WeaponSubclass, {
        "Mace1H", "Dagger", "Staff", "Wand", "Fishingpole", "Generic",
    }),
    SHAMAN = SubclassSet(WeaponSubclass, {
        "Axe1H", "Axe2H", "Mace1H", "Mace2H", "Dagger", "Staff",
        "Unarmed", "Fishingpole", "Generic",
    }),
    MAGE = SubclassSet(WeaponSubclass, {
        "Sword1H", "Dagger", "Staff", "Wand", "Fishingpole", "Generic",
    }),
    WARLOCK = SubclassSet(WeaponSubclass, {
        "Sword1H", "Dagger", "Staff", "Wand", "Fishingpole", "Generic",
    }),
    DRUID = SubclassSet(WeaponSubclass, {
        -- 无限服按巫妖王之怒规则：德鲁伊可以用长柄武器
        "Mace1H", "Mace2H", "Dagger", "Staff", "Polearm", "Unarmed",
        "Fishingpole", "Generic",
    }),
}

-- 只对已知的护甲子类下判断，避免把没见过的新类型误标成不能用
-- WotLK 没有 Buckler 物品，不把它算进限制类型
local RestrictedArmor = SubclassSet(ArmorSubclass, {
    "Cloth", "Leather", "Mail", "Plate", "Shield",
}) or {}

-- 圣物有固定职业归属：圣契/神像/图腾/魔印
local RELIC_OWNER = {}
local RELIC_CLASS = {
    Libram = "PALADIN",
    Idol = "DRUID",
    Totem = "SHAMAN",
    Sigil = "DEATHKNIGHT", -- 本服没有死骑，魔印对所有职业都是「禁」
}
for name, token in pairs(RELIC_CLASS) do
    local id = ArmorSubclass and ArmorSubclass[name]
    if type(id) == "number" then RELIC_OWNER[id] = token end
end
-- 枚举缺失时按物品子类数字兜底：7 圣契、8 神像、9 图腾、10 魔印
RELIC_OWNER[7] = RELIC_OWNER[7] or "PALADIN"
RELIC_OWNER[8] = RELIC_OWNER[8] or "DRUID"
RELIC_OWNER[9] = RELIC_OWNER[9] or "SHAMAN"
RELIC_OWNER[10] = RELIC_OWNER[10] or "DEATHKNIGHT"

local function SubclassSpellMap(enumTable, entries)
    local map = {}
    if not enumTable then return map end
    for name, spellID in pairs(entries) do
        local id = enumTable[name]
        if type(id) == "number" then map[id] = spellID end
    end
    return map
end

local function WeaponInfoMap(enumTable, entries)
    local map = {}
    if not enumTable then return map end
    for name, info in pairs(entries) do
        local id = enumTable[name]
        if type(id) == "number" then map[id] = info end
    end
    return map
end

-- 护甲熟练度 spell：布/皮/锁/板/盾
local ARMOR_PROFICIENCY_SPELL = SubclassSpellMap(ArmorSubclass, {
    Cloth = 9078,
    Leather = 9077,
    Mail = 8737,
    Plate = 750,
    Shield = 9116,
})

-- 武器子类 -> 命中技能线、教学 spell；拳套的命中技能线是徒手 162，
-- 但“是否学过拳套”要看 Fist Weapons 技能线 473，所以单独用 learn。
local WEAPON_INFO = WeaponInfoMap(WeaponSubclass, {
    Axe1H = { skill = 44, spell = 196 },
    Axe2H = { skill = 172, spell = 197 },
    Bows = { skill = 45, spell = 264 },
    Guns = { skill = 46, spell = 266 },
    Mace1H = { skill = 54, spell = 198 },
    Mace2H = { skill = 160, spell = 199 },
    Polearm = { skill = 229, spell = 200 },
    Sword1H = { skill = 43, spell = 201 },
    Sword2H = { skill = 55, spell = 202 },
    Staff = { skill = 136, spell = 227 },
    -- 本客户端 Enum.ItemWeaponSubclass.Unarmed 就是拳套（13）
    Unarmed = { skill = 162, spell = 15590, learn = 473 },
    Dagger = { skill = 173, spell = 1180 },
    Thrown = { skill = 176, spell = 2567 },
    Crossbow = { skill = 226, spell = 5011 },
    Wand = { skill = 228, spell = 5009 },
})

-- 拳套的物品子类固定是 13；本客户端枚举里叫 Unarmed。按数字再补一次，
-- 避免枚举缺失或改名时把拳套漏掉。
local FIST_SUBCLASS = 13
if not WEAPON_INFO[FIST_SUBCLASS] then
    WEAPON_INFO[FIST_SUBCLASS] = { skill = 162, spell = 15590, learn = 473 }
end
for _, token in ipairs({ "WARRIOR", "HUNTER", "ROGUE", "SHAMAN", "DRUID" }) do
    local set = WEAPON_PROFICIENCY[token]
    if set then set[FIST_SUBCLASS] = true end
end

local classToken

local function PlayerClassToken()
    if classToken then return classToken end
    if type(UnitClass) ~= "function" then return nil end
    local ok, _, token = pcall(UnitClass, "player")
    if ok and type(token) == "string" then classToken = token end
    return classToken
end

-- ---------------------------------------------------------------------------
-- 已知判断
-- ---------------------------------------------------------------------------
local function GetScanner()
    if scannerTip then return scannerTip end
    local ok, tip = pcall(CreateFrame, "GameTooltip",
        "LeatrixPlusExtAKScanningTooltip", nil, "GameTooltipTemplate")
    if ok and tip then
        tip:SetOwner(UIParent, "ANCHOR_NONE")
        scannerTip = tip
    end
    return scannerTip
end

local function ItemInfoInstant(itemLink)
    if C_Item and C_Item.GetItemInfoInstant then
        return C_Item.GetItemInfoInstant(itemLink)
    end
    if type(GetItemInfoInstant) == "function" then
        return GetItemInfoInstant(itemLink)
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 术士宠物技能书：客户端只能读到「当前召唤的恶魔」的技能书，
-- 所以每读到一次就把法术 ID 记进本角色的 SavedVariables，
-- 之后不管召唤的是哪只恶魔，都能判断这些魔典是否已学。
-- ---------------------------------------------------------------------------
local PET_SPELLS_DB_KEY = "itemMarksPetSpells"

-- 宠物动作 ID 可能把法术 ID 放在低 24 位（高位是动作槽标记）
local function PetSpellID(value)
    if type(value) ~= "number" then return nil end
    return value % 0x1000000
end

local function CachedPetSpells()
    local name = UnitName("player")
    if not name then return nil end
    local realm = type(GetRealmName) == "function" and GetRealmName() or nil
    local key = realm and (realm .. "-" .. name) or name

    local all = DB[PET_SPELLS_DB_KEY]
    if type(all) ~= "table" then
        all = {}
        DB[PET_SPELLS_DB_KEY] = all
    end
    local cache = all[key]
    if type(cache) ~= "table" then
        cache = {}
        all[key] = cache
    end
    return cache
end

-- 读取当前宠物的技能书并并入缓存；没有恶魔召唤时返回 nil
local function CapturePetSpells()
    local hasPetSpells = (C_SpellBook and C_SpellBook.HasPetSpells)
        or HasPetSpells
    local petBank = (Enum and Enum.SpellBookSpellBank
        and Enum.SpellBookSpellBank.Pet) or BOOKTYPE_PET
    if type(hasPetSpells) ~= "function" or not petBank then return nil end

    local okNum, numSpells, petToken = pcall(hasPetSpells)
    if not okNum or type(numSpells) ~= "number" or petToken ~= "DEMON" then
        return nil
    end

    local cache = CachedPetSpells()
    local live = {}
    for i = 1, numSpells do
        local spellID
        if C_SpellBook and C_SpellBook.GetSpellBookItemInfo then
            local okItem, info = pcall(
                C_SpellBook.GetSpellBookItemInfo, i, petBank)
            if okItem and type(info) == "table" then
                spellID = PetSpellID(info.spellID)
            end
        end
        if not spellID and type(GetSpellBookItemName) == "function" then
            local _, _, id = GetSpellBookItemName(i, petBank)
            spellID = PetSpellID(id)
        end
        if spellID then
            live[spellID] = true
            if cache then cache[spellID] = true end
        end
    end
    return live
end

local function CheckTooltipLine(text, i, itemLink)
    if not text then return false end

    if ITEM_SPELL_KNOWN and text:find(ITEM_SPELL_KNOWN, 1, true) then
        return true -- 物品已学会（魔典等提示行前面会带宠物名，所以用包含判断）
    end

    if S_PET_KNOWN and text:match(S_PET_KNOWN) then
        return true -- 宠物已收集
    end

    if TOY and text == TOY then
        local tipName = scannerTip and scannerTip:GetName()
        local nextLine = tipName and _G[tipName .. "TextLeft" .. (i + 2)]
        if nextLine and nextLine:GetText() == ITEM_SPELL_KNOWN then
            return true -- 玩具已学会
        end
    end

    if ITEM_COSMETIC and text == ITEM_COSMETIC
        and itemLink and C_TransmogCollection
        and C_TransmogCollection.PlayerHasTransmogByItemInfo then
        local known = C_TransmogCollection.PlayerHasTransmogByItemInfo(itemLink)
        if known then return true end
    end

    return false
end

-- 商人提示里的「<恶魔名> 已经学会」只出现在真实 GameTooltip 上
-- （别家插件加的），自己的扫描 tooltip 拿不到。页面刷新时借 GameTooltip
-- 补扫一次，用完马上隐藏；玩家正在用它时不动。
local function ScanGameTooltipKnown(itemLink, merchantIndex, itemId)
    if not (GameTooltip and type(GameTooltip.SetMerchantItem) == "function") then
        return false
    end
    if GameTooltip:IsShown() then return false end

    local slot = merchantIndex
    if MerchantFrame and MerchantFrame.page and MERCHANT_ITEMS_PER_PAGE then
        slot = merchantIndex - (MerchantFrame.page - 1) * MERCHANT_ITEMS_PER_PAGE
    end
    local button = _G["MerchantItem" .. tostring(slot) .. "ItemButton"]
    if not button then return false end

    pcall(GameTooltip.SetOwner, GameTooltip, button, "ANCHOR_RIGHT")
    local ok = pcall(GameTooltip.SetMerchantItem, GameTooltip, merchantIndex)
    local known = false
    if ok then
        local tipName = GameTooltip:GetName()
        for i = 2, GameTooltip:NumLines() or 0 do
            local line = tipName and _G[tipName .. "TextLeft" .. i]
            local text = line and line:GetText()
            if text and ITEM_SPELL_KNOWN
                and text:find(ITEM_SPELL_KNOWN, 1, true) then
                known = true
                break
            end
        end
    end
    GameTooltip:Hide()

    if known then
        local spellId = itemId and spellbookItems[itemId]
        local cache = CachedPetSpells()
        if cache and spellId then cache[spellId] = true end
    end
    return known
end

local function IsKnown(itemLink, merchantIndex)
    if not itemLink then return false end
    if knownTable[itemLink] then return true end

    local itemId, _, _, _, itemIcon, classId, subclassId = ItemInfoInstant(itemLink)
    itemId = itemId or tonumber(itemLink:match("item:(%d+)"))

    local function MarkKnown()
        knownTable[itemLink] = true
        return true
    end

    if itemId then
        -- 容器（火箭配方包）
        local contents = containerItems[itemId]
        if contents then
            local knownCount = 0
            for i = 1, #contents do
                if IsKnown(("item:%d"):format(contents[i])) then
                    knownCount = knownCount + 1
                end
            end
            if knownCount == #contents then return MarkKnown() end
            return false
        end

        -- 术士宠物技能书：当前恶魔的技能书 + 本角色记录过的恶魔技能
        local spellId = spellbookItems[itemId]
        if spellId then
            local live = CapturePetSpells()
            if live and live[spellId] then return MarkKnown() end
            local cache = CachedPetSpells()
            if cache and cache[spellId] then return MarkKnown() end
            -- 不直接返回，继续看工具提示是否写了「已学会」
        end
    end

    -- 笼装战斗宠物
    if itemLink:match("|H(.-):") == "battlepet" then
        local _, battlepetId = strsplit(":", itemLink)
        battlepetId = tonumber(battlepetId)
        if battlepetId and C_PetJournal and C_PetJournal.GetNumCollectedInfo then
            if (C_PetJournal.GetNumCollectedInfo(battlepetId) or 0) > 0 then
                return MarkKnown()
            end
        end
        return false
    end

    -- 小伙伴 / 坐骑（说明文字里不一定有"已学会"）
    if itemId and classId and ItemClass and ItemMisc then
        if classId == ItemClass.Miscellaneous and subclassId == ItemMisc.CompanionPet then
            local itemName = C_Item and C_Item.GetItemInfo and C_Item.GetItemInfo(itemId)
                or (type(GetItemInfo) == "function" and GetItemInfo(itemId))
            if itemName then
                if C_PetJournal and C_PetJournal.GetNumPets then
                    local _, numOwned = C_PetJournal.GetNumPets()
                    for i = 1, numOwned do
                        local _, _, owned, _, _, _, _, speciesName, icon =
                            C_PetJournal.GetPetInfoByIndex(i)
                        if owned and icon == itemIcon and speciesName
                            and itemName:find(speciesName, 1, true) then
                            return MarkKnown()
                        end
                    end
                elseif type(GetNumCompanions) == "function" then
                    local numCompanions = GetNumCompanions("CRITTER") or 0
                    for i = 1, numCompanions do
                        local _, creatureName, _, icon = GetCompanionInfo("CRITTER", i)
                        if icon == itemIcon and creatureName
                            and itemName:find(creatureName, 1, true) then
                            return MarkKnown()
                        end
                    end
                end
            end
            return false
        end

        if classId == ItemClass.Miscellaneous and subclassId == ItemMisc.Mount
            and C_MountJournal and C_MountJournal.GetNumMounts then
            local itemName = C_Item and C_Item.GetItemInfo and C_Item.GetItemInfo(itemId)
                or (type(GetItemInfo) == "function" and GetItemInfo(itemId))
            if itemName then
                local numMounts = C_MountJournal.GetNumMounts()
                for i = 1, numMounts do
                    local creatureName, _, icon, _, _, _, _, _, _, _, isCollected =
                        C_MountJournal.GetDisplayedMountInfo(i)
                    if isCollected and icon == itemIcon and creatureName
                        and itemName:find(creatureName, 1, true) then
                        return MarkKnown()
                    end
                end
            end
            return false
        end
    end

    -- 最后扫描物品说明。商人处用 SetMerchantItem：客户端只在商人提示里
    -- 写「<恶魔名> 已经学会」，SetHyperlink 扫不出来
    local tip = GetScanner()
    if not tip then return false end
    pcall(tip.ClearLines, tip)
    local ok
    if merchantIndex and type(tip.SetMerchantItem) == "function" then
        ok = pcall(tip.SetMerchantItem, tip, merchantIndex)
    end
    if not ok then
        ok = pcall(tip.SetHyperlink, tip, itemLink)
    end
    if not ok then return false end

    local numLines = tip:NumLines() or 0
    for i = 2, numLines do -- 第 1 行是物品名
        local line = _G["LeatrixPlusExtAKScanningTooltipTextLeft" .. i]
        local text = line and line:GetText()
        if CheckTooltipLine(text, i, itemLink) then
            return MarkKnown()
        end
    end

    -- 扫描 tooltip 看不到别家插件写在 GameTooltip 上的魔典「已经学会」
    if merchantIndex and itemId and spellbookItems[itemId]
        and ScanGameTooltipKnown(itemLink, merchantIndex, itemId) then
        return MarkKnown()
    end

    return false
end

-- 从游戏内置字符串构造需求提示的匹配式
local function RequirementPattern(format)
    if type(format) ~= "string" then return nil end
    local pattern = format:gsub("[%(%)%.%+%-%*%?%[%]%^%$]", "%%%0")
    pattern = pattern:gsub("%%d", "%%d+")
    pattern = pattern:gsub("%%s", ".+")
    return "^" .. pattern
end

local CLASS_ALLOWED_PATTERN = RequirementPattern(ITEM_CLASSES_ALLOWED)

-- 技能需求行（如「需要钓鱼 (150)」）的匹配式，捕获技能名和数值
local function FormatCapturePattern(format)
    if type(format) ~= "string" then return nil end
    local pattern = format:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    pattern = pattern:gsub("%%s", "(.+)")
    pattern = pattern:gsub("%%d", "(%%d+)")
    return pattern
end

local SKILL_REQUIREMENT_PATTERN = FormatCapturePattern(ITEM_MIN_SKILL)

local function LineText(line)
    if not line or type(line.GetText) ~= "function" then return nil end
    local ok, text = pcall(line.GetText, line)
    if not ok or type(text) ~= "string" then return nil end
    return Legible(text)
end

local function ItemSubclass(itemLink)
    if type(ItemInfoInstant) ~= "function" then return nil, nil end
    local ok, _, _, _, _, _, classId, subclassId = pcall(ItemInfoInstant, itemLink)
    if not ok then return nil, nil end
    return Legible(classId), Legible(subclassId)
end

-- 查一个 spell 是否已学；API 不可用时返回 nil，避免误判
local function SpellKnownBy(fn, spellID)
    if type(fn) ~= "function" or type(spellID) ~= "number" then return nil end
    local ok, known = pcall(fn, spellID)
    if ok and type(known) == "boolean" then return known end
    return nil
end

-- 武器技能线：Forever 用 C_SkillInfo 按技能线 ID 读，maxRank > 0 表示已学
local function SkillLineKnown(skillLineID)
    if type(skillLineID) ~= "number" then return nil end
    if not (C_SkillInfo and type(C_SkillInfo.GetSkillLineInfoByID) == "function") then
        return nil
    end
    local ok, info = pcall(C_SkillInfo.GetSkillLineInfoByID, skillLineID)
    if not ok or type(info) ~= "table" then return false end
    return type(info.maxRank) == "number" and info.maxRank > 0
end

-- 可能出现在物品要求里的技能线：专业、钓鱼/烹饪/急救、开锁、骑术、毒药
local ITEM_SKILL_LINE_IDS = {
    171, 164, 333, 202, 182, 773, 755, 165, 186, 393, 197, -- 专业
    356, 185, 129, 633, 762, 40,                          -- 钓鱼/烹饪/急救/开锁/骑术/毒药
}

-- 按技能线 ID 读名称和当前等级；没学过时 info 为 nil
local function SkillLineDisplayName(skillLineID)
    local name, rank
    if C_SkillInfo and type(C_SkillInfo.GetSkillLineInfoByID) == "function" then
        local ok, info = pcall(C_SkillInfo.GetSkillLineInfoByID, skillLineID)
        if ok and type(info) == "table" then
            name = info.name
            rank = Legible(info.rank)
        end
    end
    -- 没学过的技能读不到名称时，用静态数据库里的显示名
    if (type(name) ~= "string" or name == "")
        and C_TradeSkillUI
        and type(C_TradeSkillUI.GetTradeSkillDisplayName) == "function" then
        local ok, value = pcall(C_TradeSkillUI.GetTradeSkillDisplayName, skillLineID)
        if ok and type(value) == "string" and value ~= "" then name = value end
    end
    return name, rank
end

-- 工具提示里的技能名 -> 玩家当前等级；找不到该技能线说明没学过，按 0 算
local function PlayerSkillRank(skillName)
    if type(skillName) ~= "string" or skillName == "" then return nil end
    for _, skillLineID in ipairs(ITEM_SKILL_LINE_IDS) do
        local name, rank = SkillLineDisplayName(skillLineID)
        if name == skillName then
            if type(rank) == "number" then return rank end
            return 0
        end
    end
    return 0
end

local function SpellKnown(spellID)
    if type(spellID) ~= "number" then return nil end
    local known = SpellKnownBy(IsPlayerSpell, spellID)
    if known ~= nil then return known end
    known = SpellKnownBy(IsSpellKnown, spellID)
    if known ~= nil then return known end
    known = SpellKnownBy(C_SpellBook and C_SpellBook.IsSpellKnown, spellID)
    if known ~= nil then return known end
    return SpellKnownBy(HasSpell, spellID)
end

local function WeaponKnown(info)
    if not info then return nil end
    local known = SkillLineKnown(info.learn or info.skill)
    if known == true then return true end
    local bySpell = SpellKnown(info.spell)
    if bySpell ~= nil then return bySpell end
    return known
end

-- 两层判定：职业基线没有 -> permanent；基线有但没学 -> temporary
local function TypeVerdict(classId, subclassId)
    if type(classId) ~= "number" or type(subclassId) ~= "number" then return nil end
    local token = PlayerClassToken()
    if not token then return nil end

    -- 灵魂袋：职业不对就永远用不上
    local locked = CLASS_LOCKED_CONTAINER[classId]
    if locked then
        local owner = locked[subclassId]
        if owner then
            if owner == token then return nil end
            return "permanent"
        end
        return nil
    end

    -- 箭袋/弹药包/弹药：按对应武器技能，和武器本身同一套两层判定
    local requiredWeapons = REQUIRED_WEAPONS[classId]
        and REQUIRED_WEAPONS[classId][subclassId]
    if requiredWeapons then
        local allowed = WEAPON_PROFICIENCY[token]
        if not allowed then return nil end
        local inBaseline, learned = false, false
        for i = 1, #requiredWeapons do
            local weaponID = requiredWeapons[i]
            if type(weaponID) == "number" and allowed[weaponID] == true then
                inBaseline = true
                local info = WEAPON_INFO[weaponID]
                if info and WeaponKnown(info) == true then learned = true end
            end
        end
        if learned then return nil end
        if inBaseline then return "temporary" end
        return "permanent"
    end

    if classId == ARMOR_CLASS then
        local relicOwner = RELIC_OWNER[subclassId]
        if relicOwner then
            if relicOwner == token then return nil end
            return "permanent"
        end
        if not RestrictedArmor[subclassId] then return nil end
        local allowed = ARMOR_PROFICIENCY[token]
        if not allowed then return nil end
        if allowed[subclassId] ~= true then return "permanent" end
        local spellID = ARMOR_PROFICIENCY_SPELL[subclassId]
        if spellID and SpellKnown(spellID) == false then return "temporary" end
        return nil
    end

    if classId == WEAPON_CLASS then
        local info = WEAPON_INFO[subclassId]
        if not info then return nil end
        local allowed = WEAPON_PROFICIENCY[token]
        if not allowed then return nil end
        if allowed[subclassId] ~= true then return "permanent" end
        if WeaponKnown(info) == false then return "temporary" end
        return nil
    end

    return nil
end

-- 返回 "permanent"（以后也不能用）、"temporary"（暂时不能用）或 nil（可以使用）
local function GetUnusableKind(itemLink)
    if not itemLink then return nil end

    local classId, subclassId = ItemSubclass(itemLink)
    -- 装备按类型/技能判断；灵魂袋看职业，箭袋/弹药包/弹药看武器技能；
    -- 任务物品/消耗品/配方主要看工具提示里的限制和需求等级；其他容器不标
    local isGear = classId == ARMOR_CLASS or classId == WEAPON_CLASS
    local isAmmo = classId == PROJECTILE_CLASS
    local isQuest = classId == QUEST_CLASS
    local isConsumable = classId == CONSUMABLE_CLASS
    local isRecipe = classId == RECIPE_CLASS
    local isLockedContainer = CLASS_LOCKED_CONTAINER[classId]
        and CLASS_LOCKED_CONTAINER[classId][subclassId]
    local isWeaponDependent = REQUIRED_WEAPONS[classId]
        and REQUIRED_WEAPONS[classId][subclassId]
    if not isGear and not isAmmo and not isQuest and not isConsumable
        and not isRecipe and not isLockedContainer and not isWeaponDependent then
        return nil
    end
    local typeKind = TypeVerdict(classId, subclassId)
    if typeKind then
        return typeKind
    end
    if not isGear and not isAmmo and not isQuest and not isConsumable
        and not isRecipe then
        return nil -- 容器已判断完，不再看工具提示
    end

    local tip = GetScanner()
    local retrieving = _G.RETRIEVING_ITEM_INFO
    local skillKind
    if tip then
        pcall(tip.ClearLines, tip)
        local ok = pcall(tip.SetHyperlink, tip, itemLink)
        if ok then
            local numLines = tip:NumLines() or 0
            for i = 1, numLines do -- 第 1 行是物品名，不参与红色需求判断
                local line = _G["LeatrixPlusExtAKScanningTooltipTextLeft" .. i]
                local text = LineText(line)
                if text and retrieving and text:find(retrieving, 1, true) then
                    return nil -- 物品说明还在加载，先不下结论
                end
                -- 专业技能要求（工程、锻造、钓鱼等）：当前等级不够就标「暂」。
                -- 先记下不返回：毒药配方既有技能行又有职业行，职业限制优先
                if text and SKILL_REQUIREMENT_PATTERN then
                    local skillName, requiredSkill = text:match(SKILL_REQUIREMENT_PATTERN)
                    requiredSkill = tonumber(requiredSkill)
                    local rank = PlayerSkillRank(skillName)
                    if requiredSkill and rank and rank < requiredSkill then
                        skillKind = "temporary"
                    end
                end
                if i > 1 and IsRedLine(line)
                    and text and CLASS_ALLOWED_PATTERN
                    and text:find(CLASS_ALLOWED_PATTERN) then
                    return "permanent" -- 职业限制不会随等级改变
                end
            end
        end
    end

    if skillKind then
        return skillKind
    end

    -- 等级兜底：需求等级高于当前等级时，无论提示是否变色都算暂时不能用
    local requiredLevel
    if C_Item and type(C_Item.GetItemInfo) == "function" then
        -- 名称、链接、品质、物品等级、需求等级：第 5 个才是需求等级
        local ok, _, _, _, _, level = pcall(C_Item.GetItemInfo, itemLink)
        if ok then requiredLevel = level end
    elseif type(GetItemInfo) == "function" then
        local ok, _, _, _, _, level = pcall(GetItemInfo, itemLink)
        if ok then requiredLevel = level end
    end
    requiredLevel = Legible(requiredLevel)
    if type(requiredLevel) == "number" and requiredLevel > 0
        and type(UnitLevel) == "function" then
        local ok, playerLevel = pcall(UnitLevel, "player")
        playerLevel = ok and Legible(playerLevel) or nil
        if type(playerLevel) == "number" and playerLevel < requiredLevel then
            return "temporary"
        end
    end

    return nil
end

local function GetItemMark(itemLink, merchantIndex)
    if not itemLink then return nil end
    if IsKnown(itemLink, merchantIndex) then return "known" end
    return GetUnusableKind(itemLink)
end

-- 供自动出售模块复用：装备是否本职业以后也用不了（permanent）
NS.ItemMarksUnusableKind = GetUnusableKind

-- 角标和文字前缀用同一套颜色
local function ColorCode(r, g, b)
    return ("|cff%02x%02x%02x"):format(
        math.floor(r * 255 + 0.5),
        math.floor(g * 255 + 0.5),
        math.floor(b * 255 + 0.5))
end

local MARK_STYLE = {
    learnable = {
        text = "可", r = DEFAULT_R, g = DEFAULT_G, b = DEFAULT_B,
    },
    known = {
        text = "已", r = KNOWN_R, g = KNOWN_G, b = KNOWN_B,
    },
    temporary = {
        text = "暂", r = TEMPORARY_R, g = TEMPORARY_G, b = TEMPORARY_B,
    },
    permanent = {
        text = "禁", r = PERMANENT_R, g = PERMANENT_G, b = PERMANENT_B,
    },
}
for _, style in pairs(MARK_STYLE) do
    style.prefix = ColorCode(style.r, style.g, style.b)
        .. "[" .. style.text .. "]|r "
end

local function StripPrefix(text)
    if type(text) ~= "string" then return text end
    for _, style in pairs(MARK_STYLE) do
        local prefix = style.prefix
        if text:sub(1, #prefix) == prefix then
            return text:sub(#prefix + 1)
        end
    end
    return text
end

-- 有物品名称的界面：在名称前加同色前缀
local function SetTitlePrefix(fontString, mark)
    if not fontString or type(fontString.GetText) ~= "function" then return end
    local ok, text = pcall(fontString.GetText, fontString)
    if not ok then return end
    text = Legible(text)
    if type(text) ~= "string" then return end
    text = StripPrefix(text)
    local style = mark and MARK_STYLE[mark]
    pcall(fontString.SetText, fontString,
        style and (style.prefix .. text) or text)
end

-- 图标右上角角标：第一次用到时创建，之后复用
local function SetBadge(button, icon, mark)
    if not button then return end
    local badge = button.lpeItemMarksBadge
    if not badge then
        if not mark then return end
        badge = button:CreateFontString(nil, "OVERLAY")
        local font = GameFontNormalSmall and GameFontNormalSmall:GetFont()
        if not (font and badge:SetFont(font, 11, "OUTLINE")) then
            badge:SetFontObject(GameFontNormalSmall)
        end
        button.lpeItemMarksBadge = badge
    end

    local style = mark and MARK_STYLE[mark]
    if not style then
        badge:Hide()
        return
    end

    local anchor = icon or button
    if badge.anchor ~= anchor then
        badge.anchor = anchor
        badge:ClearAllPoints()
        badge:SetPoint("TOPRIGHT", anchor, "TOPRIGHT", 0, 0)
    end
    badge:SetText(style.text)
    badge:SetTextColor(style.r, style.g, style.b)
    badge:Show()
end

-- ---------------------------------------------------------------------------
-- 商人
-- ---------------------------------------------------------------------------
local function ApplyMerchant()
    if not MerchantFrame or not MerchantFrame:IsShown() then return end
    if not MERCHANT_ITEMS_PER_PAGE or not MerchantFrame.page then return end

    local enabled = IsEnabled()

    for i = 1, MERCHANT_ITEMS_PER_PAGE do
        local index = ((MerchantFrame.page - 1) * MERCHANT_ITEMS_PER_PAGE) + i
        local itemButton = _G["MerchantItem" .. i .. "ItemButton"]
        local merchantButton = _G["MerchantItem" .. i]
        local icon = _G["MerchantItem" .. i .. "ItemButtonIconTexture"]
        local itemLink = type(GetMerchantItemLink) == "function"
            and GetMerchantItemLink(index)

        local mark
        if enabled and itemLink then
            mark = GetItemMark(itemLink, index)
            -- 商人卖的技能书（魔典）：没过职业/等级限制又没学会，就是现在能学
            if not mark then
                local itemId = tonumber(itemLink:match("item:(%d+)"))
                if itemId and spellbookItems[itemId] then
                    mark = "learnable"
                end
            end
        end

        if itemButton and merchantButton then
            local name = merchantButton.Name
            SetTitlePrefix(name, mark)
            SetBadge(itemButton, icon, mark)
        end
    end
end

-- ---------------------------------------------------------------------------
-- 拍卖行：新版
-- ---------------------------------------------------------------------------
local function ApplyAuctionModern(scrollBox)
    if not scrollBox or not scrollBox.ScrollTarget then return end

    local enabled = IsEnabled()

    local children = { scrollBox.ScrollTarget:GetChildren() }
    for i = 1, #children do
        local button = children[i]
        local itemKey = button and button.rowData and button.rowData.itemKey
        local cell = button and button.cells and button.cells[2]
        if itemKey and itemKey.itemID then
            local itemLink
            if itemKey.itemID == 82800 and itemKey.battlePetSpeciesID then
                itemLink = ("|Hbattlepet:%d::::::|h[Dummy]|h"):format(itemKey.battlePetSpeciesID)
            else
                itemLink = ("item:%d"):format(itemKey.itemID)
            end

            local mark
            if enabled then
                mark = GetItemMark(itemLink)
            end

            SetTitlePrefix(cell and cell.Text, mark)
            SetBadge(button, cell and cell.Icon, mark)
        else
            SetTitlePrefix(cell and cell.Text, nil)
            SetBadge(button, cell and cell.Icon, nil)
        end
    end
end

local function GetModernAHScrollBox()
    local frame = _G.AuctionHouseFrame
    local browse = frame and frame.BrowseResultsFrame
    local list = browse and browse.ItemList
    return list and list.ScrollBox
end

-- ---------------------------------------------------------------------------
-- 公会银行
-- ---------------------------------------------------------------------------
local function ApplyGuildBank()
    if not GuildBankFrame or not GuildBankFrame.Columns then return end
    if type(GetCurrentGuildBankTab) ~= "function" then return end

    local slotsPerTab = MAX_GUILDBANK_SLOTS_PER_TAB or 98
    local slotsPerGroup = NUM_SLOTS_PER_GUILDBANK_GROUP or 14
    local tab = GetCurrentGuildBankTab()
    local enabled = IsEnabled()

    for i = 1, slotsPerTab do
        local index = i % slotsPerGroup
        if index == 0 then index = slotsPerGroup end
        local column = math.ceil((i - 0.5) / slotsPerGroup)
        local columnFrame = GuildBankFrame.Columns[column]
        local button = columnFrame and columnFrame.Buttons and columnFrame.Buttons[index]
        local itemLink = type(GetGuildBankItemLink) == "function"
            and GetGuildBankItemLink(tab, i)

        if button and itemLink and itemLink:find("item:82800", 1, true) then
            -- 笼装战斗宠物：从 tooltip 数据里取 speciesID
            local tip = GetScanner()
            if tip then
                local ok, speciesId = pcall(tip.SetGuildBankItem, tip, tab, i)
                if ok and type(speciesId) == "number" and speciesId > 0 then
                    itemLink = ("|Hbattlepet:%d::::::|h[Dummy]|h"):format(speciesId)
                end
            end
        end

        if button then
            local mark
            if enabled and itemLink then
                mark = GetItemMark(itemLink)
            end
            local icon = button.icon
            if not icon and type(button.GetName) == "function" then
                local name = button:GetName()
                if name then icon = _G[name .. "IconTexture"] end
            end
            SetBadge(button, icon, mark)
        end
    end
end

-- ---------------------------------------------------------------------------
-- 刷新 / 钩子
-- ---------------------------------------------------------------------------
local function RefreshAll()
    pcall(ApplyMerchant)
    pcall(ApplyGuildBank)
    local scrollBox = GetModernAHScrollBox()
    if scrollBox then pcall(ApplyAuctionModern, scrollBox) end
end

local function AnyItemWindowShown()
    if MerchantFrame and MerchantFrame:IsShown() then return true end
    if GuildBankFrame and GuildBankFrame:IsShown() then return true end
    if AuctionHouseFrame and AuctionHouseFrame:IsShown() then return true end
    return false
end

-- 物品信息是异步加载的：加载完成后再刷新一次，避免显示成“暂”
local itemInfoRefreshQueued = false
local function QueueItemInfoRefresh()
    if itemInfoRefreshQueued then return end
    itemInfoRefreshQueued = true
    local function Refresh()
        itemInfoRefreshQueued = false
        RefreshAll()
    end
    if C_Timer and type(C_Timer.After) == "function" then
        C_Timer.After(0.3, Refresh)
    else
        Refresh()
    end
end

local merchantHooked = false
local function HookMerchant()
    if merchantHooked then return end
    if type(MerchantFrame_UpdateMerchantInfo) == "function" then
        hooksecurefunc("MerchantFrame_UpdateMerchantInfo", function()
            ApplyMerchant()
        end)
        merchantHooked = true
    end
end

-- 别的插件（如 AlreadyKnown 之类）会往真实物品提示里写「已经学会」，
-- 自己的扫描 tooltip 看不到那行。商人提示一出现就把结论抄下来，
-- 并按 spell 记进宠物法术缓存，以后翻页、重开都保持
local tooltipLearnHooked = false
local function HookTooltipLearning()
    if tooltipLearnHooked then return end
    if not (GameTooltip and type(GameTooltip.SetMerchantItem) == "function") then
        return
    end
    tooltipLearnHooked = true
    hooksecurefunc(GameTooltip, "SetMerchantItem", function(_, index)
        if not IsEnabled() then return end
        local link = type(GetMerchantItemLink) == "function"
            and GetMerchantItemLink(index)
        local itemId = link and tonumber(link:match("item:(%d+)"))
        local spellId = itemId and spellbookItems[itemId]
        if not spellId then return end
        -- 晚一拍再读：其他插件可能在本钩子之后才把行写进提示
        local function Check()
            if not GameTooltip:IsShown() then return end
            local _, shownLink = GameTooltip:GetItem()
            if shownLink ~= link then return end
            local tipName = GameTooltip:GetName()
            if not tipName then return end
            for i = 2, GameTooltip:NumLines() or 0 do
                local line = _G[tipName .. "TextLeft" .. i]
                local text = line and line:GetText()
                if text and ITEM_SPELL_KNOWN
                    and text:find(ITEM_SPELL_KNOWN, 1, true) then
                    knownTable[link] = true
                    local cache = CachedPetSpells()
                    if cache then cache[spellId] = true end
                    if AnyItemWindowShown() then RefreshAll() end
                    return
                end
            end
        end
        if C_Timer and type(C_Timer.After) == "function" then
            C_Timer.After(0, Check)
        else
            Check()
        end
    end)
end

local hookedAddons = {}

local function HookBlizzardAddon(name)
    if hookedAddons[name] then return end
    if name == "Blizzard_AuctionHouseUI" then
        local scrollBox = GetModernAHScrollBox()
        if scrollBox then
            hooksecurefunc(scrollBox, "Update", ApplyAuctionModern)
            hookedAddons[name] = true
        end
    elseif name == "Blizzard_GuildBankUI" then
        if _G.GuildBankFrame then
            hooksecurefunc(_G.GuildBankFrame, "Update", ApplyGuildBank)
            hookedAddons[name] = true
        end
    end
end

local hookFrame = CreateFrame("Frame")
hookFrame:RegisterEvent("ADDON_LOADED")
hookFrame:RegisterEvent("PLAYER_LOGIN")
hookFrame:RegisterEvent("PLAYER_LEVEL_UP") -- 等级变化后重新判断哪些物品暂时不能用
hookFrame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
hookFrame:RegisterEvent("UNIT_PET") -- 召唤/解散恶魔时记录当前技能书
hookFrame:RegisterEvent("SPELLS_CHANGED") -- 学会魔典后刷新
hookFrame:SetScript("OnEvent", function(_, event, name)
    if event == "ADDON_LOADED" then
        if name == "Blizzard_AuctionHouseUI"
            or name == "Blizzard_GuildBankUI" then
            HookBlizzardAddon(name)
        end
    elseif event == "GET_ITEM_INFO_RECEIVED" then
        if IsEnabled() and AnyItemWindowShown() then
            QueueItemInfoRefresh()
        end
    elseif event == "UNIT_PET" or event == "SPELLS_CHANGED" then
        if IsEnabled() then
            local function Recapture()
                CapturePetSpells()
                if AnyItemWindowShown() then RefreshAll() end
            end
            Recapture()
            -- 召唤后技能书可能晚一拍才可读，再补一次
            if C_Timer and type(C_Timer.After) == "function" then
                C_Timer.After(0.5, Recapture)
            end
        end
    else
        HookBlizzardAddon("Blizzard_AuctionHouseUI")
        HookBlizzardAddon("Blizzard_GuildBankUI")
        HookMerchant()
        HookTooltipLearning()
        CapturePetSpells()
        RefreshAll()
    end
end)

HookMerchant()
HookTooltipLearning()

-- ---------------------------------------------------------------------------
-- 诊断：/lpext diag itemmarks
-- 输出职业、等级、API 可用性，以及每种护甲/武器的基线、技能线和 spell 结果
-- ---------------------------------------------------------------------------
local function SubclassLabel(classId, subclassId)
    local function Try(fn)
        if type(fn) ~= "function" then return nil end
        local ok, name = pcall(fn, classId, subclassId)
        if ok and type(name) == "string" and name ~= "" then return name end
        return nil
    end
    local name = Try(C_Item and C_Item.GetItemSubClassInfo) or Try(GetItemSubClassInfo)
    return name or ("#" .. tostring(subclassId))
end

local function DiagCall(fn, ...)
    if type(fn) ~= "function" then return "无" end
    local ok, value = pcall(fn, ...)
    if not ok then return "错" end
    return tostring(value)
end

-- 把扫描用 tooltip 的行原样输出，用来确认客户端到底写没写「已经学会」
-- 传了 merchantIndex 就先走 SetMerchantItem（商人真实悬停用的那条路径）
local function DiagTipLines(itemLink, Add, merchantIndex)
    local tip = GetScanner()
    if not tip then
        Add("  （扫描提示不可用）")
        return
    end
    pcall(tip.ClearLines, tip)
    local ok, mode
    if merchantIndex and type(tip.SetMerchantItem) == "function" then
        ok = pcall(tip.SetMerchantItem, tip, merchantIndex)
        mode = "SetMerchantItem"
    end
    if not ok then
        ok = pcall(tip.SetHyperlink, tip, itemLink)
        mode = "SetHyperlink"
    end
    if not ok then
        Add("  提示构造失败")
        return
    end
    local numLines = tip:NumLines() or 0
    Add("  %s 行数=%d", mode, numLines)
    for i = 1, numLines do
        local line = _G["LeatrixPlusExtAKScanningTooltipTextLeft" .. i]
        local text = line and line:GetText()
        Add("   %d: %s", i, tostring(text))
    end
end

local function SkillLineDiag(id)
    if type(id) ~= "number" then return "无" end
    if not (C_SkillInfo and type(C_SkillInfo.GetSkillLineInfoByID) == "function") then
        return "无API"
    end
    local ok, info = pcall(C_SkillInfo.GetSkillLineInfoByID, id)
    if not ok then return "错" end
    if type(info) ~= "table" then return "nil" end
    return string.format("max=%s rank=%s", tostring(info.maxRank), tostring(info.rank))
end

local function TypeLabel(kind)
    if kind == "permanent" then return "禁" end
    if kind == "temporary" then return "暂" end
    return "可"
end

function NS.DiagnoseItemMarks()
    local lines = {}
    local function Add(fmt, ...)
        lines[#lines + 1] = string.format(fmt, ...)
    end

    local token = PlayerClassToken()
    local level
    if type(UnitLevel) == "function" then
        local ok, value = pcall(UnitLevel, "player")
        if ok then level = Legible(value) end
    end
    Add("职业 = %s  等级 = %s", tostring(token), tostring(level))
    Add("API: SkillLine=%s IsPlayerSpell=%s IsSpellKnown=%s HasSpell=%s",
        type(C_SkillInfo and C_SkillInfo.GetSkillLineInfoByID),
        type(IsPlayerSpell), type(IsSpellKnown), type(HasSpell))
    Add("")

    Add("== 护甲 ==")
    local armorOrder = { "Cloth", "Leather", "Mail", "Plate", "Shield" }
    for _, key in ipairs(armorOrder) do
        local id = ArmorSubclass and ArmorSubclass[key]
        if type(id) == "number" then
            local allowed = ARMOR_PROFICIENCY[token]
            local inBase = allowed and allowed[id] == true
            local spellID = ARMOR_PROFICIENCY_SPELL[id]
            Add("%s(%d) 基线=%s spell=%s P=%s K=%s H=%s 判定=%s",
                SubclassLabel(ARMOR_CLASS, id), id, inBase and "有" or "无",
                tostring(spellID),
                DiagCall(IsPlayerSpell, spellID),
                DiagCall(IsSpellKnown, spellID),
                DiagCall(HasSpell, spellID),
                TypeLabel(TypeVerdict(ARMOR_CLASS, id)))
        end
    end

    Add("")
    Add("== 圣物 ==")
    local relicIDs = {}
    for id in pairs(RELIC_OWNER) do relicIDs[#relicIDs + 1] = id end
    table.sort(relicIDs)
    for _, id in ipairs(relicIDs) do
        Add("%s(%d) 专属=%s 判定=%s",
            SubclassLabel(ARMOR_CLASS, id), id,
            RELIC_OWNER[id], TypeLabel(TypeVerdict(ARMOR_CLASS, id)))
    end

    local function AddDependent(classId, subclassId)
        local depends = CLASS_LOCKED_CONTAINER[classId]
            and CLASS_LOCKED_CONTAINER[classId][subclassId]
        if not depends then
            local required = REQUIRED_WEAPONS[classId]
                and REQUIRED_WEAPONS[classId][subclassId]
            if required then
                local labels = {}
                for _, weaponID in ipairs(required) do
                    labels[#labels + 1] = SubclassLabel(WEAPON_CLASS, weaponID)
                end
                depends = table.concat(labels, "/")
            end
        end
        Add("%s(%d/%d) 依赖=%s 判定=%s",
            SubclassLabel(classId, subclassId), classId, subclassId,
            depends or "?", TypeLabel(TypeVerdict(classId, subclassId)))
    end

    Add("")
    Add("== 容器 ==")
    AddDependent(CONTAINER_CLASS, SOUL_BAG_SUBCLASS)
    AddDependent(QUIVER_CLASS, QUIVER_SUBCLASS)
    AddDependent(QUIVER_CLASS, AMMO_POUCH_SUBCLASS)

    Add("")
    Add("== 弹药 ==")
    AddDependent(PROJECTILE_CLASS, ARROW_SUBCLASS)
    AddDependent(PROJECTILE_CLASS, BULLET_SUBCLASS)

    Add("")
    Add("== 术士宠物技能书 ==")
    local hasPetSpells = (C_SpellBook and C_SpellBook.HasPetSpells)
        or HasPetSpells
    local petBank = (Enum and Enum.SpellBookSpellBank
        and Enum.SpellBookSpellBank.Pet) or BOOKTYPE_PET
    Add("HasPetSpells=%s Pet书页=%s", type(hasPetSpells), tostring(petBank))

    local live = CapturePetSpells()
    local cache = CachedPetSpells()
    local liveCount, cachedCount = 0, 0
    if live then
        for _ in pairs(live) do liveCount = liveCount + 1 end
    end
    if cache then
        for _ in pairs(cache) do cachedCount = cachedCount + 1 end
    end
    local mapped, liveHits, cachedHits = 0, 0, 0
    for _, spellID in pairs(spellbookItems) do
        mapped = mapped + 1
        if live and live[spellID] then liveHits = liveHits + 1 end
        if cache and cache[spellID] then cachedHits = cachedHits + 1 end
    end
    Add("当前宠物法术 %d 个；本角色已记录 %d 个", liveCount, cachedCount)
    Add("映射魔典 %d 本：当前恶魔命中 %d 本，记录命中 %d 本",
        mapped, liveHits, cachedHits)

    -- 原始宠物书页和缓存内容：确认缓存的到底是什么法术
    local spellToItem = {}
    for grimoireId, spellID in pairs(spellbookItems) do
        spellToItem[spellID] = grimoireId
    end
    if cache then
        local cacheList = {}
        for spellID in pairs(cache) do
            cacheList[#cacheList + 1] = spellID
        end
        table.sort(cacheList)
        for _, spellID in ipairs(cacheList) do
            Add("  缓存 spell=%s 魔典=%s", tostring(spellID),
                tostring(spellToItem[spellID]))
        end
    end
    if type(hasPetSpells) == "function" and petBank
        and C_SpellBook and C_SpellBook.GetSpellBookItemInfo then
        local okNum, numSpells = pcall(hasPetSpells)
        if okNum and type(numSpells) == "number" then
            for i = 1, numSpells do
                local okItem, info = pcall(C_SpellBook.GetSpellBookItemInfo,
                    i, petBank)
                if okItem and type(info) == "table" then
                    local sid = PetSpellID(info.spellID)
                    Add("  #%d type=%s spellID=%s 魔典=%s name=%s",
                        i, tostring(info.itemType), tostring(info.spellID),
                        tostring(spellToItem[sid]), tostring(info.name))
                else
                    Add("  #%d 读取失败", i)
                end
            end
        end
    end

    Add("")
    Add("== 魔典提示行（商人当前页） ==")
    Add("ITEM_SPELL_KNOWN=%s ITEM_PET_KNOWN=%s",
        tostring(ITEM_SPELL_KNOWN), tostring(ITEM_PET_KNOWN))
    if MerchantFrame and MerchantFrame:IsShown()
        and type(MERCHANT_ITEMS_PER_PAGE) == "number" then
        local shown = 0
        local realDumped = false
        for i = 1, MERCHANT_ITEMS_PER_PAGE do
            local index = ((MerchantFrame.page or 1) - 1)
                * MERCHANT_ITEMS_PER_PAGE + i
            local link = type(GetMerchantItemLink) == "function"
                and GetMerchantItemLink(index)
            local itemId = link and tonumber(link:match("item:(%d+)"))
            if itemId and spellbookItems[itemId] then
                shown = shown + 1
                Add("魔典 item=%d 判定=%s", itemId,
                    tostring(GetItemMark(link, index)))
                DiagTipLines(link, Add, index)
                -- 同一件东西再用真实 GameTooltip 构造一次：如果「已经学会」
                -- 是别的插件挂上去的，只有 GameTooltip 才会显示
                if not realDumped and GameTooltip then
                    realDumped = true
                    local button = _G["MerchantItem" .. i .. "ItemButton"]
                    if button then
                        pcall(GameTooltip.SetOwner, GameTooltip, button,
                            "ANCHOR_RIGHT")
                        local okReal = pcall(GameTooltip.SetMerchantItem,
                            GameTooltip, index)
                        local numReal = okReal and (GameTooltip:NumLines() or 0)
                            or 0
                        Add("  GameTooltip 行数=%d", numReal)
                        for j = 1, numReal do
                            local line = _G["GameTooltipTextLeft" .. j]
                            Add("   G%d: %s", j,
                                tostring(line and line:GetText()))
                        end
                        GameTooltip:Hide()
                    end
                end
            end
        end
        if shown == 0 then
            Add("当前商人页没有已映射的魔典。")
        end
    else
        Add("商人界面未打开。")
    end

    Add("")
    Add("== 已加载插件 ==")
    local getNumAddOns = (C_AddOns and C_AddOns.GetNumAddOns) or GetNumAddOns
    local getAddOnInfo = (C_AddOns and C_AddOns.GetAddOnInfo) or GetAddOnInfo
    if type(getNumAddOns) == "function" and type(getAddOnInfo) == "function" then
        local names = {}
        for i = 1, getNumAddOns() do
            local name = getAddOnInfo(i)
            if name then names[#names + 1] = name end
        end
        Add(table.concat(names, ", "))
    else
        Add("无插件列表 API")
    end

    Add("")
    Add("== 武器 ==")
    local weaponOrder = {}
    for id in pairs(WEAPON_INFO) do
        weaponOrder[#weaponOrder + 1] = id
    end
    table.sort(weaponOrder)
    for _, id in ipairs(weaponOrder) do
        local info = WEAPON_INFO[id]
        if info then
            local allowed = WEAPON_PROFICIENCY[token]
            local inBase = allowed and allowed[id] == true
            local learnID = info.learn or info.skill
            Add("%s(%d) 基线=%s 学习线=%s(%s) 命中线=%s spell=%s P=%s K=%s H=%s 判定=%s",
                SubclassLabel(WEAPON_CLASS, id), id, inBase and "有" or "无",
                tostring(learnID), SkillLineDiag(learnID), tostring(info.skill),
                tostring(info.spell),
                DiagCall(IsPlayerSpell, info.spell),
                DiagCall(IsSpellKnown, info.spell),
                DiagCall(HasSpell, info.spell),
                TypeLabel(TypeVerdict(WEAPON_CLASS, id)))
        end
    end

    return lines
end

NS.RegisterModule({
    key = "itemMarks",
    section = "物品",
    label = "标记已学会/不可用物品",
    tip = "在商人、拍卖行和公会银行中标记物品：绿色为现在可以学习/使用，灰色为已学会/已收集，黄色为等级或技能暂时不够，红色为本职业以后也不能用。标记显示为图标右上角的角标，有物品名称时会在名称前加同色前缀。",
    default = DEFAULT,
    onToggle = function()
        knownTable = {}
        RefreshAll()
    end,
})
