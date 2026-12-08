-- QDQuickSave for Queen's Domain (UE 4.27, UE4SS).
--
-- Built on the game's own hidden suspend save (written every 120 s and resumed when the slot is loaded):
-- The two hotkeys are read from config.ini in the mod folder (next to Scripts/); the defaults are F5 and F9:
--   F5 (in game)       Only once the slot has a Crystal Monument save. Ask the game to write its suspend save now
--                      (FS_GameInstance_C:GI_WriteSuspendSaveImmediately), wait until one of the slot's two suspend
--                      files has new, stable bytes, then copy it to QuickSave_World<N>.sav (the game never reads or
--                      deletes that name).
--   F9 (in game,       Press twice within 3 s. Stops the game's suspend loop, copies QuickSave_World<N>.sav into
--      also on the     World<N>_Suspend_0/1.sav, then makes the two calls the title screen makes when a slot is chosen:
--      death screen)   FS_GameInstance_C:ForceLoadNewSlot(false, 0) and GameplayStatics:OpenLevel(SaveLevel).
--                      The game then resumes the suspend save as usual.
--   F9 (title screen)  With slot N highlighted in the Play list: copy the quicksave into that slot's suspend files;
--                      selecting the slot then loads it.
--
-- No Blueprint hooks (since 1.2.0): once any mod hooks a Blueprint function, UE4SS runs extra code after every
-- Blueprint call in the game (LuaMod.cpp script_hook), which costs frame rate on slower PCs. The mod reads the game's
-- own fields when a key is pressed instead, and uses two cheaper triggers: a hook on the native
-- PlayerController:ClientRestart (runs once a load has finished) and NotifyOnNewObject for the death screen.
--
-- On-screen messages: a CommonTextBlock in the game's DefaultTextStyle in a mod-owned widget above all game screens;
-- they are also written to ue4ss/UE4SS.log. Never writes World<N>.sav, World<N>_backup.sav, System*, or Challenges*.

local TAG = "[QDQuickSave] "

local GI_CLASS = "FS_GameInstance_C"
local POLL_MS = 250
local SAVE_TIMEOUT_MS = 20000
local CONFIRM_MS = 3000
local DEATH_DUCK_MIX = "/Game/Audio/MixControls/DeathSoundsDuck.DeathSoundsDuck"
local TOAST_MS = 2500
local DEATH_HINT_MS = 8000
local CONFIG_NOTICE_MS = 10000

local function log(msg)
    print(TAG .. msg .. "\n")
end

local function safe(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    return nil
end

local function str(v)
    if type(v) == "string" then return v end
    return safe(function() return v:ToString() end)
end

---------------------------------------------------------------- files

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end

local function isGvas(data)
    return data ~= nil and #data > 4 and data:sub(1, 4) == "GVAS"
end

-- Write data to dst via dst.tmp. With keepPrev, an existing dst is rotated to dst.prev.
-- Returns true, or false and a reason.
local function writeFileSafely(dst, data, keepPrev)
    local tmp = dst .. ".tmp"
    local o = io.open(tmp, "wb")
    if not o then return false, "cannot write " .. tmp end
    o:write(data)
    o:close()
    if readFile(tmp) ~= data then
        os.remove(tmp)
        return false, "verification of " .. tmp .. " failed"
    end
    -- rename() on Windows does not replace an existing target, so clear the target first.
    if readFile(dst) ~= nil then
        if keepPrev then
            os.remove(dst .. ".prev")
            local ok, err = os.rename(dst, dst .. ".prev")
            if not ok then os.remove(tmp); return false, "cannot rotate " .. dst .. ": " .. tostring(err) end
        else
            local ok, err = os.remove(dst)
            if not ok then os.remove(tmp); return false, "cannot replace " .. dst .. ": " .. tostring(err) end
        end
    end
    local ok, err = os.rename(tmp, dst)
    if not ok then return false, "cannot rename " .. tmp .. ": " .. tostring(err) end
    return true
end

---------------------------------------------------------------- hotkeys (config.ini)

-- Paths to try for a file in the mod folder (next to Scripts/). The folder is found relative to this script, because
-- the process working directory is not the ue4ss folder (v1.0.0 always logged "dev"); relative paths are fallbacks.
local SCRIPT_SOURCE = safe(function() return debug.getinfo(1, "S").source end) or ""

local function modFilePaths(name)
    local paths = {}
    local dir = SCRIPT_SOURCE:gsub("^@", ""):match("^(.*[/\\])Scripts[/\\]main%.lua$")
    if dir then paths[#paths + 1] = dir .. name end
    paths[#paths + 1] = "Mods/QDQuickSave/" .. name
    paths[#paths + 1] = "ue4ss/Mods/QDQuickSave/" .. name
    return paths
end

local DEFAULT_HOTKEYS = { QuickSave = "F5", QuickLoad = "F9" }

-- Friendlier spellings for names in UE4SS's Key table (compared upper-case, without spaces, "_" and "-").
local KEY_ALIASES = {
    INSERT = "INS", DELETE = "DEL", ENTER = "RETURN", ESC = "ESCAPE", PGUP = "PAGE_UP", PGDN = "PAGE_DOWN",
    UP = "UP_ARROW", DOWN = "DOWN_ARROW", LEFT = "LEFT_ARROW", RIGHT = "RIGHT_ARROW",
    PLUS = "OEM_PLUS", MINUS = "OEM_MINUS", COMMA = "OEM_COMMA", PERIOD = "OEM_PERIOD",
    NUMPLUS = "ADD", NUMMINUS = "SUBTRACT", NUMMULTIPLY = "MULTIPLY", NUMDIVIDE = "DIVIDE", NUMDECIMAL = "DECIMAL",
}
for i, word in ipairs({ "ZERO", "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE" }) do
    KEY_ALIASES[tostring(i - 1)] = word
    KEY_ALIASES["NUM" .. (i - 1)] = "NUM_" .. word
    KEY_ALIASES["NUMPAD" .. (i - 1)] = "NUM_" .. word
end
local MODIFIER_ALIASES = { CTRL = "CONTROL", CONTROL = "CONTROL", STRG = "CONTROL", SHIFT = "SHIFT", ALT = "ALT" }
local MODIFIER_LABELS = { CONTROL = "Ctrl", SHIFT = "Shift", ALT = "Alt" }

local function normalizeKeyName(name)
    return (name:upper():gsub("[%s_%-]", ""))
end

local keysByName = nil
local function findKey(name)
    local norm = normalizeKeyName(name)
    if KEY_ALIASES[norm] then return Key[KEY_ALIASES[norm]] end
    if not keysByName then
        keysByName = {}
        pcall(function() for k, v in pairs(Key) do keysByName[normalizeKeyName(tostring(k))] = v end end)
    end
    return keysByName[norm] or safe(function() return Key[name:upper():gsub("[%s%-]", "_")] end)
end

-- "F8", "Ctrl+S", "Shift + PageUp" -> { key = <Key value>, mods = { <ModifierKey values> }, label = "Ctrl+S" },
-- or nil and a reason.
local function parseHotkey(text)
    local parts = {}
    for part in (text .. "+"):gmatch("%s*(.-)%s*%+") do
        if part == "" then return nil, "'" .. text .. "' is not a key" end
        parts[#parts + 1] = part
    end
    local keyName = table.remove(parts)
    if not keyName then return nil, "no key given" end
    local key = findKey(keyName)
    if key == nil then return nil, "unknown key '" .. keyName .. "'" end
    local mods, labels, seen = {}, {}, {}
    for _, part in ipairs(parts) do
        local mod = MODIFIER_ALIASES[normalizeKeyName(part)]
        if not mod then return nil, "unknown modifier '" .. part .. "' (use Ctrl, Shift or Alt)" end
        if not seen[mod] then
            seen[mod] = true
            mods[#mods + 1] = ModifierKey[mod]
            labels[#labels + 1] = MODIFIER_LABELS[mod]
        end
    end
    labels[#labels + 1] = keyName:upper()
    return { key = key, mods = mods, label = table.concat(labels, "+") }
end

-- config.ini: "Name = value" lines; ";" or "#" starts a comment. Returns { lowercase name = value }, or nil without
-- a file.
local function readConfig()
    for _, path in ipairs(modFilePaths("config.ini")) do
        local data = readFile(path)
        if data then
            local values = {}
            for line in data:gsub("^\239\187\191", ""):gmatch("[^\r\n]+") do
                local name, value = line:gsub("[;#].*$", ""):match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
                if name and value ~= "" then values[name:lower()] = value end
            end
            return values, path
        end
    end
    return nil
end

-- Returns { QuickSave = hotkey, QuickLoad = hotkey } and a list of problems. A setting that is missing or wrong
-- falls back to its default, so the mod always has both keys.
local function loadHotkeys()
    local problems = {}
    local values, path = readConfig()
    if values then log("config: " .. path) else log("config: no config.ini, using the default keys") end
    local hotkeys = {}
    for _, name in ipairs({ "QuickSave", "QuickLoad" }) do
        local default = DEFAULT_HOTKEYS[name]
        local text = values and values[name:lower()] or default
        local hotkey, why = parseHotkey(text)
        if not hotkey then
            problems[#problems + 1] = string.format("%s: %s, using %s", name, why, default)
            hotkey = assert(parseHotkey(default))
        end
        hotkeys[name] = hotkey
    end
    -- A key without modifiers also fires while modifiers are held, so the two hotkeys need different keys.
    if hotkeys.QuickSave.key == hotkeys.QuickLoad.key then
        problems[#problems + 1] = string.format("QuickSave and QuickLoad need different keys, using %s and %s",
            DEFAULT_HOTKEYS.QuickSave, DEFAULT_HOTKEYS.QuickLoad)
        hotkeys.QuickSave = assert(parseHotkey(DEFAULT_HOTKEYS.QuickSave))
        hotkeys.QuickLoad = assert(parseHotkey(DEFAULT_HOTKEYS.QuickLoad))
    end
    return hotkeys, problems
end

local HOTKEYS, hotkeyProblems = loadHotkeys()
local SAVE_KEY = HOTKEYS.QuickSave.label
local LOAD_KEY = HOTKEYS.QuickLoad.label
-- Shown on screen after the next load (onLoadFinished); always in the log.
local configNotice = nil
for _, problem in ipairs(hotkeyProblems) do log("config.ini: " .. problem) end
if #hotkeyProblems > 0 then configNotice = "QDQuickSave config.ini - " .. hotkeyProblems[1] end

---------------------------------------------------------------- game queries (game thread only)

local function getGameInstance()
    local gi = FindFirstOf(GI_CLASS)
    if gi == nil or not gi:IsValid() then return nil end
    return gi
end

local function getPlayerController()
    local pc = FindFirstOf("PlayerController")
    if pc == nil or not pc:IsValid() then return nil end
    return pc
end

local function getPawn()
    local pc = getPlayerController()
    if not pc then return nil end
    local pawn = safe(function() return pc.Pawn end)
    if pawn == nil or not pawn:IsValid() then return nil end
    return pawn
end

-- True when an instance of className is actually on screen. Some game menus stay in the viewport after closing,
-- only hidden or faded out (v9 test: F5 kept saying "close the menu first" after leaving a Crystal Monument),
-- so being in the viewport alone is not enough.
local function anyInViewport(className)
    for _, w in ipairs(FindAllOf(className) or {}) do
        if w:IsValid()
            and safe(function() return w:IsInViewport() end) == true
            and safe(function() return w:IsVisible() end) == true
            and (safe(function() return w:GetRenderOpacity() end) or 1) > 0.01 then
            return true
        end
    end
    return false
end

local function onTitleScreen() return anyInViewport("TitleScreenUI_C") end
local function onDeathScreen() return anyInViewport("DieUI_C") end

local function isPaused(worldContext)
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    return gs ~= nil and gs:IsValid() and safe(function() return gs:IsGamePaused(worldContext) end) == true
end

---------------------------------------------------------------- death duck
--
-- About a second after the death animation starts the game pushes the DeathSoundsDuck sound mix (quieter effects);
-- its own Continue pops it before reloading. Sound mix modifiers live in the audio device and survive OpenLevel, so a
-- quickload made while it is pushed kept the effects quieter until a restart (QDAudioTrace, v1.0.1).
-- Popping a mix that is not pushed does nothing, so it is simply popped whenever a death may have pushed it.
-- (v1.0.2 counted pushes with native hooks on GameplayStatics:Push/PopSoundMixModifier; UE4SS could not resolve some
-- calls through those hooks and the game crashed when opening the video options. No native hooks any more.)

local function popDeathDuck(gi)
    local mix = StaticFindObject(DEATH_DUCK_MIX)
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local popped = mix ~= nil and mix:IsValid() and gs ~= nil and gs:IsValid()
        and pcall(function() gs:PopSoundMixModifier(gi, mix) end)
    log("PopSoundMixModifier(DeathSoundsDuck) " .. (popped and "done" or "not possible"))
end

local function validSlot(n)
    if type(n) == "number" and n >= 0 and n <= 9 then return math.floor(n) end
    return nil
end

-- FS_GameInstance_C:GetActiveSaveSlotIndex (Blueprint), falling back to the native FB_SaveSubsystem.
-- Correct in game once a slot is loaded; reads 0 on the title screen after a fresh launch (test T2).
local function activeSlotIndex(gi)
    local n = validSlot(safe(function() return gi:GetActiveSaveSlotIndex() end))
    if n then return n end
    local sub = FindFirstOf("FB_SaveSubsystem")
    if sub ~= nil and sub:IsValid() then
        return validSlot(safe(function() return sub:GetCurrentSaveFileSlot() end))
    end
    return nil
end

-- Windows path of World<N>_Suspend_<k>.sav, from the game's own BlueprintUtils:GetSaveSlotName.
-- Its parameters: build 13464 (SlotIndex, bForceDemoName, bBackup, bSuspend, SuspendIndex); build 13565 added
-- BackupIndex (numbered World<N>_backup_<i>.sav files), and calling with the old argument count fails. Each known
-- argument list is tried until one returns the expected file name; the one that works is remembered.
local SLOT_NAME_CALLS = {
    function(u, slot, k) return u:GetSaveSlotName(slot, false, false, true, k, 0) end,   -- 13565: ..., SuspendIndex, BackupIndex
    function(u, slot, k) return u:GetSaveSlotName(slot, false, false, true, 0, k) end,   -- in case BackupIndex comes first
    function(u, slot, k) return u:GetSaveSlotName(slot, false, false, true, k) end,      -- 13464
}
local slotNameCall = nil
local slotNameErrorsLogged = false

local function suspendPath(slot, k)
    local utils = StaticFindObject("/Script/QueensDomain.Default__BlueprintUtils")
    if utils == nil or not utils:IsValid() then
        log("BlueprintUtils not found")
        return nil
    end
    local expected = "World" .. slot .. "_Suspend_" .. k .. "%.sav$"
    local function try(call)
        local ok, res = pcall(call, utils, slot, k)
        if not ok then return nil, "error: " .. tostring(res) end
        local name = str(res)
        if not name then return nil, "returned no string" end
        local path = name:gsub("^FULLPATH:", "")
        if not path:match(expected) then return nil, "unexpected name " .. name end
        return path
    end
    if slotNameCall then
        local path = try(slotNameCall)
        if path then return path end
    end
    local reasons = {}
    for i, call in ipairs(SLOT_NAME_CALLS) do
        local path, why = try(call)
        if path then
            if slotNameCall ~= call then log("GetSaveSlotName: using argument list #" .. i) end
            slotNameCall = call
            return path
        end
        reasons[#reasons + 1] = "#" .. i .. " " .. why
    end
    if not slotNameErrorsLogged then
        slotNameErrorsLogged = true
        log("GetSaveSlotName failed for slot " .. slot .. ", index " .. k .. ": " .. table.concat(reasons, "; "))
    end
    return nil
end

local function siblingPath(slot, fileName)
    local p = suspendPath(slot, 0)
    if not p then return nil end
    return (p:gsub("World%d+_Suspend_%d+%.sav$", fileName))
end

local function quickSavePath(slot) return siblingPath(slot, "QuickSave_World" .. slot .. ".sav") end

-- The title treats a slot without World<N>.sav as empty and starts a new game, discarding armed suspend files
-- (test T9), so quicksaving and quickloading require a regular (Crystal Monument) save in the
-- slot.
local function hasWorldSave(slot)
    local p = siblingPath(slot, "World" .. slot .. ".sav")
    if p == nil then return false end
    if not isGvas(readFile(p)) then
        log("no readable save at " .. p)
        return false
    end
    return true
end

-- Returns the quicksave bytes for slot, or nil and a short reason.
local function loadableQuickSave(slot)
    local src = quickSavePath(slot)
    local data = src and readFile(src)
    if not isGvas(data) then return nil, "no quicksave for this slot" end
    if not data:find("IsSuspendSave", 1, true) then return nil, "quicksave file is not a suspend save" end
    if not hasWorldSave(slot) then return nil, "save at a Crystal Monument in this slot first" end
    return data
end

-- Copy the quicksave into both suspend files of slot, so whichever the game picks is the quicksave.
local function armSuspendFiles(slot, data)
    for k = 0, 1 do
        local dst = suspendPath(slot, k)
        if not dst then return false, "no suspend path for index " .. k end
        local ok, err = writeFileSafely(dst, data, false)
        if not ok then return false, err end
    end
    return true
end

---------------------------------------------------------------- on-screen messages

-- One mod-owned widget at viewport z-order 10000, above every game screen (HUD, menus, death screen, title).
-- UE 4.27 cannot instantiate UUserWidget itself, so an instance of a tiny game widget (CreditLinkText_C: only a
-- PreConstruct and click handlers for its own button) is created and its root is replaced with a mod CanvasPanel
-- holding a CommonTextBlock in the game's DefaultTextStyle, before the widget is first shown.
-- History: v5 reused MenuButtonHintWidget_C (hides itself without an input binding); v6/v7 placed text inside game
-- widgets, which stayed hidden behind sub-menus such as Status & Inventory and the Bestiary (user test).
local CONTAINER_ASSET = "/Game/UI/Title/CreditLinkText"
local CONTAINER_CLASS = "/Game/UI/Title/CreditLinkText.CreditLinkText_C"
local TEXT_STYLE_CLASS = "/Game/UI/UI_Style/FontStyles/DefaultTextStyle.DefaultTextStyle_C"
local OVERLAY_ZORDER = 10000
local MESSAGE_ANCHOR_Y = 0.12      -- 12 % from the top of the screen (user feedback)
local ESLATE_COLLAPSED = 1
local ESLATE_HIT_TEST_INVISIBLE = 3
local ETEXT_JUSTIFY_CENTER = 1

local overlay = nil              -- { widget = UUserWidget, text = UCommonTextBlock, ownerAddr = number }
local toastGeneration = 0
local toastFailures = 0
local toastBroken = false

local function findClass(path, asset)
    local cls = StaticFindObject(path)
    if (cls == nil or not cls:IsValid()) and asset then
        safe(function() LoadAsset(asset) end)
        cls = StaticFindObject(path)
    end
    if cls == nil or not cls:IsValid() then return nil end
    return cls
end

-- Recreated whenever the PlayerController changes (every level load), so a widget owned by a destroyed
-- controller is never re-added to the viewport.
local function ensureOverlay(pc)
    local pcAddr = safe(function() return pc:GetAddress() end)
    if overlay and overlay.widget:IsValid() and overlay.text:IsValid() and overlay.ownerAddr == pcAddr then
        return overlay
    end
    if overlay and overlay.widget:IsValid() then safe(function() overlay.widget:RemoveFromParent() end) end
    overlay = nil
    local container = findClass(CONTAINER_CLASS, CONTAINER_ASSET)
    local canvasCls = findClass("/Script/UMG.CanvasPanel")
    local textCls = findClass("/Script/CommonUI.CommonTextBlock")
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if not (container and canvasCls and textCls) or lib == nil or not lib:IsValid() then
        error("widget classes not available")
    end
    local w = lib:Create(pc, container, pc)
    if w == nil or not w:IsValid() then error("could not create the message widget") end
    local tree = w.WidgetTree
    local canvas = StaticConstructObject(canvasCls, tree)
    local text = StaticConstructObject(textCls, tree)
    local style = findClass(TEXT_STYLE_CLASS)
    if style then safe(function() text:SetStyle(style) end) end
    safe(function() text:SetJustification(ETEXT_JUSTIFY_CENTER) end)
    local slot = canvas:AddChildToCanvas(text)
    slot:SetAnchors({ Minimum = { X = 0.5, Y = MESSAGE_ANCHOR_Y }, Maximum = { X = 0.5, Y = MESSAGE_ANCHOR_Y } })
    slot:SetAlignment({ X = 0.5, Y = 0.5 })
    slot:SetAutoSize(true)
    tree.RootWidget = canvas
    -- Never take mouse clicks or focus away from the game.
    w:SetVisibility(ESLATE_HIT_TEST_INVISIBLE)
    overlay = { widget = w, text = text, ownerAddr = pcAddr }
    return overlay
end

-- Must run on the game thread. Always logs; shows the text on screen when possible.
local function showMessage(message, ms)
    log("MESSAGE: " .. message)
    if toastBroken then return end
    local ok, err = pcall(function()
        local pc = getPlayerController()
        if not pc then error("no player controller") end
        local o = ensureOverlay(pc)
        if not o.widget:IsInViewport() then o.widget:AddToViewport(OVERLAY_ZORDER) end
        o.text:SetText(FText(message))
        o.text:SetVisibility(ESLATE_HIT_TEST_INVISIBLE)
    end)
    if not ok then
        toastFailures = toastFailures + 1
        log("on-screen message failed: " .. tostring(err))
        if toastFailures >= 5 then toastBroken = true; log("on-screen messages disabled; log only from now on") end
        return
    end
    toastGeneration = toastGeneration + 1
    local gen = toastGeneration
    ExecuteWithDelay(ms or TOAST_MS, function()
        ExecuteInGameThread(function()
            if gen == toastGeneration and overlay and overlay.text:IsValid() then
                safe(function() overlay.text:SetVisibility(ESLATE_COLLAPSED) end)
            end
        end)
    end)
end

---------------------------------------------------------------- unsupported game states

-- Game screens that do not pause the game, so IsGamePaused alone does not catch them (v8 test: F5 was accepted
-- at a Crystal Monument).
local NON_PAUSING_MENUS = { "SaveMenu_C", "SaveTeleportUI_C", "ShopMenu_C", "KeyUseMenu_C", "GameplayModalMenu_C",
                            "DialogueScreen_C" }

-- The Crystal Monument interaction, including the rest animation before its menu appears: FS_PlayerChar_C.Resting.
-- In case the game ever leaves that flag set, it is ignored once it has been set for MONUMENT_STALE_S without a
-- save or teleport menu on screen (counted from the first key press that saw it).
local MONUMENT_STALE_S = 20
local restingSeenAt = nil
local restingStaleLogged = false

local function atMonument(pawn)
    if safe(function() return pawn.Resting end) ~= true then
        restingSeenAt = nil
        restingStaleLogged = false
        return false
    end
    if anyInViewport("SaveMenu_C") or anyInViewport("SaveTeleportUI_C") then
        restingSeenAt = os.time()
        return true
    end
    restingSeenAt = restingSeenAt or os.time()
    if os.time() - restingSeenAt < MONUMENT_STALE_S then return true end
    if not restingStaleLogged then
        restingStaleLogged = true
        log("FS_PlayerChar_C.Resting is still set without a Crystal Monument menu; ignoring it")
    end
    return false
end

-- Dying: FS_PlayerChar_C.IsDead (or no health left), from the death animation until the reload spawns a new pawn.
local function isDying(pawn)
    if pawn == nil then return false end
    if safe(function() return pawn.IsDead end) == true then return true end
    local health = safe(function() return pawn.Health end)
    return type(health) == "number" and health <= 0
end

-- Returns a short reason when the player is in a Crystal Monument interaction or a non-pausing menu, else
-- nil.
local function busyReason(pawn)
    if pawn and atMonument(pawn) then return "not while at a Crystal Monument" end
    for _, cls in ipairs(NON_PAUSING_MENUS) do
        if anyInViewport(cls) then
            log("blocked by visible menu " .. cls)
            return "close the menu first"
        end
    end
    return nil
end

---------------------------------------------------------------- quicksave (F5 by default)

local saving = false
local requestCounter = 0

-- The game's own suspend-save block counter, FS_GameInstance_C.SuspendIsBlocked. Places such as boss arenas add to
-- it on entry and subtract on exit, but the game instance lives until the game is closed, so dying or quitting inside
-- such a place leaves the counter off for the rest of the session (seen: 0, -1, -3 on 1.01.00; stuck positive after a
-- boss arena on 1.01.06, which refused F5 everywhere until a restart). A load never places the player in a blocked
-- area, so the value shortly after each load is the "not blocked" level; only a value above it means blocked. A lower
-- value seen later is also not blocked and becomes the new level.
local blockBaseline = 0

local function readBlockCounter(gi)
    local v = safe(function() return gi.SuspendIsBlocked end)
    if type(v) == "number" then return v end
    return nil
end

local function rebaseBlockCounter()
    local gi = getGameInstance()
    local v = gi and readBlockCounter(gi)
    if v == nil then return end
    if v ~= blockBaseline then log(string.format("SuspendIsBlocked is %d after loading (was %d)", v, blockBaseline)) end
    blockBaseline = v
end

local function isSaveBlocked(gi)
    local v = readBlockCounter(gi)
    if v == nil then return false end
    if v < blockBaseline then blockBaseline = v end
    if v > blockBaseline then
        log(string.format("SuspendIsBlocked=%d, unblocked level %d", v, blockBaseline))
        return true
    end
    return false
end

-- Returns gi, slot on success; nil, short reason when quicksaving is not supported right now.
local function checkCanQuickSave()
    local gi = getGameInstance()
    if not gi then return nil, "game not ready" end
    if onTitleScreen() then return nil, "load a slot first" end
    local save = safe(function() return gi.ActiveSaveSlot end)
    if save == nil or not save:IsValid() then return nil, "no active save" end
    local pawn = getPawn()
    if not pawn then return nil, "not in game" end
    if onDeathScreen() or isDying(pawn) then return nil, "not while dead" end
    if safe(function() return gi.InCutscene end) == true then return nil, "not during a cutscene" end
    if isPaused(pawn) then return nil, "close the menu first" end
    local busy = busyReason(pawn)
    if busy then return nil, busy end
    if isSaveBlocked(gi) then return nil, "the game blocks saving here" end
    if safe(function() return gi.SuspendSaveCurrentlyWriting end) == true then return nil, "game is saving, try again" end
    if saving then return nil, "quicksave already in progress" end
    local slot = activeSlotIndex(gi)
    if not slot then return nil, "cannot determine the save slot" end
    if not hasWorldSave(slot) then return nil, "save at a Crystal Monument in this slot first" end
    return gi, slot
end

-- Find the suspend file the game rewrote since `before` was taken. Prefers the index the game marks as
-- written (ActiveSuspendSlot); falls back to whichever of the two files changed.
local function changedSuspendFile(gi, slot, before)
    local save = safe(function() return gi.ActiveSaveSlot end)
    local marked = save and safe(function() return save.ActiveSuspendSlot end)
    local order = (marked == 1) and { 1, 0 } or { 0, 1 }
    for _, k in ipairs(order) do
        local src = suspendPath(slot, k)
        local data = src and readFile(src)
        if isGvas(data) and data ~= before[k] then return src, data end
    end
    return nil
end

local function finishQuickSave(id, slot, before, waited)
    ExecuteInGameThread(function()
        local gi = getGameInstance()
        local writing = gi == nil or safe(function() return gi.SuspendSaveCurrentlyWriting end) == true
        local src, data = nil, nil
        if not writing then src, data = changedSuspendFile(gi, slot, before) end
        if not src then
            if waited >= SAVE_TIMEOUT_MS then
                saving = false
                log(string.format("QUICKSAVE #%d FAILED: no suspend file of slot %d changed within %d s"
                    .. " (SuspendIsBlocked=%s, unblocked level %d)", id, slot, SAVE_TIMEOUT_MS // 1000,
                    tostring(gi and readBlockCounter(gi)), blockBaseline))
                showMessage("Quicksave failed")
                return
            end
            ExecuteWithDelay(POLL_MS, function() finishQuickSave(id, slot, before, waited + POLL_MS) end)
            return
        end
        -- Read twice, one poll apart, so a file still being written is not copied.
        ExecuteWithDelay(POLL_MS, function()
            ExecuteInGameThread(function()
                local again = readFile(src)
                if again ~= data then
                    finishQuickSave(id, slot, before, waited + POLL_MS)
                    return
                end
                saving = false
                local dst = quickSavePath(slot)
                local ok, err = false, "no quicksave path"
                if dst then ok, err = writeFileSafely(dst, data, true) end
                if ok then
                    log(string.format("QUICKSAVE #%d OK: slot %d (title slot %d), from %s, %d bytes -> %s",
                        id, slot, slot + 1, src:match("[^/\\]+$"), #data, dst))
                    showMessage(string.format("Quicksave saved - Slot %d", slot + 1))
                else
                    log(string.format("QUICKSAVE #%d FAILED while copying: %s", id, err))
                    showMessage("Quicksave failed")
                end
            end)
        end)
    end)
end

local function quickSave()
    ExecuteInGameThread(function()
        local gi, slotOrWhy = checkCanQuickSave()
        if not gi then
            log("QUICKSAVE refused: " .. slotOrWhy)
            showMessage("Can't quicksave: " .. slotOrWhy)
            return
        end
        local slot = slotOrWhy
        -- Remember both suspend files so the one the game rewrites can be recognised.
        local before = { [0] = readFile(suspendPath(slot, 0) or ""), [1] = readFile(suspendPath(slot, 1) or "") }
        requestCounter = requestCounter + 1
        local id = requestCounter
        saving = true
        log(string.format("QUICKSAVE #%d requested for slot %d (GI_WriteSuspendSaveImmediately)", id, slot))
        if not pcall(function() gi:GI_WriteSuspendSaveImmediately(false) end) then
            saving = false
            log(string.format("QUICKSAVE #%d FAILED: could not call GI_WriteSuspendSaveImmediately", id))
            showMessage("Quicksave failed")
            return
        end
        finishQuickSave(id, slot, before, 0)
    end)
end

---------------------------------------------------------------- title slot, finished loads, death screen

local loadPending = false
local pendingLoadedSlot = nil   -- slot whose quicksave was armed; confirmed after the next load (onLoadFinished)
local popDuckAfterLoad = false  -- a quickload during the death animation can run before the game pushes the duck

-- The slot highlighted in the title's Play list: TitleScreenUI_C.FocusedSaveSlot (0-based, as SaveSlotFocused), but
-- only while that slot's widget really has focus or the mouse, so a slot highlighted on an earlier visit or the
-- field's starting value is never used. Returns the slot or nil and logs what it saw.
local function titleFocusedSlot()
    for _, ui in ipairs(FindAllOf("TitleScreenUI_C") or {}) do
        if ui:IsValid() and safe(function() return ui:IsInViewport() end) == true then
            local slot = validSlot(safe(function() return ui.FocusedSaveSlot end))
            local w = slot and safe(function() return ui["SaveSlotWidget_" .. slot] end)
            if w and w:IsValid() then
                local shown = safe(function() return w:IsVisible() end) == true
                local focus = safe(function() return w:HasFocusedDescendants() end) == true
                    or safe(function() return w:HasKeyboardFocus() end) == true
                    or safe(function() return w:IsHovered() end) == true
                log(string.format("title: FocusedSaveSlot=%s visible=%s focused=%s", tostring(slot), tostring(shown),
                    tostring(focus)))
                if shown and focus then return slot end
            else
                log("title: FocusedSaveSlot=" .. tostring(safe(function() return ui.FocusedSaveSlot end)))
            end
        end
    end
    return nil
end

-- Runs a little after every finished load (the game's own, ours, Continue after death, a slot from the title).
local function onLoadFinished()
    local gi = getGameInstance()
    if not gi then return end
    -- The block counter's value now is the "not blocked" level (see isSaveBlocked).
    rebaseBlockCounter()
    if popDuckAfterLoad then
        popDuckAfterLoad = false
        popDeathDuck(gi)
    end
    if configNotice and getPawn() then
        showMessage(configNotice, CONFIG_NOTICE_MS)
        configNotice = nil
    end
    local slot = pendingLoadedSlot
    if slot == nil then return end
    pendingLoadedSlot = nil
    local isSuspend = safe(function() return gi.ActiveSaveSlot.IsSuspendSave end)
    log(string.format("load finished: slot %s, IsSuspendSave=%s (quicksave armed for slot %d)",
        tostring(activeSlotIndex(gi)), tostring(isSuspend), slot))
    if activeSlotIndex(gi) == slot and isSuspend == true then
        ExecuteWithDelay(1500, function()
            ExecuteInGameThread(function() showMessage(string.format("Quicksave loaded - Slot %d", slot + 1)) end)
        end)
    end
end

-- PlayerController:ClientRestart is native and runs when the controller takes over the new pawn, once the level of a
-- load is up. Unlike a Blueprint hook it costs nothing when other functions run.
local LOAD_HOOK = "/Script/Engine.PlayerController:ClientRestart"
local LOAD_SETTLE_MS = 2000

local function onClientRestart()
    ExecuteWithDelay(LOAD_SETTLE_MS, function() ExecuteInGameThread(onLoadFinished) end)
end

-- The death screen (DieUI_C) is created when it appears; its buttons follow a little later.
local DEATH_SCREEN_CLASS = "/Game/UI/Menus/DieUI.DieUI_C"
local DEATH_HINT_DELAY_MS = 2500

local function showDeathHint()
    if loadPending or not onDeathScreen() then return end
    local gi = getGameInstance()
    local slot = gi and activeSlotIndex(gi)
    if slot and loadableQuickSave(slot) then
        showMessage(LOAD_KEY .. " (twice): continue from quicksave", DEATH_HINT_MS)
    end
end

local function registerTriggers()
    if pcall(RegisterHook, LOAD_HOOK, onClientRestart) then
        log("load trigger: " .. LOAD_HOOK)
    else
        log("could not hook " .. LOAD_HOOK .. "; no boss arena fix and no 'Quicksave loaded' message")
    end
    local ok = pcall(NotifyOnNewObject, DEATH_SCREEN_CLASS, function()
        ExecuteWithDelay(DEATH_HINT_DELAY_MS, function() ExecuteInGameThread(showDeathHint) end)
    end)
    if not ok then log("could not watch for " .. DEATH_SCREEN_CLASS .. "; no death screen hint") end
end

---------------------------------------------------------------- quickload (F9 by default)

local confirmToken = nil

local function quickLoadOnTitle(gi)
    local slot = titleFocusedSlot()
    if not slot then
        showMessage("Choose Play and highlight a slot, then press " .. LOAD_KEY)
        return
    end
    local data, why = loadableQuickSave(slot)
    if not data then
        log(string.format("QUICKLOAD refused for slot %d: %s", slot, why))
        showMessage(string.format("Slot %d: %s", slot + 1, why))
        return
    end
    local ok, err = armSuspendFiles(slot, data)
    if not ok then
        log("QUICKLOAD FAILED: " .. err)
        showMessage("Quickload failed")
        return
    end
    pendingLoadedSlot = slot
    log(string.format("QUICKLOAD armed on title: slot %d (title slot %d)", slot, slot + 1))
    showMessage(string.format("Quicksave ready - select Slot %d to load it", slot + 1), 4000)
end

local function quickLoadInGame(gi)
    local pawn = getPawn()
    local dead = onDeathScreen()
    if not pawn and not dead then showMessage("Can't quickload: not in game") return end
    if not dead then
        if safe(function() return gi.InCutscene end) == true then showMessage("Can't quickload: not during a cutscene") return end
        if pawn and isPaused(pawn) then showMessage("Can't quickload: close the menu first") return end
        local busy = busyReason(pawn)
        if busy then showMessage("Can't quickload: " .. busy) return end
    end
    if loadPending then return end
    if saving then showMessage("Can't quickload: quicksave in progress") return end
    if safe(function() return gi.SuspendSaveCurrentlyWriting end) == true then
        showMessage("Can't quickload: game is saving, try again")
        return
    end
    local slot = activeSlotIndex(gi)
    if not slot then showMessage("Can't quickload: cannot determine the save slot") return end
    local data, why = loadableQuickSave(slot)
    if not data then
        log(string.format("QUICKLOAD refused for slot %d: %s", slot, why))
        showMessage("Can't quickload: " .. why)
        return
    end

    -- First press only asks for confirmation; the second press within CONFIRM_MS loads.
    if confirmToken == nil then
        local token = {}
        confirmToken = token
        showMessage("Press " .. LOAD_KEY .. " again to load quicksave", CONFIRM_MS)
        ExecuteWithDelay(CONFIRM_MS, function() if confirmToken == token then confirmToken = nil end end)
        return
    end
    confirmToken = nil

    -- Keep the game's 120 s suspend loop from overwriting the armed files before the reload reads them.
    safe(function() gi:CancelSuspendSaveLoop() end)
    local ok, err = armSuspendFiles(slot, data)
    if not ok then
        safe(function() gi:StartSuspendSaveLoop() end)
        log("QUICKLOAD FAILED: " .. err)
        showMessage("Quickload failed")
        return
    end
    loadPending = true
    local dying = not dead and isDying(pawn)
    log(string.format("QUICKLOAD in game: slot %d armed%s", slot,
        dead and " (death screen)" or dying and " (death animation)" or ""))
    pendingLoadedSlot = slot
    -- Like the game's own Continue, remove the death duck before reloading.
    if dead or dying then
        popDeathDuck(gi)
        popDuckAfterLoad = true
    end
    -- The same two calls the title screen makes when a slot is selected (observed with a logging probe):
    --   FS_GameInstance_C:ForceLoadNewSlot(false, 0)  loads the active slot from disk (suspend files preferred) and
    --                                                 makes it the active save;
    --   GameplayStatics:OpenLevel(ctx, SaveLevel, true, "")  starts the level load.
    -- (v5 used Load Game(false); it returned without doing anything.)
    local loaded = pcall(function() gi:ForceLoadNewSlot(false, 0) end)
    local save = loaded and safe(function() return gi.ActiveSaveSlot end)
    local isSuspend = save and safe(function() return save.IsSuspendSave end)
    local level = save and str(safe(function() return save.SaveLevel end))
    if not loaded or not level or level == "" or level == "None" then
        loadPending = false
        pendingLoadedSlot = nil
        -- Undo: remove the armed files (the game's own deletion) and restart its loop. If ForceLoadNewSlot did run,
        -- the active save object now holds the disk state while the world does not; the log says so.
        safe(function() gi:GI_DeleteSuspendSaves(false, true) end)
        safe(function() gi:StartSuspendSaveLoop() end)
        log(string.format("QUICKLOAD FAILED: ForceLoadNewSlot %s, SaveLevel=%s", loaded and "ran" or "could not be called",
            tostring(level)))
        showMessage(loaded and "Quickload failed - quit to title and reload the slot" or "Quickload failed")
        return
    end
    log(string.format("QUICKLOAD: active save IsSuspendSave=%s, opening level %s", tostring(isSuspend), level))
    if isSuspend ~= true then
        pendingLoadedSlot = nil
        log("QUICKLOAD WARNING: the game did not pick the armed suspend file; the level loads from the Crystal Monument save")
    end
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local opened = gs ~= nil and gs:IsValid() and pcall(function() gs:OpenLevel(gi, FName(level), true, "") end)
    if not opened then
        loadPending = false
        pendingLoadedSlot = nil
        log("QUICKLOAD FAILED: OpenLevel could not be called")
        showMessage("Quickload failed - quit to title and reload the slot")
        return
    end
    -- The reload replaces the world; clear the flag once it has had time to start.
    ExecuteWithDelay(10000, function() loadPending = false end)
end

local function quickLoad()
    ExecuteInGameThread(function()
        local gi = getGameInstance()
        if not gi then log("QUICKLOAD refused: game instance not found") return end
        if onTitleScreen() then quickLoadOnTitle(gi) else quickLoadInGame(gi) end
    end)
end

local function bindHotkey(hotkey, fn)
    if #hotkey.mods > 0 then RegisterKeyBind(hotkey.key, hotkey.mods, fn) else RegisterKeyBind(hotkey.key, fn) end
end
bindHotkey(HOTKEYS.QuickSave, quickSave)
bindHotkey(HOTKEYS.QuickLoad, quickLoad)
registerTriggers()

-- Release builds add VERSION.txt next to Scripts/.
local function readVersion()
    for _, path in ipairs(modFilePaths("VERSION.txt")) do
        local v = (readFile(path) or ""):match("QDQuickSave%s+(%S+)")
        if v then return v end
    end
    return "dev"
end
local releaseVersion = readVersion()
log(string.format("QDQuickSave %s loaded: %s quicksave, %s (twice) quickload in game or on the death screen,"
    .. " %s on the title for the highlighted slot", releaseVersion, SAVE_KEY, LOAD_KEY, LOAD_KEY))
