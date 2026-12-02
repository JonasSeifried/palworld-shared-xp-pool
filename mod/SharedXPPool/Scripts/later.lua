-- Running something later, on the game thread.
--
-- UE4SS's ExecuteWithDelay runs its callback on the mod's async thread, while
-- the game carries on in its own. Everything the pool does touches live
-- objects -- GameState.PlayerArray, pawns, GetExp, the payout -- and from the
-- async thread every one of those races the game: a player joining or leaving,
-- a pawn respawning, a garbage collection pass. Usually nothing overlaps. Every
-- few minutes something does, the read lands on freed memory, and the game
-- dies with an access violation that no pcall can catch.
--
-- That was a player report, not a guess: "crashes every 3-15 minutes", and a
-- stress test with the old scheduling crashed nine seconds into paying. So
-- nothing in this mod touches a game object except from here, from a hook
-- (which UE4SS already runs on the game thread), or from a key press routed
-- through on_game_thread.

local later = {}

-- Whether this UE4SS build can run anything on the game thread at all.
-- ExecuteInGameThread has been there since 2.x, so in practice this is always
-- true; when it is not, the mod refuses rather than run the code that crashed.
function later.available()
    return type(ExecuteInGameThreadWithDelay) == "function"
        or type(ExecuteInGameThread) == "function"
end

local said_unavailable = false

local function refuse()
    if said_unavailable then return false end
    said_unavailable = true
    print("[SharedXPPool] this UE4SS build cannot run code on the game thread,"
        .. " and running off it crashes the game -- the mod is doing nothing."
        .. " Update UE4SS\n")
    return false
end

-- Run fn on the game thread as soon as it is free. False if it cannot be.
function later.on_game_thread(fn)
    if type(ExecuteInGameThread) ~= "function" then return refuse() end
    ExecuteInGameThread(fn)
    return true
end

-- Run fn on the game thread after ms milliseconds. False if it cannot be.
--
-- ExecuteInGameThreadWithDelay counts down and runs on the game thread in one
-- step; builds older than it get the delay from the async thread and hand the
-- work over once it is up, touching nothing in the meantime.
function later.after(ms, fn)
    if type(ExecuteInGameThreadWithDelay) == "function" then
        ExecuteInGameThreadWithDelay(ms, fn)
        return true
    end
    if type(ExecuteInGameThread) ~= "function" then return refuse() end
    ExecuteWithDelay(ms, function() later.on_game_thread(fn) end)
    return true
end

return later
