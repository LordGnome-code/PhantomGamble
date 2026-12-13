--[[
    DecentGamble
    Group gold gambling for World of Warcraft: Forever.

    How a game works:
      1. Host sets a bet (gold, or gold/silver/copper if enabled) and opens entries.
      2. Anyone in the chosen chat channel types the join word (default "1").
      3. Host closes entries; everyone does /roll <bet>.
      4. Lowest roller pays highest roller the difference between their rolls.
         Ties for highest or lowest are settled by tie-breaker re-rolls.
      5. Every result is saved to lifetime stats.

    WoW Forever characters have a first and a second name. The game may show
    either "First" or "First Second" depending on where the name comes from,
    so every incoming name is matched against both forms (see ResolveName).
]]

local ADDON_NAME = ...
local DG = CreateFrame("Frame", "DecentGambleCore")

local DB, S            -- saved variables root and settings
local PLAYER_NAME, PLAYER_GUID
local UI = {}

local PREFIX   = "[DecentGamble]"
local COLOR    = "|cffa070ff"
local MAX_ROLL = 1000000
local ROW_H    = 16
local DB_VERSION = 2
local BACKDROP_TEMPLATE = BackdropTemplateMixin and "BackdropTemplate" or nil

-- Bet units: what one point on the roll is worth, in copper.
local UNIT_VALUE = { gold = 10000, silver = 100, copper = 1 }
local UNIT_NAME  = { [10000] = "gold", [100] = "silver", [1] = "copper" }

local DEFAULTS = {
    channel        = "PARTY",
    joinWord       = "1",
    leaveWord      = "-1",
    defaultBet     = 100,      -- gold
    lastBetCopper  = nil,
    countdown      = 10,
    autoJoinHost   = true,
    announceResults= true,
    whisperLoser   = false,
    locked         = false,
    showOnLogin    = false,
    showMinimap    = true,
    minimapAngle   = 200,
    scale          = 1.0,
    maxHistory     = 100,
    statsSort      = "net",
    pos            = nil,
}

local CHANNELS = { "PARTY", "RAID", "GUILD" }
local CHANNEL_LABEL = { PARTY = "Party", RAID = "Raid", GUILD = "Guild" }
local CHANNEL_EVENTS = {
    PARTY = { CHAT_MSG_PARTY = true, CHAT_MSG_PARTY_LEADER = true },
    RAID  = { CHAT_MSG_RAID = true, CHAT_MSG_RAID_LEADER = true, CHAT_MSG_RAID_WARNING = true },
    GUILD = { CHAT_MSG_GUILD = true },
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage(COLOR .. "DecentGamble|r: " .. tostring(msg))
end

local function Commas(n)
    n = math.floor((tonumber(n) or 0) + 0.5)
    local s = tostring(math.abs(n))
    s = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    s = (s:gsub("^,", ""))
    return (n < 0 and "-" or "") .. s
end

-- Money(copper) -> "12g 34s 56c" (zero parts left out). colored = coin colors for UI only;
-- chat messages must stay plain text.
local function Money(copper, colored)
    copper = math.floor((tonumber(copper) or 0) + 0.5)
    local neg = copper < 0
    copper = math.abs(copper)
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    local parts = {}
    local gc, sc, cc, e = "", "", "", ""
    if colored then gc, sc, cc, e = "|cffffd700", "|cffc7c7cf", "|cffeda55f", "|r" end
    if g > 0 then table.insert(parts, Commas(g) .. gc .. "g" .. e) end
    if s > 0 then table.insert(parts, s .. sc .. "s" .. e) end
    if c > 0 or #parts == 0 then table.insert(parts, c .. cc .. "c" .. e) end
    if #parts == 1 and g == 0 and s == 0 and c == 0 then parts[1] = "0" .. gc .. "g" .. e end
    return (neg and "-" or "") .. table.concat(parts, " ")
end

local function MoneyColored(n)
    if n > 0 then return "|cff40ff40+|r" .. Money(n, true)
    elseif n < 0 then return "|cffff4040-|r" .. Money(-n, true) end
    return "|cffcccccc0g|r"
end

local function ShortName(n)
    if not n or n == "" then return nil end
    if Ambiguate then n = Ambiguate(n, "short") end
    n = n:gsub("%-[^%s]+$", "")      -- strip "-Realm"
    n = strtrim(n):gsub("%s+", " ")
    return n ~= "" and n or nil
end

local function FirstName(n) return n and n:match("^(%S+)") end
local function IsFullName(n) return n and n:find(" ", 1, true) ~= nil end

local function JoinNames(list, max)
    max = max or 8
    if #list <= max then return table.concat(list, ", ") end
    local t = {}
    for i = 1, max do t[i] = list[i] end
    return table.concat(t, ", ") .. (" and %d more"):format(#list - max)
end

-- Build a Lua pattern from the client's localized roll message.
local ROLL_PATTERN
do
    local fmt = RANDOM_ROLL_RESULT or "%s rolls %d (%d-%d)"
    local p = fmt:gsub("([%(%)%.%-%+%[%]%^%$%?%*])", "%%%1")
    p = p:gsub("%%%d%$s", "(.+)"):gsub("%%%d%$d", "(%%d+)")
    p = p:gsub("%%s", "(.+)"):gsub("%%d", "(%%d+)")
    ROLL_PATTERN = "^" .. p .. "$"
end

local function ChannelAvailable(ch)
    if ch == "PARTY" then return IsInGroup() end
    if ch == "RAID" then return IsInRaid() end
    if ch == "GUILD" then return IsInGuild() end
    return false
end

---------------------------------------------------------------------------
-- Stats storage (all money in copper)
---------------------------------------------------------------------------
local function NewStat()
    return { net = 0, won = 0, lost = 0, wins = 0, losses = 0, games = 0, biggestWin = 0, biggestLoss = 0 }
end

local function GetStat(name)
    local s = DB.stats[name]
    if not s then s = NewStat(); DB.stats[name] = s end
    return s
end

local function FindStatKey(name)
    if not name then return nil end
    if DB.stats[name] then return name end
    local lower = name:lower()
    for k in pairs(DB.stats) do if k:lower() == lower then return k end end
end

local function MergeStats(old, new)
    if old == new then return false end
    local a = DB.stats[old]
    if not a then return false end
    local b = GetStat(new)
    for _, k in ipairs({ "net", "won", "lost", "wins", "losses", "games" }) do b[k] = (b[k] or 0) + (a[k] or 0) end
    b.biggestWin  = math.max(b.biggestWin or 0, a.biggestWin or 0)
    b.biggestLoss = math.max(b.biggestLoss or 0, a.biggestLoss or 0)
    DB.stats[old] = nil
    for _, h in ipairs(DB.history) do
        if h.winner == old then h.winner = new end
        if h.loser == old then h.loser = new end
    end
    return true
end

---------------------------------------------------------------------------
-- Game state
---------------------------------------------------------------------------
local game = {}

local function CancelTimers()
    if game.timers then
        for _, t in ipairs(game.timers) do t:Cancel() end
    end
    game.timers = nil
    game.countingDown = false
end

local function ResetGame()
    CancelTimers()
    wipe(game)
    game.phase    = "idle"   -- idle | entries | rolling | tiebreak
    game.amount   = 0        -- roll max, in bet units
    game.unit     = 10000    -- copper per roll point
    game.betCopper= 0
    game.players  = {}
    game.joined   = {}
    game.rolls    = {}
end
ResetGame()

local function Announce(text)
    local ch = game.channel or S.channel
    if ch and ChannelAvailable(ch) then
        SendChatMessage(PREFIX .. " " .. text, ch)
    else
        Print(text)
    end
end

local Refresh, UpdateStatsWindow -- forward declarations

---------------------------------------------------------------------------
-- Name matching for two-part names
---------------------------------------------------------------------------
local function RenameInList(list, old, new)
    if not list then return end
    for i, n in ipairs(list) do if n == old then list[i] = new end end
end

local function RenameInSet(set, old, new)
    if set and set[old] ~= nil then
        if set[new] == nil then set[new] = set[old] end
        set[old] = nil
    end
end

-- Upgrade a player in the current game from one spelling to another
-- (e.g. "Kael" -> "Kael Sunstrider") without losing their entry or rolls.
local function RenamePlayer(old, new)
    if old == new then return end
    RenameInList(game.players, old, new)
    RenameInList(game.tieList, old, new)
    RenameInList(game.highs, old, new)
    RenameInList(game.lows, old, new)
    RenameInSet(game.joined, old, new)
    RenameInSet(game.rolls, old, new)
    RenameInSet(game.tiePool, old, new)
    RenameInSet(game.tieRolls, old, new)
    if game.winner == old then game.winner = new end
    if game.loser == old then game.loser = new end
end

-- Learn our own full name. Moves anything recorded under the old spelling.
local function SetSelfName(name)
    if not name or name == PLAYER_NAME then return end
    -- Only upgrade (first -> full), never downgrade to a shorter spelling.
    if PLAYER_NAME and IsFullName(PLAYER_NAME) and not IsFullName(name) then return end
    local old = PLAYER_NAME
    PLAYER_NAME = name
    if PLAYER_GUID then DB.selfNames[PLAYER_GUID] = name end
    if old then
        RenamePlayer(old, name)
        if MergeStats(old, name) then
            Print(("Merged your stats from \"%s\" into \"%s\"."):format(old, name))
        end
    end
end

-- Map an incoming name (from chat or a roll message) to the key used in this game.
-- Returns key, or nil + reason when it can't be told apart.
local function ResolveName(name, guid)
    name = ShortName(name)
    if not name then return nil end

    if guid and PLAYER_GUID and guid == PLAYER_GUID then
        if name ~= PLAYER_NAME and FirstName(name) == FirstName(PLAYER_NAME) then
            SetSelfName(IsFullName(name) and name or PLAYER_NAME)
        end
        return PLAYER_NAME
    end

    -- A chat message carries the sender's GUID, so a different GUID is never us.
    local knownOther = guid ~= nil and guid ~= PLAYER_GUID
    if game.joined[name] and not (knownOther and name == PLAYER_NAME) then return name end
    if name == PLAYER_NAME and not knownOther then return name end

    local first = FirstName(name)
    if IsFullName(name) then
        -- Full name: if a first-name-only entry exists for it, upgrade that entry.
        if first == PLAYER_NAME then
            if knownOther then return name end
            SetSelfName(name)
            return name
        end
        if game.joined[first] then RenamePlayer(first, name) end
        return name
    end

    -- First name only: match a unique joined player with that first name.
    local matches = {}
    for _, p in ipairs(game.players) do
        if FirstName(p) == name then table.insert(matches, p) end
    end
    if #matches == 1 then return matches[1] end
    if #matches > 1 then return nil, "ambiguous" end
    if not knownOther and PLAYER_NAME and FirstName(PLAYER_NAME) == name then return PLAYER_NAME end
    return name
end

---------------------------------------------------------------------------
-- Players
---------------------------------------------------------------------------
local function AddPlayer(name)
    if game.phase ~= "entries" or game.joined[name] then return end
    game.joined[name] = true
    table.insert(game.players, name)
    Print(name .. " joined (" .. #game.players .. " players).")
    Refresh()
end

local function RemovePlayer(name)
    if game.phase ~= "entries" or not game.joined[name] then return end
    game.joined[name] = nil
    for i, n in ipairs(game.players) do
        if n == name then table.remove(game.players, i) break end
    end
    Print(name .. " left (" .. #game.players .. " players).")
    Refresh()
end

local function AddHistory(entry)
    table.insert(DB.history, 1, entry)
    while #DB.history > (S.maxHistory or 100) do table.remove(DB.history) end
end

local function FinishDraw()
    for _, n in ipairs(game.players) do GetStat(n).games = GetStat(n).games + 1 end
    DB.totals.games = DB.totals.games + 1
    AddHistory({ time = time(), bet = game.betCopper, unit = game.unit, players = #game.players, draw = true })
    local text = ("Everyone rolled %d - it's a draw! No gold changes hands."):format(game.highRoll)
    Announce(text)
    game.lastResult = text
    game.phase = "idle"
    game.finished = true
    Refresh(); UpdateStatsWindow()
end

local function FinishGame()
    local diff = (game.highRoll - game.lowRoll) * game.unit   -- copper
    local w, l = game.highs[1], game.lows[1]
    game.winner, game.loser = w, l

    for _, n in ipairs(game.players) do GetStat(n).games = GetStat(n).games + 1 end
    local ws, ls = GetStat(w), GetStat(l)
    ws.net, ws.won, ws.wins = ws.net + diff, ws.won + diff, ws.wins + 1
    ws.biggestWin = math.max(ws.biggestWin, diff)
    ls.net, ls.lost, ls.losses = ls.net - diff, ls.lost + diff, ls.losses + 1
    ls.biggestLoss = math.max(ls.biggestLoss, diff)

    DB.totals.games  = DB.totals.games + 1
    DB.totals.copper = DB.totals.copper + diff
    AddHistory({ time = time(), bet = game.betCopper, unit = game.unit, players = #game.players,
                 winner = w, loser = l, high = game.highRoll, low = game.lowRoll, diff = diff })

    local text = ("%s rolled lowest (%d) and owes %s (%d) %s!"):format(l, game.lowRoll, w, game.highRoll, Money(diff))
    if S.announceResults then Announce(text) else Print(text) end
    if S.whisperLoser and l ~= PLAYER_NAME then
        SendChatMessage(("%s You owe %s %s. Please trade them!"):format(PREFIX, w, Money(diff)), "WHISPER", nil, l)
    end

    game.lastResult = text
    game.phase = "idle"
    game.finished = true
    Refresh(); UpdateStatsWindow()
end

local function StartTiebreak(kind, list)
    game.phase    = "tiebreak"
    game.tieKind  = kind
    game.tieList  = {}
    game.tiePool  = {}
    game.tieRolls = {}
    for _, n in ipairs(list) do
        table.insert(game.tieList, n)
        game.tiePool[n] = true
    end
    Announce(("%s tie between %s! Only you /roll %d again."):format(
        kind == "high" and "HIGH" or "LOW", JoinNames(list), game.amount))
    Refresh()
end

local function ContinueResolution()
    if #game.highs > 1 then StartTiebreak("high", game.highs) return end
    if #game.lows > 1 then StartTiebreak("low", game.lows) return end
    FinishGame()
end

local function ResolveMain()
    local hi, lo = -1, math.huge
    for _, n in ipairs(game.players) do
        local r = game.rolls[n]
        if r > hi then hi = r end
        if r < lo then lo = r end
    end
    game.highRoll, game.lowRoll = hi, lo
    if hi == lo then FinishDraw() return end
    game.highs, game.lows = {}, {}
    for _, n in ipairs(game.players) do
        if game.rolls[n] == hi then table.insert(game.highs, n) end
        if game.rolls[n] == lo then table.insert(game.lows, n) end
    end
    ContinueResolution()
end

local function ResolveTie()
    local best
    for _, n in ipairs(game.tieList) do
        local r = game.tieRolls[n]
        if r and (not best or (game.tieKind == "high" and r > best) or (game.tieKind == "low" and r < best)) then
            best = r
        end
    end
    local tied = {}
    for _, n in ipairs(game.tieList) do
        if game.tieRolls[n] == best then table.insert(tied, n) end
    end
    if #tied == 1 then
        if game.tieKind == "high" then game.highs = tied else game.lows = tied end
        Print(("Tie-breaker settled: %s."):format(tied[1]))
        ContinueResolution()
    else
        StartTiebreak(game.tieKind, tied)
    end
end

local function AllRolled()
    for _, n in ipairs(game.players) do if not game.rolls[n] then return false end end
    return true
end

local function AllTieRolled()
    for _, n in ipairs(game.tieList) do if not game.tieRolls[n] then return false end end
    return true
end

local function Waiting()
    local list = {}
    if game.phase == "rolling" then
        for _, n in ipairs(game.players) do if not game.rolls[n] then table.insert(list, n) end end
    elseif game.phase == "tiebreak" then
        for _, n in ipairs(game.tieList) do if not game.tieRolls[n] then table.insert(list, n) end end
    end
    return list
end

local function MyTurnToRoll()
    if game.phase == "rolling" then return game.joined[PLAYER_NAME] and not game.rolls[PLAYER_NAME] end
    if game.phase == "tiebreak" then return game.tiePool[PLAYER_NAME] and not game.tieRolls[PLAYER_NAME] end
    return false
end

---------------------------------------------------------------------------
-- Bet input
---------------------------------------------------------------------------
-- Reads the g/s/c boxes (silver and copper may be blank).
-- Rolls count in the smallest unit actually used: copper if any copper was entered,
-- otherwise silver if any silver, otherwise gold.
-- Returns rollMax (in that unit), unit (copper per point), total copper.
local function ReadBet()
    local f = UI.main
    local g = tonumber(f.gBox:GetText()) or 0
    local s = tonumber(f.sBox:GetText()) or 0
    local c = tonumber(f.cBox:GetText()) or 0
    local copper = g * 10000 + s * 100 + c
    local unit = (c > 0 and 1) or (s > 0 and 100) or 10000
    return math.floor(copper / unit), unit, copper
end

local function WriteBet(copper)
    local f = UI.main
    copper = math.max(0, math.floor(copper or 0))
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    f.gBox:SetText(g > 0 and g or "")
    f.sBox:SetText(s > 0 and s or "")
    f.cBox:SetText(c > 0 and c or "")
end

local function MaxBetText(unit)
    return Money(MAX_ROLL * unit)
end

---------------------------------------------------------------------------
-- Host actions
---------------------------------------------------------------------------
function DG:OpenEntries()
    if game.phase ~= "idle" then return end
    local rollMax, unit, copper = ReadBet()
    if copper <= 0 then
        Print("Enter a bet amount first.")
        return
    end
    if rollMax < 2 then
        Print(("Enter a bet of at least %s."):format(Money(2 * unit)))
        return
    end
    if rollMax > MAX_ROLL then
        Print(("That bet is too big for /roll. Bets using %s max out at %s."):format(UNIT_NAME[unit], MaxBetText(unit)))
        return
    end
    if not ChannelAvailable(S.channel) then
        Print(("You're not in a %s right now. Pick another channel."):format(CHANNEL_LABEL[S.channel]:lower()))
        return
    end
    ResetGame()
    S.lastBetCopper = copper
    game.phase     = "entries"
    game.amount    = rollMax
    game.unit      = unit
    game.betCopper = rollMax * unit
    game.channel   = S.channel
    local leave = (S.leaveWord ~= "") and (" (%s to leave)"):format(S.leaveWord) or ""
    local unitNote = unit ~= 10000 and (" Rolls count in %s."):format(UNIT_NAME[unit]) or ""
    Announce(("New game! Bet: %s.%s Type %s in %s chat to join%s."):format(
        Money(game.betCopper), unitNote, S.joinWord, CHANNEL_LABEL[game.channel]:lower(), leave))
    if S.autoJoinHost then AddPlayer(PLAYER_NAME) end
    Refresh()
end

function DG:StartRolling()
    if game.phase ~= "entries" then return end
    CancelTimers()
    if #game.players < 2 then
        Announce("Not enough players joined (need at least 2). Game cancelled.")
        ResetGame(); Refresh()
        return
    end
    game.phase = "rolling"
    local unitNote = game.unit ~= 10000 and (" (1 point = 1 %s)"):format(UNIT_NAME[game.unit]) or ""
    Announce(("Entries closed! %d players: %s. Everyone /roll %d now!%s"):format(
        #game.players, JoinNames(game.players), game.amount, unitNote))
    Refresh()
end

function DG:LastCall()
    if game.phase ~= "entries" or game.countingDown then return end
    local secs = math.max(3, math.floor(tonumber(S.countdown) or 10))
    Announce(("Last call! Entries close in %d seconds. Type %s to join!"):format(secs, S.joinWord))
    game.countingDown = true
    game.timers = {}
    if secs > 5 then
        table.insert(game.timers, C_Timer.NewTimer(secs - 5, function()
            if game.phase == "entries" then Announce("5 seconds left to join!") end
        end))
    end
    table.insert(game.timers, C_Timer.NewTimer(secs, function()
        if game.phase == "entries" then DG:StartRolling() end
    end))
    Refresh()
end

function DG:Roll()
    if MyTurnToRoll() then RandomRoll(1, game.amount) end
end

function DG:Remind()
    local list = Waiting()
    if #list > 0 then
        Announce(("Still waiting on: %s - /roll %d!"):format(JoinNames(list, 10), game.amount))
    end
end

function DG:DropNonRollers()
    local list = Waiting()
    if #list == 0 then return end
    if game.phase == "rolling" then
        for _, n in ipairs(list) do
            game.joined[n] = nil
            for i, p in ipairs(game.players) do
                if p == n then table.remove(game.players, i) break end
            end
        end
        Announce(("Removed for not rolling: %s."):format(JoinNames(list)))
        if #game.players < 2 then
            Announce("Not enough players left. Game cancelled.")
            ResetGame(); Refresh()
            return
        end
        Refresh()
        if AllRolled() then ResolveMain() end
    elseif game.phase == "tiebreak" then
        if game.tieKind == "low" then
            -- Skipping a LOW tie-breaker counts as rolling 0 (you lose it).
            for _, n in ipairs(list) do game.tieRolls[n] = 0 end
            Announce(("%s didn't roll the low tie-breaker and takes the loss."):format(JoinNames(list)))
        else
            local rolledAny = false
            for _, n in ipairs(game.tieList) do if game.tieRolls[n] then rolledAny = true end end
            if not rolledAny then Print("Nobody in the tie-breaker has rolled yet.") return end
            for _, n in ipairs(list) do
                game.tiePool[n] = nil
                for i, p in ipairs(game.tieList) do
                    if p == n then table.remove(game.tieList, i) break end
                end
            end
            Announce(("%s didn't roll the high tie-breaker and forfeits it."):format(JoinNames(list)))
        end
        Refresh()
        ResolveTie()
    end
end

function DG:Cancel()
    if game.phase == "idle" then return end
    Announce("Game cancelled by the host. No gold changes hands.")
    ResetGame(); Refresh()
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local function OnChat(event, ...)
    local msg, sender = ...
    local guid = select(12, ...)
    -- Learn our own full name from anything we say, even outside a game.
    if guid and guid == PLAYER_GUID then ResolveName(sender, guid) end
    if game.phase ~= "entries" then return end
    local evs = CHANNEL_EVENTS[game.channel]
    if not evs or not evs[event] then return end
    local name, why = ResolveName(sender, guid)
    if not name then
        if why == "ambiguous" then Print(("Two players match \"%s\" - ask them to rejoin."):format(ShortName(sender))) end
        return
    end
    msg = strtrim(msg or ""):lower()
    if msg == S.joinWord:lower() then
        AddPlayer(name)
    elseif S.leaveWord ~= "" and msg == S.leaveWord:lower() then
        RemovePlayer(name)
    end
end

local function OnSystem(msg)
    if game.phase ~= "rolling" and game.phase ~= "tiebreak" then return end
    local rawName, roll, low, high = msg:match(ROLL_PATTERN)
    if not rawName then return end
    local name, why = ResolveName(rawName)
    if not name then
        if why == "ambiguous" then
            Print(("Roll from \"%s\" matches more than one player - can't tell who rolled. Use Drop Non-Rollers or cancel."):format(rawName))
        end
        return
    end
    roll, low, high = tonumber(roll), tonumber(low), tonumber(high)
    if not (roll and low and high) then return end

    local eligible = (game.phase == "rolling" and game.joined[name] and not game.rolls[name])
        or (game.phase == "tiebreak" and game.tiePool[name] and not game.tieRolls[name])
    if not eligible then return end

    if low ~= 1 or high ~= game.amount then
        Print(("%s rolled %d-%d instead of 1-%d. Ignored - they need to /roll %d."):format(
            name, low, high, game.amount, game.amount))
        return
    end

    if game.phase == "rolling" then
        game.rolls[name] = roll
        Refresh()
        if AllRolled() then ResolveMain() end
    else
        game.tieRolls[name] = roll
        Refresh()
        if AllTieRolled() then ResolveTie() end
    end
end

---------------------------------------------------------------------------
-- UI building blocks
---------------------------------------------------------------------------
local FRAME_BACKDROP = {
    bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 },
}

local function StyleBackdrop(f, alpha)
    f:SetBackdrop(FRAME_BACKDROP)
    f:SetBackdropColor(0.06, 0.03, 0.10, alpha or 0.95)
    f:SetBackdropBorderColor(0.63, 0.44, 1.0, 1)
end

local function MakeWindow(name, w, h, title, movable)
    local f = CreateFrame("Frame", name, UIParent, BACKDROP_TEMPLATE)
    f:SetSize(w, h)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    StyleBackdrop(f)
    if movable then
        f:SetMovable(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", function(self) if not S.locked then self:StartMoving() end end)
        f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    end
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.title:SetPoint("TOP", 0, -12)
    f.title:SetText(title)
    f.close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    f.close:SetPoint("TOPRIGHT", -2, -2)
    f:Hide()
    table.insert(UISpecialFrames, name)
    return f
end

local function MakeButton(parent, text, w, h, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, h or 22)
    b:SetText(text)
    if onClick then b:SetScript("OnClick", onClick) end
    return b
end

local function MakeLabel(parent, text, template)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontNormal")
    fs:SetText(text)
    return fs
end

local function MakeEditBox(parent, w, numeric, onChange, maxLetters)
    local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    e:SetSize(w, 20)
    e:SetAutoFocus(false)
    if numeric then e:SetNumeric(true) end
    if maxLetters then e:SetMaxLetters(maxLetters) end
    e:SetScript("OnEscapePressed", e.ClearFocus)
    e:SetScript("OnEnterPressed", e.ClearFocus)
    if onChange then
        e:SetScript("OnTextChanged", function(self, userInput) if userInput then onChange(self:GetText()) end end)
    end
    return e
end

local function MakeCheck(parent, label, key, onChange)
    local c = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    c:SetSize(24, 24)
    local t = c:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    t:SetPoint("LEFT", c, "RIGHT", 2, 1)
    t:SetText(label)
    c:SetScript("OnClick", function(self)
        S[key] = self:GetChecked() and true or false
        if onChange then onChange(S[key]) end
    end)
    c.Refresh = function() c:SetChecked(S[key]) end
    return c
end

local function MakeList(parent, w, h, columns)
    local holder = CreateFrame("Frame", nil, parent, BACKDROP_TEMPLATE)
    holder:SetSize(w, h)
    holder:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    holder:SetBackdropColor(0, 0, 0, 0.6)
    holder:SetBackdropBorderColor(0.4, 0.3, 0.6, 1)

    local sf = CreateFrame("ScrollFrame", nil, holder, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 6, -6)
    sf:SetPoint("BOTTOMRIGHT", -26, 6)
    local child = CreateFrame("Frame", nil, sf)
    child:SetSize(w - 32, 1)
    sf:SetScrollChild(child)

    holder.columns, holder.rows = columns, {}

    function holder:LayoutRow(row)
        for c, spec in ipairs(self.columns) do
            local fs = row[c]
            if not fs then
                fs = child:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                fs:SetWordWrap(false)
                row[c] = fs
            end
            fs:ClearAllPoints()
            fs:SetPoint("TOPLEFT", child, "TOPLEFT", spec.x, -(row.index - 1) * ROW_H)
            fs:SetWidth(spec.w)
            fs:SetJustifyH(spec.justify or "LEFT")
            fs:Show()
        end
        for c = #self.columns + 1, #row do row[c]:SetText(""); row[c]:Hide() end
    end

    function holder:SetColumns(cols)
        self.columns = cols
        for _, row in ipairs(self.rows) do self:LayoutRow(row) end
    end

    function holder:SetData(data)
        for i, d in ipairs(data) do
            local row = self.rows[i]
            if not row then
                row = { index = i }
                self.rows[i] = row
                self:LayoutRow(row)
            end
            for c = 1, #self.columns do row[c]:SetText(d[c] or "") end
        end
        for i = #data + 1, #self.rows do
            for c = 1, #self.rows[i] do self.rows[i][c]:SetText("") end
        end
        child:SetHeight(math.max(1, #data * ROW_H))
    end

    return holder
end

---------------------------------------------------------------------------
-- Main window
---------------------------------------------------------------------------
local function BuildMain()
    local f = MakeWindow("DecentGambleFrame", 300, 470, COLOR .. "Decent|rGamble", true)
    UI.main = f
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        S.pos = { p, rp, x, y }
    end)
    if S.pos then
        f:SetPoint(S.pos[1], UIParent, S.pos[2], S.pos[3], S.pos[4])
    else
        f:SetPoint("CENTER", -150, 50)
    end

    -- Settings gear (top right, next to the close button)
    local gear = CreateFrame("Button", nil, f)
    gear:SetSize(18, 18)
    gear:SetPoint("RIGHT", f.close, "LEFT", -2, 0)
    gear:SetNormalTexture("Interface\\Icons\\INV_Misc_Gear_01")
    gear:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    gear:SetScript("OnClick", function() DG:ToggleSettings() end)
    gear:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetText("Settings"); GameTooltip:Show()
    end)
    gear:SetScript("OnLeave", GameTooltip_Hide)

    -- Bet: gold / silver / copper boxes (silver & copper optional, blank = 0)
    local betLabel = MakeLabel(f, "Bet:")
    betLabel:SetPoint("TOPLEFT", 18, -46)
    local onBetChange = function() Refresh() end
    f.gBox = MakeEditBox(f, 64, true, onBetChange, 7)
    f.gBox:SetPoint("LEFT", betLabel, "RIGHT", 12, 0)
    f.gLabel = MakeLabel(f, "|cffffd700g|r", "GameFontHighlight")
    f.gLabel:SetPoint("LEFT", f.gBox, "RIGHT", 2, 0)
    f.sBox = MakeEditBox(f, 30, true, onBetChange, 2)
    f.sBox:SetPoint("LEFT", f.gLabel, "RIGHT", 10, 0)
    f.sLabel = MakeLabel(f, "|cffc7c7cfs|r", "GameFontHighlight")
    f.sLabel:SetPoint("LEFT", f.sBox, "RIGHT", 2, 0)
    f.cBox = MakeEditBox(f, 30, true, onBetChange, 2)
    f.cBox:SetPoint("LEFT", f.sLabel, "RIGHT", 10, 0)
    f.cLabel = MakeLabel(f, "|cffeda55fc|r", "GameFontHighlight")
    f.cLabel:SetPoint("LEFT", f.cBox, "RIGHT", 2, 0)
    for _, b in ipairs({ f.gBox, f.sBox, f.cBox }) do
        b:SetScript("OnTabPressed", function(self)
            local order = { f.gBox, f.sBox, f.cBox }
            for i, x in ipairs(order) do
                if x == self then order[i % #order + 1]:SetFocus() return end
            end
        end)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Bet amount")
            GameTooltip:AddLine("Silver and copper are optional - leave them blank for a gold-only bet.", 1, 1, 1, true)
            GameTooltip:AddLine("If you use them, rolls count in the smallest coin used: 5g 50s is /roll 550, 1 point = 1 silver.", 1, 1, 1, true)
            GameTooltip:AddLine("/roll caps at 1,000,000, so bets using copper max out at 100g and bets using silver at 10,000g.", 0.7, 0.7, 0.7, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", GameTooltip_Hide)
    end

    -- Channel
    local chLabel = MakeLabel(f, "Channel:")
    chLabel:SetPoint("TOPLEFT", 18, -74)
    f.chanBtn = MakeButton(f, "", 90, 22, function()
        if game.phase ~= "idle" then return end
        local idx = 1
        for i, c in ipairs(CHANNELS) do if c == S.channel then idx = i end end
        S.channel = CHANNELS[idx % #CHANNELS + 1]
        Refresh()
    end)
    f.chanBtn:SetPoint("LEFT", chLabel, "RIGHT", 24, 0)

    f.joinInfo = MakeLabel(f, "", "GameFontHighlightSmall")
    f.joinInfo:SetPoint("TOPLEFT", 18, -102)
    f.joinInfo:SetWidth(264); f.joinInfo:SetJustifyH("LEFT")

    f.status = MakeLabel(f, "", "GameFontHighlight")
    f.status:SetPoint("TOPLEFT", 18, -120)
    f.status:SetWidth(264)
    f.status:SetJustifyH("LEFT")
    f.status:SetHeight(30)

    -- Controls
    local bw = 128
    f.openBtn  = MakeButton(f, "Open Entries", bw, 22, function() DG:OpenEntries() end)
    f.openBtn:SetPoint("TOPLEFT", 18, -158)
    f.lastBtn  = MakeButton(f, "Last Call", bw, 22, function() DG:LastCall() end)
    f.lastBtn:SetPoint("LEFT", f.openBtn, "RIGHT", 8, 0)

    f.startBtn = MakeButton(f, "Start Rolling", bw, 22, function() DG:StartRolling() end)
    f.startBtn:SetPoint("TOPLEFT", f.openBtn, "BOTTOMLEFT", 0, -6)
    f.rollBtn  = MakeButton(f, "Roll", bw, 22, function() DG:Roll() end)
    f.rollBtn:SetPoint("LEFT", f.startBtn, "RIGHT", 8, 0)

    f.remindBtn = MakeButton(f, "Remind", bw, 22, function() DG:Remind() end)
    f.remindBtn:SetPoint("TOPLEFT", f.startBtn, "BOTTOMLEFT", 0, -6)
    f.dropBtn   = MakeButton(f, "Drop Non-Rollers", bw, 22, function() DG:DropNonRollers() end)
    f.dropBtn:SetPoint("LEFT", f.remindBtn, "RIGHT", 8, 0)

    f.cancelBtn = MakeButton(f, "Cancel Game", bw * 2 + 8, 22, function() DG:Cancel() end)
    f.cancelBtn:SetPoint("TOPLEFT", f.remindBtn, "BOTTOMLEFT", 0, -6)

    -- Player list
    local header = MakeLabel(f, "Players", "GameFontNormalSmall")
    header:SetPoint("TOPLEFT", 20, -276)
    local header2 = MakeLabel(f, "Roll", "GameFontNormalSmall")
    header2:SetPoint("TOPRIGHT", -46, -276)
    f.list = MakeList(f, 264, 120, {
        { x = 4,   w = 150, justify = "LEFT" },
        { x = 150, w = 80,  justify = "RIGHT" },
    })
    f.list:SetPoint("TOPLEFT", 18, -290)

    f.result = MakeLabel(f, "", "GameFontHighlightSmall")
    f.result:SetPoint("TOPLEFT", f.list, "BOTTOMLEFT", 2, -6)
    f.result:SetWidth(260)
    f.result:SetJustifyH("LEFT")

    -- Lifetime stats button
    f.statsBtn = MakeButton(f, "Lifetime Stats", 264, 24, function() DG:ToggleStats() end)
    f.statsBtn:SetPoint("BOTTOM", 0, 14)

    WriteBet(S.lastBetCopper or (S.defaultBet * 10000))
end

function Refresh()
    local f = UI.main
    if not f then return end
    local idle = game.phase == "idle"

    f.chanBtn:SetText(CHANNEL_LABEL[S.channel])
    f.chanBtn:SetEnabled(idle)
    for _, b in ipairs({ f.gBox, f.sBox, f.cBox }) do b:SetEnabled(idle) end

    local rollText
    local rollMax, unit
    if idle then rollMax, unit = ReadBet() else rollMax, unit = game.amount, game.unit end
    if rollMax > MAX_ROLL then
        rollText = ("|cffff4040too big (max %s)|r"):format(MaxBetText(unit))
    elseif rollMax < 1 then
        rollText = "-"
    else
        rollText = ("1-%s"):format(Commas(rollMax))
        if unit ~= 10000 then rollText = rollText .. " (" .. UNIT_NAME[unit] .. ")" end
    end
    f.joinInfo:SetText(("Join: |cffffffff%s|r   Leave: |cffffffff%s|r   Roll: |cffffffff%s|r"):format(
        S.joinWord, S.leaveWord ~= "" and S.leaveWord or "off", rollText))

    -- Status line
    local status
    if game.phase == "entries" then
        status = ("|cff40ff40Entries open|r - %s bet, %d joined.%s"):format(
            Money(game.betCopper, true), #game.players, game.countingDown and " (last call!)" or "")
    elseif game.phase == "rolling" then
        local waiting = #Waiting()
        status = ("|cffffd100Rolling|r - /roll %d. Waiting on %d of %d."):format(game.amount, waiting, #game.players)
    elseif game.phase == "tiebreak" then
        status = ("|cffff8040%s tie-breaker|r - waiting on %s."):format(
            game.tieKind == "high" and "High" or "Low", JoinNames(Waiting(), 4))
    else
        status = "Set a bet and click Open Entries."
    end
    f.status:SetText(status)

    -- Buttons
    f.openBtn:SetEnabled(idle)
    f.lastBtn:SetEnabled(game.phase == "entries" and not game.countingDown)
    f.startBtn:SetEnabled(game.phase == "entries" and #game.players >= 2)
    f.rollBtn:SetEnabled(MyTurnToRoll() and true or false)
    f.rollBtn:SetText(game.amount > 0 and ("Roll 1-" .. game.amount) or "Roll")
    local inRolls = game.phase == "rolling" or game.phase == "tiebreak"
    f.remindBtn:SetEnabled(inRolls)
    f.dropBtn:SetEnabled(inRolls)
    f.cancelBtn:SetEnabled(not idle)

    -- Player list
    local data = {}
    for _, n in ipairs(game.players) do
        local name, roll = n, game.rolls[n]
        local right
        if roll then
            right = tostring(roll)
            if game.tieRolls and game.tieRolls[n] then
                right = right .. " |cffff8040(tie " .. game.tieRolls[n] .. ")|r"
            end
        elseif game.phase == "entries" then
            right = "|cff888888joined|r"
        else
            right = "|cff888888...|r"
        end
        if game.finished then
            if n == game.winner then name = "|cff40ff40" .. n .. " (won)|r"
            elseif n == game.loser then name = "|cffff4040" .. n .. " (pays)|r" end
        elseif game.tiePool and game.tiePool[n] then
            name = "|cffff8040" .. n .. "|r"
        end
        if n == PLAYER_NAME then name = name .. " |cffa070ff(you)|r" end
        table.insert(data, { name, right })
    end
    f.list:SetData(data)

    f.result:SetText(game.lastResult and ("Last result: " .. game.lastResult) or "")
end

---------------------------------------------------------------------------
-- Settings window (opens at the top right of the main window)
---------------------------------------------------------------------------
local function ApplyScale()
    local s = S.scale or 1
    for _, w in ipairs({ UI.main, UI.settings, UI.stats }) do
        if w then w:SetScale(s) end
    end
end

local function BuildSettings()
    local f = MakeWindow("DecentGambleSettings", 260, 470, "Settings", false)
    UI.settings = f
    f:SetPoint("TOPLEFT", UI.main, "TOPRIGHT", 4, 0)

    local y = -44
    local function Row(h) local cur = y; y = y - (h or 28); return cur end

    local l1 = MakeLabel(f, "Join word:")
    l1:SetPoint("TOPLEFT", 16, Row())
    f.joinBox = MakeEditBox(f, 80, false, function(t)
        t = strtrim(t); if t ~= "" then S.joinWord = t; Refresh() end
    end)
    f.joinBox:SetPoint("LEFT", l1, "RIGHT", 40, 0)

    local l2 = MakeLabel(f, "Leave word:")
    l2:SetPoint("TOPLEFT", 16, Row())
    f.leaveBox = MakeEditBox(f, 80, false, function(t) S.leaveWord = strtrim(t); Refresh() end)
    f.leaveBox:SetPoint("LEFT", l2, "RIGHT", 32, 0)

    local l3 = MakeLabel(f, "Default bet (g):")
    l3:SetPoint("TOPLEFT", 16, Row())
    f.betBox = MakeEditBox(f, 70, true, function(t)
        local n = tonumber(t); if n and n >= 1 then S.defaultBet = math.min(n, MAX_ROLL) end
    end)
    f.betBox:SetPoint("LEFT", l3, "RIGHT", 10, 0)

    local l4 = MakeLabel(f, "Last call (sec):")
    l4:SetPoint("TOPLEFT", 16, Row())
    f.cdBox = MakeEditBox(f, 50, true, function(t)
        local n = tonumber(t); if n then S.countdown = math.max(3, math.min(n, 120)) end
    end)
    f.cdBox:SetPoint("LEFT", l4, "RIGHT", 10, 0)


    local checks = {
        { "Auto-join me when opening", "autoJoinHost" },
        { "Announce results in chat", "announceResults" },
        { "Whisper loser what they owe", "whisperLoser" },
        { "Lock window position", "locked" },
        { "Show window on login", "showOnLogin" },
        { "Show minimap button", "showMinimap", function(v)
            if UI.minimap then UI.minimap:SetShown(v) end
        end },
    }
    f.checks = {}
    for _, c in ipairs(checks) do
        local cb = MakeCheck(f, c[1], c[2], c[3])
        cb:SetPoint("TOPLEFT", 12, Row(26))
        table.insert(f.checks, cb)
    end

    local l5 = MakeLabel(f, "Window scale:")
    l5:SetPoint("TOPLEFT", 16, Row(34) - 6)
    f.scaleText = MakeLabel(f, "", "GameFontHighlight")
    local minus = MakeButton(f, "-", 24, 20, function()
        S.scale = math.max(0.6, (S.scale or 1) - 0.05); ApplyScale(); f.scaleText:SetText(("%.2f"):format(S.scale))
    end)
    minus:SetPoint("LEFT", l5, "RIGHT", 12, 0)
    f.scaleText:SetPoint("LEFT", minus, "RIGHT", 8, 0)
    local plus = MakeButton(f, "+", 24, 20, function()
        S.scale = math.min(1.6, (S.scale or 1) + 0.05); ApplyScale(); f.scaleText:SetText(("%.2f"):format(S.scale))
    end)
    plus:SetPoint("LEFT", f.scaleText, "RIGHT", 8, 0)

    local resetPos = MakeButton(f, "Reset Window Position", 228, 22, function()
        S.pos = nil
        UI.main:ClearAllPoints(); UI.main:SetPoint("CENTER", -150, 50)
        if UI.stats then UI.stats:ClearAllPoints(); UI.stats:SetPoint("CENTER", 0, 0) end
    end)
    resetPos:SetPoint("BOTTOM", 0, 44)

    local resetStats = MakeButton(f, "Reset Lifetime Stats", 228, 22, function()
        StaticPopup_Show("DECENTGAMBLE_RESET_STATS")
    end)
    resetStats:SetPoint("BOTTOM", 0, 16)

    f:SetScript("OnShow", function()
        f.joinBox:SetText(S.joinWord)
        f.leaveBox:SetText(S.leaveWord)
        f.betBox:SetText(S.defaultBet)
        f.cdBox:SetText(S.countdown)
        f.scaleText:SetText(("%.2f"):format(S.scale or 1))
        for _, cb in ipairs(f.checks) do cb.Refresh() end
    end)
end

function DG:ToggleSettings()
    if not UI.main:IsShown() then UI.main:Show() end
    UI.settings:SetShown(not UI.settings:IsShown())
end

---------------------------------------------------------------------------
-- Lifetime stats window
---------------------------------------------------------------------------
local SORTS = { "net", "won", "lost", "games", "name" }
local SORT_LABEL = { net = "Net", won = "Won", lost = "Lost", games = "Games", name = "Name" }

local PLAYER_COLS = {
    { x = 4,   w = 140, justify = "LEFT" },
    { x = 146, w = 118, justify = "RIGHT" },
    { x = 266, w = 108, justify = "RIGHT" },
    { x = 376, w = 108, justify = "RIGHT" },
    { x = 486, w = 50,  justify = "RIGHT" },
}
local RECENT_COLS = { { x = 4, w = 532, justify = "LEFT" } }
local HEADERS = { "Player", "Net", "Won", "Lost", "W-L" }

local function SortedPlayers()
    local list = {}
    for name, s in pairs(DB.stats) do table.insert(list, { name = name, s = s }) end
    local key = S.statsSort or "net"
    table.sort(list, function(a, b)
        if key == "name" then return a.name < b.name end
        local va, vb = a.s[key] or 0, b.s[key] or 0
        if va == vb then return a.name < b.name end
        return va > vb
    end)
    return list
end

local function BuildStats()
    local f = MakeWindow("DecentGambleStats", 580, 420, "Lifetime Stats", true)
    UI.stats = f
    f:SetPoint("CENTER", 0, 0)
    f.view = "players"

    f.summary = MakeLabel(f, "", "GameFontHighlightSmall")
    f.summary:SetPoint("TOPLEFT", 18, -40)
    f.summary:SetWidth(544); f.summary:SetJustifyH("LEFT")
    f.mine = MakeLabel(f, "", "GameFontHighlightSmall")
    f.mine:SetPoint("TOPLEFT", 18, -56)
    f.mine:SetWidth(544); f.mine:SetJustifyH("LEFT")

    f.headers = {}
    for i, spec in ipairs(PLAYER_COLS) do
        local h = MakeLabel(f, HEADERS[i], "GameFontNormalSmall")
        h:SetWidth(spec.w); h:SetJustifyH(spec.justify)
        h:SetPoint("TOPLEFT", 18 + 6 + spec.x, -78)
        f.headers[i] = h
    end

    f.list = MakeList(f, 544, 270, PLAYER_COLS)
    f.list:SetPoint("TOPLEFT", 18, -92)

    f.sortBtn = MakeButton(f, "", 110, 22, function()
        local idx = 1
        for i, k in ipairs(SORTS) do if k == S.statsSort then idx = i end end
        S.statsSort = SORTS[idx % #SORTS + 1]
        UpdateStatsWindow()
    end)
    f.sortBtn:SetPoint("BOTTOMLEFT", 18, 16)

    f.viewBtn = MakeButton(f, "", 130, 22, function()
        f.view = (f.view == "players") and "recent" or "players"
        UpdateStatsWindow()
    end)
    f.viewBtn:SetPoint("LEFT", f.sortBtn, "RIGHT", 6, 0)

    f.announceBtn = MakeButton(f, "Announce Top 5", 150, 22, function() DG:AnnounceTop() end)
    f.announceBtn:SetPoint("LEFT", f.viewBtn, "RIGHT", 6, 0)

    f.announceLosersBtn = MakeButton(f, "Announce Biggest Losers", 190, 22, function() DG:AnnounceBiggestLosers() end)
    f.announceLosersBtn:SetPoint("TOPLEFT", f.sortBtn, "BOTTOMLEFT", 0, -6)

    f:SetScript("OnShow", function() UpdateStatsWindow() end)
end

function UpdateStatsWindow()
    local f = UI.stats
    if not f or not f:IsShown() then return end

    local count = 0
    for _ in pairs(DB.stats) do count = count + 1 end
    f.summary:SetText(("Players tracked: |cffffffff%d|r    Games: |cffffffff%d|r    Gold moved: %s"):format(
        count, DB.totals.games, Money(DB.totals.copper, true)))
    local me = DB.stats[PLAYER_NAME]
    if me then
        f.mine:SetText(("You: %s net  |  %d-%d  |  biggest win %s, biggest loss %s"):format(
            MoneyColored(me.net), me.wins, me.losses, Money(me.biggestWin, true), Money(me.biggestLoss, true)))
    else
        f.mine:SetText("You haven't played a game yet.")
    end

    f.sortBtn:SetText("Sort: " .. SORT_LABEL[S.statsSort or "net"])
    local data = {}
    if f.view == "players" then
        f.viewBtn:SetText("Show Recent Games")
        f.sortBtn:Enable()
        for i, h in ipairs(f.headers) do h:SetText(HEADERS[i]) end
        f.headers[1]:SetWidth(PLAYER_COLS[1].w)
        f.list:SetColumns(PLAYER_COLS)
        for _, e in ipairs(SortedPlayers()) do
            local s = e.s
            local name = e.name == PLAYER_NAME and (COLOR .. e.name .. "|r") or e.name
            table.insert(data, {
                name, MoneyColored(s.net),
                Money(s.won, true),
                Money(s.lost, true),
                s.wins .. "-" .. s.losses,
            })
        end
    else
        f.viewBtn:SetText("Show Players")
        f.sortBtn:Disable()
        for i, h in ipairs(f.headers) do h:SetText(i == 1 and "Recent games (newest first)" or "") end
        f.headers[1]:SetWidth(RECENT_COLS[1].w)
        f.list:SetColumns(RECENT_COLS)
        for _, h in ipairs(DB.history) do
            local when = date("%m/%d %H:%M", h.time)
            local line
            if h.draw then
                line = ("|cff888888%s|r  Draw - %s bet, %d players"):format(when, Money(h.bet), h.players)
            else
                line = ("|cff888888%s|r  |cffff4040%s|r (%d) paid |cff40ff40%s|r (%d) %s  - %s bet, %d players"):format(
                    when, h.loser, h.low, h.winner, h.high, Money(h.diff, true), Money(h.bet), h.players)
            end
            table.insert(data, { line })
        end
    end
    f.list:SetData(data)
end

function DG:ToggleStats()
    UI.stats:SetShown(not UI.stats:IsShown())
end

function DG:AnnounceTop()
    local ch = S.channel
    if not ChannelAvailable(ch) then
        Print(("You're not in a %s, can't announce."):format(CHANNEL_LABEL[ch]:lower()))
        return
    end
    local list = SortedPlayers()
    table.sort(list, function(a, b) return a.s.net > b.s.net end)
    if #list == 0 then Print("No stats yet.") return end
    local entries = {}
    for i = 1, math.min(5, #list) do
        local s = list[i].s
        local sign = s.net > 0 and "+" or ""
        entries[#entries + 1] = ("%d. %s %s%s (%d-%d)"):format(
            i, list[i].name, sign, Money(s.net), s.wins, s.losses)
    end
    local message = PREFIX .. " Lifetime leaderboard: " .. table.concat(entries, "; ")
    if #message > 255 then message = message:sub(1, 252) .. "..." end
    SendChatMessage(message, ch)
end

function DG:AnnounceBiggestLosers()
    local ch = S.channel
    if not ChannelAvailable(ch) then
        Print(("You're not in a %s, can't announce."):format(CHANNEL_LABEL[ch]:lower()))
        return
    end
    local list = SortedPlayers()
    table.sort(list, function(a, b)
        if a.s.net == b.s.net then return a.name < b.name end
        return a.s.net < b.s.net
    end)
    local losers = {}
    for _, entry in ipairs(list) do
        if (entry.s.net or 0) < 0 then
            losers[#losers + 1] = entry
        end
    end
    if #losers == 0 then Print("No players have a lifetime net loss.") return end
    local entries = {}
    for i = 1, math.min(5, #losers) do
        local s = losers[i].s
        entries[#entries + 1] = ("%d. %s %s (%d-%d)"):format(
            i, losers[i].name, Money(s.net), s.wins, s.losses)
    end
    local message = PREFIX .. " Biggest lifetime losers: " .. table.concat(entries, "; ")
    if #message > 255 then message = message:sub(1, 252) .. "..." end
    SendChatMessage(message, ch)
end

---------------------------------------------------------------------------
-- Minimap button (no libraries needed)
---------------------------------------------------------------------------
local function BuildMinimap()
    local b = CreateFrame("Button", "DecentGambleMinimapButton", Minimap)
    UI.minimap = b
    b:SetSize(31, 31)
    b:SetFrameStrata("MEDIUM")
    b:SetFrameLevel(8)
    b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
    local icon = b:CreateTexture(nil, "BACKGROUND")
    icon:SetSize(20, 20)
    icon:SetTexture("Interface\\Icons\\INV_Misc_Coin_02")
    icon:SetPoint("TOPLEFT", 7, -5)
    local border = b:CreateTexture(nil, "OVERLAY")
    border:SetSize(53, 53)
    border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
    border:SetPoint("TOPLEFT")

    local function UpdatePos()
        local a = math.rad(S.minimapAngle or 200)
        b:ClearAllPoints()
        b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * 80, math.sin(a) * 80)
    end
    UpdatePos()

    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    b:RegisterForDrag("LeftButton")
    b:SetScript("OnDragStart", function(self)
        self:SetScript("OnUpdate", function()
            local mx, my = Minimap:GetCenter()
            local cx, cy = GetCursorPosition()
            local scale = Minimap:GetEffectiveScale()
            S.minimapAngle = math.deg(math.atan2(cy / scale - my, cx / scale - mx))
            UpdatePos()
        end)
    end)
    b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
    b:SetScript("OnClick", function(_, button)
        if button == "RightButton" then DG:ToggleStats() else DG:Toggle() end
    end)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine(COLOR .. "Decent|rGamble")
        GameTooltip:AddLine("Left-click: open game window", 1, 1, 1)
        GameTooltip:AddLine("Right-click: lifetime stats", 1, 1, 1)
        GameTooltip:AddLine("Drag: move button", 0.7, 0.7, 0.7)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", GameTooltip_Hide)
    b:SetShown(S.showMinimap)
end

---------------------------------------------------------------------------
-- Init, slash commands
---------------------------------------------------------------------------
function DG:Toggle()
    UI.main:SetShown(not UI.main:IsShown())
    if UI.main:IsShown() then Refresh() end
end

StaticPopupDialogs["DECENTGAMBLE_RESET_STATS"] = {
    text = "Reset ALL DecentGamble lifetime stats and game history?\nThis cannot be undone.",
    button1 = YES, button2 = NO,
    OnAccept = function()
        wipe(DB.stats); wipe(DB.history)
        DB.totals.games, DB.totals.copper = 0, 0
        Print("Lifetime stats reset.")
        UpdateStatsWindow()
    end,
    timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}

local function MigrateDB()
    local v = DB.version or 1
    if v < 2 then
        -- v1 stored everything in whole gold; v2 stores copper.
        for _, s in pairs(DB.stats) do
            for _, k in ipairs({ "net", "won", "lost", "biggestWin", "biggestLoss" }) do
                s[k] = (s[k] or 0) * 10000
            end
        end
        for _, h in ipairs(DB.history) do
            h.bet = (h.bet or 0) * 10000
            if h.diff then h.diff = h.diff * 10000 end
            h.unit = 10000
        end
        DB.totals.copper = (DB.totals.gold or 0) * 10000
        DB.totals.gold = nil
        if S.lastBet then S.lastBetCopper = S.lastBet * 10000; S.lastBet = nil end
    end
    DB.version = DB_VERSION
end

local function InitDB()
    DecentGambleDB = DecentGambleDB or {}
    DB = DecentGambleDB
    DB.settings  = DB.settings or {}
    DB.stats     = DB.stats or {}
    DB.history   = DB.history or {}
    DB.totals    = DB.totals or { games = 0, copper = 0 }
    DB.selfNames = DB.selfNames or {}
    for k, v in pairs(DEFAULTS) do
        if DB.settings[k] == nil then DB.settings[k] = v end
    end
    S = DB.settings
    if not DB.version and DB.totals.copper == nil and DB.totals.gold == nil then DB.totals.gold = 0 end
    MigrateDB()
    DB.totals.games  = DB.totals.games or 0
    DB.totals.copper = DB.totals.copper or 0
    if not CHANNEL_LABEL[S.channel] then S.channel = "PARTY" end
    S.betUnits = nil    -- old setting, no longer used
end

-- One-time import from the addon's old name (phantomGamble). Runs at login, once every
-- addon is loaded, and only while DecentGamble has no stats of its own yet.
local function AdoptOldData()
    local old = rawget(_G, "PhantomGambleDB")
    if type(old) ~= "table" or old == DecentGambleDB then return end
    if next(DB.stats) or (DB.totals.games or 0) > 0 then return end
    if not (old.stats and next(old.stats)) then return end
    DecentGambleDB = old
    InitDB()
    Print("Imported your stats and settings from phantomGamble. You can now remove the old phantomGamble addon.")
end

-- Work out our own name. Prefers the full two-part name when the game gives it.
local function InitSelf()
    PLAYER_GUID = UnitGUID and UnitGUID("player")
    local candidates = { UnitName("player") }
    if GetPlayerInfoByGUID and PLAYER_GUID then
        local _, _, _, _, _, n = GetPlayerInfoByGUID(PLAYER_GUID)
        table.insert(candidates, n)
    end
    if PLAYER_GUID and DB.selfNames[PLAYER_GUID] then table.insert(candidates, DB.selfNames[PLAYER_GUID]) end
    local best
    for _, n in ipairs(candidates) do
        n = ShortName(n)
        if n and (not best or (IsFullName(n) and not IsFullName(best))) then best = n end
    end
    PLAYER_NAME = best or UnitName("player")
    if PLAYER_GUID then DB.selfNames[PLAYER_GUID] = PLAYER_NAME end
    -- If older games recorded us under just the first name, fold those in.
    local first = FirstName(PLAYER_NAME)
    if IsFullName(PLAYER_NAME) and DB.stats[first] then
        if MergeStats(first, PLAYER_NAME) then
            Print(("Merged your stats from \"%s\" into \"%s\"."):format(first, PLAYER_NAME))
        end
    end
end

local function MergeCommand(rest)
    local a, b = rest:match("^(.-)%s*>%s*(.+)$")
    a, b = a and strtrim(a), b and strtrim(b)
    if not a or a == "" or not b or b == "" then
        Print("Usage: /dg merge Old Name > New Name   (moves Old Name's stats into New Name)")
        return
    end
    local ka = FindStatKey(a)
    if not ka then Print(("No stats found for \"%s\"."):format(a)) return end
    local kb = FindStatKey(b) or b
    if MergeStats(ka, kb) then
        Print(("Merged \"%s\" into \"%s\"."):format(ka, kb))
        UpdateStatsWindow()
    end
end

SLASH_DECENTGAMBLE1 = "/dg"
SLASH_DECENTGAMBLE2 = "/decentgamble"
SlashCmdList.DECENTGAMBLE = function(input)
    input = strtrim(input or "")
    local cmd, rest = input:match("^(%S*)%s*(.-)$")
    cmd = (cmd or ""):lower()
    if cmd == "stats" then DG:ToggleStats()
    elseif cmd == "config" or cmd == "settings" or cmd == "options" then DG:ToggleSettings()
    elseif cmd == "merge" then MergeCommand(rest or "")
    elseif cmd == "reset" then
        S.pos = nil; UI.main:ClearAllPoints(); UI.main:SetPoint("CENTER", -150, 50); UI.main:Show()
        Print("Window position reset.")
    elseif cmd == "minimap" then
        S.showMinimap = not S.showMinimap; UI.minimap:SetShown(S.showMinimap)
    elseif cmd == "help" then
        Print("/dg - toggle window | /dg stats | /dg config | /dg minimap | /dg reset")
        Print("/dg merge Old Name > New Name - combine two stats entries for the same person")
    else
        DG:Toggle()
    end
end

DG:RegisterEvent("ADDON_LOADED")
DG:RegisterEvent("PLAYER_LOGIN")
DG:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if ... == ADDON_NAME then InitDB(); self:UnregisterEvent("ADDON_LOADED") end
    elseif event == "PLAYER_LOGIN" then
        AdoptOldData()
        InitSelf()
        BuildMain(); BuildSettings(); BuildStats(); BuildMinimap()
        ApplyScale()
        Refresh()
        if S.showOnLogin then UI.main:Show() end
        self:RegisterEvent("CHAT_MSG_SYSTEM")
        for _, evs in pairs(CHANNEL_EVENTS) do
            for ev in pairs(evs) do self:RegisterEvent(ev) end
        end
        Print("loaded. Type /dg to play, /dg help for commands.")
    elseif event == "CHAT_MSG_SYSTEM" then
        OnSystem((...))
    else
        OnChat(event, ...)
    end
end)
