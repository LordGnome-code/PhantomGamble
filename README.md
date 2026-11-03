# phantomGamble

Group gold gambling for World of Warcraft: Forever, with lifetime win/loss tracking.

## Install
1. Copy the `phantomGamble` folder into your WoW Forever client's `Interface\AddOns` folder
   (inside the WoW Forever game folder in your World of Warcraft install).
2. Restart the game or `/reload`. If it shows as "out of date" on the character screen,
   tick **Load out of date AddOns** or update the `## Interface:` line in `phantomGamble.toc`
   (in game, `/dump select(4, GetBuildInfo())` prints the right number).

## How to play
1. `/pg` (or left-click the coin on the minimap) to open the window.
2. Enter the bet in gold and pick the channel (Party / Raid / Guild).
3. **Open Entries** — players type `1` in that chat to join (`-1` to leave).
4. **Last Call** starts a countdown that closes entries automatically, or click **Start Rolling**.
5. Everyone does `/roll <bet>` (your own **Roll** button does it for you).
6. Lowest roll pays the highest roll the difference. Ties for high or low are settled by re-rolls
   between only the tied players.

During rolls: **Remind** pings the slowpokes, **Drop Non-Rollers** removes AFK players
(skipping a *low* tie-breaker counts as losing it), **Cancel Game** ends with no payout.

Rolls of the wrong range (e.g. `/roll` instead of `/roll 500`) are ignored and flagged to you.

## Settings (gear icon, top right of the window)
Join / leave words, default bet, last-call seconds, auto-join yourself, announce results,
whisper the loser, lock window, show on login, minimap button, window scale,
reset window position, reset lifetime stats.

## Lifetime stats
**Lifetime Stats** button (or right-click minimap, or `/pg stats`): net gold, total won, total lost
and W-L for every player you've hosted, sortable, plus a recent-games log and an
**Announce Top 5** button. Stats are saved account-wide in `PhantomGambleDB`.

## Commands
`/pg` toggle · `/pg stats` · `/pg config` · `/pg minimap` · `/pg reset` · `/pg help`

## Notes
- The addon only tracks results; players still trade the gold themselves.
- Say/Yell aren't offered: Blizzard blocks addons from posting there automatically.
- Stats are recorded from the host's point of view — only games you run are counted.
