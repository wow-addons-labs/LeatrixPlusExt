-- LeatrixPlusExt：聊天框右键选中玩家（多语言文本）
-- 语言按 GetLocale() 选择；缺少的键回退到 enUS，再缺则使用 enUS 的默认值。
local addonName, NS = ...

local enUS = {
    MODULE_LABEL = "Chat Right-Click Target",
    MODULE_TIP = "Adds \"Target Player\" to the right-click menu on player names in chat and runs /target through a secure button."
        .. "\n\nThe option is only added out of combat. Cross-realm players are targeted by the name returned by the client.",
    MENU_ITEM = "Target Player",
    MSG_UNSUPPORTED = "This client does not support menu extensions; Chat Right-Click Target is unavailable.",
}

local strings = {
    enUS = enUS,

    zhCN = {
        MODULE_LABEL = "聊天框右键选中玩家",
        MODULE_TIP = "在聊天框里右键玩家名字时，菜单中增加“选中该玩家”，点击后通过安全按钮执行 /target。"
            .. "\n\n该菜单项只在战斗外显示；跨服玩家按客户端返回的名字选中。",
        MENU_ITEM = "选中该玩家",
        MSG_UNSUPPORTED = "当前客户端不支持菜单扩展，聊天框右键选中玩家功能不可用。",
    },

    zhTW = {
        MODULE_LABEL = "聊天框右鍵選中玩家",
        MODULE_TIP = "在聊天框裡對玩家名字點右鍵時，選單中增加「選中該玩家」，點擊後透過安全按鈕執行 /target。"
            .. "\n\n此選單項只在戰鬥外顯示；跨伺服器玩家依客戶端回傳的名字選中。",
        MENU_ITEM = "選中該玩家",
        MSG_UNSUPPORTED = "目前客戶端不支援選單擴充，聊天框右鍵選中玩家功能無法使用。",
    },

    deDE = {
        MODULE_LABEL = "Ziel per Chat-Klick",
        MODULE_TIP = "Fügt „Spieler anvisieren“ dem Rechtsklickmenü auf Spielernamen im Chat hinzu und führt /target über einen sicheren Button aus."
            .. "\n\nDer Eintrag erscheint nur außerhalb des Kampfes. Spieler anderer Realms werden über den vom Client gelieferten Namen anvisiert.",
        MENU_ITEM = "Spieler anvisieren",
        MSG_UNSUPPORTED = "Dieser Client unterstützt keine Menüerweiterungen; „Ziel per Chat-Klick“ ist nicht verfügbar.",
    },

    frFR = {
        MODULE_LABEL = "Cibler depuis le chat",
        MODULE_TIP = "Ajoute « Cibler le joueur » au menu contextuel des noms de joueurs dans le chat, puis exécute /target via un bouton sécurisé."
            .. "\n\nL'option n'apparaît pas en combat. Les joueurs d'un autre royaume sont ciblés avec le nom fourni par le client.",
        MENU_ITEM = "Cibler le joueur",
        MSG_UNSUPPORTED = "Ce client ne prend pas en charge l'extension des menus ; « Cibler depuis le chat » est indisponible.",
    },

    esES = {
        MODULE_LABEL = "Objetivo desde el chat",
        MODULE_TIP = "Añade «Seleccionar jugador» al menú contextual de los nombres de jugador en el chat y ejecuta /target mediante un botón seguro."
            .. "\n\nLa opción solo aparece fuera de combate. Los jugadores de otro reino se seleccionan con el nombre que devuelve el cliente.",
        MENU_ITEM = "Seleccionar jugador",
        MSG_UNSUPPORTED = "Este cliente no admite extensiones de menú; «Objetivo desde el chat» no está disponible.",
    },

    esMX = {
        MODULE_LABEL = "Objetivo desde el chat",
        MODULE_TIP = "Añade «Seleccionar jugador» al menú contextual de los nombres de jugador en el chat y ejecuta /target mediante un botón seguro."
            .. "\n\nLa opción solo aparece fuera de combate. Los jugadores de otro reino se seleccionan con el nombre que devuelve el cliente.",
        MENU_ITEM = "Seleccionar jugador",
        MSG_UNSUPPORTED = "Este cliente no admite extensiones de menú; «Objetivo desde el chat» no está disponible.",
    },

    ruRU = {
        MODULE_LABEL = "Цель через ПКМ в чате",
        MODULE_TIP = "Добавляет «Выбрать игрока» в контекстное меню имён игроков в чате и выполняет /target через защищённую кнопку."
            .. "\n\nПункт появляется только вне боя. Игроки с других серверов выбираются по имени, которое возвращает клиент.",
        MENU_ITEM = "Выбрать игрока",
        MSG_UNSUPPORTED = "Этот клиент не поддерживает расширение меню; функция «Цель через ПКМ в чате» недоступна.",
    },

    koKR = {
        MODULE_LABEL = "채팅 우클릭으로 대상 지정",
        MODULE_TIP = "채팅에서 플레이어 이름을 우클릭할 때 메뉴에 '플레이어 대상 지정'을 추가하고 보안 버튼으로 /target을 실행합니다."
            .. "\n\n전투 중에는 메뉴 항목이 표시되지 않습니다. 다른 서버 플레이어는 클라이언트가 반환한 이름으로 대상 지정합니다.",
        MENU_ITEM = "플레이어 대상 지정",
        MSG_UNSUPPORTED = "이 클라이언트는 메뉴 확장을 지원하지 않아 채팅 우클릭 대상 지정 기능을 사용할 수 없습니다.",
    },

    ptBR = {
        MODULE_LABEL = "Mirar pelo chat",
        MODULE_TIP = "Adiciona «Selecionar jogador» ao menu de contexto dos nomes de jogador no chat e executa /target por um botão seguro."
            .. "\n\nA opção só aparece fora de combate. Jogadores de outro reino são selecionados pelo nome retornado pelo cliente.",
        MENU_ITEM = "Selecionar jogador",
        MSG_UNSUPPORTED = "Este cliente não oferece suporte a extensões de menu; «Mirar pelo chat» indisponível.",
    },

    itIT = {
        MODULE_LABEL = "Bersaglio dalla chat",
        MODULE_TIP = "Aggiunge «Seleziona giocatore» al menu contestuale dei nomi dei giocatori in chat ed esegue /target tramite un pulsante sicuro."
            .. "\n\nLa voce compare solo fuori combattimento. I giocatori di altri reami vengono selezionati con il nome restituito dal client.",
        MENU_ITEM = "Seleziona giocatore",
        MSG_UNSUPPORTED = "Questo client non supporta le estensioni dei menu; «Bersaglio dalla chat» non è disponibile.",
    },
}

local selected = strings[GetLocale()] or enUS
-- enUS 本身就是兜底表，不再给它设置指向自己的 __index，避免缺键时自引用
if selected ~= enUS then
    setmetatable(selected, { __index = enUS })
end
NS.ChatTargetLocale = selected
