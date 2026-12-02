-- Just enough of the UE4SS and Palworld API to exercise the mod's logic
-- outside the game. Only the calls the mod actually makes are here; anything
-- else should fail loudly rather than quietly return nil.

local fake = {}

local state

-- UE4SS runs ExecuteWithDelay callbacks and key presses on its own async
-- thread, and a game object touched from there races the game: freed memory,
-- an access violation, a crash every few minutes that no pcall catches. Here
-- the touch is recorded instead, so a test can assert it never happens.
local function touch(what)
    if not state.game_thread and not state.off_thread_access then
        state.off_thread_access = what .. " touched off the game thread"
    end
end

-- The mod tries several ways to reach a character's individual parameter,
-- because which one is reachable from Lua is build-dependent. The fake
-- implements only the second, so the tests exercise the fall-through rather
-- than the happy first guess.
local function make_parameter(player)
    return {
        IsValid = function() return true end,
        GetExp = function()
            touch("GetExp")
            state.exp_reads = state.exp_reads + 1
            return player._exp
        end,
        GetLevel = function() return player._level end,
    }
end

function fake.reset(player_names)
    state = {
        players = {},
        grants = {},     -- { character = <fake player>, amount = n }
        hooks = {},
        keybinds = {},   -- key -> handler
        output = {},
        -- When set, a grant raises every player, not just the one standing at
        -- the target point. This is what the game actually does: paying one
        -- player raised the other too, because Palworld shares XP with nearby
        -- players and the exp call is a sphere. It is the behaviour that turned
        -- the first live run into a feedback loop.
        propagate = false,
        -- Set by make_property when a type-specific accessor is used on the
        -- wrong property kind, which in game is a crash rather than an error.
        unsafe_property_access = false,
        -- Whether the list-based payout can be reached at all, so a test can
        -- force the radius fallback.
        precise_available = true,
        -- Whether a payout actually moves the number. Set false to model a
        -- call that succeeds and quietly does nothing -- a recipient the game
        -- will not take past the level cap, or a patched-out function.
        grants_land = true,
        -- The loaded world's identity. Change it to model the host returning
        -- to the menu and loading a different save without restarting.
        world_id = 0x9000,
        sphere_calls = 0,
        delayed = {},    -- { callback, game_thread }
        -- Tests that call pool.tick directly stand in for the game thread.
        game_thread = true,
        off_thread_access = nil,
        -- World scans the mod has made, and whether there is a world to find.
        -- The clock the mod's backoffs read, in seconds. fake.advance moves it.
        clock = 1000000,
        scans = 0,
        -- XP readings taken, for holding the mod to not reading when alone.
        exp_reads = 0,
        -- Put a player state in the list that raises when touched, as one
        -- being destroyed mid-read can.
        broken_entry = false,
        no_game_state = false,
        init_game_state_hook = nil,
    }

    for i, name in ipairs(player_names or {}) do
        state.players[i] = fake.add_player(name, 0, 1)
    end

    return state
end

function fake.add_player(name, exp, level)
    local index = #state.players + 1
    local player
    player = {
        _name = name,
        _exp = exp or 0,
        _level = level or 1,
        _index = index,
        IsValid = function() return true end,
        GetAddress = function(self) return 0x1000 + self._index end,
        -- In play: possessed by a controller. Set to nil to model a character
        -- that has died, is being replaced on respawn, or whose player is
        -- leaving -- still IsValid, and not safe to pay.
        Controller = { IsValid = function() return true end },
        bActorIsBeingDestroyed = false,
        -- Distinct positions: the real grant resolves a recipient by
        -- overlapping a sphere at a point. Set _x to place players a chosen
        -- distance apart.
        K2_GetActorLocation = function(self)
            return { X = self._x or (self._index * 10000), Y = 0, Z = 0 }
        end,
        GetCharacterParameterComponent = function(self)
            return { GetIndividualParameter = function() return make_parameter(self) end }
        end,
        GetPlayerState = function(self)
            return {
                IsValid = function() return true end,
                PlayerNamePrivate = { ToString = function() return self._name end },
                PlayerUId = { A = self._index, B = 0, C = 0, D = 0 },
            }
        end,
    }

    if state.players[index] ~= player then
        state.players[index] = player
    end
    return player
end

function fake.state() return state end

-- Run whatever has been queued so far, once each, on the thread it was queued
-- for.
function fake.run_delayed()
    local queued = state.delayed
    state.delayed = {}
    for _, entry in ipairs(queued) do
        local was = state.game_thread
        state.game_thread = entry.game_thread
        entry.callback()
        state.game_thread = was
    end
    return #queued
end

-- Let time pass, for the scan backoffs.
function fake.advance(seconds)
    state.clock = state.clock + seconds
end

-- Remove the game-thread scheduling functions, to model an older UE4SS.
function fake.without(...)
    for _, name in ipairs({ ... }) do _G[name] = nil end
end

function fake.param(value)
    return { get = function() return value end }
end

local utility = {
    IsValid = function() return true end,

    GetPlayerListDisplayMessages = function(_, _)
        local list = {}
        for i, p in ipairs(state.players) do
            list[i] = { get = function() return { ToString = function() return p._name end } end }
        end
        return list
    end,

    GetPlayerCharacterByPlayerIndex = function(_, _, index)
        return state.players[index + 1]
    end,

    -- Granting really moves the number, so the mod's own payouts come back
    -- round on the next reading exactly as they would in game. Without that,
    -- the bookkeeping that stops a payout being mirrored again is untested.
    GiveExpToAroundPlayerCharacter = function(_, _, location, radius, amount, _)
        local target = nil
        for _, p in ipairs(state.players) do
            local at = p:K2_GetActorLocation()
            if at.X == location.X and at.Y == location.Y and at.Z == location.Z then
                target = p
                break
            end
        end
        if not target then
            error("GiveExpToAroundPlayerCharacter: nobody at that location")
        end

        state.sphere_calls = state.sphere_calls + 1
        state.grants[#state.grants + 1] = { character = target, amount = amount }

        for _, p in ipairs(state.players) do
            if p == target or state.propagate then
                p._exp = p._exp + amount
            end
        end
    end,
}

-- The list-based payout: it names its recipients, so nothing is forwarded to
-- bystanders even when the game would otherwise share.
local exp_database = {
    IsValid = function() return true end,
    GetFullName = function() return "BP_PalExpDatabase_C /Engine/Transient.fake" end,
    AddExpValue_forPlayerParty_Server = function(_, amount, gift_list, _)
        touch("AddExpValue_forPlayerParty_Server")
        for _, character in ipairs(gift_list) do
            if state.grants_land then character._exp = character._exp + amount end
            state.grants[#state.grants + 1] = { character = character, amount = amount }
        end
    end,
}

-- UEHelpers ships with UE4SS and the mod requires it by name. Standing it up
-- through package.preload means the mod's own require finds it, rather than the
-- test reaching inside the mod to inject anything.
-- The loaded world's game state. It belongs to the world that was loaded when
-- it was made: change state.world_id to model loading another world, and the
-- old one stops being valid, as a destroyed actor does in game.
function fake.game_state()
    local world = state.world_id
    local game_state = {
        IsValid = function() return state.world_id == world end,
        -- The pool tells one world from another by address.
        GetAddress = function() return world end,
        GetWorld = function()
            touch("GetWorld")
            return { IsValid = function() return state.world_id == world end }
        end,
    }
    -- Read fresh each time, so players added later show up as they do in game.
    return setmetatable(game_state, {
        __index = function(_, key)
            if key ~= "PlayerArray" then return nil end
            touch("PlayerArray")
            local list = {}
            if state.broken_entry then
                list[1] = setmetatable({}, { __index = function() error("destroyed") end })
            end
            for _, p in ipairs(state.players) do
                list[#list + 1] = { IsValid = function() return true end, PawnPrivate = p }
            end
            return list
        end,
    })
end

local function install_uehelpers()
    package.loaded["UEHelpers"] = nil
    package.preload["UEHelpers"] = function()
        return {
            -- The expensive one in game: a scan of every object. Counted, so a
            -- test can hold the mod to not doing it every tick.
            GetGameStateBase = function()
                touch("GetGameStateBase")
                state.scans = state.scans + 1
                if state.no_game_state then return { IsValid = function() return false end } end
                return fake.game_state()
            end,
        }
    end
end

-- A reflected property, with the accessors that only exist on its own kind.
--
-- In game, calling GetInner on a non-array (or GetStruct on a non-struct) reads
-- a wrong offset and kills the process -- it is not a catchable error, and it
-- did kill it once. Here a mismatched call is recorded and raised, so a test
-- can assert it never happened even though the code under test wraps these in
-- pcall.
local function named(text)
    return { GetFName = function() return { ToString = function() return text end } end }
end

local function make_property(name, kind, extras)
    extras = extras or {}
    local property = named(name)
    property.GetClass = function() return named(kind) end

    local function only_for(allowed, accessor, value)
        return function()
            local permitted = false
            for _, k in ipairs(allowed) do
                if k == kind then permitted = true end
            end
            if not permitted then
                state.unsafe_property_access =
                    accessor .. " on a " .. kind .. " would crash the game"
                error(state.unsafe_property_access)
            end
            return value
        end
    end

    property.GetInner = only_for({ "ArrayProperty" }, "GetInner", extras.inner)
    property.GetPropertyClass = only_for({ "ObjectProperty", "ClassProperty" },
        "GetPropertyClass", extras.class)
    property.GetStruct = only_for({ "StructProperty" }, "GetStruct", extras.struct)

    return property
end

local EXP_FUNCTIONS = {
    ["/Script/Pal.PalExpDatabase:AddExpValue_forPlayerParty_Server"] = {
        make_property("ExpValue", "Int64Property"),
        make_property("GiftPlayerList", "ArrayProperty", {
            inner = make_property("Item", "ObjectProperty",
                { class = named("PalPlayerCharacter") }),
        }),
        make_property("isCallDelegate", "BoolProperty"),
    },
    ["/Script/Pal.PalUtility:GiveExpToAroundPlayerCharacter"] = {
        make_property("WorldContextObject", "ObjectProperty",
            { class = named("Object") }),
        make_property("Center", "StructProperty", { struct = named("Vector") }),
        make_property("Radius", "FloatProperty"),
        make_property("Exp", "FloatProperty"),
        make_property("bCallDelegate", "BoolProperty"),
    },
}

function fake.install()
    install_uehelpers()

    _G.StaticFindObject = function(path)
        if path == "/Script/Pal.Default__PalUtility" then return utility end

        local properties = EXP_FUNCTIONS[path]
        if properties then
            return {
                IsValid = function() return true end,
                GetFullName = function() return "Function " .. path end,
                ForEachProperty = function(_, visit)
                    for _, property in ipairs(properties) do visit(property) end
                end,
            }
        end
        return nil
    end

    _G.FindFirstOf = function(class)
        if class == "World" then return { IsValid = function() return true end } end
        if class == "PalExpDatabase" and state.precise_available then
            return exp_database
        end
        return nil
    end

    _G.FindAllOf = function() return nil end
    _G.RegisterHook = function(path, callback) state.hooks[path] = callback return 1, 2 end
    -- A key press arrives on the async thread, like ExecuteWithDelay.
    _G.RegisterKeyBind = function(key, handler)
        state.keybinds[key] = function(...)
            local was = state.game_thread
            state.game_thread = false
            handler(...)
            state.game_thread = was
        end
    end
    -- Queue rather than run. Running immediately would send the pool's
    -- self-rescheduling loop straight into a stack overflow, and never running
    -- would leave the probe's delayed reading untested. fake.run_delayed drains
    -- what is queued at that moment, so a callback that queues another one does
    -- not loop.
    -- The mod times its backoffs with os.time. A fake clock, so a test can
    -- let a minute pass without waiting one.
    os.time = function() return state.clock end
    _G.RegisterLoadMapPreHook = function(callback)
        state.load_map_hook = callback
    end
    _G.RegisterInitGameStatePostHook = function(callback)
        state.init_game_state_hook = callback
    end
    _G.ExecuteWithDelay = function(_, callback)
        state.delayed[#state.delayed + 1] = { callback = callback, game_thread = false }
    end
    _G.ExecuteInGameThreadWithDelay = function(_, callback)
        state.delayed[#state.delayed + 1] = { callback = callback, game_thread = true }
    end
    _G.ExecuteInGameThread = function(callback)
        state.delayed[#state.delayed + 1] = { callback = callback, game_thread = true }
    end
    -- Distinct values, so a test can tell the keys apart rather than watching
    -- them overwrite each other at index 0.
    _G.Key = { F6 = 6, F7 = 7, F8 = 8, F9 = 9, F11 = 11 }
    _G.print = function(line) state.output[#state.output + 1] = line end
end

return fake
