-- Guild.lua: guild roster membership, so games are only accepted from guildies.
local ADDON_NAME, ns = ...
local Compat = ns.Compat

local Guild = {}
ns.Guild = Guild

Guild.members = {}
Guild.count = 0

function Guild.Request()
    if C_GuildInfo and C_GuildInfo.GuildRoster then
        pcall(C_GuildInfo.GuildRoster)
    end
end

Guild.byLower = {} -- "bob" -> "Bob": how the server spells each member's name
-- "eoka" -> "Eoka Pistol": the one member whose name starts with that word (false: several do).
-- On Forever, UnitName gives only the first word of a name with spaces, so an addon can say
-- "Eoka" for "Eoka Pistol" (rows saved like that showed up twice on the leaderboard, 13.12.).
Guild.byFirst = {}

Guild.online = {} -- "bob" -> true while they're online (from the roster)

function Guild.Rebuild()
    local members, byLower, online, count, byFirst = {}, {}, {}, 0, {}
    local n = (GetNumGuildMembers and GetNumGuildMembers()) or 0
    for i = 1, n do
        local name, _, _, _, _, _, _, _, isOnline = GetGuildRosterInfo(i)
        name = Compat.Safe(name)
        if name then
            local base = name:gsub("%-.*$", "")
            members[base:lower()] = true
            byLower[base:lower()] = base
            local first = base:match("^(%S+)%s")
            if first then
                first = first:lower()
                byFirst[first] = byFirst[first] == nil and base or false
            end
            if Compat.Safe(isOnline) then online[base:lower()] = true end
            count = count + 1
        end
    end
    Guild.members, Guild.byLower, Guild.online, Guild.count = members, byLower, online, count
    for first in pairs(byFirst) do
        if members[first] then byFirst[first] = false end -- (someone is called just that)
    end
    Guild.byFirst = byFirst
    Guild.rosterKnown = n > 0
    -- my own name: if the game only gave me my first word, the roster has the whole of it
    local mine, saved = ns.Me(), ns.charDB and ns.charDB.myName -- (Me: the roster can come first)
    if mine and not mine:find(" ") and not members[mine:lower()] and byFirst[mine:lower()] then
        ns.AddMyName(byFirst[mine:lower()], true)
    elseif mine and not ns.serverName and type(saved) == "string" and saved:find(" ")
        and members[saved:lower()] and ns.MayBeMe(saved) then
        -- a first word others share too: the whole name the server gave us last time (still in the guild)
        ns.AddMyName(saved, true)
    end
    -- We're always online ourselves: if the roster doesn't say so, its online data can't be
    -- trusted, and "online" falls back to "heard from recently".
    local me = ns.Me()
    Guild.onlineKnown = me ~= nil and online[me:lower()] == true
    if ns.UI then ns.UI.Refresh() end
end

--- True if name is in our guild's roster (loads the roster if we haven't yet).
local lastLook = -1e9
function Guild.IsMember(name)
    if not Guild.rosterKnown then Guild.Rebuild() end
    local full = ns.Full(name)
    if full and not Guild.members[full:lower()] and GetTime() - lastLook > 2 then
        -- someone who just logged in (or joined) can be heard from before our roster event: look again
        lastLook = GetTime()
        Guild.Rebuild()
        Guild.Request()
        full = ns.Full(name)
    end
    return full ~= nil and Guild.members[full:lower()] == true
end

--- Online according to the roster; nil when we have no roster to ask.
function Guild.IsOnline(name)
    if not Guild.rosterKnown or not Guild.onlineKnown then return nil end
    local full = ns.Full(name)
    return full ~= nil and Guild.online[full:lower()] == true
end

--- True if name may play with us under the current settings.
function Guild.Allowed(name)
    if not ns.db.guildOnly then return true end
    if not (IsInGuild and IsInGuild()) then return false end
    if Guild.count == 0 then Guild.Rebuild() end
    local full = ns.Full(name)
    return full ~= nil and Guild.members[full:lower()] == true
end
