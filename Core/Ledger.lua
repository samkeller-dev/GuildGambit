-- Ledger.lua: who owes whom. Games add debts; payments (trade, mail or entered by hand) pay
-- them down. When a balance with someone reaches zero, everything with them is settled.
local ADDON_NAME, ns = ...

local Ledger = {}
ns.Ledger = Ledger

--- entry: { id, game, opponent, net (copper, + = they owe me), verified, practice }
Ledger.DEDUP_WINDOW = 6 * 3600 -- a result for the same game and player within this long is a repeat

--- Server time (the same on both players' clients). Every ledger stamp uses it, so a season
--- reset or a clear compares the same clock on both sides, however far off a PC clock is.
local function Now() return (GetServerTime and GetServerTime()) or time() end
Ledger.Now = Now

--- The game result already on the ledger for this game id and opponent, if any (recent only:
--- ids are short and could in theory come round again in a later session).
--- window: how far back to look (default DEDUP_WINDOW; a result that arrives days late looks further).
function Ledger.FindGame(id, opponent, window)
    if not id or not opponent then return nil end
    local list = ns.charDB.ledger
    local now = Now()
    for i = #list, 1, -1 do
        local e = list[i]
        if now - (e.time or 0) > (window or Ledger.DEDUP_WINDOW) then break end
        if e.kind == "game" and e.id == id and ns.SameName(e.opponent or "", opponent) then return e end
    end
end

--- True if any result of game `id` is on the ledger (against anyone).
function Ledger.HasGameId(id, window)
    if not id then return false end
    local list = ns.charDB.ledger
    local now = Now()
    for i = #list, 1, -1 do
        local e = list[i]
        if now - (e.time or 0) > (window or Ledger.DEDUP_WINDOW) then break end
        if e.kind == "game" and e.id == id then return true end
    end
    return false
end

--- Keeps the ledger to its size by dropping the oldest entries that are settled (or practice).
--- An open debt is never dropped, however old: the other player's ledger still has it.
function Ledger.Trim()
    local list, max = ns.charDB.ledger, ns.db.maxLedger or 500
    local i = 1
    while #list > max and i <= #list do
        local e = list[i]
        if e.settled or e.practice then table.remove(list, i) else i = i + 1 end
    end
end

--- Records a game result. The same game against the same player is only ever recorded once
--- (it can reach us twice - e.g. the end of the game and a catch-up after a reload).
--- Returns the entry, and false when it was a repeat (nothing added).
function Ledger.Record(entry)
    local existing = (entry.kind or "game") == "game" and Ledger.FindGame(entry.id, entry.opponent)
    if existing then
        ns.Debug("ledger: game %s vs %s already recorded", tostring(entry.id), tostring(entry.opponent))
        return existing, false
    end
    entry.time = Now()
    entry.kind = entry.kind or "game"
    entry.settled = entry.practice and true or false
    local list = ns.charDB.ledger
    list[#list + 1] = entry
    Ledger.Trim()
    if not entry.practice then
        local before = Ledger.Balance(entry.opponent) - entry.net
        if Ledger.SettleIfSquare(entry.opponent) and before ~= 0 and entry.net ~= 0 then
            -- e.g. losing 1g to someone who owed you 1g: say so, or the debt just vanishes
            local who = ns.Short(entry.opponent)
            C_Timer.After(0.1, function()
                ns.Log("That evens out with %s (%s %s) - |cff20ff20you're all square|r.", who,
                    before > 0 and "they owed you" or "you owed them", ns.Money(math.abs(before)))
            end)
        end
    end
    return entry, true
end

--- Unsettled balance with one opponent (+ = they owe me, - = I owe them).
function Ledger.Balance(opponent)
    opponent = ns.Full(opponent)
    local sum = 0
    for _, e in ipairs(ns.charDB.ledger) do
        if not e.settled and e.opponent == opponent then sum = sum + e.net end
    end
    return sum
end

--- { [opponent] = balance } for every opponent with a non-zero balance.
function Ledger.Balances()
    local out = {}
    for _, e in ipairs(ns.charDB.ledger) do
        if not e.settled then out[e.opponent] = (out[e.opponent] or 0) + e.net end
    end
    for name, bal in pairs(out) do
        if bal == 0 then out[name] = nil end
    end
    return out
end

--- Sorted lists for display: owedToMe = {{name, amount}}, iOwe = {{name, amount}}.
function Ledger.Debts()
    local owedToMe, iOwe = {}, {}
    for name, bal in pairs(Ledger.Balances()) do
        if bal > 0 then owedToMe[#owedToMe + 1] = { name = name, amount = bal }
        else iOwe[#iOwe + 1] = { name = name, amount = -bal } end
    end
    table.sort(owedToMe, function(a, b) return a.amount > b.amount end)
    table.sort(iOwe, function(a, b) return a.amount > b.amount end)
    return owedToMe, iOwe
end

--- Squaring settles everything with opponent. Entries settled together share a tag (sq), so if
--- one of them later stops counting (/gg undo, a season reset heard late) the rest open again.
function Ledger.SettleIfSquare(opponent)
    if Ledger.Balance(opponent) ~= 0 then return false end
    opponent = ns.Full(opponent)
    local tag
    for _, e in ipairs(ns.charDB.ledger) do
        if e.opponent == opponent and not e.settled then
            tag = tag or ns.NewId()
            e.settled, e.sq = true, tag
        end
    end
    return true
end

--- Opens again what was squared together with entries that no longer count (tags: sq -> true).
function Ledger.Reopen(opponent, tags)
    if not next(tags) then return end
    for _, e in ipairs(ns.charDB.ledger) do
        if e.opponent == opponent and e.sq and tags[e.sq] and not e.clearedByReset then
            e.settled, e.sq = false, nil
        end
    end
    Ledger.SettleIfSquare(opponent)
end

--- When everything with name was last cleared (by hand or by a season reset), or 0.
function Ledger.ClearedAt(name)
    local at = ns.charDB.clearedAt and ns.charDB.clearedAt[ns.Full(name)] or 0
    return math.max(at, ns.charDB.clearedAll or 0)
end

--- Clearing wipes the slate, including gold mailed before it that wasn't confirmed yet:
--- otherwise that confirmation arrives later and opens the debt again the other way.
--- before: only gold mailed up to then (a season reset we heard of late).
local function DropPendingMail(name, before)
    local pending = ns.charDB.pendingPays
    if not pending then return end
    for id, r in pairs(pending) do
        if (not name or ns.SameName(r.to, name)) and (not before or (r.t or 0) <= before) then pending[id] = nil end
    end
end
Ledger.DropPendingMail = DropPendingMail

--- Marks everything with opponent as settled regardless of balance (forgive / clear).
--- before (my clock): only what was on the ledger up to then - for a clear the other player
--- agreed to a while ago, whose "yes" only reached us now.
function Ledger.Settle(opponent, before)
    opponent = ns.Full(opponent)
    local sum = 0
    for _, e in ipairs(ns.charDB.ledger) do
        if e.opponent == opponent and (not before or (e.time or 0) <= before) then
            if not e.settled then sum = sum + e.net end
            e.settled = true
        end
    end
    ns.charDB.clearedAt = ns.charDB.clearedAt or {}
    local at = before and math.min(Now(), before) or Now()
    ns.charDB.clearedAt[opponent] = math.max(ns.charDB.clearedAt[opponent] or 0, at)
    DropPendingMail(opponent, before and at or nil)
    return sum
end

--- Records a payment. direction: "paid" (I gave gold) or "received".
--- With onlyDebt, only the part that pays down an open debt in that direction is counted
--- (used for automatic trade/mail detection, so unrelated gold isn't mistaken for a payment).
--- Returns the copper actually recorded (0 if nothing).
function Ledger.Payment(opponent, copper, direction, via, onlyDebt)
    opponent = ns.Full(opponent)
    copper = math.floor(tonumber(copper) or 0)
    if not opponent or copper <= 0 then return 0 end
    local amount = copper
    if onlyDebt then
        local bal = Ledger.Balance(opponent)
        if direction == "paid" and bal < 0 then amount = math.min(copper, -bal)
        elseif direction == "received" and bal > 0 then amount = math.min(copper, bal)
        else return 0 end
    end
    local list = ns.charDB.ledger
    list[#list + 1] = {
        kind = "payment", game = "payment", opponent = opponent, via = via or "manual",
        net = direction == "paid" and amount or -amount, verified = true, time = Now(), settled = false,
    }
    local cleared = Ledger.SettleIfSquare(opponent)
    ns.Sound("coin")
    local left = Ledger.Balance(opponent)
    local how = (via == "mail" and " by mail") or (via == "trade" and " by trade") or ""
    ns.Log("%s%s.%s", direction == "paid" and ("You paid %s %s"):format(ns.Short(opponent), ns.Money(amount))
            or ("%s paid you %s"):format(ns.Short(opponent), ns.Money(amount)), how,
        cleared and " |cff20ff20All square!|r" or (left > 0 and (" They still owe you " .. ns.Money(left) .. ".")
            or (" You still owe them " .. ns.Money(-left) .. ".")))
    if ns.Board then ns.Board.Changed() end
    return amount
end

--- Removes my most recent game from the ledger and leaderboard (e.g. a mistyped bet).
--- Only affects this client: the other player runs it too. Returns the removed entry.
function Ledger.VoidLast()
    local list = ns.charDB.ledger
    for i = #list, 1, -1 do
        local e = list[i]
        if (e.kind or "game") == "game" and not e.practice then
            table.remove(list, i)
            local tags = {} -- opponent -> { sq = true }: what this game had squared
            local function Gone(x)
                if x.sq then tags[x.opponent] = tags[x.opponent] or {} tags[x.opponent][x.sq] = true end
            end
            Gone(e)
            for j = #list, 1, -1 do
                local x = list[j]
                if x.id == e.id and (x.kind or "game") == "game" then Gone(x) table.remove(list, j) end
            end
            -- the debts or payments it had evened out count again (the other player undoes it too)
            for opponent, t in pairs(tags) do Ledger.Reopen(opponent, t) end
            -- gone for good: a catch-up after a reload, or a late result, must not bring it back
            if ns.Games and ns.Games.Void then ns.Games.Void(e.id) end
            if ns.Board then ns.Board.Changed() end
            return e
        end
    end
end

function Ledger.Recent(n)
    local list, out = ns.charDB.ledger, {}
    for i = #list, math.max(1, #list - (n or 10) + 1), -1 do out[#out + 1] = list[i] end
    return out
end

---------------------------------------------------------------------------
-- Payments, confirmed by the other player. Gold is never matched up automatically (mail
-- and trades from other things threw the ledger off). "I paid Bob 4g" asks Bob's addon;
-- only when Bob accepts do both ledgers record it (Bob's as "received"). The same goes for
-- "I received" and for clearing everything with a player.
--
-- Gold mailed with "Pay debts" is different: it counts as soon as the gold has actually left
-- our bags (a "sent" mail without the gold counts for nothing), and the other player's addon
-- records it without a popup. That notice is kept (across reloads) and sent again whenever
-- the player is seen online, until their addon has it. (An addon older than 2.4.3 still shows
-- them the old confirm popup.)
---------------------------------------------------------------------------
Ledger.CONFIRM_TIMEOUT = 60
Ledger.REASK = 60       -- seconds between asking again about mailed gold
Ledger.requests = {}    -- id -> { to, copper, kind } (in-session requests)

-- kind -> the other side's view. "fix": both ledgers are set to one agreed balance (see below).
local KINDS = { paid = "received", received = "paid", settle = "settle", fix = "fix" }

--- Mailed gold waiting for the recipient to confirm: id -> { to, copper, kind, via, asked }.
function Ledger.Pending()
    ns.charDB.pendingPays = ns.charDB.pendingPays or {}
    return ns.charDB.pendingPays
end

--- Requests we've already confirmed, so a repeated ask isn't recorded twice: "sender:id" -> time.
--- (Ids are short and come round again, so an id alone could match someone else's request.)
--- answeredPays is the old id-only list, still honoured for a while for asks made before 2.10.
Ledger.ANSWERED_KEEP = 30 * 86400
local function Answered()
    ns.charDB.answeredFrom = ns.charDB.answeredFrom or {}
    return ns.charDB.answeredFrom
end
local function AnswerKey(sender, id) return (ns.Full(sender) or sender):lower() .. ":" .. tostring(id) end
local function WasAnswered(sender, id)
    if Answered()[AnswerKey(sender, id)] then return true end
    local old = ns.charDB.answeredPays
    return old ~= nil and type(old[id]) == "number" and time() - old[id] < 14 * 86400
end
local function MarkAnswered(sender, id)
    local list, now = Answered(), time()
    for k, at in pairs(list) do if type(at) ~= "number" or now - at > Ledger.ANSWERED_KEEP then list[k] = nil end end
    list[AnswerKey(sender, id)] = now
end

--- Copper mailed to name that they haven't confirmed yet.
function Ledger.InTransit(name)
    local sum = 0
    for _, r in pairs(Ledger.Pending()) do
        -- (gold already counted on our side isn't "on its way" any more)
        if r.kind == "paid" and not r.recorded and ns.SameName(r.to, name) then sum = sum + r.copper end
    end
    return sum
end

local function Apply(kind, name, copper, via, before)
    if kind == "fix" then
        Ledger.Fix(name, copper, before)
    elseif kind == "settle" then
        local amount = Ledger.Settle(name, before)
        ns.Log("Cleared everything with %s (%s). |cff20ff20All square!|r", ns.Short(name), ns.Money(amount, true))
        if ns.Board then ns.Board.Changed() end
    else
        Ledger.Payment(name, copper, kind, via or "confirmed", false)
    end
end

--- What the asker is claiming, from the asker's side.
--- "Bob owes you 10g" / "you owe Bob 10g" / "you're all square" (balance: + = they owe me).
local function BalanceText(name, balance)
    if balance > 0 then return ("%s owes you %s"):format(ns.Short(name), ns.Money(balance)) end
    if balance < 0 then return ("you owe %s %s"):format(ns.Short(name), ns.Money(-balance)) end
    return ("you and %s are all square"):format(ns.Short(name))
end
Ledger.BalanceText = BalanceText

local function MineText(kind, name, copper, via)
    if kind == "fix" then return "both ledgers say " .. BalanceText(name, copper) end
    if kind == "paid" then
        return ("you %s %s %s"):format(via == "mail" and "mailed" or "paid", ns.Short(name), ns.Money(copper))
    end
    if kind == "received" then return ("%s paid you %s"):format(ns.Short(name), ns.Money(copper)) end
    return ("you and %s are all square"):format(ns.Short(name))
end

local function Ask(id, r)
    r.asked = time()
    ns.Comm.Send("PAY_REQ", { id = id, k = r.kind, c = r.copper, v = r.via, t = r.t, a = r.recorded and 1 or nil }, r.to)
end

--- Requests made by hand ("I paid", "I received", "clear") that we haven't had an answer to:
--- id -> { to, copper, kind, t, tl, asked, tries }. Saved, so a "yes" that only reaches us after
--- the minute is up, or after a reload, still counts - otherwise their ledger has it and ours doesn't.
Ledger.ASKED_KEEP = 7 * 86400
Ledger.ASKED_TRIES = 10
Ledger.ASKED_MIN_VERSION = "2.6.3" -- (older addons would show the popup again)
function Ledger.Asked()
    ns.charDB.askedPays = ns.charDB.askedPays or {}
    return ns.charDB.askedPays
end

-- "did you say yes to this?" - answered only by an addon that did (q: no popup otherwise)
local queried = {} -- id -> GetTime() we last asked (this session)
local function Query(id, r)
    queried[id], r.tries = GetTime(), (r.tries or 0) + 1
    ns.Comm.Send("PAY_REQ", { id = id, k = r.kind, c = r.copper, q = 1 }, r.to)
end

--- Asks name's addon to confirm a payment (kind "paid" / "received") or clearing all debts
--- ("settle"). Nothing is recorded until they accept. via "mail": gold we just mailed - the
--- request is kept until they answer, however long that takes.
function Ledger.Request(kind, name, copper, via)
    name = ns.Full(name)
    if not KINDS[kind] or not name then return false end
    if ns.IsMe(name) then ns.Print("That's you.") return false end
    copper = math.floor(tonumber(copper) or 0)
    if kind ~= "settle" and kind ~= "fix" and copper <= 0 then return false end
    local id = ns.NewId()
    if via == "mail" then
        local r = { to = name, copper = copper, kind = kind, via = via, t = Now() }
        Ledger.Pending()[id] = r
        Ask(id, r)
        ns.Log("Mailed %s %s. It counts once they confirm - they'll be asked whenever they're online.",
            ns.Short(name), ns.Money(copper))
        return true
    end
    if ns.House.CheckOpponent(name) then return false end -- their addon can't confirm (shown in chat)
    local at = Now()
    Ledger.requests[id] = { to = name, copper = copper, kind = kind, t = at }
    Ledger.Asked()[id] = { to = name, copper = copper, kind = kind, t = at, tl = time() }
    ns.Comm.Send("PAY_REQ", { id = id, k = kind, c = copper, at = (kind == "settle" or kind == "fix") and at or nil }, name)
    ns.Log("Asked %s to confirm that %s. Nothing is recorded until they accept.", ns.Short(name), MineText(kind, name, copper))
    C_Timer.After(Ledger.CONFIRM_TIMEOUT, function()
        if Ledger.requests[id] then
            Ledger.requests[id] = nil
            ns.Log("%s didn't confirm that %s - nothing recorded. They need to be online with GuildGambit.",
                ns.Short(name), MineText(kind, name, copper))
        end
    end)
    return true
end

--- We heard from name: ask again about any mailed gold they haven't confirmed.
function Ledger.Reask(name)
    local key = ns.Full(name)
    if key and GetTime() - (Ledger.checked[key] or -1e9) >= Ledger.CHECK_EVERY then
        Ledger.CheckWith(key)
    end
    local now = time()
    for id, r in pairs(Ledger.Pending()) do
        if ns.SameName(r.to, name) and now - (r.asked or 0) >= Ledger.REASK then Ask(id, r) end
    end
    -- requests made by hand that were never answered: did their "yes" get lost?
    local asked = ns.charDB.askedPays
    if not asked or not next(asked) then return end
    local p = ns.House and ns.House.peers and ns.House.peers[ns.Full(name) or ""]
    local old = p and p.version and ns.House.IsNewer(Ledger.ASKED_MIN_VERSION, p.version)
    for id, r in pairs(asked) do
        if type(r) ~= "table" or Now() - (r.t or 0) > Ledger.ASKED_KEEP or (r.tries or 0) >= Ledger.ASKED_TRIES then
            asked[id] = nil
        elseif ns.SameName(r.to, name) and not Ledger.requests[id] and not old
            and GetTime() - (queried[id] or -1e9) >= Ledger.REASK then
            Query(id, r)
        end
    end
end

ns.Comm.On("PAY_REQ", function(f, sender)
    local kind, copper = f.k, math.floor(tonumber(f.c) or 0)
    if not f.id or not KINDS[kind] or (kind ~= "settle" and kind ~= "fix" and copper <= 0) then return end
    local function no(reason) ns.Comm.Send("PAY_NO", { id = f.id, r = reason }, sender) end
    if WasAnswered(sender, f.id) then return ns.Comm.Send("PAY_OK", { id = f.id, b = f.b }, sender) end -- our "yes" got lost
    if f.q then return end -- (only asking whether we'd said yes: we hadn't)
    if kind == "fix" and not tonumber(f.at) then return end
    if not ns.Guild.Allowed(sender) then return no("not in my guild") end
    local who = ns.Short(sender)
    local mail = f.v == "mail"
    -- gold mailed before we cleared everything with them was part of that clear
    local sentAt = tonumber(f.t)
    local function Stale() return mail and sentAt ~= nil and sentAt <= Ledger.ClearedAt(sender) end
    if Stale() then return no("cleared") end
    -- Pay debts: the gold has left their bags and their addon has counted it - just record it
    if kind == "paid" and mail and f.a then
        MarkAnswered(sender, f.id)
        Apply("received", sender, copper, "mail")
        -- just so they know (nothing to confirm)
        ns.Print("|cff20ff20%s mailed you %s|r for what they owed - it's in your mailbox (already on your ledger).", who, ns.Money(copper))
        return ns.Comm.Send("PAY_OK", { id = f.id }, sender)
    end
    local text
    if kind == "paid" and mail then
        text = ("%s mailed you %s to pay what they owe. Confirm once it's in your mailbox?"):format(who, ns.Money(copper))
    elseif kind == "paid" then
        text = ("%s says they paid you %s. Did you get it?"):format(who, ns.Money(copper))
    elseif kind == "received" then
        text = ("%s says you paid them %s. Is that right?"):format(who, ns.Money(copper))
    elseif kind == "fix" then
        text = ("Your ledger and %s's don't match (yours: %s). %s asks to make both say: %s. Agree?"):format(
            who, BalanceText(sender, Ledger.Balance(sender)), who, BalanceText(sender, -copper))
    else
        local bal = Ledger.Balance(sender)
        local now = bal > 0 and ("they owe you " .. ns.Money(bal)) or bal < 0 and ("you owe them " .. ns.Money(-bal))
            or "you're all square"
        text = ("%s wants to clear everything between you (%s). Agree?"):format(who, now)
    end
    ns.UI.ShowInvite(text, function()
        if WasAnswered(sender, f.id) then return end
        if Stale() then -- cleared while the popup was up
            ns.Log("Not counting %s's mailed %s - you've cleared everything with them since.", who, ns.Money(copper))
            return no("cleared")
        end
        MarkAnswered(sender, f.id)
        -- a clear covers what was on the ledger when they asked (both sides use that cutoff)
        local before = (kind == "settle" or kind == "fix") and tonumber(f.at) or nil
        -- (a fix's figure is from their side: ours is the other way round)
        Apply(KINDS[kind], sender, kind == "fix" and -copper or copper, mail and "mail" or nil, before)
        ns.Comm.Send("PAY_OK", { id = f.id, b = before }, sender)
    end, function()
        no("declined")
    end, mail and function() end or nil) -- mailed gold: no answer isn't a "no", they'll be asked again
end)

ns.Comm.On("PAY_OK", function(f, sender)
    local late = not Ledger.requests[f.id] and not Ledger.Pending()[f.id] and Ledger.Asked()[f.id]
    local r = Ledger.requests[f.id] or Ledger.Pending()[f.id] or late
    if not r or not ns.SameName(r.to, sender) then return end
    Ledger.requests[f.id], Ledger.Pending()[f.id], Ledger.Asked()[f.id] = nil, nil, nil
    if r.recorded then return end -- (already counted on our side when the gold left)
    if late then
        ns.Log("%s had confirmed that %s - their answer only reached you now.", ns.Short(sender),
            MineText(r.kind, r.to, r.copper, r.via))
    end
    -- a clear covers what was on the ledger when we asked: the cutoff they used (b), so both
    -- ledgers agree. (Older addons send none: they cleared everything when they said yes.)
    local before
    if r.kind == "settle" or r.kind == "fix" then
        before = tonumber(f.b) or (late and (r.t or r.tl)) or nil
    end
    Apply(r.kind, r.to, r.copper, r.via, before)
end)

ns.Comm.On("PAY_NO", function(f, sender)
    local r = Ledger.requests[f.id] or Ledger.Pending()[f.id]
    if not r or not ns.SameName(r.to, sender) then return end
    -- "not in my guild" right after they log in is their roster not having loaded yet: mailed
    -- gold we've already counted is asked about again later instead of being dropped
    if r.recorded and f.r == "not in my guild" and (r.refused or 0) < 10 then
        r.refused = (r.refused or 0) + 1
        return
    end
    Ledger.requests[f.id], Ledger.Pending()[f.id], Ledger.Asked()[f.id] = nil, nil, nil
    if r.recorded then
        if f.r ~= "cleared" then
            ns.Log("|cffff8040%s's addon didn't take the %s you mailed (%s)|r - it still counts on your side, as the gold left your bags. Check with them that the mail arrived.",
                ns.Short(sender), ns.Money(r.copper), f.r or "no reason")
        end
        if ns.UI then ns.UI.Refresh() end
        return
    end
    if f.r == "cleared" then
        ns.Log("The %s you mailed %s no longer counts - you cleared everything with them after sending it.",
            ns.Money(r.copper), ns.Short(sender))
        if ns.UI then ns.UI.Refresh() end
        return
    end
    ns.Log("%s didn't confirm that %s (%s) - nothing recorded.%s", ns.Short(sender), MineText(r.kind, r.to, r.copper, r.via),
        f.r or "no reason", r.via == "mail" and " Check with them that the mail arrived." or "")
    if ns.UI then ns.UI.Refresh() end
end)

---------------------------------------------------------------------------
-- Ledger check. Older versions could leave a game or payment on one player's ledger only, and
-- nothing compared the two. When we hear from a guildie (2.10.0 or later) and nothing between us
-- is still on its way, both addons compare what they say is owed. A mismatch is only reported:
-- "/gg fix <name> mine|theirs" asks the other player to agree on one figure, and only when they
-- say yes do both ledgers change - settled up to the moment of asking (as a clear), plus one
-- "ledger fix" entry for the agreed balance. Games played since then stay on both.
-- (The leaderboard is untouched: a fix can't tell a missing game from a missing payment.)
---------------------------------------------------------------------------
Ledger.CHECK_MIN_VERSION = "2.10.0"
Ledger.CHECK_QUIET = 600   -- nothing with them for 10 minutes: no result or payment still on its way
Ledger.CHECK_EVERY = 1800  -- seconds between checks with the same player
Ledger.checked = {}        -- name -> GetTime() of our last check with them (this session)
Ledger.mismatch = {}       -- name -> { mine, theirs } (both from our side), as last found

--- Our newest ledger entry with name (any kind, settled or not): its time, or 0.
local function Newest(name)
    local list = ns.charDB.ledger
    for i = #list, 1, -1 do
        local e = list[i]
        if e.opponent and ns.SameName(e.opponent, name) then return e.time or 0 end
    end
    return 0
end

--- True if nothing between us and name is still on its way, so the two ledgers should match.
local function Quiet(name)
    if Ledger.Now() - Newest(name) < Ledger.CHECK_QUIET then return false end
    if ns.Games and ns.Games.IsParticipant and ns.Games.IsParticipant(name) then return false end
    for _, set in ipairs({ Ledger.requests, Ledger.Pending(), Ledger.Asked() }) do
        for _, r in pairs(set) do
            if type(r) == "table" and r.to and ns.SameName(r.to, name) then return false end
        end
    end
    local out = ns.MailPay and ns.MailPay.Out and ns.MailPay.Out()
    if out and ns.SameName(out.to, name) then return false end
    for _, r in pairs(ns.charDB.results or {}) do
        for n in pairs(type(r) == "table" and r.to or {}) do
            if ns.SameName(n, name) then return false end
        end
    end
    return true
end

local function SeasonT()
    local s = ns.Board and ns.Board.Season and ns.Board.Season()
    return s and s.t or 0
end

--- True if name's addon knows the ledger check.
local function CanCheck(name)
    local p = ns.House and ns.House.peers and ns.House.peers[ns.Full(name) or ""]
    return p ~= nil and p.version ~= nil and not ns.House.IsNewer(Ledger.CHECK_MIN_VERSION, p.version)
end
Ledger.CanCheck = CanCheck

local function SendCheck(name, reply)
    Ledger.checked[ns.Full(name)] = GetTime()
    ns.Comm.Send("LCHK", { b = Ledger.Balance(name), s = SeasonT(), r = reply and 1 or nil }, name)
end

--- Compares ledgers with name now, if we can (also called when we hear from them).
function Ledger.CheckWith(name)
    name = ns.Full(name)
    if not name or ns.IsMe(name) or not ns.charDB or not CanCheck(name) then return false end
    if not ns.Guild.Allowed(name) or not Quiet(name) then return false end
    SendCheck(name, false)
    return true
end

--- Which entries differ. Once a mismatch is found, both addons send the entries they hold
--- with the other player (newest first, at most DETAIL_MAX), and each lists what differs: a game
--- (matched by its id) on one ledger only or with another result, or a payment or fix on one
--- side only (matched by amount, within a day). Shown, never acted on: only the players know
--- which one is right (see the "limit:" tests in audit_ledgercheck.lua).
Ledger.DETAIL_MAX = 40
Ledger.DETAIL_SHOW = 5
local CODES = { deathroll = "d", coinflip = "c", blackjack = "b", groupdr = "g" }
local WHAT = { d = "deathroll", c = "coinflip", b = "blackjack", g = "group deathroll", p = "payment",
    a = "ledger fix", l = "lottery", o = "game" }
local incoming = {} -- sender -> { x, n, parts }
local received = {} -- sender -> their items (nets from our side)

--- Our entries with name since everything was last cleared (by hand, a fix or a season reset):
--- open ones and ones that evened out (an extra payment shows up as itself, not as the game it
--- squared), newest first.
local function Items(name)
    local out, list, since = {}, ns.charDB.ledger, Ledger.ClearedAt(name)
    for i = #list, 1, -1 do
        local e = list[i]
        local inPlay = not e.settled or (not e.clearedByReset and (e.time or 0) > since)
        if inPlay and not e.practice and e.opponent == name and #out < Ledger.DETAIL_MAX then
            local code = (e.kind == "payment" and "p") or (e.kind == "adjust" and "a") or (e.kind == "lottery" and "l")
                or CODES[e.game] or "o"
            local id = (e.kind == "game" or e.kind == "lottery" or e.kind == nil) and e.id or nil
            out[#out + 1] = { code = code, id = id and tostring(id) or nil, net = e.net or 0, t = e.time or 0 }
        end
    end
    return out
end

local function SendDetails(name)
    local parts, cur = {}, ""
    for _, it in ipairs(Items(name)) do
        local id = it.id or ""
        if not id:find("[,;]") then
            local item = ("%s,%s,%d,%d"):format(it.code, id, it.net, it.t)
            if cur ~= "" and #cur + #item + 1 > 180 then parts[#parts + 1] = cur cur = "" end
            cur = cur == "" and item or (cur .. ";" .. item)
        end
    end
    parts[#parts + 1] = cur
    local x = ns.NewId()
    for i, e in ipairs(parts) do ns.Comm.Send("LDET", { x = x, i = i, n = #parts, e = e }, name) end
end

--- "you lost 10g" / "you paid Bob 10g" / ... (net from our side).
local function What(code, net, name)
    local who = ns.Short(name)
    if code == "p" then
        return net > 0 and ("you paid %s %s"):format(who, ns.Money(net)) or ("%s paid you %s"):format(who, ns.Money(-net))
    end
    if code == "a" then return BalanceText(name, net) end
    if net == 0 then return "nobody won" end
    return net > 0 and ("you won " .. ns.Money(net)) or ("you lost " .. ns.Money(-net))
end

--- Lines saying which entries differ between our ledger with name and theirs.
local function Differences(name, mine, theirs)
    local found, byId, used = {}, {}, {}
    for i, it in ipairs(theirs) do if it.id then byId[it.id] = i end end
    local who = ns.Short(name)
    local function Day(t) return date("%d %b", t) end
    local function Only(it, ours)
        found[#found + 1] = { t = it.t, text = ("%s, %s, %s: counts on %s, not %s."):format(WHAT[it.code] or "game",
            Day(it.t), What(it.code, it.net, name), ours and "your ledger" or (who .. "'s ledger"),
            ours and (who .. "'s") or "yours") }
    end
    for _, it in ipairs(mine) do
        local j = it.id and byId[it.id]
        if j then
            used[j] = true
            local th = theirs[j]
            if th.net ~= it.net then
                found[#found + 1] = { t = it.t, text = ("%s, %s: yours says %s, %s's says %s."):format(
                    WHAT[it.code] or "game", Day(it.t), What(it.code, it.net, name), who, What(th.code, th.net, name)) }
            end
        elseif not it.id then
            local best, gap
            for k, th in ipairs(theirs) do
                local d = math.abs(th.t - it.t)
                if not used[k] and not th.id and th.code == it.code and th.net == it.net and d <= 86400
                    and (not gap or d < gap) then best, gap = k, d end
            end
            if best then used[best] = true else Only(it, true) end
        else
            Only(it, true)
        end
    end
    for k, th in ipairs(theirs) do if not used[k] then Only(th, false) end end
    table.sort(found, function(a, b) return a.t > b.t end)
    local lines = {}
    for _, f in ipairs(found) do lines[#lines + 1] = f.text end
    return lines
end

--- Shows the differences, once both the mismatch and their entries are in. all: every line.
local function Explain(name, all)
    local m = Ledger.mismatch[name]
    if not m then return end
    if received[name] then
        m.lines = Differences(name, Items(name), received[name])
        received[name] = nil
    end
    if not m.lines then return end
    if #m.lines == 0 then
        ns.Log("  (the difference is in older entries, or in what was settled on one side and not the other)")
        return
    end
    local show = all and #m.lines or math.min(#m.lines, Ledger.DETAIL_SHOW)
    for i = 1, show do ns.Log("  " .. m.lines[i]) end
    if #m.lines > show then ns.Log("  ... and %d more (|cffffff00/gg fix %s|r lists them all).", #m.lines - show, ns.Short(name)) end
end

ns.Comm.On("LDET", function(f, sender)
    local i, n = tonumber(f.i), tonumber(f.n)
    if not f.x or not i or not n or n < 1 or n > 20 or not ns.Guild.Allowed(sender) then return end
    local box = incoming[sender]
    if not box or box.x ~= f.x then box = { x = f.x, n = n, parts = {}, got = 0 } incoming[sender] = box end
    if box.parts[i] then return end
    box.parts[i], box.got = f.e or "", box.got + 1
    if box.got < box.n then return end
    incoming[sender] = nil
    local items = {}
    for i2 = 1, box.n do
        for item in (box.parts[i2] or ""):gmatch("[^;]+") do
            local code, id, net, t = item:match("^(%a),([^,]*),(%-?%d+),(%d+)$")
            if code then
                -- (their net is from their side: ours is the other way round)
                items[#items + 1] = { code = code, id = id ~= "" and id or nil, net = -tonumber(net), t = tonumber(t) }
            end
        end
    end
    received[sender] = items
    Explain(sender)
end)

local function Compare(name, mine, theirs)
    if mine == theirs then
        Ledger.mismatch[name] = nil
        return
    end
    local old = Ledger.mismatch[name]
    Ledger.mismatch[name] = { mine = mine, theirs = theirs }
    if old and old.mine == mine and old.theirs == theirs then
        Ledger.mismatch[name] = old -- (told already: keep what we found)
        return
    end
    SendDetails(name) -- (so they can list what differs; they send us theirs)
    local who = ns.Short(name)
    ns.Log("|cffff8040Your ledger and %s's don't match.|r Yours: %s. %s's: %s. To agree on one: |cffffff00/gg fix %s mine|r or |cffffff00/gg fix %s theirs|r (they're asked first).",
        who, BalanceText(name, mine), who, BalanceText(name, theirs), who, who)
    Explain(name) -- (if their entries came first)
end

ns.Comm.On("LCHK", function(f, sender)
    local b = tonumber(f.b)
    if not b or not ns.Guild.Allowed(sender) then return end
    if (tonumber(f.s) or 0) ~= SeasonT() then return end -- (a season one of us hasn't heard of yet)
    if not Quiet(sender) then return end                 -- (something between us is on its way)
    if not f.r then SendCheck(sender, true) end          -- so they compare too
    Compare(sender, Ledger.Balance(sender), -b)
end)

--- Sets the ledger with opponent to an agreed balance (+ = they owe me): everything up to
--- `before` (when it was asked) is settled and one "ledger fix" entry holds the agreed figure.
function Ledger.Fix(opponent, amount, before)
    opponent = ns.Full(opponent)
    amount = math.floor(tonumber(amount) or 0)
    Ledger.Settle(opponent, before)
    if amount ~= 0 then
        local list = ns.charDB.ledger
        list[#list + 1] = { kind = "adjust", game = "ledger fix", opponent = opponent, net = amount,
            verified = true, time = Now(), settled = false }
    end
    Ledger.SettleIfSquare(opponent)
    Ledger.mismatch[opponent] = nil
    ns.Log("Your ledger with %s is fixed: %s. |cff20ff20Both ledgers agree.|r", ns.Short(opponent),
        BalanceText(opponent, Ledger.Balance(opponent)))
    if ns.Board then ns.Board.Changed() end
end

--- /gg fix <name> mine|theirs: ask name to agree on one of the two figures.
function Ledger.AskFix(name, which)
    name = ns.Full(name)
    if not name then return false end
    if not CanCheck(name) then
        ns.Print("%s needs GuildGambit %s or later (and to be online) to compare ledgers.", ns.Short(name), Ledger.CHECK_MIN_VERSION)
        return false
    end
    local m = Ledger.mismatch[name]
    if not m then
        ns.Print("No mismatch found with %s. Ledgers are compared when you're both online and nothing is still on its way.", ns.Short(name))
        return false
    end
    if which ~= "mine" and which ~= "theirs" then
        if m.lines and #m.lines > 0 then
            ns.Print("What differs between your ledger and %s's:", ns.Short(name))
            Explain(name, true)
        end
        ns.Print("Usage: /gg fix %s mine (your figure: %s) or /gg fix %s theirs (theirs: %s)", ns.Short(name),
            BalanceText(name, m.mine), ns.Short(name), BalanceText(name, m.theirs))
        return false
    end
    return Ledger.Request("fix", name, which == "mine" and m.mine or m.theirs)
end

---------------------------------------------------------------------------
-- Pay debts by mail. With a mailbox open, one click mails every player you owe what you
-- still owe them (minus anything already on its way), one mail after another: each is sent
-- once the server has confirmed the last. If the game won't let the next one go without
-- another click, the button picks up where it left off.
---------------------------------------------------------------------------
local Mail = {}
ns.MailPay = Mail
Mail.open = false
Mail.STEP_TIMEOUT = 8
Mail.NEXT_DELAY = 0.5
Mail.MONEY_WAIT = 5 -- seconds after "mail sent" for the gold to leave our bags
Mail.SUBJECT = "GuildGambit: paying what I owe"

--- A debt mail the server hasn't confirmed yet: { to, amount, before, t }. Saved, so a "sent"
--- that comes late, after the mailbox was closed, or never (a reload) still gets counted once the
--- gold is seen to have left - and Pay debts doesn't mail the same debt again meanwhile.
local function Out() return ns.charDB and ns.charDB.mailOut end
local function SetOut(job) if ns.charDB then ns.charDB.mailOut = job end end
Mail.Out = Out

--- { { name, amount } } still to pay, biggest first.
function Mail.Owed()
    local _, iOwe = Ledger.Debts()
    local out, job = {}, Out()
    for _, d in ipairs(iOwe) do
        local left = d.amount - Ledger.InTransit(d.name)
        if job and ns.SameName(job.to, d.name) then left = left - job.amount end
        if left > 0 then out[#out + 1] = { name = d.name, amount = left } end
    end
    return out
end

function Mail.Busy() return Mail.sending ~= nil or Mail.confirming ~= nil end

--- True once the mail's gold has left our bags. Gold that came in meanwhile (seen as PLAYER_MONEY
--- rises, e.g. an auction sale taken from the inbox) is added back.
local function GoldLeft(job)
    local now = tonumber(GetMoney and GetMoney())
    if not job.before or not now then return true end -- (can't tell: trust the game's "sent")
    return job.before - now + (job.gained or 0) >= job.amount
end

--- PLAYER_MONEY while a debt mail is out: keep count of gold coming in.
local function Track(job)
    local now = tonumber(GetMoney and GetMoney())
    if not job or not now then return end
    if job.last and now > job.last then job.gained = (job.gained or 0) + now - job.last end
    job.last = now
end

local function Call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a = pcall(fn, ...)
    if ok then return a end
end

local function Stop(why)
    Mail.sending, Mail.queue = nil, nil
    if why then ns.Print(why) end
    if ns.UI then ns.UI.Refresh() end
end

function Mail.SendNext()
    if not Mail.open then return Stop() end
    local d = Mail.queue and table.remove(Mail.queue, 1)
    if not d then
        Stop()
        ns.Log("Done - everyone you owed has been mailed.")
        return
    end
    local postage = tonumber(Call(GetSendMailPrice)) or 30
    local money = tonumber(Call(GetMoney)) or 0
    if money < d.amount + postage then
        return Stop(("Not enough gold to mail %s %s (plus %s postage) - stopped."):format(
            ns.Short(d.name), ns.Money(d.amount), ns.Money(postage)))
    end
    Call(ClearSendMail)
    if Call(SetSendMailMoney, d.amount) == false then
        return Stop(("Couldn't put %s on the mail to %s - stopped."):format(ns.Money(d.amount), ns.Short(d.name)))
    end
    local before = tonumber(Call(GetMoney))
    local token = { to = d.name, amount = d.amount, before = before, last = before, t = Ledger.Now() }
    Mail.sending = token
    SetOut(token)
    if ns.UI then ns.UI.Refresh() end
    local ok, err = pcall(SendMail, d.name, Mail.SUBJECT,
        ("Paying the %s I owe you on GuildGambit - both our ledgers count it once it's sent."):format(ns.Money(d.amount)))
    if not ok then SetOut(nil) return Stop("Couldn't send the mail: " .. tostring(err)) end
    C_Timer.After(Mail.STEP_TIMEOUT, function()
        if Mail.sending ~= token then return end
        Mail.sending = nil
        if Out() == token and GoldLeft(token) then return Mail.Paid(token) end -- (the "sent" got lost)
        Mail.queue = nil
        -- not counted, not dropped: a late "sent", or the gold leaving, still counts it
        ns.Print("The game hasn't confirmed the mail to %s yet - it counts as soon as the gold leaves your bags. Click |cffffff00Pay debts|r again to pay the rest.", ns.Short(d.name))
        if ns.UI then ns.UI.Refresh() end
    end)
end

--- The Pay debts button.
function Mail.PayAll()
    if not Mail.open then ns.Print("Open a mailbox first.") return false end
    if Mail.Busy() then return false end
    local lot = ns.Lottery
    if lot and (lot.sending or lot.confirming) then ns.Print("Still sending your lottery ticket mail - try again in a moment.") return false end
    local queue = Mail.Owed()
    if #queue == 0 then ns.Print("You don't owe anyone anything.") return false end
    Mail.queue = queue
    Mail.SendNext()
    return true
end

function Mail.MAIL_SHOW()
    Mail.open = true
    -- a debt mail from a visit before that never went (its gold is still here): forget it
    local job = Out()
    if job and not Mail.sending and not Mail.confirming then
        if GoldLeft(job) then Mail.Paid(job)
        elseif Ledger.Now() - (job.t or 0) > 60 then SetOut(nil) end
    end
    if ns.UI then ns.UI.Refresh() end
end
function Mail.MAIL_CLOSED()
    Mail.open = false
    if ns.Lottery then ns.Lottery.OnMailClosed() end
    -- (a mail already sent stays out: its "sent" can still come after the mailbox closes)
    Mail.sending, Mail.queue = nil, nil
    if ns.UI then ns.UI.Refresh() end
end

--- At login: a debt mail was out when we last logged off or reloaded. If its gold is gone it was sent.
function Mail.Resume()
    local job = Out()
    if not job or Mail.sending or Mail.confirming then return end
    job.gained = nil -- (gold since then can't be told apart)
    if GoldLeft(job) then
        Mail.Paid(job)
    else
        SetOut(nil)
        ns.Log("The mail to %s from before the reload didn't go - nothing was paid or recorded.", ns.Short(job.to))
    end
end

--- The gold has left our bags: count it now, tell their addon, and mail the next one.
local function Paid(s)
    if s.counted then return end -- (once only, whichever sign of it came first)
    s.counted = true
    SetOut(nil)
    Ledger.Payment(s.to, s.amount, "paid", "mail", false)
    local r = { to = s.to, copper = s.amount, kind = "paid", via = "mail", t = Now(), recorded = true }
    local id = ns.NewId()
    Ledger.Pending()[id] = r
    Ask(id, r)
    if Mail.queue then C_Timer.After(Mail.NEXT_DELAY, Mail.SendNext) end
end
Mail.Paid = Paid

--- MAIL_SEND_SUCCESS. A "sent" mail only pays the debt once its gold has left our bags.
function Mail.MAIL_SEND_SUCCESS()
    if ns.Lottery and ns.Lottery.OnMailSent() then return end -- a lottery ticket or payout
    local s = Mail.sending or (not Mail.confirming and Out()) -- (late, or after the mailbox closed)
    if not s then return end
    Mail.sending = nil
    if GoldLeft(s) then return Paid(s) end
    Mail.confirming = s
    C_Timer.After(Mail.MONEY_WAIT, function()
        if Mail.confirming ~= s then return end
        Mail.confirming = nil
        SetOut(nil)
        Stop()
        ns.Log("|cffff8040The mail to %s was sent, but the %s didn't leave your bags|r - nothing was paid or recorded. Check your gold and try again.",
            ns.Short(s.to), ns.Money(s.amount))
    end)
    if ns.UI then ns.UI.Refresh() end
end

--- PLAYER_MONEY: the gold for a sent debt mail has left our bags.
function Mail.OnMoney()
    Track(Out())
    local s = Mail.confirming
    if s and GoldLeft(s) then
        Mail.confirming = nil
        Paid(s)
        if ns.UI then ns.UI.Refresh() end
    end
end
function Mail.MAIL_FAILED()
    if ns.Lottery and ns.Lottery.OnMailFailed() then return end
    local s = Mail.sending
    if s then
        SetOut(nil)
        Mail.sending = nil
        Stop(("The mail to %s failed - nothing was sent or recorded."):format(ns.Short(s.to)))
    end
end
