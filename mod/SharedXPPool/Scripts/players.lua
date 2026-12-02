-- Finding the connected players, reading their XP, and paying one of them.
--
-- Enumeration deliberately uses nothing Palworld-specific. The first attempt
-- went through PalUtility -- StaticFindObject on the CDO, then
-- GetPlayerListDisplayMessages(FindFirstOf("World")) -- and hard-crashed the
-- game the moment it ran. Two likely reasons, both avoided here:
-- FindFirstOf("World") can return a UWorld that is not the one being played,
-- and passing that into a Pal function is undefined; and the call returns an
-- array of FText, which this build of UE4SS has a changelog entry about
-- crashing on.
--
-- UEHelpers walks GameState.PlayerArray to PlayerState.PawnPrivate instead,
-- which is plain Unreal with no text marshalling and a world resolved through
-- the player controller. It ships with UE4SS and is maintained alongside it.

local players = {}

local UEHelpers = nil
do
    local ok, helpers = pcall(require, "UEHelpers")
    if ok then
        UEHelpers = helpers
    else
        print("[SharedXPPool] could not load UEHelpers: " .. tostring(helpers) .. "\n")
    end
end

-- The loaded world's game state, which holds the player list.
--
-- Remembered rather than looked up each tick. UEHelpers finds the world by
-- scanning every object in the game for a PlayerController -- measured at 30
-- ms in a world -- and a tick needed it twice. On the game thread that was a
-- 60 ms freeze every second. The game state only changes when a world loads,
-- and UE4SS says when that happens, so the scan is only the fallback: for a
-- mod loaded into a world that is already running, and for anything the hook
-- misses.
local game_state = nil

-- PalExpDatabase, found the same expensive way and remembered the same way.
-- Declared here so a map load can forget it along with the game state.
local database = nil

-- Scans that find nothing -- the menu before a world exists, a load screen, a
-- database not spawned yet -- back off rather than retrying every tick: each
-- one is a full scan of every object, on the game thread.
local BACKOFF_S = { 5, 10, 20, 40, 60 }

local function backoff()
    return { failures = 0, next_at = 0 }
end

local function may_scan(b)
    return os.time() >= b.next_at
end

local function scan_failed(b)
    b.failures = b.failures + 1
    b.next_at = os.time() + BACKOFF_S[math.min(b.failures, #BACKOFF_S)]
end

local function scan_found(b)
    b.failures, b.next_at = 0, 0
end

local state_scans, database_scans = backoff(), backoff()

-- While a map is loading, the world is half torn down or half built; nothing
-- should be read from it. Set by the LoadMap hook and cleared once the new
-- world's game state exists. The deadline is for a build that has the one hook
-- but not the other: being stuck "loading" forever would turn the mod off.
local LOADING_TIMEOUT_S = 60
local loading_until = nil

local function valid(object)
    if not object then return false end
    local ok, is = pcall(function() return object:IsValid() end)
    return ok and is
end

local function loading()
    if loading_until and os.time() < loading_until then return true end
    loading_until = nil
    return false
end

-- Both hooks run on the game thread, and both are optional: a build without
-- them still works through the scan.
pcall(RegisterLoadMapPreHook, function()
    game_state, database = nil, nil
    loading_until = os.time() + LOADING_TIMEOUT_S
end)

pcall(RegisterInitGameStatePostHook, function(context)
    local ok, state = pcall(function() return context:get().GameState end)
    if ok and valid(state) then
        game_state = state
        scan_found(state_scans)
        loading_until = nil
    end
end)

local function current_game_state()
    if loading() then return nil end
    if valid(game_state) then return game_state end
    game_state = nil

    if not UEHelpers or not may_scan(state_scans) then return nil end
    local ok, state = pcall(UEHelpers.GetGameStateBase)
    if ok and valid(state) then
        game_state = state
        scan_found(state_scans)
        return state
    end
    scan_failed(state_scans)
    return nil
end

function players.world()
    local state = current_game_state()
    if not state then return nil end
    local ok, w = pcall(function() return state:GetWorld() end)
    if ok and valid(w) then return w end
    return nil
end

-- An identity for the loaded world, so the pool can tell that a *different*
-- one has been loaded without the game being restarted -- go to the main menu,
-- load another save, and everything remembered about the last world is wrong.
--
-- The game state's address stands for the world: each loaded world gets its
-- own. Addresses do get reused, so two worlds can in principle look like one;
-- that costs a missed reset, which is the direction worth being wrong in,
-- because the other one would throw away good baselines mid-session.
function players.world_id()
    local state = current_game_state()
    if not state then return nil end
    local ok, address = pcall(function() return state:GetAddress() end)
    if ok and address then return tostring(address) end
    return nil
end

-- A pawn worth reading and paying: one a player is actually in control of.
--
-- IsValid alone stays true for a moment after a character dies, is replaced
-- on respawn, or belongs to a player who is disconnecting. Paying one of
-- those runs the game's levelling, party and pal code on a character being
-- torn down, and a fault in there is a native crash no pcall catches. A pawn
-- somebody is playing has a controller; one in any of those states does not.
local function in_play(pawn)
    if not valid(pawn) then return false end
    local ok, playing = pcall(function()
        if pawn.bActorIsBeingDestroyed then return false end
        return valid(pawn.Controller)
    end)
    return ok and playing
end

-- Every player currently connected and in play, as pawns.
-- GameState.PlayerArray to PlayerState.PawnPrivate, as UEHelpers.GetAllPlayers
-- does, minus its scan. One entry at a time, so a player state being destroyed
-- costs only that player, not the whole tick.
function players.connected()
    local state = current_game_state()
    if not state then return {} end

    local ok, list = pcall(function() return state.PlayerArray end)
    if not (ok and list) then return {} end
    local counted, n = pcall(function() return #list end)
    if not counted then return {} end

    local out = {}
    for i = 1, n do
        local got, pawn = pcall(function()
            local player_state = list[i]
            if not valid(player_state) then return nil end
            return player_state.PawnPrivate
        end)
        if got and in_play(pawn) then out[#out + 1] = pawn end
    end
    return out
end

-- Reaching a character's individual parameter, which is where XP lives.
--
-- All four names are in the shipping binary, but which one is a reflected
-- UFunction (and so reachable from Lua) is not something the binary says. Try
-- them in order and remember what worked, so a patch that moves the access path
-- costs a different branch rather than a rewrite.
local ACCESSORS = {
    {
        name = "character:GetIndividualCharacterParameter()",
        get = function(c) return c:GetIndividualCharacterParameter() end,
    },
    {
        name = "character:GetCharacterParameterComponent():GetIndividualParameter()",
        get = function(c) return c:GetCharacterParameterComponent():GetIndividualParameter() end,
    },
    {
        name = "character.CharacterParameterComponent.IndividualParameter",
        get = function(c) return c.CharacterParameterComponent.IndividualParameter end,
    },
    {
        name = "character.IndividualParameter",
        get = function(c) return c.IndividualParameter end,
    },
}

local chosen = nil

local function usable(parameter)
    if not parameter then return false end
    local ok, valid = pcall(function() return parameter:IsValid() end)
    if not (ok and valid) then return false end
    return pcall(function() return parameter:GetExp() end)
end

local function individual_parameter(character)
    if not (character and character:IsValid()) then return nil end

    if chosen then
        local ok, parameter = pcall(chosen.get, character)
        if ok and usable(parameter) then return parameter end
        chosen = nil  -- it stopped working; look again
    end

    for _, accessor in ipairs(ACCESSORS) do
        local ok, parameter = pcall(accessor.get, character)
        if ok and usable(parameter) then
            chosen = accessor
            return parameter
        end
    end
    return nil
end

-- Which accessor is in use, for the probe to report. nil until one is found.
function players.access_path()
    return chosen and chosen.name or nil
end

local function number(value)
    if type(value) == "number" then return value end
    local ok, inner = pcall(function() return value:get() end)
    if ok and type(inner) == "number" then return inner end
    return nil
end

-- Total XP earned over the character's life, not progress within the level: a
-- save stores 73,865 for a level 21 player whose level began at 68,784. That
-- makes the difference between two readings the amount actually earned.
function players.exp(character)
    local parameter = individual_parameter(character)
    if not parameter then return nil end
    local ok, value = pcall(function() return parameter:GetExp() end)
    if not ok then return nil end
    return number(value)
end

function players.level(character)
    local parameter = individual_parameter(character)
    if not parameter then return nil end
    local ok, value = pcall(function() return parameter:GetLevel() end)
    if not ok then return nil end
    return number(value)
end

local function player_state(character)
    local ok, state = pcall(function() return character:GetPlayerState() end)
    if ok and state and state:IsValid() then return state end
    ok, state = pcall(function() return character.PlayerState end)
    if ok and state and state:IsValid() then return state end
    return nil
end

-- A stable identity. The player's UId survives a reconnect and is not reused,
-- unlike an object address.
function players.key(character)
    if not (character and character:IsValid()) then return nil end

    local state = player_state(character)
    if state then
        local ok, text = pcall(function()
            local uid = state.PlayerUId
            -- The four words come back as signed integers, so a high bit set
            -- prints as FFFFFFFFD0686E06 rather than D0686E06. Mask to 32 bits
            -- to get the form the save files use.
            local function word(v) return (v or 0) & 0xFFFFFFFF end
            return string.format("%08X-%08X-%08X-%08X",
                word(uid.A), word(uid.B), word(uid.C), word(uid.D))
        end)
        if ok and text then return text end
    end

    local addressed, address = pcall(function() return character:GetAddress() end)
    if addressed and address then return tostring(address) end
    return nil
end

-- Straight-line distance between two characters, in Unreal units, or nil if
-- either position cannot be read. Used to tell players the game has already
-- shared XP between from players who are too far apart for that.
function players.distance(a, b)
    local ok, d = pcall(function()
        local pa, pb = a:K2_GetActorLocation(), b:K2_GetActorLocation()
        local dx, dy, dz = pa.X - pb.X, pa.Y - pb.Y, pa.Z - pb.Z
        return math.sqrt(dx * dx + dy * dy + dz * dz)
    end)
    if ok then return d end
    return nil
end

function players.name(character)
    if not (character and character:IsValid()) then return "?" end

    local state = player_state(character)
    if state then
        local ok, n = pcall(function() return state.PlayerNamePrivate:ToString() end)
        if ok and n then return n end
    end
    return "?"
end

-- Paying a player.
--
-- Through the game's own function rather than by writing the Exp field, so
-- level-ups, the UI and replication happen normally:
--
--   AddExpValue_forPlayerParty_Server(ExpValue: Int64,
--                                     GiftPlayerList: Array of PalPlayerCharacter,
--                                     isCallDelegate: Bool)
--
-- Named recipients, no radius, nothing for the game to forward to bystanders.
-- That is a correctness requirement, not a preference: the pool moves everybody
-- toward the highest total, so a payout that also raises a bystander moves the
-- top every time it is approached. The sphere-based alternative leaks by
-- design and is not used; if this call fails, the mod shares nothing.

-- nil until the list-based call has been tried, then true or false for good.
local precise_works = nil

local function exp_database()
    if valid(database) then return database end
    database = nil
    if loading() or not may_scan(database_scans) then return nil end
    local ok, found = pcall(FindFirstOf, "PalExpDatabase")
    if ok and valid(found) then
        database = found
        scan_found(database_scans)
        return database
    end
    scan_failed(database_scans)
    return nil
end

-- One of "paid", "unverified", "unavailable" or "failed".
--
-- On the first attempt, check the XP actually moved. A call that raises is easy
-- to notice; one that quietly does nothing would leave the pool believing it
-- had paid everybody, forever.
--
-- The four answers are kept apart because only one of them says anything about
-- the route. A call that raised is a broken route. A total that could not be
-- read back afterwards is a bad moment -- a level-up, a respawn, a pawn
-- streaming in -- and says nothing at all; treating it as a broken route turns
-- one unreadable instant into a whole session with no sharing in it. A database
-- that is not there yet is neither, and is worth waiting a tick for.
local function grant_by_list(character, amount)
    local db = exp_database()
    if not db then return "unavailable" end

    local verify = (precise_works == nil)
    local before = verify and players.exp(character) or nil

    local ok = pcall(function()
        db:AddExpValue_forPlayerParty_Server(amount, { character }, true)
    end)
    if not ok then return "failed" end
    if not verify then return "paid" end

    local after = players.exp(character)
    if not (before and after) then return "unverified" end
    return after > before and "paid" or "failed"
end

local said_unverified = false

-- How many scans in a row that found no PalExpDatabase is no longer "it has
-- not spawned yet". Counted in scans, not ticks: the scans back off, so five of
-- them span over a minute of a world being loaded, and a build is not called
-- broken over one early tick.
local MISSING_DATABASE_LIMIT = 5

function players.grant(character, amount)
    if not in_play(character) then return false end
    if not amount or amount <= 0 then return false end
    if precise_works == false then return false end

    local outcome = grant_by_list(character, amount)
    if outcome == "unavailable" then
        if database_scans.failures >= MISSING_DATABASE_LIMIT and precise_works == nil then
            precise_works = false
            print(string.format(
                "[SharedXPPool] PalExpDatabase was not found in %d scans, so there"
                .. " is nothing to pay anybody through -- and no safe fallback,"
                .. " because a payout that reaches bystanders would make the pool"
                .. " chase a moving target\n", database_scans.failures))
        end
        return false
    end

    if outcome == "paid" then
        if precise_works == nil then
            precise_works = true
            print("[SharedXPPool] paying via AddExpValue_forPlayerParty_Server"
                .. " -- named recipients, nothing forwarded to bystanders\n")
        end
        return true
    end

    -- The payout went out and almost certainly landed; the reading that would
    -- have proved it did not come back. Leave precise_works nil so the next
    -- payout checks again, and say it once, so a log that never gets the
    -- confirmation line above is not a mystery. The pool watches every later
    -- payout land on its own, so nothing here is left permanently unchecked.
    if outcome == "unverified" then
        if not said_unverified then
            said_unverified = true
            print("[SharedXPPool] paid, but could not read the total back to confirm"
                .. " it -- checking again on the next payout\n")
        end
        return true
    end

    if outcome == "unavailable" then
        return false
    end

    if precise_works == nil then
        precise_works = false
        print("[SharedXPPool] AddExpValue_forPlayerParty_Server does not work on this"
            .. " build, and there is no safe fallback -- a payout that reaches"
            .. " bystanders would make the pool chase a moving target\n")
    end
    return false
end

-- Which route is in use: true, false, or nil before anything has been paid.
function players.precise_payout()
    return precise_works
end

return players
