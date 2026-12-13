-- House.lua: knowing which guildies have GuildGambit (and which version), plus a few
-- messages every game shares. (Houses - one player covering everyone's bets - were removed:
-- every game is 1v1 between two guildies.)
local ADDON_NAME, ns = ...
local Comm = ns.Comm

local House = {}
ns.House = House

House.peers = {} -- name -> { version, protocol, seen }

-- Bumped only when the game messages change, so bug-fix releases stay compatible.
-- Versions before 0.5.1 don't send it and count as outdated.
House.PROTOCOL = 8

local function Peer(name)
    local p = House.peers[name] or {}
    House.peers[name] = p
    p.seen = time()
    return p
end

--- Any message from a guildie's addon: they have GuildGambit.
function House.SeePeer(name)
    if name and not ns.IsMe(name) then
        Peer(name)
        if ns.Ledger and ns.Ledger.Reask then ns.Ledger.Reask(name) end -- mailed gold to confirm
        if ns.Games and ns.Games.Seen then ns.Games.Seen(name) end      -- game results to confirm
    end
end

House.PEER_RECENT = 600 -- with no guild roster to ask, "online" = heard from in the last 10 min

--- "ok", "outdated" (theirs is too old), "newer" (ours is too old - we need to update), or
--- "unknown" (no version heard yet). Only "ok" can play together.
function House.Status(name)
    local p = House.peers[ns.Full(name) or ""]
    if not p or not p.version then return "unknown" end
    local theirs = tonumber(p.protocol) or 0
    if theirs < House.PROTOCOL then return "outdated" end
    if theirs > House.PROTOCOL then return "newer" end
    return "ok"
end

--- Guild members with GuildGambit who are online now, sorted by name.
--- Each entry: { name, version, status }.
function House.OnlinePeers()
    ns.Guild.Rebuild() -- fresh membership and online status every time the list is built
    local out = {}
    for name, p in pairs(House.peers) do
        if not ns.IsMe(name) and ns.Guild.IsMember(name) then
            local online = ns.Guild.IsOnline(name)
            if online == nil then online = (time() - (p.seen or 0)) < House.PEER_RECENT end
            if online then out[#out + 1] = { name = name, version = p.version, status = House.Status(name), dnd = p.dnd } end
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

local function Hello(target, isReply)
    local f = { v = ns.version, p = House.PROTOCOL, n = (not target) and ns.nonce or nil,
        r = isReply and 1 or nil, d = ns.db.dnd and 1 or nil, wn = ns.WHATS_NEW, wb = ns.WHATS_NEW_BIG and 1 or nil }
    -- our game ID, so a rename is recognised (see Board.lua) - never at the price of the hello
    -- itself: left out if it would make the message too long to send
    f.g = ns.Board and ns.Board.MyID and ns.Board.MyID() or nil
    if f.g and #Comm.Encode("HELLO", f) > 250 then f.g = nil end
    Comm.Send("HELLO", f, target)
end

--- Do not disturb was switched: tell the guild (a reply-style hello, so nobody answers).
function House.SayDnd()
    Comm.Send("HELLO", { v = ns.version, p = House.PROTOCOL, r = 1, d = ns.db.dnd and 1 or 0 }, nil)
end

--- True if name has do not disturb on (as far as we've heard).
function House.IsDnd(name)
    local p = House.peers[ns.Full(name) or ""]
    return p and p.dnd or false
end

--- Our own HELLO coming back is how we learn the whole of our name ("Eoka Pistol" when the game
--- only says "Eoka"). Messages right after a loading screen are often lost: until it comes back,
--- send a quiet one again (a reply-style hello: nobody answers it).
House.ECHO_RETRY = { 20, 60, 180 }
local function EchoCheck(i)
    if ns.serverName or not House.ECHO_RETRY[i] then return end
    Comm.Send("HELLO", { v = ns.version, p = House.PROTOCOL, n = ns.nonce, r = 1, d = ns.db.dnd and 1 or nil }, nil)
    local wait = House.ECHO_RETRY[i + 1] and House.ECHO_RETRY[i + 1] - House.ECHO_RETRY[i]
    if wait then C_Timer.After(wait, function() EchoCheck(i + 1) end) end
end

function House.SayHello()
    Hello(nil, false)
    if not House.echoChecking then
        House.echoChecking = true
        C_Timer.After(House.ECHO_RETRY[1], function() EchoCheck(1) end)
    end
    if ns.Board then
        ns.Board.CatchUp() -- (a season reset another of our characters heard first)
        if ns.MailPay then ns.MailPay.Resume() end -- (a debt mail that was out when we reloaded)
        -- (a rename another of our characters heard first: this one's ledger follows it too)
        local moved = ns.Board.CatchUpRenames and ns.Board.CatchUpRenames() or 0
        if moved > 0 then ns.Log("Moved %d ledger entr%s to renamed guildies' new names.", moved, moved == 1 and "y" or "ies") end
        if ns.Board.CheckMyName then
            -- (the name we had last session, before sending our row below records today's)
            if ns.Board.prevName == nil then ns.Board.prevName = ns.charDB.myName or false end
            C_Timer.After(ns.Board.NAME_CHECK_AFTER, function() ns.Board.CheckMyName() end)
        end
        ns.Board.Send(nil)
        -- once the answers are in (a season reset among them): compare boards with the guild
        C_Timer.After(ns.Board.DIGEST_DELAY, ns.Board.SendDigest)
    end
    -- and tell the guild what we know of the lottery (tickets, a result they may have missed)
    if ns.Lottery and ns.Lottery.OnLogin then
        C_Timer.After(ns.Board and ns.Board.DIGEST_DELAY or 10, function() ns.Lottery.OnLogin() end)
    end
    if ns.Wealth then
        ns.Wealth.Send(nil, true)
        -- (after the leaderboard's comparison, so the two don't go out together)
        if ns.Wealth.SendDigest then
            C_Timer.After((ns.Board and ns.Board.DIGEST_DELAY or 10) + 8, function() ns.Wealth.SendDigest() end)
        end
    end
end

--- Asks one player for their version (they answer with a HELLO reply).
function House.AskVersion(name)
    Hello(name, false)
end

--- For a big update: where to read everything that changed.
function House.PrintChangelogHint()
    ns.Print("|cffffd100Lots changed - see the full changelog on CurseForge (GuildGambit's Files tab).|r")
end

--- The red error for an outdated player, at most once per player per session.
local warnedOutdated = {}
function House.WarnOutdated(name, force)
    local key = (ns.Full(name) or ""):lower()
    if warnedOutdated[key] and not force then return end
    warnedOutdated[key] = true
    local p = House.peers[ns.Full(name) or ""] or {}
    if House.Status(name) == "newer" then
        ns.Print("|cffff4040Your GuildGambit is outdated (v%s) - %s has v%s. Update to play together.|r",
            ns.version, ns.Short(name), p.version or "?")
        if p.whatsNew then ns.Print("|cffffd100What's new in v%s:|r %s", p.version or "?", p.whatsNew) end
        if p.whatsNewBig then House.PrintChangelogHint() end
    else
        ns.Print("|cffff4040%s has an outdated GuildGambit (v%s) - you have v%s. They need to update before you can play together.|r",
            ns.Short(name), p.version or "?", ns.version)
    end
end

--- nil if we can play name, otherwise the reason (also printed as an error in chat).
function House.CheckOpponent(name)
    if not name then return "no opponent" end
    if ns.db.guildOnly and not ns.Guild.IsMember(name) and ns.Guild.rosterKnown then
        ns.Print("|cffff4040%s isn't in your guild.|r", ns.Short(name))
        return "not in my guild"
    end
    local status = House.Status(name)
    if status == "outdated" or status == "newer" then
        House.WarnOutdated(name, true)
        return "outdated GuildGambit - please update"
    end
    return nil
end

--- Compares "1.2.3" version strings: returns true if a is newer than b.
function House.IsNewer(a, b)
    local function parts(v)
        local out = {}
        for n in tostring(v or ""):gmatch("%d+") do out[#out + 1] = tonumber(n) end
        return out
    end
    local pa, pb = parts(a), parts(b)
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x ~= y then return x > y end
    end
    return false
end

local warnedVersion
local function CheckVersion(theirs, sender, whatsNew)
    if theirs and House.IsNewer(theirs, ns.version) and theirs ~= warnedVersion then
        warnedVersion = theirs
        ns.Print("|cffffd100%s has GuildGambit v%s - you have v%s. Please update - older versions may not play with newer ones.|r",
            ns.Short(sender), theirs, ns.version)
        -- (an incompatible version prints this with its red error instead)
        local p = House.peers[ns.Full(sender) or ""]
        if whatsNew and whatsNew ~= "" and not (p and House.Status(sender) == "newer") then
            ns.Print("|cffffd100What's new in v%s:|r %s", theirs, whatsNew:sub(1, 160))
            if p and p.whatsNewBig then House.PrintChangelogHint() end
        end
    end
end

Comm.On("HELLO", function(f, sender)
    local p = Peer(sender)
    p.version, p.protocol = f.v, tonumber(f.p)
    if f.wn and f.wn ~= "" then p.whatsNew = f.wn:sub(1, 160) end
    p.whatsNewBig = f.wb == "1"
    p.dnd = f.d == "1"
    if f.g and ns.Board and ns.Board.HeardID then ns.Board.HeardID(sender, f.g) end
    CheckVersion(f.v, sender, f.wn)
    -- a version mismatch with a guildie: a red error in chat (whoever is behind is named)
    local status = House.Status(sender)
    -- a guildie on an older version: no message (it got noisy with many of them online at login) -
    -- you're told if you try to play them, and the opponent list marks them. Our own version being
    -- the old one: said once per session, not once per guildie.
    if status == "newer" and ns.Guild.IsMember(sender) and not House.warnedSelf then
        House.warnedSelf = true
        House.WarnOutdated(sender)
    end
    if ns.UI then ns.UI.Refresh() end
    if f.r then return end -- a reply to our hello: nothing more to send
    Hello(sender, true)    -- tell them our version too
    if ns.Board then
        ns.Board.SendSeason(sender) -- first, so their board resets before our stats arrive
        ns.Board.Send(sender)
        if ns.Board.TellRenames then ns.Board.TellRenames(sender) end -- (our old names, if we were renamed)
    end
    if ns.Wealth then ns.Wealth.Send(sender) end
    if ns.Lottery then ns.Lottery.OnHello(sender) end
end)

-- Shared messages handled here so every module is loaded first.
Comm.On("ROLL", function(f, sender) ns.Rolls.OnRelay(f, sender) end)

Comm.On("CANCEL", function(f, sender)
    local game = ns.Games.Get(f.id)
    if game and game.kind ~= "groupdr" and ns.SameName(game.opponent, sender) then
        ns.Games.Cancel(game, "by " .. ns.Short(sender), true)
        ns.Games.Unnote(f.id) -- they cancelled: there can be no result to come
    end
end)

---------------------------------------------------------------------------
-- Live games and spectators (kept in this file so it loads without changing the file list).
--
-- Every real game (deathroll, group deathroll, blackjack, coinflip) is announced to the
-- guild by ONE addon - the challenger's, or the group host's - with a LIVE message, repeated
-- every LIVE_HEARTBEAT seconds while it runs and ended with LIVE_END. Guildies see them in the
-- Live tab. Watching one sends WATCH to that addon, which then sends the watcher SPEC updates:
-- a few lines of plain text describing the table from a neutral seat. Blackjack hole cards
-- stay hidden until the showdown, so a spectator can't tip anyone off.
---------------------------------------------------------------------------
local Live = {}
ns.Live = Live

Live.HEARTBEAT = 20     -- seconds between LIVE repeats
Live.EXPIRE = 70        -- a game we haven't heard about for this long is gone
Live.ENDED_SHOW = 15    -- the game you were watching shows its result this long, then clears
Live.MAX_WATCHERS = 15
Live.LINE_MAX = 120
Live.games = {}         -- id -> { id, host, h, a, b, seen, ended, endedAt } (other people's games)
Live.watching = nil     -- id we're watching

local function Cut(s)
    s = tostring(s or "")
    if #s > Live.LINE_MAX then s = s:sub(1, Live.LINE_MAX - 3) .. "..." end
    return s
end

--- True if this addon is the one that announces this game.
function Live.IsAnnouncer(game)
    if not game or game.practice or game.asHouse then return false end
    if game.kind == "groupdr" then return ns.IsMe(game.host) end
    return game.a ~= nil and ns.IsMe(game.a) and game.state ~= "invite"
end

local function Name(n) return ns.Short(n) end

-- Blackjack hand as a spectator sees it: hidden cards (unknown, or my own hole card before
-- the showdown) as "?".
local function HandLine(name, hand, cards, hideIndex)
    local BJR = ns.Rules.Blackjack
    local shown, hidden = {}, 0
    for i, c in ipairs(cards or {}) do
        if c and i ~= hideIndex then shown[#shown + 1] = c else hidden = hidden + 1 end
    end
    local text = #shown > 0 and BJR.HandText(shown) or ""
    if hidden > 0 then text = text .. (" ?"):rep(hidden) end
    local value = #shown > 0 and BJR.ValueText(shown) or "?"
    local flags = ""
    if hand and hand.doubled then flags = flags .. "  doubled" end
    if hand and hand.done then flags = flags .. "  done" end
    return ("%s: %s  (%s%s)%s"):format(Name(name), text ~= "" and text or "-", value, hidden > 0 and " + ?" or "", flags)
end

--- header, line 1, line 2 describing the game from a neutral seat.
function Live.Describe(game)
    local kind = game.kind
    if kind == "groupdr" then
        local each = ns.Stake(game.bet) .. (game.bet > 0 and " each" or "")
        local h = ("Group Deathroll: %d players - %s"):format(#game.players, each)
        local out = {}
        for _, n in ipairs(game.out or {}) do out[n] = true end
        local names = {}
        for _, n in ipairs(game.players) do
            local s = Name(n)
            if out[n] then s = s .. " (out)" elseif game.turn and ns.SameName(game.turn, n) then s = "> " .. s end
            names[#names + 1] = s
        end
        if game.state == "lobby" then
            return h, "Waiting to start: " .. table.concat(names, ", "), ("Host: %s, 1-%d"):format(Name(game.host), game.start)
        end
        local lr = game.lastRoll
        local l2 = lr and (("%s rolled %d (1-%d)"):format(Name(lr.who), lr.value, lr.max)
            .. (lr.value == 1 and " - OUT!" or "")) or ("Starting at 1-%d"):format(game.start)
        if game.turn then l2 = l2 .. ("  |  %s rolls 1-%d"):format(Name(game.turn), game.max) end
        return h, table.concat(names, ", "), l2
    end
    local h = ("%s: %s vs %s - %s"):format(game.title or kind, Name(game.a), Name(game.b), ns.Stake(game.bet or game.stake or 0))
    if kind == "deathroll" then
        local lr = game.lastRoll
        local l1 = lr and ("%s rolled %d (1-%d)"):format(Name(lr.who), lr.value, lr.max)
            or ("%s rolls first: 1-%d"):format(Name(game.a), game.start)
        local l2 = (game.turn and not game.finished) and ("Next: %s rolls 1-%d"):format(Name(game.turn), game.max) or ""
        return h, l1, l2
    elseif kind == "blackjack" and game.mode == "duel" then
        local mySide = ns.IsMe(game.a) and "a" or "b"
        local function line(side)
            local hand = game.hands[side]
            local mine = side == mySide
            return HandLine(side == "a" and game.a or game.b, hand, hand.cards,
                (mine and not game.finished) and game.myHole or nil)
        end
        return h, line("a"), line("b")
    elseif kind == "coinflip" then
        local CF = ns.Coinflip
        local call = game.call and CF.Label(game.call) or "?"
        local other = game.call and CF.Label(game.call == "A" and "H" or "A") or "?"
        return h, ("%s calls %s, %s has %s"):format(Name(game.a), call, Name(game.b), other),
            game.landed and ("Landed " .. CF.Label(game.landed)) or "Flipping..."
    end
    return h, game.status or "", ""
end

--- "Eoka won 10g from Bob" (neutral), for the end of a game.
function Live.ResultText(game)
    if game.kind == "groupdr" then
        if not game.winner then
            -- the host's addon let go of a room still being played (they were out and stopped
            -- watching, or lost track of it): there is no result, the others may still be rolling
            if game.state == "play" and not game.finished and #(game.alive or {}) >= 2 then
                return "The host stopped following it - the game may still be going"
            end
            return "Ended with no winner"
        end
        local pot = game.bet * (#game.players - 1)
        return ("%s is the last one standing%s"):format(Name(game.winner), pot > 0 and (" - wins " .. ns.Money(pot)) or "")
    end
    if not game.finished then return "Cancelled" end
    local o = game.outcome or 0
    if o == 0 then return "Push - nobody wins" end
    local winner = o > 0 and ns.Me() or game.opponent
    local loser = o > 0 and game.opponent or ns.Me()
    local amount = math.abs(game.net or 0)
    return ("%s beat %s%s"):format(Name(winner), Name(loser), amount > 0 and (" - wins " .. ns.Money(amount)) or " (just for fun)")
end

local function SendSpec(game, target)
    local h, l1, l2 = Live.Describe(game)
    Comm.Send("SPEC", { id = game.id, h = Cut(h), a = Cut(l1), b = Cut(l2) }, target)
end

--- Called when one of my games ends (from Games.Remove).
function Live.End(game)
    local live = game.live
    if not live then return end
    game.live = nil
    -- the final table first, then the result
    if next(live.watchers) then Comm.Send("STATE", Live.State(game), nil, { key = "STATE" .. game.id }) end
    for name, w in pairs(live.watchers) do if w == "text" then SendSpec(game, name) end end
    local result = Cut(Live.ResultText(game))
    local function send()
        Comm.Send("LIVE_END", { id = game.id, r = result }, nil)
    end
    if game.revealDelay then C_Timer.After(game.revealDelay, send) else send() end
end

function Live.WatcherCount(game)
    local n = 0
    if game and game.live then for _ in pairs(game.live.watchers) do n = n + 1 end end
    return n
end

--- Once a second: announce my game, update its watchers, forget stale games.
local function Tick()
    local now = GetTime()
    local game = ns.Games and ns.Games.Mine()
    if game and Live.IsAnnouncer(game) then
        local live = game.live
        if not live then
            live = { sent = 0, watchers = {}, last = nil }
            game.live = live
        end
        local h = Live.Describe(game)
        if now - live.sent >= Live.HEARTBEAT or live.header ~= h then
            live.sent, live.header = now, h
            Comm.Send("LIVE", { id = game.id, h = Cut(h) }, nil)
        end
        if next(live.watchers) then
            -- text lines, only for watchers on an older GuildGambit
            local h2, l1, l2 = Live.Describe(game)
            local text = h2 .. "\n" .. l1 .. "\n" .. l2
            if text ~= live.last then
                live.last = text
                for name, w in pairs(live.watchers) do
                    if w == "text" then SendSpec(game, name) end
                end
            end
            -- the table itself: ONE broadcast for every watcher (not one per watcher), at most a
            -- couple a second, and a newer one replaces any still waiting to go out
            local state = Comm.Encode("STATE", Live.State(game))
            if state ~= live.lastState and now - (live.stateAt or 0) >= Live.STATE_EVERY then
                live.lastState, live.stateAt = state, now
                Comm.Send("STATE", Live.State(game), nil, { key = "STATE" .. game.id })
            end
        end
    end
    -- watching, but the table hasn't arrived: a message must have been lost
    local w = Live.watching and Live.games[Live.watching]
    if w and not w.ended and not w.mirror and now - (w.askedAt or 0) >= Live.REASK then
        w.askedAt = now
        Comm.Send("WATCH", { id = w.id, v = 2 }, w.host)
    end
    local changed = false
    for id, g in pairs(Live.games) do
        -- a finished game not being watched goes at once; the one being watched after a moment;
        -- one we haven't heard about for a while is gone too (its end message may have been lost)
        local finishedState = g.mirror and g.mirror.finished
        if finishedState and not g.ended then g.ended, g.endedAt = "Finished", now end
        if (g.ended and (Live.watching ~= id or now - g.endedAt > Live.ENDED_SHOW))
            or (not g.ended and now - g.seen > Live.EXPIRE) then
            if Live.watching == id and not g.ended then g.ended, g.endedAt = "Lost touch with this game", now
            else
                Live.games[id] = nil
                if Live.watching == id then Live.watching = nil end
            end
            changed = true
        end
    end
    if changed and ns.UI then ns.UI.Refresh() end
    C_Timer.After(Live.TICK, Tick)
end
Live.TICK = 0.25 -- quick, so watchers see each roll almost as soon as the players do
Live.STATE_EVERY = 0.4 -- at most this often (a newer state replaces one still waiting)
Live.REASK = 5 -- no table from a player we're watching after this long: ask again
Live.REWATCH = 15 -- a table, but no update for this long while the game is still announced: ask again
C_Timer.After(1, Tick)

--- Games other people are playing, newest first.
function Live.List()
    local list = {}
    for _, g in pairs(Live.games) do list[#list + 1] = g end
    -- my own game too (at the top), so I can see it's live for the guild
    local mine = ns.Games and ns.Games.Mine()
    if mine and not mine.practice and not mine.asHouse and mine.state ~= "invite" then
        local ok, h = pcall(Live.Describe, mine)
        if ok then list[#list + 1] = { id = mine.id, h = h, own = true, first = math.huge } end
    end
    -- games still running first, newest first
    table.sort(list, function(x, y)
        if (x.ended == nil) ~= (y.ended == nil) then return x.ended == nil end
        return (x.first or 0) > (y.first or 0)
    end)
    return list
end

function Live.Watch(id)
    local g = Live.games[id]
    if not g then return false end
    if Live.watching and Live.watching ~= id then Live.Unwatch() end
    Live.watching = id
    g.askedAt = GetTime()
    Comm.Send("WATCH", { id = id, v = 2 }, g.host)
    if ns.UI then ns.UI.Refresh() end
    return true
end

function Live.Unwatch()
    local id = Live.watching
    if not id then return end
    Live.watching = nil
    local g = Live.games[id]
    if g and not g.ended then
        Comm.Send("UNWATCH", { id = id }, g.host)
    end
    if ns.UI then ns.UI.Refresh() end
end

Comm.On("LIVE", function(f, sender)
    if not f.id or not ns.Guild.Allowed(sender) then return end
    local g = Live.games[f.id]
    if not g then
        g = { id = f.id, host = sender, first = GetTime() }
        Live.games[f.id] = g
    end
    if not ns.SameName(g.host, sender) then return end
    g.h, g.seen = f.h, GetTime()
    -- we were watching and the host forgot us (e.g. they reloaded): ask again
    if Live.watching == f.id and not g.mirror and not g.l1 then Comm.Send("WATCH", { id = f.id, v = 2 }, sender)
    elseif Live.watching == f.id and not g.ended and not (g.mirror and g.mirror.finished) then
        -- we have a table, but nothing new for a while although the game is still announced:
        -- the host's addon may have reloaded and forgotten us, so ask again (rate-limited; a
        -- host who still has us just sends the table once more)
        local now = GetTime()
        if now - (g.updatedAt or 0) >= Live.REWATCH and now - (g.askedAt or 0) >= Live.REWATCH then
            g.askedAt = now
            Comm.Send("WATCH", { id = f.id, v = 2 }, sender)
        end
    end
    if ns.UI then ns.UI.Refresh() end
end)

Comm.On("LIVE_END", function(f, sender)
    local g = Live.games[f.id or ""]
    if not g or not ns.SameName(g.host, sender) then return end
    if Live.watching == f.id then
        -- the game we're watching: keep its final table up for a moment, with the result
        g.ended, g.endedAt = f.r or "Finished", GetTime()
    else
        Live.games[f.id] = nil -- finished games leave the list straight away
    end
    if ns.UI then ns.UI.Refresh() end
end)

Comm.On("WATCH", function(f, sender)
    local game = ns.Games.Get(f.id)
    if not game or not ns.Guild.Allowed(sender) then return end
    -- (my opponent sees the game already, not as a spectator)
    if not game.live or ns.SameName(game.opponent, sender) then return end
    local kind = f.v and "table" or "text" -- 1.7.1+ watchers say v=2 and want the table
    if not game.live.watchers[sender] then
        if Live.WatcherCount(game) >= Live.MAX_WATCHERS then return end
        ns.Log("%s is watching your game.", Name(sender))
    end
    game.live.watchers[sender] = kind
    -- straight to them, so they see the table right away
    if kind == "text" then SendSpec(game, sender) end
    Live.SendState(game, sender)
    if ns.UI then ns.UI.Refresh() end
end)

Comm.On("UNWATCH", function(f, sender)
    local game = ns.Games.Get(f.id)
    if game and game.live then
        game.live.watchers[sender] = nil
        if ns.UI then ns.UI.Refresh() end
    end
end)

Comm.On("SPEC", function(f, sender)
    local g = Live.games[f.id or ""]
    if not g or not ns.SameName(g.host, sender) then return end
    g.h, g.l1, g.l2, g.seen = f.h or g.h, f.a or "", f.b or "", GetTime()
    g.updatedAt = g.seen
    if ns.UI then ns.UI.Refresh() end
end)

---------------------------------------------------------------------------
-- Live table state (1.7.0+): besides the text lines above, the announcer sends watchers the
-- game's actual state in a STATE message, and the watcher's addon rebuilds a stand-in game
-- ("mirror") that the normal table view draws - the big deathroll number, the cards, the
-- coin - exactly as the players see it, from a neutral seat. Older watchers just
-- ignore STATE and keep the text.
---------------------------------------------------------------------------
local KIND_CODE = { deathroll = "dr", groupdr = "gd", blackjack = "bj", coinflip = "cf" }
local CODE_KIND = {}
for k, v in pairs(KIND_CODE) do CODE_KIND[v] = k end

local cardNumber -- "Kh" style key -> 1..52, built on first use
local function CardNumber(card)
    if not card then return 0 end
    if not cardNumber then
        cardNumber = {}
        for n = 1, 52 do
            local c = ns.Rules.Blackjack.Card(n)
            cardNumber[c.rank .. c.suit] = n
        end
    end
    return cardNumber[card.rank .. card.suit] or 0
end

local function Csv(list) return table.concat(list, ",") end
local function Split(text)
    local out = {}
    for v in tostring(text or ""):gmatch("[^,]+") do out[#out + 1] = v end
    return out
end

-- name cut to at most len bytes plus a ".", never in the middle of a UTF-8 character
local function ShortName(s, len)
    s = tostring(s or "")
    if #s <= len then return s end
    local i = len
    while i > 0 and (s:byte(i + 1) or 0) >= 128 and (s:byte(i + 1) or 0) < 192 do i = i - 1 end
    return s:sub(1, i) .. "."
end

--- The fields describing a game for watchers (all short, to fit one addon message).
function Live.State(game)
    local f = { id = game.id, k = KIND_CODE[game.kind], f = game.finished and 1 or 0 }
    local function side(name) -- "a" / "b" instead of repeating names
        if not name then return "" end
        if ns.SameName(name, game.a) or (ns.IsMe(name) and ns.IsMe(game.a)) then return "a" end
        if ns.SameName(name, game.b) or (ns.IsMe(name) and ns.IsMe(game.b)) then return "b" end
        return ""
    end
    if game.kind == "groupdr" then
        local idx = {}
        for i, n in ipairs(game.players) do idx[n:lower()] = i end
        local function num(n) return n and idx[ns.Full(n):lower()] or 0 end
        local out = {}
        for _, n in ipairs(game.out or {}) do out[#out + 1] = num(n) end
        f.pl, f.ou, f.s = Csv(game.players), Csv(out), game.bet
        f.t, f.w, f.mx, f.st, f.ga = num(game.turn), num(game.winner), game.max or game.start, game.start, game.state
        local lr = game.lastRoll
        if lr then f.lw, f.lv, f.lm, f.ls = num(lr.who), lr.value, lr.max, lr.seq end
        -- a full room of long names can be too long for one addon message (it would be dropped
        -- and the watcher would get no table at all): shorten the names until it fits
        if #Comm.Encode("STATE", f) > 255 then
            for _, len in ipairs({ 8, 6, 4, 2 }) do
                local short = {}
                for i, n in ipairs(game.players) do short[i] = ShortName(Name(n), len) end
                f.pl = Csv(short)
                if #Comm.Encode("STATE", f) <= 255 then break end
            end
        end
        return f
    end
    f.a, f.b, f.s = game.a, game.b, game.bet or game.stake or 0
    if game.finished then
        local o = game.outcome or 0
        f.o = o == 0 and "" or side(o > 0 and ns.Me() or game.opponent)
    end
    if game.kind == "deathroll" then
        f.st, f.mx, f.t = game.start, game.max, side(game.turn)
        local lr = game.lastRoll
        if lr then f.lw, f.lv, f.lm, f.ls = side(lr.who), lr.value, lr.max, lr.seq end
    elseif game.kind == "blackjack" and game.mode == "duel" then
        local mySide = ns.IsMe(game.a) and "a" or "b"
        for _, s in ipairs({ "a", "b" }) do
            local hand = game.hands[s]
            local nums = {}
            for i, c in ipairs(hand.cards) do
                -- my own hole card stays face down for watchers until the showdown
                local hide = s == mySide and i == game.myHole and not game.finished
                nums[i] = hide and 0 or CardNumber(c)
            end
            f["h" .. s] = Csv(nums)
            f["x" .. s] = (hand.doubled and "d" or "") .. (hand.done and "s" or "")
        end
    elseif game.kind == "coinflip" then
        f.c, f.l, f.cs = game.call, game.landed, game.specStatus
    end
    return f
end

--- Rebuilds (or updates) a stand-in game from STATE fields, for the table view to draw.
function Live.Mirror(entry, f)
    local kind = CODE_KIND[f.k or ""]
    if not kind then return nil end
    local m = entry.mirror
    if not m or m.kind ~= kind then
        m = { id = entry.id, kind = kind, spectator = true }
        entry.mirror = m
    end
    m.finished = f.f == "1"
    local num = tonumber
    if kind == "groupdr" then
        m.players = Split(f.pl)
        local function name(i) i = num(i) or 0 return i > 0 and m.players[i] or nil end
        m.out = {}
        for _, i in ipairs(Split(f.ou)) do m.out[#m.out + 1] = name(i) end
        m.title, m.bet, m.host = "Group Deathroll", num(f.s) or 0, m.players[1]
        m.turn, m.winner, m.max, m.start, m.state = name(f.t), name(f.w), num(f.mx), num(f.st), f.ga
        m.lastRoll = f.lv and { who = name(f.lw), value = num(f.lv), max = num(f.lm), seq = num(f.ls) } or nil
        return m
    end
    m.a, m.b, m.opponent = f.a, f.b, f.a
    local function who(s) return s == "a" and m.a or (s == "b" and m.b or nil) end
    m.winnerName = f.o and who(f.o) or nil
    if kind == "deathroll" then
        m.title, m.stake, m.start, m.max, m.turn = "Deathroll", num(f.s) or 0, num(f.st), num(f.mx), who(f.t)
        m.lastRoll = f.lv and { who = who(f.lw), value = num(f.lv), max = num(f.lm), seq = num(f.ls) } or nil
    elseif kind == "blackjack" then
        m.title, m.mode, m.bet = "Blackjack duel", "duel", num(f.s) or 0
        m.hands = m.hands or { a = {}, b = {} }
        for _, s in ipairs({ "a", "b" }) do
            local cards = {}
            for i, v in ipairs(Split(f["h" .. s])) do
                v = num(v) or 0
                cards[i] = v > 0 and ns.Rules.Blackjack.Card(v) or false
            end
            local x = f["x" .. s] or ""
            m.hands[s] = { cards = cards, doubled = x:find("d") ~= nil, done = x:find("s") ~= nil }
        end
        -- the table view's top row is game.d (the "opponent"), the bottom row game.p
        m.d, m.p = m.hands.a.cards, m.hands.b.cards
    elseif kind == "coinflip" then
        m.title, m.bet, m.call = "Coinflip", num(f.s) or 0, f.c
        m.landed = (f.l and f.l ~= "") and f.l or nil
        m.status = (f.cs and f.cs ~= "") and f.cs or "Flipping..." -- the lobby and the countdown
    end
    return m
end



Comm.On("STATE", function(f, sender)
    local g = Live.games[f.id or ""]
    if not g or Live.watching ~= f.id or not ns.SameName(g.host, sender) then return end
    g.seen = GetTime()
    g.updatedAt = g.seen
    local ok, m = pcall(Live.Mirror, g, f)
    if ok and m then
        g.mirror = m
        if ns.UI then ns.UI.Refresh() end
    end
end)

function Live.SendState(game, target)
    Comm.Send("STATE", Live.State(game), target)
end
