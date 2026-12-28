-- UE4SS 4.0.0. This mod uses a private, local mailbox supplied by the launcher.
local mailbox = os.getenv("PUKEY_MCP_DIR")
if not mailbox or mailbox == "" then return end

-- The launcher copies these modules next to this file.
local gameTexts = require("game_texts")
local readCatalog = require("game_catalog")

-- Minimal JSON encoder: the mod runs without external Lua libraries.
local function quote(value)
    return '"' .. value:gsub('[%z\1-\31\\"]', function(c)
        if c == '"' or c == '\\' then return '\\' .. c end
        return string.format("\\u%04x", c:byte())
    end) .. '"'
end

-- Keys are sorted so that equal states always produce equal text; current() relies on this.
local function json(value)
    if type(value) == "string" then return quote(value) end
    if type(value) == "number" or type(value) == "boolean" then return tostring(value) end
    if value == nil then return "null" end
    local out = {}
    if value[1] ~= nil or next(value) == nil then
        for i, item in ipairs(value) do out[i] = json(item) end
        return "[" .. table.concat(out, ",") .. "]"
    end
    for key, item in pairs(value) do out[#out + 1] = quote(key) .. ":" .. json(item) end
    table.sort(out)
    return "{" .. table.concat(out, ",") .. "}"
end

-- Unreal objects can be destroyed at any time, so check them before every use.
local function valid(object)
    return object and object:IsValid()
end

-- First live instance of a class, whether or not it is on screen.
local function find(class)
    local object = FindFirstOf(class)
    if valid(object) then return object end
end

local function widget(class)
    -- FindFirstOf can return an inactive leftover instance, so prefer one that is really on screen.
    for _, item in ipairs(FindAllOf(class) or {}) do
        if valid(item) and item:IsInViewport() then
            local ok, visibility = pcall(function() return item:GetVisibility() end)
            if not ok or type(visibility) ~= "number" then
                if item:IsVisible() then return item end
            elseif visibility ~= 1 and visibility ~= 2 then
                return item
            end
        end
    end
    return nil
end

-- Build a function that injects one of the game's own input actions, or nil if unavailable.
local function inputAction(name)
    local input = find("EnhancedInputLocalPlayerSubsystem")
    local action = StaticFindObject("/Game/Bacchus/Gameplay/Input/" .. name .. "." .. name)
    if input and valid(action) then
        return function()
            input:InjectInputVectorForAction(action, {X = 1.0, Y = 0.0, Z = 0.0}, {}, {})
        end
    end
end

-- Convert Unreal text to a Lua string of at most 200 characters.
local function text(value)
    local valueText = value:ToString()
    local cut = utf8.offset(valueText, 201)
    return cut and valueText:sub(1, cut - 1) or valueText
end

-- Drunkenness and limit of one drinker.
local function stats(drinker)    if not valid(drinker) or not valid(drinker.DrinkerStatus) then return nil end
    local status = drinker.DrinkerStatus
    return {
        alcohol = status.AlcoholCurrent, max_alcohol = status.AlcoholMax, tp = status.TotalTP,
        busted = status.bBusted or nil,
    }
end

-- Who busted this round. Phase 0 means the round has not started, so nothing counts yet.
local function roundResult(game, phase)
    if not valid(game) then return nil end
    if type(phase) ~= "number" then
        local okPhase, value = pcall(function() return game.CurrentPhase end)
        if not okPhase then return nil end
        phase = value
    end
    if type(phase) ~= "number" or phase == 0 then return nil end
    local player, opponent = stats(game.Player), stats(game.Bartender)
    if not player or not opponent then return nil end
    if player.busted and opponent.busted then return "draw" end
    if player.busted and not opponent.busted then return "loss" end
    if opponent.busted and not player.busted then return "win" end
end

local function rounded(number)
    return math.floor(number + 0.5)
end

-- When the start screen may be asked to continue, by os.time(); nil until it has been seen.
local bootReadyAt

local function fullName(object)
    local ok, name = pcall(function() return object:GetFullName() end)
    if ok and type(name) == "string" then return name end
    return ""
end

-- UMG labels are usually HitTestInvisible, so IsVisible() is too strict for text.
-- ESlateVisibility: 1 is Collapsed and 2 is Hidden; every other value is drawn.
local function shown(object)
    local ok, visibility = pcall(function() return object:GetVisibility() end)
    if ok and type(visibility) == "number" then return visibility ~= 1 and visibility ~= 2 end
    local okVisible, visible = pcall(function() return object:IsVisible() end)
    return okVisible and visible or false
end

-- Text of one label with whitespace collapsed, at most 40 characters.
local function labelText(widget)
    local ok, value = pcall(function() return widget:GetText() end)
    if not ok or value == nil then return nil end
    local okText, line = pcall(function() return value:ToString() end)
    if not okText or type(line) ~= "string" then return nil end
    line = line:gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
    if line == "" then return nil end
    local cut = utf8.offset(line, 41)
    return cut and line:sub(1, cut - 1) or line
end

-- Whether a game label equals one of the texts in a game_texts.lua entry, ignoring case and extra whitespace.
-- Only ASCII letters are lowered, so the bytes of Chinese and Japanese text stay intact.
local function sameText(label, texts)
    local function normalize(value)
        value = value:gsub("\194\160", " "):gsub("\227\128\128", " ") -- no-break and ideographic spaces
        value = value:gsub("[ \t\r\n]+", " "):gsub("^ ", ""):gsub(" $", "")
        return (value:gsub("[A-Z]", function(c) return string.char(c:byte() + 32) end))
    end
    if type(label) ~= "string" then return false end
    label = normalize(label)
    for _, expected in ipairs(texts) do
        if label == normalize(expected) then return true end
    end
    return false
end

-- First label found in a widget or its children, searched a few levels deep.
local function childText(widget, depth)
    local own = labelText(widget)
    if own then return own end
    if (depth or 0) >= 3 then return nil end
    local okCount, count = pcall(function() return widget:GetChildrenCount() end)
    if not okCount or type(count) ~= "number" then return nil end
    for index = 0, math.min(count - 1, 4) do
        local okChild, child = pcall(function() return widget:GetChildAt(index) end)
        if okChild and valid(child) then
            local found = childText(child, (depth or 0) + 1)
            if found then return found end
        end
    end
    return nil
end

local TEXT_CLASSES = {"TextBlock", "RichTextBlock", "BCS_FitTextBlock"}

-- Every label drawn inside one panel, in tree order, without knowing field names.
local function textsIn(panel, limit)
    local out = {}
    local name = fullName(panel)
    local root = name:match("^%S+%s+(.-)$") or name
    if root == "" then return out end
    local maximum = limit or 10
    for _, class in ipairs(TEXT_CLASSES) do
        for _, item in ipairs(FindAllOf(class) or {}) do
            if #out >= maximum then return out end
            if valid(item) and shown(item) then
                local label = labelText(item)
                if label and fullName(item):find(root, 1, true) then table.insert(out, label) end
            end
        end
    end
    return out
end

-- The clickable button inside a small wrapper widget such as WB_MainGame_HandCheckButton_C.
-- HUD wrappers are drawn inside the main panel, so IsInViewport is false for them; fall back to
-- a plain lookup and rely on the visibility check instead.
local function wrapper(panelClass)
    return widget(panelClass) or (function()
        local panel = find(panelClass)
        if panel and shown(panel) then return panel end
    end)()
end

local function pressable(panelClass)
    local panel = wrapper(panelClass)
    if not panel then return nil end
    for _, field in ipairs({"Button", "OpenButton", "NavButton", "SkipButton", "Base"}) do
        local ok, value = pcall(function() return panel[field] end)
        if ok and valid(value) then return value end
    end
    return nil
end

-- First button drawn inside a panel, for wrappers whose field name is unknown.
local function buttonIn(panelClass)
    local panel = wrapper(panelClass)
    if not panel then return nil end
    local name = fullName(panel)
    local root = name:match("^%S+%s+(.-)$") or name
    if root == "" then return nil end
    local fallback = nil
    for _, item in ipairs(FindAllOf("Button") or {}) do
        local path = valid(item) and fullName(item) or ""
        if path:find(root, 1, true) then
            if shown(item) then return item end
            fallback = fallback or item
        end
    end
    return fallback
end

-- UMG buttons in this build do not always expose OnButtonClicked, so try the delegate first.
local function press(button)
    return function()
        local ok = pcall(function() button.OnClicked:Broadcast() end)
        if not ok then pcall(function() button:OnButtonClicked() end) end
    end
end

-- Function that opens the hand panel through its button inside the given owner panel, or nil
-- while that button cannot be clicked. Broadcasting OnClicked does nothing here: the game opens
-- the panel from the button's own HandleClicked. Matching by owner path also skips the widget
-- templates, which have the same class but are never drawn.
local function handOpener(owner)
    local root = fullName(owner):match("^%S+%s+(.+)$")
    for _, button in ipairs(FindAllOf("WB_MainGame_HandCheckButton_C") or {}) do
        if root and valid(button) and fullName(button):find(root .. ".", 1, true) and shown(button) then
            local ok, enabled = pcall(function() return button.OpenButton:GetIsEnabled() end)
            if ok and enabled then return function() button:HandleClicked() end end
        end
    end
end

-- State kept between snapshots, because the game does not expose it directly.
local lockedOffer
local glassLayout
-- Traces of card targeting left behind by an earlier card (seen after Demon's Blessing): glasses with
-- the flag still set and the Return button. Also when the last card was played. See staleTargeting.
local staleTargets, cardPlayedAt = {}, 0
local interactionUntil = 0
local lastRoomInteraction
local choiceUntil = 0
local drawJourney = false
local lastDrawKey
local coinWatch
local lastCoinResult
-- The last key picked up from the table and until when the game may take to react.
local keyPick

-- Watch the spinning coin and tell the client when the wanted side comes up, by writing coin-ready.txt.
-- The game ignores the coin's events when they are called from here and reacts only to a real key, so the
-- client presses Enter at that moment. The side that lands is the one the animation shows then. The signal
-- is given when the side appears, which leaves the longest time to press. Gives up after four seconds.
local function watchCoin(coin, front)
    local state = {deadline = os.time() + 4}
    coinWatch = state
    local handle, last
    handle = LoopInGameThreadWithDelay(8, function()
        if coinWatch ~= state or not valid(coin) or not coin:IsInViewport() or not shown(coin)
            or os.time() >= state.deadline then
            CancelDelayedAction(handle)
            return
        end
        local ok, face = pcall(function() return coin["IsCurrentFront?"](coin) end)
        if not ok or type(face) ~= "boolean" then return end
        if last ~= nil and last ~= face and face == front then
            CancelDelayedAction(handle)
            local signal = io.open(mailbox .. "/coin-ready.txt", "w")
            if signal then signal:close() end
        end
        last = face
    end)
end

-- The running story command that waits until the player picks up the keys Femme gives back, with the
-- keys still on the table. Both are nil when no such command is waiting.
local function waitingKeys(selection)
    if not valid(selection) then return nil end
    for _, command in ipairs(FindAllOf("BCS_ChobiCommand_WaitPickKeyItems") or {}) do
        if valid(command) and valid(command.SelectionSubsystem) then
            local keys = {}
            selection.RegisteredActors:ForEach(function(key)
                local actor = key:get()
                -- Glasses use the same selection, so they are left out.
                if valid(actor) and not fullName(actor):match("^%S*Glass") then keys[#keys + 1] = actor end
            end)
            if #keys > 0 then
                table.sort(keys, function(a, b) return fullName(a) < fullName(b) end)
                return command, keys
            end
        end
    end
end

-- Name and effect descriptions of one of the opponent's rules.
local function readRule(asset, library)
    if not valid(asset) then return nil end
    local rule = {name = text(asset.ItemName), effects = {}}
    if valid(library) then
        local descriptions = {}
        pcall(function()
            asset.SkillDataMap:ForEach(function(key, value)
                local ok, effect = pcall(function() return text(library:GetSkillDescriptionMain(value:get(), 0)) end)
                if ok and effect ~= "" then descriptions[#descriptions + 1] = {key = key:get(), text = effect} end
            end)
        end)
        table.sort(descriptions, function(a, b) return a.key < b.key end)
        for _, effect in ipairs(descriptions) do rule.effects[#rule.effects + 1] = effect.text end
    end
    return rule
end

-- Whether the soul of a point has already been swallowed. The point keeps its data until the room
-- is loaded again, so the soul subsystem is asked instead. A soul that was only declined stays.
local function soulTaken(point, soulID)
    local taken = false
    pcall(function()
        local souls = find("BCS_SoulSubsystem")
        if not souls then return end
        -- One-time souls cannot be acquired twice. Repeatable ones can, but leave their point.
        taken = (souls:IsSoulAcquired(soulID) and not souls:CanAcquireSoul(soulID))
            or not valid(souls:GetAssignedSoul(point))
    end)
    return taken
end

-- What an exploration point holds right now: whether there is anything at all, and its soul if any.
local function readPoint(actor)
    local isReward = false
    pcall(function() isReward = actor:GetClass():GetFName():ToString() == "BP_InteractObjectReward_C" end)
    -- Rabbits are a different class: they are hidden while there is nothing to find.
    if not isReward then return true, nil, true end
    local filled, soul = true, nil
    pcall(function()
        local reward, effects = actor.InteractPointData, 0
        reward.RewardEffects:ForEach(function() effects = effects + 1 end)
        -- bIsInteracted is no use here: it is also set by declining a soul that stays available.
        filled = effects > 0
        if filled and text(reward.SoulID) ~= "None" then
            soul = {id = text(reward.SoulID), name = text(reward.RewardChoiceTitle),
                effect = text(reward.RewardChoiceDescriptionSub), cost = reward.RequiredCoin}
            if soulTaken(actor.InteractPointID, reward.SoulID) then filled = false end
        end
    end)
    return filled, soul, false
end

local function rememberCoinResult(widget, round, turn)
    lastCoinResult = {face = widget.IsFront and "front" or "back", round = round, turn = turn}
    return lastCoinResult
end

-- While the hand is shown no card is waiting for a target, so a flag or Return button present now is
-- a leftover and must not make the next drinking selection look like a card target.
local function staleTargeting(trickReturn, board)
    local stale = {}
    if trickReturn then stale[fullName(trickReturn)] = true end
    pcall(function()
        board.GlassesOnBoard:ForEach(function(_, item)
            local glass = item:get()
            if valid(glass) and glass.WaitSelectForSkill == true then stale[fullName(glass)] = true end
        end)
    end)
    return stale
end

-- Give each glass a left-to-right number that stays stable for the whole turn.
local function numberGlasses(glasses, boardKey, round, turn)
    if not glassLayout or glassLayout.board ~= boardKey
        or glassLayout.round ~= round or glassLayout.turn ~= turn then
        glassLayout = {board = boardKey, round = round, turn = turn, positions = {}}
    end
    local positions = glassLayout.positions
    local complete, hasNew = true, false
    for _, glass in ipairs(glasses) do
        if glass.index < 0 then complete = false end
        if not positions[glass.key] then hasNew = true end
    end
    -- Unreal's display indices run from screen right to left. After selection some become -1.
    table.sort(glasses, function(a, b)
        if a.index ~= b.index then return a.index > b.index end
        return a.key < b.key
    end)
    if hasNew and (complete or next(positions) == nil) then
        positions = {}
        for i, glass in ipairs(glasses) do positions[glass.key] = i end
        glassLayout.positions = positions
    end
    local nextPosition = 0
    for _, position in pairs(positions) do nextPosition = math.max(nextPosition, position) end
    for _, glass in ipairs(glasses) do
        if not positions[glass.key] then
            nextPosition = nextPosition + 1
            positions[glass.key] = nextPosition
        end
        glass.position = positions[glass.key]
    end
    table.sort(glasses, function(a, b) return a.position < b.position end)
end

-- Describe one hand card, with its level, threshold and effects at the current rank.
local function cardDetails(item, index, progress, library)
    local identity = fullName(item)
    local card = {
        index = index, name = text(item.ItemName), required_alcohol = item.RequiredAlcohol,
        threshold_is_percent = item.bRequiredAlcoholIsPercentage == true,
        sealed = item.bIsSealed == true, target = identity:match("([^%.]+)$"),
    }
    if valid(library) and valid(progress) then
        local ok, level, required = pcall(function()
            return library:GetEffectiveTrickRank(progress, item),
                library:GetEffectiveTrickRequiredAlcohol(progress, item)
        end)
        if ok and type(required) == "number" then card.required_alcohol = required end
        if ok and type(level) == "number" then
            card.level = level + 1
            local effects = {}
            pcall(function()
                item.SkillDataMap:ForEach(function(key, value)
                    local success, description = pcall(function()
                        return text(library:GetSkillDescriptionMain(value:get(), level))
                    end)
                    if success and description ~= "" then
                        effects[#effects + 1] = {key = key:get(), description = description}
                    end
                end)
            end)
            table.sort(effects, function(a, b) return a.key < b.key end)
            if #effects > 0 then
                card.effects = {}
                for _, effect in ipairs(effects) do
                    card.effects[#card.effects + 1] = effect.description
                end
            end
        end
    end
    return card
end

local discardLockedUntil = 0

-- Fill in the discard screen: mark or unmark cards, then confirm.
local function discardState(data, add, panel, progress, library, locked)
    data.scene = "discard"
    data.cards = {}
    local selection = panel.DiscardSelection
    if not valid(selection) then return end
    data.discard_required = selection:GetRequiredCount()
    data.discard_selected = selection:GetSelectedCount()
    data.discard_remaining = math.max(0, data.discard_required - data.discard_selected)
    local canAct = not locked and not panel:IsMenuInputLocked() and os.time() >= discardLockedUntil
    data.discard_can_confirm = canAct and selection:CanConfirm()
    local selectedIndices = {}
    selection.AvailableItems:ForEach(function(index, wrapper)
        local item = wrapper:get()
        if not valid(item) then return end
        local entry = cardDetails(item, index, progress, library)
        entry.selected = selection:IsSelected(item) == true
        if entry.selected then selectedIndices[#selectedIndices + 1] = tostring(index) end
        data.cards[#data.cards + 1] = entry
        if canAct and (entry.selected or data.discard_remaining > 0) then
            local id = "toggle_discard_" .. index
            local label = string.format("card %d (%s)", index, entry.name)
            entry.toggle_action_id = id
            add(id, (entry.selected and "Keep " or "Mark for discard: ") .. label, function()
                selection:Toggle(item)
                if selection:IsSelected(item) == entry.selected then
                    return "The game did not change the discard mark of this card."
                end
                panel:RefreshDiscardVisuals()
            end)
        end
    end)
    if data.discard_can_confirm then
        add("confirm_discard", "Discard marked cards: " .. table.concat(selectedIndices, ", "), function()
            local confirmed = panel:ConfirmDiscard()
            if confirmed == false then return "The game did not accept the discard." end
            discardLockedUntil = os.time() + 2
        end)
    end
end

-- Read the whole visible game state and the actions that are legal right now.
-- Returns the state and a table of handlers by action id; only these handlers can be executed.
-- Branches are ordered by priority: the panel that covers the others is checked first.
local function snapshot()
    local data = {scene = "loading", actions = {}}
    local handlers, actionSlots = {}, {}
    -- Register an action; adding the same id again replaces the earlier entry.
    local function add(id, label, callback)
        local slot = actionSlots[id] or (#data.actions + 1)
        actionSlots[id] = slot
        data.actions[slot] = {id = id, label = label}
        handlers[id] = callback
    end

    -- The always-on HUD is read before any scene branch: coins, hand and the challenge bonus are
    -- wanted during card choice and cup choice too, and those branches return early.
    local mainPanel = widget("WB_MainGame_C")
    local locked = (function()
        local lockSubsystem = find("BCS_InputLockSubsystem")
        return lockSubsystem and lockSubsystem:IsInputLocked() or false
    end)()
    if mainPanel then
        -- Rules as drawn on the HUD; the subsystem data read later is more precise.
        local okRule, ruleName, secondRule = pcall(function()
            local panel = mainPanel.CurrentFamRule
            return labelText(panel.TextBlock_SkillName),
                shown(panel.TextBlock_SkillName2) and labelText(panel.TextBlock_SkillName2) or nil
        end)
        if okRule and ruleName then data.rule = ruleName end
        if okRule and secondRule and not sameText(secondRule, gameTexts.empty_label) and secondRule ~= ruleName then
            data.second_rule = secondRule
        end
        local okCoin, coin = pcall(function() return mainPanel.WB_Coin end)
        if okCoin and valid(coin) then
            local okText, value = pcall(function() return coin.Money_text:GetText():ToString() end)
            if okText and tonumber(value) then data.coins = tonumber(value) end
        end
    end
    -- Candles are the lives of the story; the game calls them LP. A lost match costs one.
    local lifeProgress = find("BCS_PlayerProgressSubsystem")
    if lifeProgress then
        local okLives, current, most = pcall(function() return lifeProgress.CurrentLP, lifeProgress.CurrentMaxLP end)
        if okLives and type(current) == "number" and type(most) == "number" then
            data.candles = {current = current, max = most}
        end
    end
    -- These panels are children of the HUD, so IsInViewport is false even when they are drawn.
    local bonusPanel = find("WB_MainGame_DrinkDeckBonus_C")
    if bonusPanel and shown(bonusPanel) then data.bonus = textsIn(bonusPanel, 8) end
    -- The hand panel covers the table, so closing it is the only action offered.
    -- A closed panel can linger in memory, hence the on-screen check in widget().
    local handPanel = widget("WB_MainGame_HandCheck_C")
    if handPanel then
        data.scene = "hand_check"
        data.hand = textsIn(handPanel, 30)
        data.actions, handlers, actionSlots = {}, {}, {}
        add("close_hand", "Close hand", function() handPanel:OnReturn() end)
        return data, handlers
    end

    -- Menus and startup screens.
    local confirm = widget("WB_Setting_Confirm_C")
    local choices = widget("WB_ChoiseSimple_C")
    local title = widget("WB_Title_C")
    local boot = widget("WB_Boot_C")
    if confirm then
        data.scene = "confirmation"
        data.message = text(confirm.MessageText:GetText())
        return data, handlers
    elseif choices then
        data.scene = "choice"
        if not choices:IsMenuInputLocked() then
            choices.ChoiceButtons:ForEach(function(index, item)
                local button = item:get()
                if valid(button) and button:IsVisible() and button:CanBeNavigated() then
                    -- The buttons ignore click events, so tell the menu's listeners directly. They
                    -- count the options from one, as ChoiceButtons does here. Broadcast() does not
                    -- reach every listener: the menu for talking to Femme ignores it.
                    add("choose_" .. index, text(button.NavText:GetText()), function()
                        local reached = false
                        for _, binding in ipairs(choices.OnChoiceSelected:GetBindings()) do
                            local listener = binding.Object
                            if valid(listener) then
                                listener[binding.FunctionName:ToString()](listener, index)
                                reached = true
                            end
                        end
                        if not reached then return "The menu did not accept the choice yet." end
                    end)
                end
            end)
        end
        return data, handlers
    elseif title then
        data.scene = "title"
        if not title:IsMenuInputLocked() and title.Button_Continue:IsVisible()
            and title.Button_Continue.NavButton:GetIsEnabled() then
            add("continue_game", "Continue game", function()
                title["BndEvt__WB_Title_Button_Continue_K2Node_ComponentBoundEvent_6_OnPressedEvent__DelegateSignature"](title)
            end)
        end
        return data, handlers
    elseif boot then
        data.scene = "boot"
        if valid(boot.SkipButton) and boot.SkipButton:IsSkipAvailable() then
            add("skip_intro", "Skip intro", function() boot.SkipButton:HandleButtonClicked() end)
        else
            -- The warning ignores input for its first half second (MinInputTime) and then waits for
            -- a click forever. So wait before asking, and offer it again if the screen is still there.
            -- An accepted request takes about six seconds, and asking again meanwhile restarts it.
            bootReadyAt = bootReadyAt or os.time() + 2
            if os.time() >= bootReadyAt then
                add("continue_boot", "Continue past the start screen", function()
                    boot:RequestStart()
                    bootReadyAt = os.time() + 10
                end)
            end
        end
        return data, handlers
    end

    local game = find("BCS_MainGameSubsystem")
    local dialogue = find("BCS_DialogueSubsystem")
    -- Pause menu: it covers the room, and its buttons are custom widgets that ignore delegate
    -- calls, so the client closes it with the same Escape key a player would press.
    local gameMenu = widget("WB_GameMenu_C")
    if gameMenu then
        data.scene = "menu"
        data.menu = textsIn(gameMenu, 12)
        add("key_esc", "Close menu", function() end)
        return data, handlers
    end
    -- Card window shown after swallowing a soul. It covers the room until it is confirmed.
    local soulResult = widget("WB_SoulTrickResult_C")
    if soulResult then
        data.scene = "soul_result"
        -- Enter acts on whatever has the focus, which may be a card in the list, so the window's own
        -- method is used.
        if not soulResult:IsMenuInputLocked() then
            add("soul_result_ok", "OK", function() soulResult:Confirm() end)
        end
        return data, handlers
    end
    -- Souls that raise the limit, the hand or the candles show the new stats in another window instead.
    -- Its OK button has the focus, so a real Enter closes it.
    local soulStats = widget("WB_SoulResult_C")
    if soulStats then
        data.scene = "soul_result"
        data.soul_stats = textsIn(soulStats, 12)
        add("key_enter", "OK (Enter)", function() end)
        return data, handlers
    end
    -- Game-over / level-up screen: the run is over until its OK button is pressed.
    local gameOver = widget("WB_GameOver_C")
    if gameOver then
        data.scene = "game_over"
        if roundResult(game) == "loss" then data.match_result = "loss" end
        local gauge = widget("WB_GameOver_Gauge_C")
        if gauge then data.progress = textsIn(gauge, 6) end
        -- The OK dialog appears after the progress gauge; it is confirmed by its own method, since
        -- its button ignores a broadcast click. Enter stays available as a fallback.
        local okDialog = widget("WB_LevelUpOk_C")
        if okDialog and not okDialog:IsMenuInputLocked() then
            add("game_over_ok", "OK", function() okDialog:Confirm() end)
        end
        add("key_enter", "Confirm and return", function() end)
        return data, handlers
    end

    -- Tutorial popups swallow the clicks of the board behind them, so they come first.
    local tutorialPanel = widget("WB_TutorialDialog_C")
    local tutorialButton = widget("WB_TutorialDialogButton_C")
    if tutorialPanel or tutorialButton then
        data.scene = "tutorial"
        if tutorialPanel then
            data.tutorial_text = textsIn(tutorialPanel, 12)
            local root = fullName(tutorialPanel):match("^%S+%s+(.+)$")
            for _, button in ipairs(FindAllOf("WB_TutorialDialogButton_C") or {}) do
                if root and valid(button) and shown(button) and fullName(button):find(root .. ".", 1, true)
                    and (fullName(button):match("%.OkButton$") or sameText(labelText(button.NavText), gameTexts.ok)) then
                    tutorialButton = button
                    break
                end
            end
        end
        if tutorialButton and tutorialButton:CanBeNavigated() then
            add("key_enter", "Close tutorial (Enter)", function() end)
            add("tutorial_ok", "OK", function() tutorialButton:OnButtonClicked() end)
        end
        return data, handlers
    end
    -- The list of collected notes, opened from the room. It covers everything else.
    local notes = widget("WB_TipsList_C")
    if notes then
        data.scene = "notes"
        data.notes = textsIn(notes, 30)
        if not notes:IsMenuInputLocked() then
            add("close_notes", "Close notes", function() notes:OnReturn() end)
        end
        return data, handlers
    end
    local progress = find("BCS_PlayerProgressSubsystem")
    local ruleLibrary
    if game then
        data.scene = "game"
        data.round = game:GetCurrentRoundNumber()
        data.turn = game.CurrentTurn
        data.phase = game.CurrentPhase
        data.player = stats(game.Player)
        data.opponent = stats(game.Bartender)
        if lockedOffer and lockedOffer.round == data.round and lockedOffer.turn == data.turn then
            data.before_shuffle = lockedOffer.drinks
        end
        data.locked = locked
        if progress then
            data.hand_capacity = {
                limit = progress:GetHandLimit(),
                remaining = progress:GetRemainingHandCapacity(),
                overflow = progress:GetHandOverflowCount(),
            }
        end
        for _, key in ipairs({"Coin", "Coins", "Money", "CurrentCoin", "CoinCount"}) do
            local okCoin, coins = pcall(function() return game[key] end)
            if okCoin and type(coins) == "number" then
                data.coins = coins
                break
            end
        end
        if data.phase ~= 0 and data.player and data.opponent then
            data.round_result = roundResult(game, data.phase)
            if data.round_result == "draw" then
                local drawKey = tostring(data.round) .. ":" .. tostring(data.turn)
                if lastDrawKey ~= drawKey then
                    lastDrawKey, drawJourney = drawKey, true
                end
            elseif data.round_result == nil and data.turn == 0 then
                lastDrawKey = nil
            end
            if game:IsPlayingFinalLevelClearedScript() then data.match_result = "win" end
        end
        ruleLibrary = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary")
        local rules = {}
        local read = pcall(function()
            game.CurrentFamSkills:ForEach(function(_, wrapped)
                local rule = readRule(wrapped:get(), ruleLibrary)
                if rule then rules[#rules + 1] = rule end
            end)
            if #rules == 0 and valid(game.CurrentFamSkill) then
                rules[1] = readRule(game.CurrentFamSkill, ruleLibrary)
            end
        end)
        if read then
            data.rules = rules
            if not rules[1] and data.rule then data.rule_hud = data.rule end
            data.rule = rules[1] and rules[1].name or nil
            data.second_rule = rules[2] and rules[2].name or nil
        end
        if lastCoinResult and lastCoinResult.round == data.round and lastCoinResult.turn == data.turn then
            data.last_coin_flip = lastCoinResult
        end
    end
    -- Coin flip: the result screen first, then the spinning coin.
    local coin = widget("WB_CoinFlip_C")
    local coinResult = widget("WB_CoinFlipResult_C")
    if coinResult then
        data.scene = "coin_flip"
        data.last_coin_flip = rememberCoinResult(coinResult, data.round, data.turn)
        data.coin_flip = {stage = "result", face = data.last_coin_flip.face}
        return data, handlers
    elseif coin then
        data.scene = "coin_flip"
        data.coin_flip = {stage = "spinning"}
        if valid(coin.Button_24) and shown(coin.Button_24) and coin.Button_24:GetIsEnabled() then
            -- The client presses Enter for all three; the handlers only prepare the signal.
            add("stop_coin_flip", "Stop the coin", function() end)
            -- Without the animation the game draws the side at random, so there is nothing to wait for.
            if coin.bUseFallbackResult == false then
                add("stop_coin_flip_front", "Stop the coin on heads", function() watchCoin(coin, true) end)
                add("stop_coin_flip_back", "Stop the coin on tails", function() watchCoin(coin, false) end)
            end
        end
        return data, handlers
    else
        coinWatch = nil
    end
    -- Story scenes, skipped only through the game's own skip feature.
    local comicSkip = widget("WB_ComicEvent_C") and find("BCS_ChobiComicSkipSubsystem")
    if comicSkip and comicSkip:IsSkipping() then
        data.scene = "comic"
        return data, handlers
    elseif comicSkip and comicSkip:CanSkip() then
        data.scene = "comic"
        add("skip_comic", "Skip story scene", function()
            if not comicSkip:RequestSkip() then return "The game did not accept the skip yet." end
        end)
        return data, handlers
    end
    -- Keys that Femme gives back after the last win on level 3. The story waits until all are picked up.
    local selector = find("BCS_ActorSelectionSubsystem")
    local keyCommand, keys = waitingKeys(selector)
    if keyCommand then
        data.scene = "key_pickup"
        data.keys_left = #keys
        -- Name and description of the key under the cursor.
        local info = keyCommand.KeyInfoWidget
        if valid(info) and shown(info) then data.key_info = textsIn(info, 6) end
        for i, actor in ipairs(keys) do
            local name = fullName(actor)
            local tried = keyPick and keyPick.key == name
            if tried and os.time() >= keyPick.deadline then
                -- The game did not react to the click event, so select the key and press a real Enter.
                data.pick_status = "ignored"
                add("key_enter", "Pick up key " .. i .. " (Enter)", function() selector:SetSelectedActor(actor) end)
            elseif not tried then
                add("pick_key_" .. i, "Pick up key " .. i, function()
                    keyPick = {key = name, deadline = os.time() + 4}
                    selector:SetSelectedActor(actor)
                    keyCommand:HandleActorClicked(actor, {KeyName = FName("LeftMouseButton")})
                end)
            end
        end
        return data, handlers
    end
    keyPick = nil
    -- Leaving a card inspection does not drink the glass.
    local trickReturn = widget("WB_Common_TrickCancelButton_C")
    local canReturnFromCard = trickReturn and not locked and trickReturn:IsSkipAvailable()
    if canReturnFromCard then
        add("return_from_card", "Return", function()
            trickReturn:HandleButtonClicked()
        end)
    end
    -- Generic escape hatch for unhandled modal dialogs: press the shared Accept button.
    local commonButton = widget("WB_CommonButton_C")
    if commonButton and not locked then
        local accept = buttonIn("WB_CommonButton_C")
        if accept then add("accept", "OK", press(accept)) end
        local _, navText = pcall(function() return commonButton.NavText end)
        local label = labelText(navText) or (accept and childText(accept))
        if sameText(label, gameTexts.ok) then
            add("key_enter", "Press OK (Enter)", function() end)
        end
    end
    local preTurn = widget("WB_MainGame_BeforeStart_V2_C")
    if preTurn and preTurn.bDiscardMode then
        data.actions, handlers, actionSlots = {}, {}, {}
        local library = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary")
        discardState(data, add, preTurn, progress, library, locked)
        return data, handlers
    end
    -- Two-option panel shared by drink offers, rule offers and exploration offers.
    local handChoice = widget("WB_Choise_C")
    if handChoice then
        local searchPanel = widget("WB_CommonDialogue_ForSearch_C")
        if data.round_result and data.round_result ~= "draw" and not searchPanel then
            data.scene = "result"
            return data, handlers
        end
        data.scene = "hand_choice"
        -- Coin price shown on one side of the panel, or nil when it cannot be read.
        local function costOf(field)
            local okField, item = pcall(function() return handChoice[field] end)
            if not okField or not valid(item) then return nil end
            local okText, value = pcall(function() return item:GetText():ToString() end)
            if okText then return tonumber(value) end
        end
        local leftCost, rightCost = costOf("TextBox_UseCoin_Left_01"), costOf("TextBox_UseCoin_Right_01")
        local rightLabel = text((handChoice.UseMoneyRight and handChoice.TextBox_UseCoin_Right_00 or handChoice.TextBox_Right):GetText())
        local drinkOffer = sameText(rightLabel, gameTexts.lock_in)
        if searchPanel then
            data.choice_purpose = "exploration_offer"
            local offer = {details = textsIn(searchPanel, 12)}
            local search = find("BCS_SearchModeSubsystem")
            local actor = search and search.CurrentInteractingObject
            if valid(actor) then
                offer.point_id = actor.InteractPointID
                local ok, soul = pcall(function() return actor["Soul DataAsset"] end)
                if ok and valid(soul) then
                    data.choice_purpose = "soul_offer"
                    offer.name = text(soul.SoulName)
                    offer.effect = text(soul.DescriptionSub)
                end
            end
            data.exploration_offer = offer
        elseif drinkOffer then
            data.choice_purpose = "drink_offer"
            local board = find("BP_DrinkBoard_C")
            if board then
                data.proposed_drinks = {}
                board["Drink Options"]:ForEach(function(_, wrapper)
                    local drink = wrapper:get()
                    if valid(drink) then
                        table.insert(data.proposed_drinks, {name = text(drink.DrinkName), base_alcohol = drink.Alcohol})
                    end
                end)
            end
        elseif sameText(rightLabel, gameTexts.accept) then
            data.choice_purpose = "rule_offer"
            local suggested = wrapper("WB_MainGame_SuggestFamRule_C")
            if suggested then
                data.proposed_rule = textsIn(suggested, 12)
                local proposals = {}
                pcall(function()
                    local primary = suggested["Skill Item Data"]
                    if not valid(primary) and game then primary = game.LastSuggestedFamSkill end
                    local rule = readRule(primary, ruleLibrary)
                    if rule then proposals[#proposals + 1] = rule end
                    if game then
                        local partner = game:GetSuggestedFamSkillPartner()
                        if valid(partner) and fullName(partner) ~= fullName(primary) then
                            proposals[#proposals + 1] = readRule(partner, ruleLibrary)
                        end
                    end
                end)
                if #proposals > 0 then data.proposed_rules = proposals end
            end
            if not data.proposed_rule or #data.proposed_rule == 0 then
                data.proposed_rule = textsIn(handChoice, 14)
            end
        end
        -- The hand matters for both offers, so list it here instead of making the player open the hand view.
        if progress and (data.choice_purpose == "drink_offer" or data.choice_purpose == "rule_offer") then
            data.cards = {}
            progress.CurrentSkillItems:ForEach(function(i, wrapper)
                local item = wrapper:get()
                if valid(item) then data.cards[#data.cards + 1] = cardDetails(item, i, progress, ruleLibrary) end
            end)
        end
        data.hand_left_cost = handChoice.UseMoney and leftCost or (not handChoice.UseMoney and 0 or nil)
        data.hand_right_cost = handChoice.UseMoneyRight and rightCost or (not handChoice.UseMoneyRight and 0 or nil)
        if os.time() < choiceUntil then
            data.choice_pending = true
            return data, handlers
        end
        -- "View hand" lives inside this same panel. The game only enables it in some phases,
        -- so it is offered only while the underlying button is actually clickable.
        local openHand = handOpener(handChoice)
        if openHand then add("view_hand", "View hand", openHand) end
        if not handChoice:IsMenuInputLocked() then
            if handChoice.NavButtonLeft:IsVisible() and handChoice.NavButtonLeft:CanBeNavigated() then
                local label = handChoice.UseMoney and handChoice.TextBox_UseCoin_Left_00 or handChoice.TextBox_Left
                add("hand_left", text(label:GetText()), function()
                    choiceUntil = os.time() + 2
                    handChoice["BndEvt__WB_Choise_NavButtonLeft_K2Node_ComponentBoundEvent_7_OnPressedEvent__DelegateSignature"](handChoice)
                end)
            end
            if rightLabel ~= "" and handChoice.NavButtonRight:IsVisible()
                and handChoice.NavButtonRight:CanBeNavigated() then
                add("hand_right", rightLabel, function()
                    choiceUntil = os.time() + 2
                    handChoice["BndEvt__WB_Choise_NavButtonRight_K2Node_ComponentBoundEvent_6_OnPressedEvent__DelegateSignature"](handChoice)
                    if drinkOffer then lockedOffer = {round = data.round, turn = data.turn, drinks = data.proposed_drinks} end
                end)
            end
        end
        return data, handlers
    end
    if preTurn then
        -- Hand cards before drinking: inspect, play, or go on to choosing a glass.
        data.scene = "before_turn"
        -- The hand stays up for a moment after a card is played; what appears then is not a leftover.
        if os.time() - cardPlayedAt >= 2 then staleTargets = staleTargeting(trickReturn, game.GlassPlacementHandler) end
        local nextHand = preTurn.WB_ChoiseHandItem_Right
        data.cards = {}
        local panelPath = fullName(preTurn):match("^%S+%s+(.+)$")
        local widgetsByItem = {}
        for _, card in ipairs(FindAllOf("WB_MainGame_SkillCard_C") or {}) do
            if valid(card) and panelPath and fullName(card):find(panelPath .. ".", 1, true)
                and shown(card) and valid(card.SkillData) then
                local id = fullName(card.SkillData)
                local existing = widgetsByItem[id]
                if not existing or (card.CanSelect and not existing.CanSelect) then
                    widgetsByItem[id] = card
                end
            end
        end
        local library = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary")
        if progress then progress.CurrentSkillItems:ForEach(function(i, wrapper)
            local item = wrapper:get()
            if not valid(item) then return end
            local identity = fullName(item)
            local card = widgetsByItem[identity]
            local reason = {}
            local ok, usable = pcall(function() return game:CanUseTrick(item, reason) end)
            local enabled = card and not preTurn:IsMenuInputLocked() and card.CanSelect and ok and usable == true
            local entry = cardDetails(item, i, progress, library)
            local name = entry.name
            entry.usable = enabled == true
            data.cards[#data.cards + 1] = entry
            local active = preTurn.CurrentComponent
            if card and valid(active) and fullName(active) == fullName(card) then
                data.preview_card = i
            elseif card and card.CanSelect then
                add("inspect_card_" .. i, "Inspect card: " .. name, function()
                    card:SetUserFocus(preTurn:GetOwningPlayer())
                    preTurn:OnFocused_Event(card)
                end)
            end
            if enabled then
                local id = "use_card_" .. i
                entry.action = id
                add(id, "Play card: " .. name, function()
                    cardPlayedAt = os.time()
                    preTurn:OnSelected_Event(card)
                end)
            end
        end) end
        local detail = preTurn.WB_CommonDialogue
        if valid(detail) and shown(detail) then
            local seen = {}
            data.card_preview = {}
            for _, line in ipairs(textsIn(detail, 12)) do
                if not seen[line] and not sameText(line, gameTexts.card_unusable) then
                    table.insert(data.card_preview, line)
                    seen[line] = true
                end
            end
        end
        if not preTurn:IsMenuInputLocked() and not preTurn.bDiscardMode and nextHand:IsVisible() then
            local label = text(nextHand.TextBox_Right:GetText())
            add("draw", label, function()
                preTurn["BndEvt__WB_MainGame_BeforeStart_V2_WB_ChoiseHandItem_Right_K2Node_ComponentBoundEvent_1_OnPressedRight__DelegateSignature"](preTurn)
            end)
        end
        return data, handlers
    end
    if dialogue and dialogue:IsDialogueVisible() then
        local message = text(dialogue.CurrentDialogueText)
        if message ~= "" then data.dialogue = message end
        -- Only a line that is really waiting blocks the board: a finished line stays on screen
        -- for a while, and taking it as a scene would freeze the room behind it.
        if dialogue:IsWaitingForNext() then
            data.scene = "dialogue"
            -- Injecting IA_Common_Next moves the value but never fires the bound event, so the
            -- controller's own event node is called instead; that is what really advances a line.
            local nextLine = function()
                local controller = find("BP_PlayerController_MainGame_C")
                local fired = false
                if valid(controller) then
                    fired = pcall(function()
                        controller:InpActEvt_IA_Common_Next_K2Node_EnhancedInputActionEvent_5(
                            {Value = {X = 1.0, Y = 0.0, Z = 0.0}, ValueType = 0}, 0.0, 0.0, nil
                        )
                    end)
                end
                if not fired then
                    local injected = inputAction("IA_Common_Next")
                    if injected then injected() end
                end
            end
            add("advance_dialogue", "Continue dialogue", nextLine)
            return data, handlers
    end
        end

    local selection = find("BCS_ActorSelectionSubsystem")
    local board = game and valid(game.GlassPlacementHandler) and game.GlassPlacementHandler or nil
    local cupsOnBoard = 0
    if board then
        board.GlassesOnBoard:ForEach(function() cupsOnBoard = cupsOnBoard + 1 end)
    end
    -- Cups already on the board mean the pick-a-cup step is up, which must win over roaming: the
    -- search HUD and the search pawn both survive into the drinking board.
    local selecting = widget("WB_Choise_C") ~= nil or cupsOnBoard > 0
    -- Only offer room interactions while the exploration HUD owns the screen.
    local search = not selecting and widget("WB_SearchMode_C") and find("BCS_SearchModeSubsystem")
    if search then
        -- Room exploration: list the visible targets and let them be used from anywhere.
        data.scene = "exploration"
        data.searches_left = search.CurrentCanSearchCount
        data.interactions = {}
        data.interaction_pending = os.time() < interactionUntil or nil
        local pawn = find("BP_Player_Search_C")
        if pawn and pawn:IsLocallyControlled() then
            local here = pawn:K2_GetActorLocation()
            data.position = {x = rounded(here.X), y = rounded(here.Y), z = rounded(here.Z)}
        end
        search.InteractObjects:ForEach(function(index, item)
            local actor = item:get()
            if not valid(actor) or actor.bHidden then return end
            local label = text(actor:GetInteractActionText())
            if label == "" then return end
            -- Points without anything left to find only open an empty window, so leave them out.
            local filled, soul, isRabbit = readPoint(actor)
            if not filled then return end
            local point = actor.InteractPointID
            local title = text(actor.FocusingText)
            local entry = {point_id = point, label = label, used = actor.bIsInteracted == true}
            if title ~= "" then entry.description = title end
            if sameText(label, gameTexts.talk) then
                entry.name = "Femme"
                entry.kind = "talk"
            elseif sameText(label, gameTexts.return_to_bar) then
                entry.name = "Bar"
                entry.kind = "return_to_bar"
            else
                local ok, mesh = pcall(function()
                    return fullName(actor.OutlineActor.StaticMeshComponent.StaticMesh)
                end)
                local picture = ok and mesh:match("SM_Picture(%d+)[%.]")
                if picture then
                    entry.kind = "picture_frame"
                    entry.name = "Picture frame " .. picture
                end
                if soul then
                    entry.kind, entry.soul = "soul", soul
                    entry.name = soul.name .. " (" .. soul.cost .. " coins)"
                elseif isRabbit then
                    entry.kind, entry.name = "rabbit", "Rabbit"
                end
            end
            if not locked and not data.interaction_pending and actor:CanAcceptInteractInput() then
                local id = "interact_" .. index
                entry.action_id = id
                local targetLabel = entry.name or entry.description or ("Target " .. tostring(point))
                add(id, label .. " · " .. targetLabel, function()
                    local wasUsed = actor.bIsInteracted
                    local previousActor = fullName(search.CurrentInteractingObject)
                    actor:Interacted()
                    interactionUntil = os.time() + 3
                    lastRoomInteraction = {
                        id = id, point_id = point, label = targetLabel, status = "pending",
                        actor = actor, was_used = wasUsed, previous_actor = previousActor,
                        returns_to_bar = entry.kind == "return_to_bar",
                    }
                end)
                if drawJourney and entry.kind == "return_to_bar" then
                    data.draw_recovery_action = id
                end
            end
            table.insert(data.interactions, entry)
        end)
        return data, handlers
    end

    -- Glasses on the board: pick one to drink or as the target of a card.
    if selecting and valid(board) and selection then
        local current = selection:GetSelectedActor()
        local registered = {}
        selection.RegisteredActors:ForEach(function(key)
            local actor = key:get()
            if valid(actor) then registered[actor:GetFullName()] = true end
        end)
        local selected = valid(current) and current:GetFullName() or nil
        local placed, glasses = {}, {}
        board.GlassesOnBoard:ForEach(function(_, item)
            local glass = item:get()
            if valid(glass) then
                placed[#placed + 1] = {index = board:GetDisplayIndex(glass), key = fullName(glass), actor = glass}
            end
        end)
        numberGlasses(placed, fullName(board), data.round, data.turn)
        for _, glass in ipairs(placed) do
            if registered[glass.key] then glasses[#glasses + 1] = glass end
        end
        if #glasses > 0 then
            data.scene = "glass_selection"
            data.glasses = {}
            -- A Return button that works, or that was not there with the hand, belongs to a waiting card.
            local returnShown = trickReturn ~= nil
                and (trickReturn:IsSkipAvailable() or not staleTargets[fullName(trickReturn)])
            local cardTargeting, leftover = returnShown, trickReturn ~= nil and not returnShown
            for _, glass in ipairs(glasses) do
                if glass.actor.WaitSelectForSkill == true then
                    if staleTargets[glass.key] and not returnShown then leftover = true else cardTargeting = true end
                end
            end
            -- Right after a card is played its Return button may not work yet, so leftovers cannot be told
            -- from the real thing. Offer no glass until that is settled.
            if leftover and os.time() - cardPlayedAt < 2 then locked = true end
            data.glass_purpose = cardTargeting and "card_target" or "drink"
            for _, glass in ipairs(glasses) do
                local i = glass.position
                local skillTarget = glass.actor.WaitSelectForSkill == true
                local eligible = not locked and (not cardTargeting or skillTarget) and glass.actor:CanSelect()
                local entry = {position = i, target = glass.actor:GetFName():ToString(),
                    selectable = eligible == true}
                if glass.actor.bIsOpenedToPlayer then
                    entry.revealed = true
                    if canReturnFromCard then data.card_return_ready = true end
                    local label = text(glass.actor.GlassLabel)
                    if label ~= "" then entry.label = label end
                    local drink = glass.actor.DrinkData
                    if valid(drink) then
                        entry.drink = text(drink.DrinkName)
                        entry.base_alcohol = drink.Alcohol
                        local description = text(drink.Description)
                        if description ~= "" then entry.description = description end
                    end
                end
                data.glasses[#data.glasses + 1] = entry
                if eligible then
                    local title = cardTargeting and "Use the card on glass " .. i or "Choose glass " .. i
                    local id = "select_glass_" .. i
                    entry.action_id = id
                    add(id, title, function()
                        selection:SetSelectedActor(glass.actor)
                        glass.actor:ReceiveActorOnClicked({KeyName = FName("LeftMouseButton")})
                    end)
                end
                if glass.actor:GetFullName() == selected then
                    data.selected_glass = i
                    if eligible then
                        -- Clicking the glass in game calls Select with the player controller.
                        add("confirm_glass", cardTargeting and "Use the card on glass " .. i or "Confirm glass " .. i, function()
                            glass.actor:ReceiveActorOnClicked({KeyName = FName("LeftMouseButton")})
                        end)
                    end
                elseif eligible then
                    add("focus_glass_" .. i, "Focus glass " .. i, function()
                        selection:SetSelectedActor(glass.actor)
                    end)
                end
            end
        end
    end
    return data, handlers
end

-- Helpers for the diagnostic dump: class name, object path and label.
local function shortName(object)
    local ok, class = pcall(function() return object:GetClass() end)
    if ok and valid(class) then
        local okName, name = pcall(function() return class:GetFName():ToString() end)
        if okName and type(name) == "string" then return name end
    end
    return "?"
end

local function pathOf(object)
    local ok, name = pcall(function() return object:GetFullName() end)
    if ok and type(name) == "string" then
        local cut = utf8.offset(name, 121)
        return cut and name:sub(1, cut - 1) or name
    end
    return "?"
end

local function labelOf(object)
    local ok, value = pcall(function() return object:GetText() end)
    if not ok or type(value) ~= "string" then return nil end
    local okText, line = pcall(function() return value:ToString() end)
    if not okText or type(line) ~= "string" or line == "" then return nil end
    local cut = utf8.offset(line, 61)
    return cut and line:sub(1, cut - 1) or line
end

-- Diagnostic dump: which widgets, labels and buttons are on screen right now.
local function diagnose(state)
    local report = {
        scene = state.scene, round = state.round, turn = state.turn, phase = state.phase,
        locked = state.locked, count = {}, actions = {}, panels = {}, texts = {}, buttons = {},
    }
    for _, action in ipairs(state.actions or {}) do
        table.insert(report.actions, action.id .. "=" .. action.label)
    end
    for _, item in ipairs(FindAllOf("UserWidget") or {}) do
        if valid(item) and item:IsInViewport() and shown(item) then
            local class = shortName(item)
            report.count[class] = (report.count[class] or 0) + 1
            if #report.panels < 30 and (class:find("^WB") or class:find("^BCS")) then
                table.insert(report.panels, class .. " @ " .. pathOf(item))
            end
        end
    end
    for _, class in ipairs({"TextBlock", "RichTextBlock", "BCS_FitTextBlock"}) do
        for _, item in ipairs(FindAllOf(class) or {}) do
            local label = labelText(item)
            if label and #report.texts < 80 and valid(item) and shown(item) then
                table.insert(report.texts, label .. " @ " .. pathOf(item))
            end
        end
    end
    for _, item in ipairs(FindAllOf("Button") or {}) do        if #report.buttons < 30 and valid(item) and shown(item) then
            local okEnabled, enabled = pcall(function() return item:GetIsEnabled() end)
            table.insert(report.buttons, shortName(item) .. " enabled=" .. tostring(okEnabled and enabled)
                .. " label=" .. (childText(item) or "-") .. " @ " .. pathOf(item))
        end
    end
    report.probes = {}
    for _, class in ipairs({"WB_LevelUpOk_C", "WB_CommonButton_C", "WB_GameOver_C", "WB_TutorialDialogButton_C"}) do
        local press = pressable(class)
        table.insert(report.probes, class .. " widget=" .. (widget(class) and "yes" or "no")
            .. " pressClass=" .. (press and shortName(press) or "-")
            .. " buttonIn=" .. (buttonIn(class) and "yes" or "no"))
    end
    for _, class in ipairs({"WB_MainGame_HandCheckButton_C", "WB_MainGame_StatusCheckButton_C",
        "WB_MainGame_DrinkDeckBonus_C", "WB_Coin_C", "WB_MainGame_C"}) do
        local item = find(class)
        if item then
            local okView, inView = pcall(function() return item:IsInViewport() end)
            local okVis, visibility = pcall(function() return item:GetVisibility() end)
            local texts = textsIn(item, 6)
            table.insert(report.probes, string.format("%s viewport=%s vis=%s widget=%s press=%s texts=[%s]",
                class, tostring(inView), tostring(visibility), widget(class) and "yes" or "no",
                pressable(class) and "yes" or "no", table.concat(texts, " | ")))
        else
            table.insert(report.probes, class .. " missing")
        end
    end
    report.actionsFound = {}
    for _, name in ipairs({"IA_Common_Next", "IA_Common_Decide", "IA_Common_Decision", "IA_Common_Select",
        "IA_Common_Confirm", "IA_Common_Submit", "IA_Common_Interact", "IA_Common_Cancel",
        "IA_Common_Pause", "IA_Common_Draw", "IA_Common_Left", "IA_Common_Right", "IA_Common_Skip"}) do
        if valid(StaticFindObject("/Game/Bacchus/Gameplay/Input/" .. name .. "." .. name)) then
            table.insert(report.actionsFound, name)
        end
    end
    report.inputs = {}
    for _, action in ipairs(FindAllOf("InputAction") or {}) do
        local name = fullName(action)
        if name:find("IA_", 1, true) then table.insert(report.inputs, name) end
    end
    report.functions = {}
    for _, class in ipairs({"BCS_ActorSelectionSubsystem", "BCS_Glass"}) do
        local object = find(class)
        if valid(object) then
            local okClass, cls = pcall(function() return object:GetClass() end)
            if okClass and valid(cls) then
                local names = {}
                cls:ForEachFunction(function(fn)
                    if #names < 60 then
                        local okName, name = pcall(function() return fn:GetFName():ToString() end)
                        if okName and type(name) == "string" then table.insert(names, name) end
                    end
                end)
                table.insert(report.functions, class .. ": " .. table.concat(names, ","))
            end
        end
    end
    report.main = {}
    local mainPanel = widget("WB_MainGame_C")
    if mainPanel then
        local root = fullName(mainPanel):match("^%S+%s+(.-)$") or ""
        for _, item in ipairs(FindAllOf("Button") or {}) do
            local path = fullName(item)
            if root ~= "" and path:find(root, 1, true) then
                local okEnabled, enabled = pcall(function() return item:GetIsEnabled() end)
                table.insert(report.main, "B " .. path .. " enabled=" .. tostring(okEnabled and enabled)
                    .. " label=" .. (childText(item) or "-"))
            end
        end
        for _, class in ipairs(TEXT_CLASSES) do
            for _, item in ipairs(FindAllOf(class) or {}) do
                local path = fullName(item)
                if path:find(root, 1, true) then
                    table.insert(report.main, "T " .. path .. " => " .. (labelText(item) or "-")
                        .. " vis=" .. tostring(select(2, pcall(function() return item:GetVisibility() end))))
                end
            end
        end
    end
    return report
end

-- The revision grows with every visible change, so an action based on an old state is refused.
-- It starts from the clock to stay ahead of revisions from an earlier game session.
local previous, revision = nil, os.time() * 1000
local function current()
    local data, handlers = snapshot()
    if lastRoomInteraction then
        local attempt = lastRoomInteraction
        if attempt.status == "pending" then
            local search = find("BCS_SearchModeSubsystem")
            local currentActor = search and fullName(search.CurrentInteractingObject)
            local targetActor = fullName(attempt.actor)
            local matches = targetActor ~= "" and currentActor == targetActor
            local newlyUsed = valid(attempt.actor) and attempt.actor.bIsInteracted and not attempt.was_used
            if newlyUsed or (matches and (currentActor ~= attempt.previous_actor or data.scene ~= "exploration")) then
                attempt.status = "confirmed"
                if attempt.returns_to_bar then drawJourney = false end
            elseif os.time() >= interactionUntil then
                attempt.status = "unconfirmed"
            end
        end
        data.last_room_interaction = {
            action_id = attempt.id, point_id = attempt.point_id, label = attempt.label, status = attempt.status,
        }
    end
    local signature = json(data)
    if signature ~= previous then
        revision = revision + 1
        previous = signature
    end
    data.revision = revision
    return data, handlers
end

-- What the player actually did last, with the caller's reason. The overlay reads this, so it
-- shows the action that ran rather than a plan that may never have been sent.
local lastAction

-- Execute one request. Only ids offered by the current snapshot are accepted, never code.
local function handle(verb, version, id, reason)
    -- Reference data does not depend on the screen, so it needs no snapshot.
    if verb == "catalog" then
        local catalog, problem = readCatalog()
        return {ok = catalog ~= nil, catalog = catalog, error = problem}
    end
    local state, handlers = current()
    if verb == "state" then return {ok = true, state = state} end
    if verb == "diag" then return {ok = true, diag = diagnose(state)} end
    if verb ~= "act" or tonumber(version) ~= state.revision or not handlers[id] then
        return {ok = false, error = "The state has changed, or the action is not available now.", state = state}
    end
    local label
    for _, entry in ipairs(state.actions or {}) do
        if entry.id == id then label = entry.label end
    end
    local actionError = handlers[id]()
    if type(actionError) == "string" then return {ok = false, error = actionError, state = state} end
    lastAction = {id = id, label = label or id, at = os.time(), scene = state.scene, turn = state.turn}
    if reason and reason ~= "" then lastAction.reason = reason end
    -- Consume this revision even when the engine updates the UI on a later tick.
    previous = nil
    return {ok = true, accepted = id, label = label or id}
end

-- The overlay runs in its own process, so the scoreboard is published as a small file it polls.
-- It is refreshed on a timer rather than on request, so it also stays live during manual play.
local function publishHud()
    local hud = {updated = os.time()}
    local result = widget("WB_CoinFlipResult_C")
    if result then
        local game = find("BCS_MainGameSubsystem")
        if game then rememberCoinResult(result, game:GetCurrentRoundNumber(), game.CurrentTurn) end
    end
    hud.last = lastAction
    local temp = mailbox .. "/hud.tmp"
    local out = io.open(temp, "w")
    if not out then return end
    out:write(json(hud))
    out:close()
    -- os.rename cannot overwrite on Windows, so drop the previous snapshot first.
    os.remove(mailbox .. "/hud.json")
    os.rename(temp, mailbox .. "/hud.json")
end

-- Keep a single bridge polling the mailbox.
local stamp = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
local function claim()
    local handle = io.open(mailbox .. "/bridge-active.txt", "w")
    if handle then
        handle:write(stamp)
        handle:close()
    end
end
claim()
local pollHandle
local hudTick = 0
pollHandle = LoopInGameThreadWithDelay(75, function()
    local active = io.open(mailbox .. "/bridge-active.txt", "r")
    local owner = active and active:read("*l") or nil
    if active then active:close() end
    -- A newer bridge has taken over, for example after a mod reload.
    if owner ~= stamp then
        CancelDelayedAction(pollHandle)
        return
    end
    -- Roughly twice a second, which is enough for a scoreboard and cheap on the game thread.
    hudTick = hudTick + 1
    if hudTick % 8 == 0 then pcall(publishHud) end
    local request = io.open(mailbox .. "/request.txt", "r")
    if not request then return end
    local ticket, expiry, verb, version, id, reason =
        request:read("*l", "*l", "*l", "*l", "*l", "*l")
    request:close()
    os.remove(mailbox .. "/request.txt")
    if reason then reason = reason:gsub("^%s+", ""):gsub("%s+$", "") end
    if reason == "" then reason = nil end
    -- The ticket becomes a file name, so accept only 32 hexadecimal characters.
    if not ticket or not ticket:match("^[a-f0-9]+$") or #ticket ~= 32 then return end
    -- Drop stale requests, for example ones left over from before a loading screen.
    if not tonumber(expiry) or os.time() > tonumber(expiry) then return end
    local ok, result = pcall(handle, verb, version, id, reason)
    if not ok then result = {ok = false, error = tostring(result)} end
    -- Write to a temporary file and rename it, so the client never reads a partial reply.
    local path = mailbox .. "/" .. ticket
    local reply = io.open(path .. ".tmp", "w")
    if reply then
        reply:write(json(result))
        reply:close()
        os.rename(path .. ".tmp", path .. ".json")
    end
end)
