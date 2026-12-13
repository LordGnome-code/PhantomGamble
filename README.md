# DecentGamble

Group gold gambling for World of Warcraft: Forever, with lifetime win/loss tracking.

## Install
1. Copy the `DecentGamble` folder into your WoW Forever client's `Interface\AddOns` folder
   (inside the WoW Forever game folder in your World of Warcraft install).
2. Restart the game or `/reload`. If it shows as "out of date" on the character screen,
   tick **Load out of date AddOns** or update the `## Interface:` line in `DecentGamble.toc`
   (in game, `/dump select(4, GetBuildInfo())` prints the right number).

## Coming from phantomGamble?
Your stats carry over. Do either one:
- **Easiest:** install DecentGamble but leave phantomGamble enabled for one login. DecentGamble
  copies everything over and tells you in chat. Then delete the `phantomGamble` folder.
- **Or:** in `WTF\Account\<ACCOUNT>\SavedVariables\`, rename `phantomGamble.lua` to
  `DecentGamble.lua` before logging in, then delete the old addon folder.

## How to play
1. `/dg` (or left-click the coin on the minimap) to open the window.
2. Enter the bet in the gold, silver and copper boxes and pick the channel (Party / Raid / Guild).
   Silver and copper are optional; leave them blank for a gold-only bet.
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
**Lifetime Stats** button (or right-click minimap, or `/dg stats`): net gold, total won, total lost
and W-L for every player you've hosted, sortable, plus a recent-games log, an
**Announce Top 5** button, and an **Announce Biggest Losers** button. The loser announcement lists up to five players with negative lifetime net gold, worst net first. Stats are saved account-wide in `DecentGambleDB`.

## Silver & copper bets
Leave silver and copper blank and nothing mentions them. If you fill them in, rolls count in the
smallest coin used: a `5g 50s` bet is `/roll 550` and every point is 1 silver, so rolls of
500 vs 123 means 377s = **3g 77s** owed.
Because `/roll` tops out at 1,000,000, gold-only bets max out at 1,000,000g, bets using silver
at 10,000g, and bets using copper at 100g.

## Two-part names (WoW Forever)
Every character has a first and second name, and the game doesn't always show both.
DecentGamble treats `Kael` and `Kael Sunstrider` as the same player, recognizes you by your
character ID, and folds any stats saved under just your first name into your full name.
If two players in one game share a first name and a roll only shows that first name, you'll
get a warning instead of a guess. To combine two stats entries by hand:
`/dg merge Kael > Kael Sunstrider`

## Commands
`/dg` toggle · `/dg stats` · `/dg config` · `/dg minimap` · `/dg reset` · `/dg merge A > B` · `/dg help`

## Notes
- The addon only tracks results; players still trade the gold themselves.
- Say/Yell aren't offered: Blizzard blocks addons from posting there automatically.
- Stats are recorded from the host's point of view — only games you run are counted.
