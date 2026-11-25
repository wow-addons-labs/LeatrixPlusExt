-- LeatrixPlusExt 模块：在聊天框里右键玩家名字时增加“选中该玩家”
-- 逻辑迁移自 ChatTarget：用安全按钮执行 /target，菜单项只在战斗外注入。
-- 只挂聊天框使用的 MENU_UNIT_FRIEND，不碰单位框体和好友列表。
-- 菜单文字与选项说明见 Locale.lua，随客户端语言切换。
local addonName, NS = ...

local L = NS.ChatTargetLocale or {}
local DB = NS.DB or _G.LeatrixPlusExtDB or {}

local BUTTON_NAME = "LeatrixPlusExtChatTargetSecureButton"
-- 聊天框、团队/小队频道和密语里的玩家名右键都走 MENU_UNIT_FRIEND
local MENU_IDS = { "MENU_UNIT_FRIEND" }

local secureButton
local activeMenu
local warned

local function IsEnabled()
    return DB.chatTarget ~= false
end

-- 用客户端返回的最短名字：同服不带服务器后缀，跨服保留 Name-Realm。
local function CleanName(raw)
    if type(raw) ~= "string" then return nil end
    local name = raw
    if type(Ambiguate) == "function" then
        -- 与原始 ChatTarget 一致用 "mail"：跨服玩家保留 Name-Realm，/target 才能选对人；
        -- "short" 会把跨服名字里的 Realm 去掉，/target 可能选错同名的本服玩家。
        local ok, full = pcall(Ambiguate, raw, "mail")
        if ok and type(full) == "string" and full ~= "" then
            name = full
        end
    end
    name = name:match("^%s*(.-)%s*$")
    if not name or name == "" then return nil end
    return name
end

-- 只创建一个安全按钮；所有菜单行共用，点击时执行当前设置的宏。
local function EnsureSecureButton()
    if secureButton then return secureButton end

    local button = CreateFrame("Button", BUTTON_NAME, UIParent, "SecureActionButtonTemplate")
    button:SetAttribute("type", "macro")
    -- 关键：创建后保持一直 Show，只用透明度 + 鼠标开关来“隐藏/显示”。
    -- Hide 过再 Show 的安全按钮，点击时受保护宏不会执行（本客户端实测，见 QuickMark）。
    button:SetAlpha(0)
    button:EnableMouse(false)
    button:Show()
    button:RegisterForClicks("AnyDown")
    if type(button.SetMouseClickEnabled) == "function" then
        pcall(button.SetMouseClickEnabled, button, true)
    end

    local highlight = button:CreateTexture(nil, "HIGHLIGHT")
    highlight:SetAllPoints()
    highlight:SetTexture("Interface\\QuestFrame\\UI-QuestLogTitleHighlight")
    highlight:SetBlendMode("ADD")
    highlight:SetVertexColor(1, 0.82, 0, 0.2)

    -- 关键：必须用 HookScript，不能用 SetScript。SecureActionButtonTemplate 自带的
    -- OnClick 才是真正执行受保护宏的那一步；SetScript 会把它整个盖掉，宏就永远不跑。
    -- （原版 ChatTarget 用的也是 HookScript，所以能选中目标。）
    button:HookScript("OnClick", function(self)
        local menu = activeMenu
        activeMenu = nil
        -- 战斗中 Hide/SetParent 是受保护操作，交给父框架关闭时自动隐藏。
        if not InCombatLockdown() then
            self:SetAlpha(0)
            self:EnableMouse(false)
            self:ClearAllPoints()
            self:SetParent(nil)
        end
        if menu and type(menu.Close) == "function" then
            pcall(menu.Close, menu)
        end
    end)

    secureButton = button
    return button
end

local function InjectSecureTargetOption(_, rootDescription, contextData)
    if not IsEnabled() or InCombatLockdown() or not rootDescription then return end
    -- 好友列表右键和聊天框共用这个菜单，用 friendsList 把好友列表排除掉
    if contextData and contextData.friendsList then return end

    local name = CleanName(contextData and contextData.name)
    if not name then return end

    local button = EnsureSecureButton()
    -- 用 /targetexact 精确匹配，避免 /target 的模糊匹配选错同名玩家；跨服 Name-Realm 同样支持。
    local macrotext = "/targetexact " .. name
    -- 修饰键（Ctrl/Shift/Alt）点击时客户端按 ctrl-type1 等前缀查找，找不到就整条宏不执行；
    -- 同时设 type1/macrotext1 与不带后缀的 type/macrotext 作兜底（见 QuickMark SetMacroAction）。
    button:SetAttribute("type1", "macro")
    button:SetAttribute("*type1", "macro")
    button:SetAttribute("macrotext1", macrotext)
    button:SetAttribute("*macrotext1", macrotext)
    button:SetAttribute("type", "macro")
    button:SetAttribute("macrotext", macrotext)

    if type(rootDescription.CreateDivider) == "function" then
        pcall(rootDescription.CreateDivider, rootDescription)
    end

    local item
    if type(rootDescription.CreateButton) == "function" then
        local ok, value = pcall(rootDescription.CreateButton, rootDescription,
            L.MENU_ITEM or "Target Player")
        if ok then item = value end
    end
    if not item or type(item.AddInitializer) ~= "function" then
        return
    end

    -- 菜单行建好后把安全按钮覆盖上去，点击由安全按钮接管。
    pcall(item.AddInitializer, item, function(frame, _, menu)
        if not frame or InCombatLockdown() then return end
        activeMenu = menu
        button:SetParent(frame)
        button:ClearAllPoints()
        button:SetAllPoints(frame)
        button:SetFrameStrata(frame:GetFrameStrata())
        button:SetFrameLevel(frame:GetFrameLevel() + 50)
        button:SetAlpha(1)
        button:EnableMouse(true)
        button:Show()
    end)
end

local function WarnUnsupported()
    if warned then return end
    warned = true
    print("|cff66ccffLeatrixPlusExt|r " .. tostring(L.MSG_UNSUPPORTED or ""))
end

local menuSupported = type(_G.Menu) == "table" and type(_G.Menu.ModifyMenu) == "function"

if menuSupported then
    for _, menuId in ipairs(MENU_IDS) do
        local ok = pcall(_G.Menu.ModifyMenu, menuId, InjectSecureTargetOption)
        if not ok then WarnUnsupported() end
    end
end

NS.RegisterModule({
    key = "chatTarget",
    label = L.MODULE_LABEL or "Target from Chat Right-Click",
    tip = L.MODULE_TIP or "",
    default = true,
    isVisible = function()
        return menuSupported
    end,
    onToggle = function(enabled)
        if enabled then return end
        activeMenu = nil
        if secureButton and not InCombatLockdown() then
            secureButton:SetAlpha(0)
            secureButton:EnableMouse(false)
            secureButton:ClearAllPoints()
            secureButton:SetParent(nil)
        end
    end,
})
