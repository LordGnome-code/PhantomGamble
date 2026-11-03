--[[
    phantomGamble
    Group gold gambling for World of Warcraft: Forever.

    How a game works:
      1. Host sets a bet (e.g. 500g) and opens entries.
      2. Anyone in the chosen chat channel types the join word (default "1").
      3. Host closes entries; everyone does /roll <bet>.
      4. Lowest roller pays highest roller the difference between their rolls.
         Ties for highest or lowest are settled by tie-breaker re-rolls.
      5. Every result is saved to lifetime stats.
]]

local ADDON_NAME = ...
local PG = CreateFrame("Frame", "PhantomGambleCore")

local DB, S            -- saved variables root and settings
local PLAYER_NAME
local UI = {}

local PREFIX   = "[phantomGamble]"
local COLOR    = "|cffa070ff"
local MAX_BET  = 1000000
local ROW_H    = 16
local BACKDROP_TEMPLATE = BackdropTemplateMixin and "BackdropTemplate" or nil

local DEFAULTS = {
    channel        = "PARTY",
    joinWord       = "1",
    leaveWord      = "-1",
    defaultBet     = 100,
    lastBet        = nil,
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
    DEFAULT_CHAT_FRAME:AddMessage(COLOR .. "phantomGamble|r: " .. tostring(msg))
end

local function Commas(n)
    n = math.floor((tonumber(n) or 0) + 0.5)
    local s = tostring(math.abs(n))
    s = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    s = (s:gsub("^,", ""))
    return (n < 0 and "-" or "") .. s
end

local function Gold(n) return Commas(n) .. "g" end

local function GoldColored(n)
    if n > 0 then return "|cff40ff40+" .. Gold(n) .. "|r"
    elseif n < 0 then return "|cffff4040" .. Gold(n) .. "|r" end
    return "|cffcccccc0g|r"
end

local function ShortName(n)
    if not n or n == "" then return nil end
    if Ambiguate then n = Ambiguate(n, "short") end
    return (n:gsub("%-.+$", ""))
end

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
    game.phase   = "idle"   -- idle | entries | rolling | tiebreak
    game.amount  = 0
    game.players = {}
    game.joined  = {}
    game.rolls   = {}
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

local function GetStat(name)
    local s = DB.stats[name]
    if not s then
        s = { net = 0, won = 0, lost = 0, wins = 0, losses = 0, games = 0, biggestWin = 0, biggestLoss = 0 }
        DB.stats[name] = s
    end
    return s
end

local function AddHistory(entry)
    table.insert(DB.history, 1, entry)
    while #DB.history > (S.maxHistory or 100) do table.remove(DB.history) end
end

local function FinishDraw()
    for _, n in ipairs(game.players) do GetStat(n).games = GetStat(n).games + 1 end
    DB.totals.games = DB.totals.games + 1
    AddHistory({ time = time(), bet = game.amount, players = #game.players, draw = true })
    local text = ("Everyone rolled %d - it's a draw! No gold changes hands."):format(game.highRoll)
    Announce(text)
    game.lastResult = text
    game.phase = "idle"
    game.finished = true
    Refresh(); UpdateStatsWindow()
end

local function FinishGame()
    local diff = game.highRoll - game.lowRoll
    local w, l = game.highs[1], game.lows[1]
    game.winner, game.loser = w, l

    for _, n in ipairs(game.players) do GetStat(n).games = GetStat(n).games + 1 end
    local ws, ls = GetStat(w), GetStat(l)
    ws.net, ws.won, ws.wins = ws.net + diff, ws.won + diff, ws.wins + 1
    ws.biggestWin = math.max(ws.biggestWin, diff)
    ls.net, ls.lost, ls.losses = ls.net - diff, ls.lost + diff, ls.losses + 1
    ls.biggestLoss = math.max(ls.biggestLoss, diff)

    DB.totals.games = DB.totals.games + 1
    DB.totals.gold  = DB.totals.gold + diff
    AddHistory({ time = time(), bet = game.amount, players = #game.players,
                 winner = w, loser = l, high = game.highRoll, low = game.lowRoll, diff = diff })

    local text = ("%s rolled lowest (%d) and owes %s (%d) %s!"):format(l, game.lowRoll, w, game.highRoll, Gold(diff))
    if S.announceResults then Announce(text) else Print(text) end
    if S.whisperLoser and l ~= PLAYER_NAME then
        SendChatMessage(("%s You owe %s %s. Please trade them!"):format(PREFIX, w, Gold(diff)), "WHISPER", nil, l)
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
-- Host actions
---------------------------------------------------------------------------
function PG:OpenEntries()
    if game.phase ~= "idle" then return end
    local amt = tonumber(UI.main.betBox:GetText())
    if not amt or amt < 2 then Print("Enter a bet of at least 2 gold.") return end
    amt = math.min(math.floor(amt), MAX_BET)
    UI.main.betBox:SetText(amt)
    if not ChannelAvailable(S.channel) then
        Print(("You're not in a %s right now. Pick another channel."):format(CHANNEL_LABEL[S.channel]:lower()))
        return
    end
    ResetGame()
    S.lastBet     = amt
    game.phase    = "entries"
    game.amount   = amt
    game.channel  = S.channel
    local leave = (S.leaveWord ~= "") and (" (%s to leave)"):format(S.leaveWord) or ""
    Announce(("New game! Bet: %s. Type %s in %s chat to join%s."):format(
        Gold(amt), S.joinWord, CHANNEL_LABEL[game.channel]:lower(), leave))
    if S.autoJoinHost then AddPlayer(PLAYER_NAME) end
    Refresh()
end

function PG:StartRolling()
    if game.phase ~= "entries" then return end
    CancelTimers()
    if #game.players < 2 then
        Announce("Not enough players joined (need at least 2). Game cancelled.")
        ResetGame(); Refresh()
        return
    end
    game.phase = "rolling"
    Announce(("Entries closed! %d players: %s. Everyone /roll %d now!"):format(
        #game.players, JoinNames(game.players), game.amount))
    Refresh()
end

function PG:LastCall()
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
        if game.phase == "entries" then PG:StartRolling() end
    end))
    Refresh()
end

function PG:Roll()
    if MyTurnToRoll() then RandomRoll(1, game.amount) end
end

function PG:Remind()
    local list = Waiting()
    if #list > 0 then
        Announce(("Still waiting on: %s - /roll %d!"):format(JoinNames(list, 10), game.amount))
    end
end

function PG:DropNonRollers()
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

function PG:Cancel()
    if game.phase == "idle" then return end
    Announce("Game cancelled by the host. No gold changes hands.")
    ResetGame(); Refresh()
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local function OnChat(event, msg, sender)
    if game.phase ~= "entries" then return end
    local evs = CHANNEL_EVENTS[game.channel]
    if not evs or not evs[event] then return end
    local name = ShortName(sender)
    if not name then return end
    msg = strtrim(msg or ""):lower()
    if msg == S.joinWord:lower() then
        AddPlayer(name)
    elseif S.leaveWord ~= "" and msg == S.leaveWord:lower() then
        RemovePlayer(name)
    end
end

local function OnSystem(msg)
    if game.phase ~= "rolling" and game.phase ~= "tiebreak" then return end
    local name, roll, low, high = msg:match(ROLL_PATTERN)
    if not name then return end
    name = ShortName(name)
    roll, low, high = tonumber(roll), tonumber(low), tonumber(high)
    if not (name and roll and low and high) then return end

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

local function MakeEditBox(parent, w, numeric, onChange)
    local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    e:SetSize(w, 20)
    e:SetAutoFocus(false)
    if numeric then e:SetNumeric(true) end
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
    local f = MakeWindow("PhantomGambleFrame", 300, 470, COLOR .. "phantom|rGamble", true)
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
    gear:SetScript("OnClick", function() PG:ToggleSettings() end)
    gear:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetText("Settings"); GameTooltip:Show()
    end)
    gear:SetScript("OnLeave", GameTooltip_Hide)

    -- Bet
    local betLabel = MakeLabel(f, "Bet (gold):")
    betLabel:SetPoint("TOPLEFT", 18, -46)
    f.betBox = MakeEditBox(f, 90, true)
    f.betBox:SetPoint("LEFT", betLabel, "RIGHT", 12, 0)
    f.betBox:SetText(S.lastBet or S.defaultBet)
    local betHint = MakeLabel(f, "(roll 1 - bet)", "GameFontDisableSmall")
    betHint:SetPoint("LEFT", f.betBox, "RIGHT", 6, 0)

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

    f.status = MakeLabel(f, "", "GameFontHighlight")
    f.status:SetPoint("TOPLEFT", 18, -120)
    f.status:SetWidth(264)
    f.status:SetJustifyH("LEFT")
    f.status:SetHeight(30)

    -- Controls
    local bw = 128
    f.openBtn  = MakeButton(f, "Open Entries", bw, 22, function() PG:OpenEntries() end)
    f.openBtn:SetPoint("TOPLEFT", 18, -158)
    f.lastBtn  = MakeButton(f, "Last Call", bw, 22, function() PG:LastCall() end)
    f.lastBtn:SetPoint("LEFT", f.openBtn, "RIGHT", 8, 0)

    f.startBtn = MakeButton(f, "Start Rolling", bw, 22, function() PG:StartRolling() end)
    f.startBtn:SetPoint("TOPLEFT", f.openBtn, "BOTTOMLEFT", 0, -6)
    f.rollBtn  = MakeButton(f, "Roll", bw, 22, function() PG:Roll() end)
    f.rollBtn:SetPoint("LEFT", f.startBtn, "RIGHT", 8, 0)

    f.remindBtn = MakeButton(f, "Remind", bw, 22, function() PG:Remind() end)
    f.remindBtn:SetPoint("TOPLEFT", f.startBtn, "BOTTOMLEFT", 0, -6)
    f.dropBtn   = MakeButton(f, "Drop Non-Rollers", bw, 22, function() PG:DropNonRollers() end)
    f.dropBtn:SetPoint("LEFT", f.remindBtn, "RIGHT", 8, 0)

    f.cancelBtn = MakeButton(f, "Cancel Game", bw * 2 + 8, 22, function() PG:Cancel() end)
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
    f.statsBtn = MakeButton(f, "Lifetime Stats", 264, 24, function() PG:ToggleStats() end)
    f.statsBtn:SetPoint("BOTTOM", 0, 14)
end

local PHASE_TEXT = {
    idle = "Set a bet and click Open Entries.",
}

function Refresh()
    local f = UI.main
    if not f then return end
    local idle = game.phase == "idle"

    f.chanBtn:SetText(CHANNEL_LABEL[S.channel])
    f.chanBtn:SetEnabled(idle)
    f.betBox:SetEnabled(idle)
    f.joinInfo:SetText(("Join: |cffffffff%s|r   Leave: |cffffffff%s|r"):format(
        S.joinWord, S.leaveWord ~= "" and S.leaveWord or "off"))

    -- Status line
    local status
    if game.phase == "entries" then
        status = ("|cff40ff40Entries open|r - %s bet, %d joined.%s"):format(
            Gold(game.amount), #game.players, game.countingDown and " (last call!)" or "")
    elseif game.phase == "rolling" then
        local waiting = #Waiting()
        status = ("|cffffd100Rolling|r - /roll %d. Waiting on %d of %d."):format(game.amount, waiting, #game.players)
    elseif game.phase == "tiebreak" then
        status = ("|cffff8040%s tie-breaker|r - waiting on %s."):format(
            game.tieKind == "high" and "High" or "Low", JoinNames(Waiting(), 4))
    else
        status = PHASE_TEXT.idle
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
    local f = MakeWindow("PhantomGambleSettings", 260, 470, "Settings", false)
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

    local l3 = MakeLabel(f, "Default bet:")
    l3:SetPoint("TOPLEFT", 16, Row())
    f.betBox = MakeEditBox(f, 80, true, function(t)
        local n = tonumber(t); if n and n >= 2 then S.defaultBet = math.min(n, MAX_BET) end
    end)
    f.betBox:SetPoint("LEFT", l3, "RIGHT", 30, 0)

    local l4 = MakeLabel(f, "Last call (sec):")
    l4:SetPoint("TOPLEFT", 16, Row(34))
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
        StaticPopup_Show("PHANTOMGAMBLE_RESET_STATS")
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

function PG:ToggleSettings()
    if not UI.main:IsShown() then UI.main:Show() end
    UI.settings:SetShown(not UI.settings:IsShown())
end

---------------------------------------------------------------------------
-- Lifetime stats window
---------------------------------------------------------------------------
local SORTS = { "net", "won", "lost", "games", "name" }
local SORT_LABEL = { net = "Net", won = "Won", lost = "Lost", games = "Games", name = "Name" }

local PLAYER_COLS = {
    { x = 4,   w = 112, justify = "LEFT" },
    { x = 118, w = 82,  justify = "RIGHT" },
    { x = 202, w = 70,  justify = "RIGHT" },
    { x = 274, w = 70,  justify = "RIGHT" },
    { x = 346, w = 50,  justify = "RIGHT" },
}
local RECENT_COLS = { { x = 4, w = 392, justify = "LEFT" } }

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
    local f = MakeWindow("PhantomGambleStats", 440, 420, "Lifetime Stats", true)
    UI.stats = f
    f:SetPoint("CENTER", 0, 0)
    f.view = "players"

    f.summary = MakeLabel(f, "", "GameFontHighlightSmall")
    f.summary:SetPoint("TOPLEFT", 18, -40)
    f.summary:SetWidth(404); f.summary:SetJustifyH("LEFT")
    f.mine = MakeLabel(f, "", "GameFontHighlightSmall")
    f.mine:SetPoint("TOPLEFT", 18, -56)
    f.mine:SetWidth(404); f.mine:SetJustifyH("LEFT")

    f.headers = {}
    local headerText = { "Player", "Net", "Won", "Lost", "W-L" }
    for i, spec in ipairs(PLAYER_COLS) do
        local h = MakeLabel(f, headerText[i], "GameFontNormalSmall")
        h:SetWidth(spec.w); h:SetJustifyH(spec.justify)
        h:SetPoint("TOPLEFT", 18 + 6 + spec.x, -78)
        f.headers[i] = h
    end

    f.list = MakeList(f, 404, 270, PLAYER_COLS)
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

    f.announceBtn = MakeButton(f, "Announce Top 5", 150, 22, function() PG:AnnounceTop() end)
    f.announceBtn:SetPoint("LEFT", f.viewBtn, "RIGHT", 6, 0)

    f:SetScript("OnShow", function() UpdateStatsWindow() end)
end

function UpdateStatsWindow()
    local f = UI.stats
    if not f or not f:IsShown() then return end

    local count = 0
    for _ in pairs(DB.stats) do count = count + 1 end
    f.summary:SetText(("Players tracked: |cffffffff%d|r    Games: |cffffffff%d|r    Gold moved: |cffffd100%s|r"):format(
        count, DB.totals.games, Gold(DB.totals.gold)))
    local me = DB.stats[PLAYER_NAME]
    if me then
        f.mine:SetText(("You: %s net  |  %d-%d  |  biggest win %s, biggest loss %s"):format(
            GoldColored(me.net), me.wins, me.losses, Gold(me.biggestWin), Gold(me.biggestLoss)))
    else
        f.mine:SetText("You haven't played a game yet.")
    end

    f.sortBtn:SetText("Sort: " .. SORT_LABEL[S.statsSort or "net"])
    local data = {}
    if f.view == "players" then
        f.viewBtn:SetText("Show Recent Games")
        f.sortBtn:Enable()
        for i, h in ipairs(f.headers) do h:SetText(({ "Player", "Net", "Won", "Lost", "W-L" })[i]) end
        f.list:SetColumns(PLAYER_COLS)
        for _, e in ipairs(SortedPlayers()) do
            local s = e.s
            local name = e.name == PLAYER_NAME and (COLOR .. e.name .. "|r") or e.name
            table.insert(data, {
                name, GoldColored(s.net),
                "|cff40ff40" .. Gold(s.won) .. "|r",
                "|cffff4040" .. Gold(s.lost) .. "|r",
                s.wins .. "-" .. s.losses,
            })
        end
    else
        f.viewBtn:SetText("Show Players")
        f.sortBtn:Disable()
        for i, h in ipairs(f.headers) do h:SetText(i == 1 and "Recent games (newest first)" or "") end
        f.headers[1]:SetWidth(392)
        f.list:SetColumns(RECENT_COLS)
        for _, h in ipairs(DB.history) do
            local when = date("%m/%d %H:%M", h.time)
            local line
            if h.draw then
                line = ("|cff888888%s|r  Draw - %s bet, %d players"):format(when, Gold(h.bet), h.players)
            else
                line = ("|cff888888%s|r  |cffff4040%s|r (%d) paid |cff40ff40%s|r (%d) |cffffd100%s|r  - %s bet, %d players"):format(
                    when, h.loser, h.low, h.winner, h.high, Gold(h.diff), Gold(h.bet), h.players)
            end
            table.insert(data, { line })
        end
    end
    if f.view == "players" then f.headers[1]:SetWidth(PLAYER_COLS[1].w) end
    f.list:SetData(data)
end

function PG:ToggleStats()
    UI.stats:SetShown(not UI.stats:IsShown())
end

function PG:AnnounceTop()
    local ch = S.channel
    if not ChannelAvailable(ch) then
        Print(("You're not in a %s, can't announce."):format(CHANNEL_LABEL[ch]:lower()))
        return
    end
    local list = SortedPlayers()
    table.sort(list, function(a, b) return a.s.net > b.s.net end)
    if #list == 0 then Print("No stats yet.") return end
    SendChatMessage(PREFIX .. " Lifetime leaderboard (net gold):", ch)
    for i = 1, math.min(5, #list) do
        local s = list[i].s
        local sign = s.net > 0 and "+" or ""
        SendChatMessage(("%d. %s %s%s (%d-%d)"):format(i, list[i].name, sign, Gold(s.net), s.wins, s.losses), ch)
    end
end

---------------------------------------------------------------------------
-- Minimap button (no libraries needed)
---------------------------------------------------------------------------
local function BuildMinimap()
    local b = CreateFrame("Button", "PhantomGambleMinimapButton", Minimap)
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
        if button == "RightButton" then PG:ToggleStats() else PG:Toggle() end
    end)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine(COLOR .. "phantom|rGamble")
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
function PG:Toggle()
    UI.main:SetShown(not UI.main:IsShown())
    if UI.main:IsShown() then Refresh() end
end

StaticPopupDialogs["PHANTOMGAMBLE_RESET_STATS"] = {
    text = "Reset ALL phantomGamble lifetime stats and game history?\nThis cannot be undone.",
    button1 = YES, button2 = NO,
    OnAccept = function()
        wipe(DB.stats); wipe(DB.history)
        DB.totals.games, DB.totals.gold = 0, 0
        Print("Lifetime stats reset.")
        UpdateStatsWindow()
    end,
    timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}

local function InitDB()
    PhantomGambleDB = PhantomGambleDB or {}
    DB = PhantomGambleDB
    DB.settings = DB.settings or {}
    DB.stats    = DB.stats or {}
    DB.history  = DB.history or {}
    DB.totals   = DB.totals or { games = 0, gold = 0 }
    for k, v in pairs(DEFAULTS) do
        if DB.settings[k] == nil then DB.settings[k] = v end
    end
    S = DB.settings
    if not CHANNEL_LABEL[S.channel] then S.channel = "PARTY" end
end

SLASH_PHANTOMGAMBLE1 = "/pg"
SLASH_PHANTOMGAMBLE2 = "/phantomgamble"
SlashCmdList.PHANTOMGAMBLE = function(msg)
    msg = strtrim(msg or ""):lower()
    if msg == "stats" then PG:ToggleStats()
    elseif msg == "config" or msg == "settings" or msg == "options" then PG:ToggleSettings()
    elseif msg == "reset" then
        S.pos = nil; UI.main:ClearAllPoints(); UI.main:SetPoint("CENTER", -150, 50); UI.main:Show()
        Print("Window position reset.")
    elseif msg == "minimap" then
        S.showMinimap = not S.showMinimap; UI.minimap:SetShown(S.showMinimap)
    elseif msg == "help" then
        Print("/pg - toggle window | /pg stats | /pg config | /pg minimap | /pg reset")
    else
        PG:Toggle()
    end
end

PG:RegisterEvent("ADDON_LOADED")
PG:RegisterEvent("PLAYER_LOGIN")
PG:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if ... == ADDON_NAME then InitDB(); self:UnregisterEvent("ADDON_LOADED") end
    elseif event == "PLAYER_LOGIN" then
        PLAYER_NAME = UnitName("player")
        BuildMain(); BuildSettings(); BuildStats(); BuildMinimap()
        ApplyScale()
        Refresh()
        if S.showOnLogin then UI.main:Show() end
        self:RegisterEvent("CHAT_MSG_SYSTEM")
        for _, evs in pairs(CHANNEL_EVENTS) do
            for ev in pairs(evs) do self:RegisterEvent(ev) end
        end
        Print("loaded. Type /pg to play, /pg help for commands.")
    elseif event == "CHAT_MSG_SYSTEM" then
        OnSystem((...))
    else
        OnChat(event, ...)
    end
end)
