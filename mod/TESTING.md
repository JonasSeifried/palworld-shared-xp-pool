# Testing a release

The suite covers the rule. It cannot cover UE4SS, and it cannot cover a second
player, so a release gets tried in a game as well.

```
lua mod/tests/test_pool.lua
```

**Run `.\tools\unlink_mod.ps1` before installing an archive.** `link_mod.ps1`
makes the game's mod folder a junction into this repo, and extracting an
archive while that junction is there writes through it and overwrites the
working tree.

The load path differs per install route; the behaviour does not. So test
loading on each route with one player, and test sharing once with two.

## What a change needs

Not every fix needs a second player. What decides it is what the change
touches:

| The change touches | Run |
|---|---|
| The rule -- amounts, rounding, when to pay, the join wait | the suite; the fake covers joins, leaves and deaths |
| Logs, settings, docs, store text | the suite |
| Reaching into the game -- finding players, reading xp, paying, threading | the suite, a solo launch that loads, and the five-minute check |
| A Palworld or UE4SS update | the five-minute check |
| Something large, or the first release after it | all of phase B |

The five-minute check: the other player joins, one of you earns xp, the other's
total climbs on their own screen. It is the only thing that proves a payout
reaches a player on another machine, which nothing solo can stand in for.

## Phase A -- does it load

Only one UE4SS can be installed at a time, so these are sequential. Ordered to
switch UE4SS once: A3 uses a manual install, A2 and A1 share a Workshop one.

| | UE4SS from | Mod from | Loads from |
|---|---|---|---|
| A3 | Okaetsu's GitHub release | the archive | `Pal\Binaries\Win64\ue4ss\Mods\` |
| A2 | Steam Workshop | the archive | `Mods\NativeMods\UE4SS\Mods\` |
| A1 | Steam Workshop | a hidden Workshop item | `Mods\NativeMods\UE4SS\Mods\` |

The archive installs three copies, one per layout, so a pass does not say which
one loaded. Delete the two you are not testing first, or the result means
nothing.

A1 needs an upload, but not a public one: the Palworld Mod Uploader creates
items hidden, and you can subscribe to your own hidden item. It is the only
test of the subscription path and of the payload loading *without* an
`enabled.txt`, so a manual copy cannot stand in for it.

Pass: in `UE4SS.log`, which sits next to the UE4SS dll and therefore moves with
the install route --

```
[SharedXPPool] loading
[SharedXPPool] sharing active, checking every 1000 ms
[SharedXPPool] ready -- bound: F11 pause/resume sharing  (debug keys off)
```

Disable a manual UE4SS by renaming `dwmapi.dll` to `dwmapi.dll.bak`, which is
what Okaetsu's release notes suggest. Unsubscribe the Workshop one in Steam.
Never both at once -- two copies load and the game crashes on launch.

### Results, v1.0.0-beta.1, 2026-09-20

All three routes loaded. Two things worth keeping:

**The Workshop route reports itself differently.** A3 and A2 log `Mod
'SharedXPPool' has enabled.txt, starting mod.`; A1 logs `Starting Lua mod
'SharedXPPool'` with no mention of `enabled.txt`. That is Palworld's own Mod
Management enabling it, and it confirms the Workshop payload is right to leave
the file out.

**The world object changes three times a session, then stops.** Twice between
launching the game and the main menu, once on entering a world, and never
again -- measured across two full logs. `pool.lua` leans on that: a change is
only acted on when there is something to forget, so the transitions at startup
are silent. If a future build logs `a different world is loaded` repeatedly
during play, that assumption has broken.

## Phase B -- does it share

Two players, once. **Host a throwaway world for the first run**, not one that
matters: the mod grants XP that cannot be taken back. The mod runs on the host,
so it goes on whoever hosts.

1. Both join, and confirm two players are seen. Below two, every tick is a
   deliberate no-op and nothing is being tested.
2. One player earns XP far away from the other.
3. `paying via AddExpValue_forPlayerParty_Server` appears. That is the first
   payout verifying, and the session is doing real work from here.
4. The player behind climbs and levels up on their own. The player in front
   never moves.
5. F11 -> `sharing PAUSED`, earn XP, nobody is topped up, F11 again.
6. The player behind logs out, the other earns, they come back and are caught
   up -- about ten seconds after they appear, not at once: a joining player's
   reading has to hold that long first, in case it is a placeholder from a save
   still loading. No login hook is involved; it is the same rule.
7. The player behind dies while owed XP, and respawns. Nothing happens while
   they are dead; they are caught up once they are back.
8. Play for at least twenty minutes, with travel, dungeons and deaths. The game
   must not crash, and there must be no stutter once a second -- the tick now
   runs between frames, so any cost it has is the game's.

For the session, set `config.verbose = true` on the host (it ships off). It logs
`<name> is here with <n> xp` when a player arrives, which is what shows whether
a join reads a placeholder first, and the arithmetic of every payout.

Lines that mean an assumption about the game was wrong:

- `is here with 0 xp` for somebody who is plainly not new, followed later by
  their real total -> a join does read a placeholder first. Fine if it settles
  inside the ten seconds; if not, raise the 10000 in `JOIN_SETTLE_TICKS`.
- `could not schedule the next check` or `cannot run code on the game thread`
  -> the UE4SS build lacks what the mod needs to stay off the async thread.
- `has been paid N times without their total moving`, while XP is visibly
  moving in game -> the game applies XP more slowly than assumed. Raise
  `STUCK_AFTER` in `pool.lua`.
- `read ... below the ... seen before`, recurring in ordinary play -> the
  refusal rule is too strict. It no longer lowers a baseline on its own, which
  is deliberate, so a false positive now persists instead of healing.

### Results, v1.0.0-beta.2, 2026-09-20

Two players on a hosted test world, apart. It works, and the XP arrived on the
other machine as well as in the host's log.

`paying via AddExpValue_forPlayerParty_Server` on the first payout, and the
arithmetic matches the rule exactly: 721 behind paid 180, 541 paid 135, 406
paid 101. Pause held through eleven XP earned and paid nobody; resume caught
up. A player who logged out, missed a chunk and rejoined was level again within
seconds, with no login hook involved. Neither `does not go down` nor `without
their total moving` appeared, and the world message fired once, on leaving the
world, which is the beta.2 fix behaving in a game.

One thing to fix, and it is the reason a phase B exists: the tail dribbled. Ten
XP of mining crossed one point per second for ten seconds, because at 0.25
every gap of seven or less rounds down to the minimum payout and the minimum
was 1. Raised to `MIN_STEP`, so a gap worth less than one early-game action
closes in a single tick.

### Results, v1.0.0-beta.3, 2026-09-20

The re-test of the raised minimum. Twelve payouts, every one matching the rule:
62 behind paid 25, then 37 paid 25, then 12 paid 12; after that every small gap
-- 2, 5, 10, 11 -- closed in a single tick paying exactly the gap. No tail.

Two things this session proved that the earlier ones did not:

**The overshoot clamp carries ordinary play.** It used to matter only for a
`catch_up_rate` above 1; now the minimum is larger than most early gaps, so
every payout under 25 relies on it. Across the whole session the player behind
never once read above the player in front, and every gap closed to exact
equality.

**Granted XP survives a restart.** Both players rejoined at 2067, which is
exactly where the previous session left them. The XP the mod hands out goes
through the game's own path and is saved like any other, rather than living in
memory until the world unloads.

The pal question is still open: payouts of 2 to 25 give a pal roughly 0 to 5,
where the old 1-XP dribbles gave it nothing. That is closer to what the README
promises than the old behaviour was, and small enough that it was not visible
in a session. Nobody has watched for it deliberately.

### Results, v1.0.1, 2026-12-02

The crash fix: every touch of a game object moved onto the game thread, and the
player list read from a cached GameState instead of a scan of every object.

**Solo first, because the crash did not need two players.** A stress build
(since removed) paid on every frame. With the old scheduling it crashed nine
seconds in, with the access violation the report described. With the new one it
ran eleven minutes through deaths, respawns and teleports, and a tick cost 0.03
ms where the first attempt at the fix cost 64 -- that attempt scanned for the
world every second, and the scan was the once-a-second stutter.

**Then two players, briefly, the host carrying the mod.** About four minutes:

- The join wait held to the tick: Keddo seen at 18:36:55, first payout at
  18:37:05. A moment before that one player read as unreadable and was skipped,
  which is the join the wait exists for.
- A remote player passed the new in-play check and was paid through the
  game-thread path; the xp arrived on their screen. 7246 behind closed in
  nineteen ticks, matching the rule exactly (7246 paid 1811, 5435 paid 1358,
  ... 24 paid 24), then every small gap closed in one tick.
- Pause held through 159 xp earned; resume closed it in six ticks.

Not done: a rejoin after missing xp, a death while owed, and a long two-player
session. The first two the suite covers; the long session is the solo run's to
answer, since the crash was a threading race and not a second-player one.
