-- Reads the game's own reference data: drinks, cards, rules, souls, levels, odds and achievements.
-- The numbers come from the loaded data assets, so they always match the installed game version
-- and the language it runs in. Nothing here changes the game.
local MAIN_RULE = "BCS_MainGameRuleDataAsset"
local LEVEL_TABLE = "/Game/Bacchus/Gameplay/MainGame/DT_PlayerLevelStatus.DT_PlayerLevelStatus"
local GLASS_CHOICE = "/Game/Bacchus/Gameplay/Character/Fam/DA_Fam_SelectGrassAlgorithm.DA_Fam_SelectGrassAlgorithm"

local function valid(object)
    return object and object:IsValid()
end

local function text(value)
    return (value:ToString():gsub("\r", ""))
end

-- Unreal stores 32-bit floats, so 0.7 is read as 0.69999998807907.
local function round(value)
    return math.floor(value * 10000 + 0.5) / 10000
end

local function list(array, convert)
    local out = {}
    array:ForEach(function(_, item) out[#out + 1] = convert(item:get()) end)
    return out
end

local function plain(value) return value end

local function assetName(object)
    return valid(object) and object:GetFName():ToString() or nil
end

-- Follow a soft reference, loading the asset when the game has not needed it yet.
local function load(reference)
    local system = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local path = type(reference) == "string" and reference
        or system:Conv_SoftObjectReferenceToString(reference):ToString()
    if path == "" or path == "None" then return nil end
    local object = StaticFindObject(path)
    if not valid(object) then
        LoadAsset(path)
        object = StaticFindObject(path)
    end
    return valid(object) and object or nil
end

-- All loaded assets of a class, sorted by the given numeric or text key. Only objects from the game
-- files count: the hand and the glasses on the table hold temporary copies, which may have been
-- modified. Copies live inside another object, so their path has a colon, for example in a level.
-- Assets whose name matches the optional pattern are left out.
local function assets(class, convert, key, except)
    local out = {}
    for _, asset in ipairs(FindAllOf(class) or {}) do
        if valid(asset) and asset:GetFullName():find("^%S+ /Game/[^:]+$") and asset.bIsEnabled
            and not (except and assetName(asset):find(except)) then
            out[#out + 1] = convert(asset)
        end
    end
    table.sort(out, function(a, b) return a[key] < b[key] end)
    return out
end

-- Effect texts of a card or rule at one level (zero-based), in the game's order.
local function effects(asset, library, level)
    local found = {}
    asset.SkillDataMap:ForEach(function(key, value)
        local description = text(library:GetSkillDescriptionMain(value:get(), level))
        if description ~= "" then found[#found + 1] = {key = key:get(), text = description} end
    end)
    table.sort(found, function(a, b) return a.key < b.key end)
    local out = {}
    for i, effect in ipairs(found) do out[i] = effect.text end
    return table.concat(out, "\n")
end

local function readDrink(drink)
    local special = drink.AdditionalSpecialSkill
    return {
        id = drink.DrinkID, name = text(drink.DrinkName), alcohol = drink.DefaultAlcohol,
        special = drink.bIsSpecial, only_by_rule = drink.bDrawOnlyByTransform,
        alcohol_follows_opponent = drink.bAlcoholFollowsBartender or nil,
        rule_progress = drink.TP,
        gives_card = valid(special) and text(special.ItemName) or nil,
    }
end

local function readCard(card, library)
    local out = {
        id = card.SkillItemID, name = text(card.ItemName), special = card.bIsSpecial,
        draw_weight = card.RandomDrawRate, levels = {},
    }
    -- Mode 1 counts the threshold back from the drinker's own limit instead of up from zero.
    local fromLimit = card.RankRequiredAlcoholMode == 1
    local required = list(card.RankRequiredAlcohol, plain)
    if #required == 0 then
        out.passive = true
        out.levels[1] = {level = 1, effect = effects(card, library, 0)}
    end
    for i, amount in ipairs(required) do
        out.levels[i] = {level = i, effect = effects(card, library, i - 1),
            [fromLimit and "required_from_limit" or "required_alcohol"] = amount}
    end
    if card.bAutoRemove then out.lasts_turns = card.AutoRemoveRemainTurn end
    return out
end

local function readRule(rule, library)
    local out = {
        id = rule.SkillItemID, name = text(rule.ItemName), enabled = rule.bIsEnabled,
        effect = effects(rule, library, 0),
    }
    if rule.RequiredFamAlcoholPercent > 0 then out.opponent_alcohol_percent = rule.RequiredFamAlcoholPercent end
    if rule.RequiredUnlockedSpecialDrinkCount > 0 then
        out.special_drinks_needed = rule.RequiredUnlockedSpecialDrinkCount
    end
    return out
end

local function readSoul(soul)
    local condition = soul.AppearCondition
    return {
        id = text(soul.SoulID), name = text(soul.SoulName), effect = text(soul.DescriptionSub),
        cost = soul.RequiredCoin, draw_weight = soul.DrawWeight,
        next_round_only = soul.Category == 1, min_level = condition.MinGameLevel,
        requires = list(condition.RequiredSoulIDs, text),
    }
end

local function readLevel(level)
    local function ruleName(reference)
        local rule = load(reference)
        return rule and text(rule.ItemName) or nil
    end
    return {
        level = level.LevelIndex,
        -- Limits by round. The last one repeats when a level goes on for longer.
        opponent_limits = list(level.Rounds, function(entry) return entry.FamAlcoholMax end),
        reroll_cost_step = level.RerollCostBase,
        rules = list(level.FamSkillItems, function(entry)
            return {name = ruleName(entry.SkillItem), weight = round(entry.Weight), change_cost = entry.ChangeCost}
        end),
        rule_pair_chance = round(level.FamSkillComboBaseChance),
        rule_pairs = list(level.FamSkillCombos, function(entry)
            if entry.bRandomPair then return {random = true, weight = round(entry.Weight)} end
            return {names = {ruleName(entry.SkillItem), ruleName(entry.PartnerSkillItem)},
                weight = round(entry.Weight), change_cost = entry.ChangeCost}
        end),
        keys_to_advance = list(level.AdvanceCondition.RequiredKeyItems, function(reference)
            local key = load(reference)
            return key and text(key.KeyItemName) or nil
        end),
        wins_to_advance = level.AdvanceCondition.RequiredLevelWinCount,
    }
end

-- Player limit, hand size and required experience for each player level.
local function readPlayerLevels()
    local out = {}
    local sheet = load(LEVEL_TABLE)
    local library = StaticFindObject("/Script/Engine.Default__DataTableFunctionLibrary")
    for column, name in pairs({XPToThisLevel = "xp", AlcoholMax = "max_alcohol", HandLimit = "hand_limit"}) do
        for i, value in ipairs(library:GetDataTableColumnAsString(sheet, FName(column))) do
            out[i] = out[i] or {level = i}
            out[i][name] = tonumber(type(value) == "userdata" and value:get():ToString() or value)
        end
    end
    return out
end

local function readGeneral(rule)
    return {
        -- "strong" and "weak" are the 5 and 1 drinks, or the special drinks of the same strength.
        drink_sets = list(rule.DrinkDeckPatterns, function(entry)
            return {strong = entry.StrongDrinkCount, weak = entry.WeakDrinkCount, weight = entry.Weight}
        end),
        special_drink_rate_per_kind = rule.SpecialDrinkRatePerKind,
        base_drink_min_rate = rule.BaseDrinkMinRate,
        rule_offer_progress = rule.FamRuleGaugeMax,
        max_coins = rule.MaxCoins, discard_coins_per_card = rule.HandDiscardCoinPerCard,
        overkill_margin = rule.OverkillAlcoholMargin,
        overkill_coins_per_alcohol = rule.OverkillCoinPerAlcohol,
        max_searches = rule.MaxSearchAvailableCount,
        hard_mode_opponent_limit_multiplier = round(rule.HardModifiers.FamAlcoholMaxMultiplier),
    }
end

-- Raw tuning values of the opponent's glass choice, under the game's own names.
local function readOpponent()
    local asset, out = load(GLASS_CHOICE), {}
    asset:GetClass():ForEachProperty(function(property)
        local name = property:GetFName():ToString()
        local value = asset[name]
        if type(value) == "number" then out[name] = round(value) end
    end)
    return out
end

-- Plain wording for counters whose meaning is clear. The others are reported by name only.
local COUNTERS = {
    FAM_WIN = "Win against Femme", COIN_ZERO = "Have no coins left", MAX_LEVEL = "Reach game level",
    KEY_SILVER = "Get the Silver Key", KEY_GOLD = "Get the Golden Key",
    KEY_GODDESS_FRAGMENT = "Get the Goddess Fragment", RABBIT_FOUND = "Find a rabbit",
    TOILET_SEARCH = "Search the restroom",
    -- The game data only has the name of this counter; the condition was confirmed in play.
    Glass_99 = "Raise a glass to 99 ABV",
    ONE_NIGHT = "Enter Femme's room after an Overkill win on level 3 or later",
}

-- Every achievement with its condition and progress, hidden ones included. Only reads: the same
-- subsystem can also unlock achievements and change counters, which must never be done from here.
local function readAchievements(drinks, cards)
    local records = FindFirstOf("BCS_AchievementSubsystem")
    local settings = StaticFindObject("/Script/Bacchus.Default__BCS_DeveloperSettings_Achievement")
    if not valid(records) or not valid(settings) then return {} end
    local meaning = {}
    for id, wording in pairs(COUNTERS) do meaning[id] = wording end
    settings.Stats:ForEach(function(_, item)
        local stat = item:get()
        local id = text(stat.ID)
        for _, drink in ipairs(drinks) do
            if drink.id == stat.DrinkID then meaning[id] = "Drink " .. drink.name end
        end
        if stat.EndingID > 0 then meaning[id] = "Reach ending " .. stat.EndingID end
    end)
    for _, card in ipairs(cards) do meaning[string.format("TRICK_%04d", card.id)] = "Play " .. card.name end
    return list(settings.Achievements, function(entry)
        local id = text(entry.ID)
        local out = {
            id = id, name = text(records:GetDisplayName(FName(id))),
            description = text(records:GetDescription(FName(id))), unlocked = records:IsUnlocked(FName(id)),
        }
        local stats = list(entry.StatIds, text)
        if #stats == 0 and text(entry.StatId) ~= "None" then stats = {text(entry.StatId)} end
        if #stats == 0 then return out end
        out.counters, out.target, out.progress = stats, entry.StatThreshold, 0
        for _, stat in ipairs(stats) do out.progress = out.progress + records:GetStatValue(FName(stat)) end
        if #stats > 1 then
            out.condition = "Play any Drunken Deception card"
        elseif stats[1] == "MAX_LEVEL" then
            out.condition = meaning.MAX_LEVEL .. " " .. entry.StatThreshold
        else
            out.condition = meaning[stats[1]]
        end
        return out
    end)
end

-- Build the whole catalog, or return nil and a message when the game is not ready.
return function()
    local rule
    for _, asset in ipairs(FindAllOf(MAIN_RULE) or {}) do
        if valid(asset) and not assetName(asset):find("^Default__") then rule = asset end
    end
    local library = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary")
    if not rule or not valid(library) then return nil, "The game data is not loaded yet." end
    local catalog = {
        drinks = assets("BCS_DrinkDataAsset", readDrink, "id"),
        -- Femme's rules are stored as skill items too, but they are listed separately.
        cards = assets("BCS_SkillItemDataAsset", function(card) return readCard(card, library) end, "id",
            "^DA_FamSkillItem_"),
        rules = {},
        souls = assets("BCS_SoulDataAsset", readSoul, "id"),
        levels = list(rule.GameLevelDatas, function(reference) return readLevel(load(reference)) end),
        player_levels = readPlayerLevels(),
        general = readGeneral(rule),
        opponent_choice = readOpponent(),
    }
    catalog.achievements = readAchievements(catalog.drinks, catalog.cards)
    rule.FamSkillItemDataAssets:ForEach(function(_, reference)
        local entry = load(reference:get())
        if entry then catalog.rules[#catalog.rules + 1] = readRule(entry, library) end
    end)
    return catalog
end
