-- NYRA-I Ranked: lobby parties, invitations, matchmaking, map bans, friends and presence.
local core = exports.core
local Guard = require '@core.modules.guard'
local ranks = require '@core.modules.ranks'
local defaultPeds = require '@core.data.default-peds'
local sharedConfig = require 'config.shared'

Ranked = Ranked or {}
local Ranked = Ranked

local INVITE_MS = sharedConfig.partyInviteExpiryMsec or 300000
local ACCEPT_MS = sharedConfig.matchAcceptTimeMsec or 20000
local BAN_MS = sharedConfig.matchBanningTimeMsec or 15000
local BAN_FINISH_MS = sharedConfig.matchBanFinishTimeMsec or 5000
local SOLO_TEST = GetConvar('nyra-i_rankedSoloTest', 'false') == 'true'

local MODES = {
    { id = 'hopouts', statMode = 'hopouts', name = 'Hopouts', title = 'Hopouts', label = 'Hopouts', description = 'Vehicle hopouts with a shrinking zone. First to five rounds.', formations = { 'solo', 'duo', 'squad' }, maxSquadPlayers = 5, kind = 'match' },
    { id = 'ap', statMode = 'wingman', name = 'Facechecks', title = 'Facechecks', label = 'Facechecks', description = 'Close quarters rifle and pistol fights in custom arenas.', formations = { 'solo', 'duo' }, maxSquadPlayers = 2, kind = 'match' },
    { id = 'rifle_ffa', statMode = 'rifle_ffa', name = 'Rifle FFA', title = 'Rifle FFA', label = 'Rifle FFA', description = 'Free-for-all rifle arena combat.', formations = { 'solo' }, maxSquadPlayers = 1, kind = 'ffa' },
    { id = 'wingman_ffa', statMode = 'wingman_ffa', name = 'Wingman FFA', title = 'Wingman FFA', label = 'Wingman FFA', description = 'Pistol free-for-all.', formations = { 'solo' }, maxSquadPlayers = 1, kind = 'ffa' },
    { id = 'car_fights_ffa', statMode = 'car_fights_ffa', name = 'Car Fights', title = 'Car Fights', label = 'Car Fights', description = 'Vehicle-based shootouts.', formations = { 'solo' }, maxSquadPlayers = 1, kind = 'ffa' },
}
local MODE_BY_ID = {}
for _, mode in ipairs(MODES) do MODE_BY_ID[mode.id] = mode end

local parties = {}      -- [partyId] = party
local partyOf = {}      -- [src] = partyId
local invites = {}      -- [targetSrc] = { [senderSrc] = expiresAt }
local joinRequests = {} -- [leaderSrc] = { [requesterSrc] = expiresAt }
local queue = {}        -- [partyId] = entry
local pending = {}      -- [pendingId] = pending match
local pendingOf = {}    -- [src] = pendingId
local nextPartyId, nextPendingId = 1, 1

---------------------------------------------------------------------------
-- Map pools
---------------------------------------------------------------------------

local mapPools = { hopouts = {}, ap = {} }
CreateThread(function()
    local available = {}
    pcall(function() available = (require '@hopouts.config.server').availableMaps or {} end)
    for name in pairs(available) do
        local data = Ranked.GetMapData(name)
        if data and data.teamSpawns and data.teamSpawns[1] and data.teamSpawns[2] then
            local pool = data.isHopouts and mapPools.hopouts or mapPools.ap
            pool[#pool + 1] = { label = data.label or name, mapName = name, imagePath = data.image or ('locations/%s.webp'):format(name:lower():gsub('%s+', '_')) }
        end
    end
    for _, pool in pairs(mapPools) do table.sort(pool, function(a, b) return a.label < b.label end) end
    if #mapPools.hopouts == 0 then mapPools.hopouts[1] = { label = 'Little Seoul', mapName = 'Little Seoul', imagePath = 'locations/little_seoul.webp' } end
    if #mapPools.ap == 0 then mapPools.ap = mapPools.hopouts end
end)

function Ranked.MapPool(modeId)
    return mapPools[modeId] or mapPools.hopouts
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function online(src)
    return src and src > 0 and GetPlayerPing(src) > 0
end

local function notify(src, kind, text)
    TriggerClientEvent('uis:notify', src, { type = kind, text = text })
end

local function teamSizeFor(formation, partySize)
    if formation == 'solo' then return 1 end
    if formation == 'duo' then return 2 end
    return math.max(3, math.min(5, partySize))
end

local function eloFor(identifier, mode)
    return core:GetElo(identifier, (MODE_BY_ID[mode] or MODES[1]).statMode)
end

local function lobbyWeapon(src)
    if GetResourceState('shop') ~= 'started' then return false end
    local ok, model = pcall(function() return exports.shop:GetLobbyWeaponModel(src) end)
    return ok and model or false
end

local function memberCount(party)
    local n = 0
    for _ in pairs(party.players) do n = n + 1 end
    return n
end

local function partyMembers(party)
    local list = {}
    for src in pairs(party.players) do list[#list + 1] = src end
    table.sort(list, function(a, b) return party.players[a].index < party.players[b].index end)
    return list
end

local function profile(src, player, index, mode)
    return {
        source = src,
        userId = player.userId,
        username = player.username,
        avatar = core:GetAvatar(player),
        banner = player.metadata and (player.metadata.calling_card or player.metadata.callingCard) or '',
        rank = eloFor(player.identifier, mode),
        isLeader = false,
        isMuted = false,
        isTalking = false,
        index = index,
        podiumIndex = index,
        appearance = player.appearance or (defaultPeds and defaultPeds.male) or {},
        lobbyWeapon = lobbyWeapon(src),
    }
end

local function clientParty(party)
    local leader = party.players[party.leader]
    return {
        id = party.id,
        leader = leader and leader.userId or nil,
        formation = party.formation,
        mode = party.mode,
        queueStartTime = queue[party.id] and queue[party.id].clientTime or nil,
        players = party.players,
    }
end

local function broadcast(party, event, ...)
    for src in pairs(party.players) do
        if online(src) then TriggerClientEvent(event, src, ...) end
    end
end

local function inOtherActivity(src)
    local activity = Player(src).state.activityOwner
    return activity ~= nil and activity ~= 'ranked'
end

local function timeoutRemaining(player)
    local untilTs = tonumber(player.metadata and player.metadata.rankedTimeoutUntil) or 0
    return math.max(0, untilTs - os.time())
end

local function setLobbyState(src, inLobby)
    local state = Player(src).state
    state:set('activityOwner', inLobby and 'ranked' or nil, true)
    state:set('inSafezone', true, true)
    state:set('pvpAllowed', false, true)
end

---------------------------------------------------------------------------
-- Queue
---------------------------------------------------------------------------

local function cancelQueue(party, reason)
    if not queue[party.id] then return end
    queue[party.id] = nil
    broadcast(party, 'ranked:setQueueTimer', nil)
    if reason then
        for src in pairs(party.players) do notify(src, 'error', reason) end
    end
end

local function createParty(src, player)
    local party = {
        id = nextPartyId,
        leader = src,
        formation = 'solo',
        mode = 'hopouts',
        players = {},
    }
    nextPartyId = nextPartyId + 1
    party.players[src] = profile(src, player, 1, party.mode)
    party.players[src].isLeader = true
    parties[party.id] = party
    partyOf[src] = party.id
    return party
end

local function reindex(party)
    for index, src in ipairs(partyMembers(party)) do
        local member = party.players[src]
        if member.index ~= index then
            member.index, member.podiumIndex = index, index
            broadcast(party, 'ranked:updatePlayerPosition', src, index)
        end
    end
end

local function fitFormation(party)
    local size = memberCount(party)
    local mode = MODE_BY_ID[party.mode] or MODES[1]
    if teamSizeFor(party.formation, size) >= size then return end
    for _, formation in ipairs(mode.formations) do
        if teamSizeFor(formation, size) >= size then
            party.formation = formation
            broadcast(party, 'ranked:setPartyFormation', formation)
            return
        end
    end
end

local function removeFromParty(src)
    local id = partyOf[src]
    local party = id and parties[id]
    partyOf[src] = nil
    if not party then return end
    cancelQueue(party, party.players[src] and memberCount(party) > 1 and 'A party member left; matchmaking was cancelled.' or nil)
    party.players[src] = nil
    if not next(party.players) then
        parties[id] = nil
        return
    end
    broadcast(party, 'ranked:removePlayerFromParty', src)
    if party.leader == src then
        local nextLeader = partyMembers(party)[1]
        party.leader = nextLeader
        for memberSrc, member in pairs(party.players) do member.isLeader = memberSrc == nextLeader end
        broadcast(party, 'ranked:updatePartyLeader', party.players[nextLeader].userId)
    end
    reindex(party)
end

function Ranked.EnterLobby(src)
    if not online(src) then return false, 'Player not found' end
    local player = core:GetPlayer(src)
    if not player then return false, 'Player not loaded' end
    if Ranked.GetMatchOf(src) then return false, 'You are already in a match.' end
    if inOtherActivity(src) then return false, 'Leave your current activity first (/leave).' end

    local party = parties[partyOf[src] or -1] or createParty(src, player)
    setLobbyState(src, true)
    TriggerClientEvent('ranked:setGameModes', src, Ranked.GameModesFor(player))
    TriggerClientEvent('ranked:initParty', src, clientParty(party))
    if Ranked.NotifyReconnect then Ranked.NotifyReconnect(src, player.identifier) end
    return true
end

--- Leaves the ranked lobby entirely (or only the party when stayInLobby).
function Ranked.LeaveLobby(src, silent, stayInLobby)
    local party = parties[partyOf[src] or -1]
    local wasMulti = party and memberCount(party) > 1
    if pendingOf[src] then Ranked.CancelPending(pendingOf[src], src) end
    removeFromParty(src)
    if stayInLobby and wasMulti then
        local player = core:GetPlayer(src)
        if player then
            local fresh = createParty(src, player)
            TriggerClientEvent('ranked:initParty', src, clientParty(fresh))
            return
        end
    end
    if Player(src).state.activityOwner == 'ranked' then setLobbyState(src, false) end
    if not silent and online(src) then TriggerClientEvent('ranked:destroyParty', src, false, false) end
end

function Ranked.GameModesFor(player)
    local list = {}
    for _, mode in ipairs(MODES) do
        local elo = core:GetElo(player.identifier, mode.statMode)
        local progress = ranks.progress(elo)
        list[#list + 1] = {
            id = mode.id, name = mode.name, title = mode.title, label = mode.label, description = mode.description,
            formations = mode.formations, maxSquadPlayers = mode.maxSquadPlayers, enabled = true,
            elo = elo, maxElo = 1001,
            rankProgress = progress.totalEloRequiredForNextRank > 0 and progress.currentEloForNextRank / progress.totalEloRequiredForNextRank or 1,
            rank = progress.tier,
        }
    end
    return list
end

---------------------------------------------------------------------------
-- Matchmaking
---------------------------------------------------------------------------

local function queueParty(party)
    local mode = MODE_BY_ID[party.mode]
    local size = memberCount(party)
    local now = GetGameTimer()
    queue[party.id] = {
        party = party,
        mode = party.mode,
        formation = party.formation,
        teamSize = teamSizeFor(party.formation, size),
        size = size,
        time = now,
        clientTime = now,
    }
    for src in pairs(party.players) do
        TriggerClientEvent('ranked:setQueueTimer', src, core:GetPlayerNetworkTime(src))
    end
    return mode
end

function Ranked.CancelPending(id, culprit)
    local match = pending[id]
    if not match then return end
    pending[id] = nil
    if match.timer then match.timer = nil end
    for _, p in ipairs(match.players) do
        pendingOf[p.source] = nil
        if online(p.source) then
            TriggerClientEvent('ranked:matchAcceptCancelled', p.source)
            TriggerClientEvent('ranked:setInBackground', p.source, false)
        end
    end
    for _, party in ipairs(match.parties) do
        if parties[party.id] then
            local requeue = true
            for src in pairs(party.players) do
                if src == culprit or (match.phase == 'accept' and not match.accepted[src]) or not online(src) then requeue = false end
            end
            if requeue then
                queueParty(party)
            else
                for src in pairs(party.players) do
                    if online(src) and src ~= culprit then notify(src, 'error', 'Match cancelled - not everyone accepted.') end
                end
            end
        end
    end
end

local function startBanPhase(match)
    match.phase = 'ban'
    match.voted = {}
    local pool = Ranked.MapPool(match.mode)
    local picks, used = {}, {}
    while #picks < math.min(3, #pool) do
        local index = math.random(1, #pool)
        if not used[index] then
            used[index] = true
            picks[#picks + 1] = pool[index]
        end
    end
    match.mapBans = {}
    for i, map in ipairs(picks) do
        match.mapBans[tostring(i)] = { id = tostring(i), label = map.label, mapName = map.mapName, imagePath = map.imagePath, isBanned = false, votes = 0 }
    end
    for _, p in ipairs(match.players) do
        TriggerClientEvent('ranked:matchBanningPhase', p.source, match.mapBans)
    end
    SetTimeout(BAN_MS, function()
        if pending[match.id] == match then Ranked.FinishBans(match) end
    end)
end

function Ranked.FinishBans(match)
    if match.banFinished then return end
    match.banFinished = true
    local selected, lowest
    for _, entry in pairs(match.mapBans) do
        if not lowest or entry.votes < lowest or (entry.votes == lowest and math.random() < 0.5) then
            selected, lowest = entry, entry.votes
        end
    end
    for _, entry in pairs(match.mapBans) do entry.isBanned = entry ~= selected end
    for _, p in ipairs(match.players) do
        TriggerClientEvent('ranked:matchUpdateBanVotes', p.source, match.mapBans, true)
    end
    SetTimeout(math.min(BAN_FINISH_MS, 3500), function()
        if pending[match.id] ~= match then return end
        for _, p in ipairs(match.players) do TriggerClientEvent('ranked:matchBanningFinished', p.source) end
        SetTimeout(1000, function()
            if pending[match.id] ~= match then return end
            pending[match.id] = nil
            for _, p in ipairs(match.players) do pendingOf[p.source] = nil end
            local teams = { Red = {}, Blue = {} }
            for _, p in ipairs(match.players) do
                if online(p.source) then
                    teams[p.team][#teams[p.team] + 1] = { source = p.source, elo = p.elo }
                end
            end
            for _, party in ipairs(match.parties) do
                for src in pairs(party.players) do partyOf[src] = nil end
                parties[party.id] = nil
            end
            local mode = MODE_BY_ID[match.mode]
            local id, err = Ranked.StartMatch(teams, { mode = match.mode, statMode = mode.statMode, formation = match.formation, mapName = selected and selected.mapName or 'Little Seoul', ranked = true })
            if not id then
                for _, p in ipairs(match.players) do
                    if online(p.source) then
                        notify(p.source, 'error', err or 'Unable to start match')
                        setLobbyState(p.source, false)
                        TriggerClientEvent('ranked:setInBackground', p.source, false)
                        TriggerClientEvent('ranked:destroyParty', p.source, false, false)
                    end
                end
            end
        end)
    end)
end

local function createPending(entries, teams, key)
    local id = nextPendingId
    nextPendingId = nextPendingId + 1
    local first = entries[1]
    local match = { id = id, mode = first.mode, formation = first.formation, parties = {}, players = {}, accepted = {}, acceptedCount = 0, phase = 'accept' }
    for teamName, teamEntries in pairs(teams) do
        for _, entry in ipairs(teamEntries) do
            queue[entry.party.id] = nil
            match.parties[#match.parties + 1] = entry.party
            for _, src in ipairs(partyMembers(entry.party)) do
                local player = core:GetPlayer(src)
                if player then
                    match.players[#match.players + 1] = { source = src, team = teamName, elo = eloFor(player.identifier, match.mode) }
                    pendingOf[src] = id
                end
            end
        end
    end
    pending[id] = match
    for _, p in ipairs(match.players) do
        TriggerClientEvent('core:client:syncNetworkTime', p.source, GetGameTimer())
        TriggerClientEvent('ranked:setQueueTimer', p.source, nil)
        TriggerClientEvent('ranked:matchAcceptPhase', p.source, { totalPlayers = #match.players, countdownSeconds = math.floor(ACCEPT_MS / 1000) })
    end
    SetTimeout(ACCEPT_MS + 1000, function()
        if pending[id] == match and match.phase == 'accept' then Ranked.CancelPending(id) end
    end)
end

local function runMatchmaker()
    local groups = {}
    for _, entry in pairs(queue) do
        local mode = MODE_BY_ID[entry.mode]
        if mode and mode.kind == 'match' then
            local key = ('%s:%s:%s'):format(entry.mode, entry.formation, entry.teamSize)
            groups[key] = groups[key] or {}
            table.insert(groups[key], entry)
        end
    end
    for key, entries in pairs(groups) do
        table.sort(entries, function(a, b) return a.time < b.time end)
        local teamSize = entries[1].teamSize
        local teams, fills = { {}, {} }, { 0, 0 }
        local built = false
        local open = {}
        for _, entry in ipairs(entries) do
            local placed = false
            for t = 1, 2 do
                if not placed and fills[t] + entry.size <= teamSize then
                    teams[t][#teams[t] + 1] = entry
                    fills[t] = fills[t] + entry.size
                    placed = true
                end
            end
            if fills[1] == teamSize and fills[2] == teamSize then
                createPending(entries, { Red = teams[1], Blue = teams[2] }, key)
                built = true
                break
            end
            if not placed then open[#open + 1] = entry end
        end
        if not built and SOLO_TEST and fills[1] == teamSize and GetGameTimer() - entries[1].time > 5000 then
            createPending(entries, { Red = teams[1], Blue = {} }, key)
        end
    end
end

CreateThread(function()
    while true do
        Wait(1000)
        for id, entry in pairs(queue) do
            if not parties[id] then queue[id] = nil end
        end
        local ok, err = pcall(runMatchmaker)
        if not ok then core:Log('ERROR', ('Matchmaker error: %s'):format(err)) end
    end
end)

---------------------------------------------------------------------------
-- Lobby / party callbacks
---------------------------------------------------------------------------

lib.callback.register('ranked:server:startLobby', function(source)
    return Ranked.EnterLobby(source)
end)

lib.callback.register('ranked:server:getStats', function(source)
    local player = core:GetPlayer(source)
    if not player then return nil end
    return core:GetModeStats(player.identifier, 'hopouts') or { elo = 0, wins = 0, losses = 0, kills = 0, deaths = 0 }
end)

lib.callback.register('ranked:server:setPartyFormation', function(source, formation)
    local party = parties[partyOf[source] or -1]
    if not party or party.leader ~= source or queue[party.id] then return false end
    local mode = MODE_BY_ID[party.mode]
    local allowed = false
    for _, f in ipairs(mode.formations) do if f == formation then allowed = true end end
    if not allowed or teamSizeFor(formation, memberCount(party)) < memberCount(party) then return false end
    party.formation = formation
    broadcast(party, 'ranked:setPartyFormation', formation)
    return true
end)

lib.callback.register('ranked:server:setPartyMode', function(source, modeId)
    local party = parties[partyOf[source] or -1]
    local mode = MODE_BY_ID[modeId]
    if not party or not mode or party.leader ~= source or queue[party.id] then return false end
    if memberCount(party) > mode.maxSquadPlayers then return false end
    party.mode = modeId
    broadcast(party, 'ranked:setPartyMode', modeId)
    local valid = false
    for _, f in ipairs(mode.formations) do if f == party.formation then valid = true end end
    if not valid then
        party.formation = mode.formations[1]
        broadcast(party, 'ranked:setPartyFormation', party.formation)
    end
    fitFormation(party)
    for src, member in pairs(party.players) do
        local player = core:GetPlayer(src)
        if player then
            member.rank = eloFor(player.identifier, modeId)
            broadcast(party, 'ranked:setPlayerRank', src, member.rank)
        end
    end
    return true
end)

lib.callback.register('ranked:server:togglePartyQueue', function(source)
    if not Guard.rateLimit(source, 'rankedQueue', 4, 4000) then return false, 'Please wait a moment.' end
    local party = parties[partyOf[source] or -1]
    if not party then
        local ok, err = Ranked.EnterLobby(source)
        if not ok then return false, err end
        party = parties[partyOf[source]]
    end
    if party.leader ~= source then return false, 'Only the party leader can start matchmaking' end
    if queue[party.id] then
        cancelQueue(party)
        return true
    end
    if pendingOf[source] then return false, 'A match is already being prepared.' end

    for src in pairs(party.players) do
        local player = core:GetPlayer(src)
        if not player or not online(src) then return false, 'A party member is not connected.' end
        local remaining = timeoutRemaining(player)
        if remaining > 0 then
            TriggerClientEvent('ranked:displayTimeoutWarning', src, remaining)
            if src ~= source then TriggerClientEvent('ranked:displayTimeoutWarning', source, remaining) end
            return false, nil
        end
        if Ranked.GetMatchOf(src) then return false, 'A party member is still in a match.' end
    end

    local mode = MODE_BY_ID[party.mode] or MODES[1]
    if mode.kind == 'ffa' then
        if GetResourceState('gamemodes') ~= 'started' then return false, 'This mode is unavailable right now.' end
        for _, src in ipairs(partyMembers(party)) do
            Ranked.LeaveLobby(src, false)
            local ok, err = pcall(function() return exports.gamemodes:JoinMode(src, mode.id) end)
            if not ok then core:Log('ERROR', ('Failed to send %s to %s: %s'):format(src, mode.id, err)) end
        end
        return true
    end
    queueParty(party)
    return true
end)

lib.callback.register('ranked:server:sendPartyInvite', function(source, userId)
    if not Guard.rateLimit(source, 'partyInvite', 5, 10000) then return false, 'Please wait before sending more invites.' end
    local sender = core:GetPlayer(source)
    local target = core:GetPlayerByUserId(userId)
    if not sender then return false, 'Player not loaded' end
    if not target then return false, 'That player is offline.' end
    if target.source == source then return false, 'You cannot invite yourself.' end
    local party = parties[partyOf[source] or -1]
    if not party then
        local ok, err = Ranked.EnterLobby(source)
        if not ok then return false, err end
        party = parties[partyOf[source]]
    end
    if party.leader ~= source then return false, 'Only the party leader can invite players.' end
    if queue[party.id] then return false, 'Leave the queue before inviting players.' end
    if memberCount(party) >= (MODE_BY_ID[party.mode] or MODES[1]).maxSquadPlayers then return false, 'Your party is full for this mode.' end
    if party.players[target.source] then return false, 'That player is already in your party.' end
    if Ranked.IsBlocked(sender.identifier, target.identifier) then return false, 'You cannot invite this player.' end
    if (target.metadata and target.metadata.presence) == 'dnd' then return false, 'That player has Do Not Disturb enabled.' end
    invites[target.source] = invites[target.source] or {}
    invites[target.source][source] = GetGameTimer() + INVITE_MS
    TriggerClientEvent('ranked:setPartyInvite', target.source, sender.userId, sender.username, core:GetAvatar(sender))
    TriggerClientEvent('ranked:setFriendInviteStatus', source, target.userId, true)
    return true
end)

local function joinParty(src, party)
    local player = core:GetPlayer(src)
    if not player then return false end
    if Ranked.GetMatchOf(src) or pendingOf[src] then
        notify(src, 'error', 'You cannot join a party right now.')
        return false
    end
    if inOtherActivity(src) then
        notify(src, 'error', 'Leave your current activity first (/leave).')
        return false
    end
    if memberCount(party) >= (MODE_BY_ID[party.mode] or MODES[1]).maxSquadPlayers then
        notify(src, 'error', 'That party is full.')
        return false
    end
    if queue[party.id] then
        notify(src, 'error', 'That party is in matchmaking.')
        return false
    end
    removeFromParty(src)
    local member = profile(src, player, memberCount(party) + 1, party.mode)
    party.players[src] = member
    partyOf[src] = party.id
    setLobbyState(src, true)
    for other in pairs(party.players) do
        if other ~= src then TriggerClientEvent('ranked:addPlayerToParty', other, src, member) end
    end
    fitFormation(party)
    TriggerClientEvent('ranked:setGameModes', src, Ranked.GameModesFor(player))
    TriggerClientEvent('ranked:initParty', src, clientParty(party))
    return true
end

RegisterNetEvent('ranked:server:acceptPartyInvite', function(senderUserId)
    local src = source
    local sender = core:GetPlayerByUserId(senderUserId)
    local list = invites[src]
    if not sender or not list or not list[sender.source] or list[sender.source] < GetGameTimer() then
        return notify(src, 'error', 'That invitation has expired.')
    end
    list[sender.source] = nil
    local party = parties[partyOf[sender.source] or -1]
    if not party then return notify(src, 'error', 'That party no longer exists.') end
    local joiner = core:GetPlayer(src)
    if joinParty(src, party) and joiner then
        TriggerClientEvent('ranked:partyOfferResolved', sender.source, 'party_invite', joiner.userId)
        TriggerClientEvent('ranked:setFriendInviteStatus', sender.source, joiner.userId, false)
    end
end)

RegisterNetEvent('ranked:server:rejectPartyInvite', function(senderUserId)
    local src = source
    local sender = core:GetPlayerByUserId(senderUserId)
    local joiner = core:GetPlayer(src)
    if sender and invites[src] then invites[src][sender.source] = nil end
    if sender and joiner then
        TriggerClientEvent('ranked:setFriendInviteStatus', sender.source, joiner.userId, false)
        TriggerClientEvent('ranked:partyOfferResolved', src, 'party_invite', sender.userId)
    end
end)

lib.callback.register('ranked:server:requestPartyJoin', function(source, userId)
    if not Guard.rateLimit(source, 'partyJoin', 5, 10000) then return false, 'Please wait before sending more requests.' end
    local requester = core:GetPlayer(source)
    local target = core:GetPlayerByUserId(userId)
    if not requester or not target then return false, 'That player is offline.' end
    if not Ranked.AreFriends(requester.identifier, target.identifier) then return false, 'You can only join friends.' end
    local party = parties[partyOf[target.source] or -1]
    if not party then return false, 'That player is not in a lobby.' end
    if party.players[source] then return false, 'You are already in that party.' end
    local leader = party.leader
    joinRequests[leader] = joinRequests[leader] or {}
    joinRequests[leader][source] = GetGameTimer() + INVITE_MS
    TriggerClientEvent('ranked:setPartyJoinRequest', leader, requester.userId, requester.username, core:GetAvatar(requester))
    return true
end)

RegisterNetEvent('ranked:server:acceptPartyJoinRequest', function(requesterUserId)
    local src = source
    local requester = core:GetPlayerByUserId(requesterUserId)
    local list = joinRequests[src]
    if not requester or not list or not list[requester.source] or list[requester.source] < GetGameTimer() then
        return notify(src, 'error', 'That request has expired.')
    end
    list[requester.source] = nil
    local party = parties[partyOf[src] or -1]
    if not party or party.leader ~= src then return end
    local leader = core:GetPlayer(src)
    if joinParty(requester.source, party) and leader then
        TriggerClientEvent('ranked:partyOfferResolved', src, 'party_join_request', requester.userId)
    end
end)

RegisterNetEvent('ranked:server:rejectPartyJoinRequest', function(requesterUserId)
    local src = source
    local requester = core:GetPlayerByUserId(requesterUserId)
    if requester and joinRequests[src] then joinRequests[src][requester.source] = nil end
    local leader = core:GetPlayer(src)
    if requester and leader then
        notify(requester.source, 'error', ('%s declined your request.'):format(leader.username))
        TriggerClientEvent('ranked:partyOfferResolved', src, 'party_join_request', requester.userId)
    end
end)

local function memberByUserId(party, userId)
    userId = tonumber(userId)
    for src, member in pairs(party.players) do
        if member.userId == userId then return src, member end
    end
end

RegisterNetEvent('ranked:server:kickPartyPlayer', function(userId)
    local src = source
    local party = parties[partyOf[src] or -1]
    if not party or party.leader ~= src then return end
    local target = memberByUserId(party, userId)
    if not target or target == src then return end
    Ranked.LeaveLobby(target, true, true)
    notify(target, 'error', 'You were removed from the party.')
end)

RegisterNetEvent('ranked:server:promotePartyPlayer', function(userId)
    local src = source
    local party = parties[partyOf[src] or -1]
    if not party or party.leader ~= src then return end
    local target, member = memberByUserId(party, userId)
    if not target then return end
    party.leader = target
    for memberSrc, data in pairs(party.players) do data.isLeader = memberSrc == target end
    broadcast(party, 'ranked:updatePartyLeader', member.userId)
end)

RegisterNetEvent('ranked:server:leaveParty', function(stayInLobby)
    Ranked.LeaveLobby(source, false, stayInLobby == true)
end)

RegisterNetEvent('ranked:server:setTalking', function(talking)
    local src = source
    local party = parties[partyOf[src] or -1]
    if not party then return end
    for other in pairs(party.players) do
        if other ~= src then TriggerClientEvent('ranked:setTalking', other, src, talking == true) end
    end
end)

RegisterNetEvent('ranked:server:acceptMatch', function()
    local src = source
    local match = pending[pendingOf[src] or -1]
    if not match or match.phase ~= 'accept' or match.accepted[src] then return end
    match.accepted[src] = true
    match.acceptedCount = match.acceptedCount + 1
    for _, p in ipairs(match.players) do TriggerClientEvent('ranked:matchAcceptUpdate', p.source, match.acceptedCount) end
    if match.acceptedCount >= #match.players then
        SetTimeout(800, function()
            if pending[match.id] == match and match.phase == 'accept' then startBanPhase(match) end
        end)
    end
end)

local function voteBan(source, mapId)
    local match = pending[pendingOf[source] or -1]
    if not match or match.phase ~= 'ban' or match.voted[source] then return false end
    match.voted[source] = true
    local entry = mapId and match.mapBans[tostring(mapId)]
    if entry and not entry.isBanned then entry.votes = entry.votes + 1 end
    for _, p in ipairs(match.players) do TriggerClientEvent('ranked:matchUpdateBanVotes', p.source, match.mapBans, false) end
    for _, p in ipairs(match.players) do
        if not match.voted[p.source] then return true end
    end
    SetTimeout(600, function()
        if pending[match.id] == match then Ranked.FinishBans(match) end
    end)
    return true
end

lib.callback.register('ranked:server:voteForMapBan', function(source, mapId) return voteBan(source, mapId) end)
lib.callback.register('ranked:server:voteForMapSkip', function(source) return voteBan(source, nil) end)

RegisterNetEvent('ranked:server:fetchGameModes', function()
    local src = source
    local player = core:GetPlayer(src)
    if player then TriggerClientEvent('ranked:setGameModes', src, Ranked.GameModesFor(player)) end
end)

RegisterNetEvent('ranked:server:reconnectToMatch', function(accepted)
    local src = source
    if not Guard.rateLimit(src, 'reconnect', 2, 5000) then return end
    if accepted and Ranked.GetMatchOf(src) then return end
    if accepted then Ranked.LeaveLobby(src, true) end
    Ranked.Reconnect(src, accepted == true)
end)

-- Only shown by servers that run post-lobby continue prompts; nothing is pending here.
RegisterNetEvent('ranked:server:setContinueLobbyResult', function() end)

lib.callback.register('ranked:server:confirmClips', function(source, value)
    if value == false then return false, 'Clips must be enabled to play ranked.' end
    core:SetMetadata(source, 'clipsConfirmed', true)
    return true
end)

---------------------------------------------------------------------------
-- Friends, blocks and presence
---------------------------------------------------------------------------

function Ranked.IsBlocked(a, b)
    return MySQL.scalar.await('SELECT 1 FROM user_blocks WHERE (identifier = ? AND blocked_identifier = ?) OR (identifier = ? AND blocked_identifier = ?) LIMIT 1', { a, b, b, a }) ~= nil
end

function Ranked.AreFriends(a, b)
    return MySQL.scalar.await("SELECT 1 FROM friends WHERE identifier = ? AND friend_identifier = ? AND status = 'accepted' LIMIT 1", { a, b }) ~= nil
end

local activityLabels = { ranked = 'In Lobby', hopouts = 'In Hopouts', gamemodes = 'In Game Modes', aimtraining = 'Aim Training', sns = 'Shooting Scenes', wars = 'In a War' }

local function presenceOf(identifier)
    local player = core:GetPlayerByIdentifier(identifier)
    if not player then return false, nil, 'offline' end
    local status = player.metadata and player.metadata.presence or 'online'
    if status == 'invisible' then return false, nil, 'offline' end
    local activity = Player(player.source).state.activityOwner
    return true, activityLabels[activity] or 'Free Roam', status
end

local function friendData(row)
    local isOnline, activity, presence = presenceOf(row.identifier)
    local meta = {}
    if row.metadata then
        local ok, decoded = pcall(json.decode, row.metadata)
        meta = ok and decoded or {}
    end
    return {
        id = row.userId, userId = row.userId, username = row.username or 'Unknown',
        avatar = core:GetAvatar(meta), isOnline = isOnline, activity = activity, presence = presence,
    }
end

local function userByUserId(userId)
    userId = tonumber(userId)
    if not userId then return nil end
    return MySQL.single.await('SELECT id AS userId, identifier, username, metadata FROM users WHERE id = ?', { userId })
end

local function selfRow(player)
    return { userId = player.userId, identifier = player.identifier, username = player.username, metadata = json.encode(player.metadata or {}) }
end

function Ranked.FriendsData(identifier)
    local data = { friends = {}, incoming = {}, outgoing = {}, blocked = {}, recents = {}, presenceStatus = 'online' }
    local rows = MySQL.query.await([[
        SELECT f.status, u.id AS userId, u.identifier, u.username, u.metadata FROM friends f
        JOIN users u ON u.identifier = f.friend_identifier WHERE f.identifier = ? LIMIT 300
    ]], { identifier }) or {}
    for _, row in ipairs(rows) do
        local entry = friendData(row)
        if row.status == 'accepted' then data.friends[#data.friends + 1] = entry
        elseif row.status == 'pending' then data.outgoing[#data.outgoing + 1] = entry end
    end
    local incoming = MySQL.query.await([[
        SELECT u.id AS userId, u.identifier, u.username, u.metadata FROM friends f
        JOIN users u ON u.identifier = f.identifier WHERE f.friend_identifier = ? AND f.status = 'pending' LIMIT 100
    ]], { identifier }) or {}
    for _, row in ipairs(incoming) do data.incoming[#data.incoming + 1] = friendData(row) end
    local blocked = MySQL.query.await([[
        SELECT u.id AS userId, u.identifier, u.username, u.metadata FROM user_blocks b
        JOIN users u ON u.identifier = b.blocked_identifier WHERE b.identifier = ? LIMIT 200
    ]], { identifier }) or {}
    for _, row in ipairs(blocked) do data.blocked[#data.blocked + 1] = friendData(row) end
    local recents = MySQL.query.await([[
        SELECT DISTINCT u.id AS userId, u.identifier, u.username, u.metadata FROM match_players mine
        JOIN match_players other ON other.match_id = mine.match_id AND other.identifier <> mine.identifier
        JOIN users u ON u.identifier = other.identifier
        WHERE mine.identifier = ? ORDER BY mine.match_id DESC LIMIT 20
    ]], { identifier }) or {}
    for _, row in ipairs(recents) do data.recents[#data.recents + 1] = friendData(row) end
    local player = core:GetPlayerByIdentifier(identifier)
    data.presenceStatus = player and player.metadata and player.metadata.presence or 'online'
    return data
end

RegisterNetEvent('ranked:server:fetchInitialData', function()
    local src = source
    if not Guard.rateLimit(src, 'friendsInit', 3, 5000) then return end
    local player = core:GetPlayer(src)
    if player then TriggerClientEvent('ranked:setInitialData', src, Ranked.FriendsData(player.identifier)) end
end)

lib.callback.register('ranked:server:getFriendsPresence', function(source)
    if not Guard.rateLimit(source, 'presence', 3, 5000) then return {} end
    local player = core:GetPlayer(source)
    if not player then return {} end
    local rows = MySQL.query.await([[
        SELECT u.id AS userId, u.identifier, u.username, u.metadata FROM friends f
        JOIN users u ON u.identifier = f.friend_identifier WHERE f.identifier = ? AND f.status = 'accepted' LIMIT 300
    ]], { player.identifier }) or {}
    local list = {}
    for _, row in ipairs(rows) do list[#list + 1] = friendData(row) end
    return list
end)

lib.callback.register('ranked:server:setPresenceStatus', function(source, status)
    if status ~= 'online' and status ~= 'invisible' and status ~= 'dnd' then return false end
    core:SetMetadata(source, 'presence', status)
    return true
end)

local function resolveFriendTarget(data)
    if type(data) == 'table' then
        if data.userId then return userByUserId(data.userId) end
        if type(data.username) == 'string' and #data.username <= 32 then
            return MySQL.single.await('SELECT id AS userId, identifier, username, metadata FROM users WHERE username = ?', { data.username })
        end
        return nil
    end
    return userByUserId(data)
end

lib.callback.register('ranked:server:sendFriendRequest', function(source, data)
    if not Guard.rateLimit(source, 'friendRequest', 5, 10000) then return false, 'Please wait before sending more requests.' end
    local player = core:GetPlayer(source)
    local target = resolveFriendTarget(data)
    if not player then return false, 'Player not loaded' end
    if not target then return false, 'User not found.' end
    if target.identifier == player.identifier then return false, 'You cannot add yourself.' end
    if Ranked.IsBlocked(player.identifier, target.identifier) then return false, 'You cannot add this user.' end
    if Ranked.AreFriends(player.identifier, target.identifier) then return false, 'You are already friends.' end
    local count = tonumber(MySQL.scalar.await('SELECT COUNT(*) FROM friends WHERE identifier = ?', { player.identifier })) or 0
    if count >= 200 then return false, 'Your friends list is full.' end

    local theirRequest = MySQL.scalar.await("SELECT 1 FROM friends WHERE identifier = ? AND friend_identifier = ? AND status = 'pending'", { target.identifier, player.identifier })
    local other = core:GetPlayerByIdentifier(target.identifier)
    local me = friendData(selfRow(player))
    if theirRequest then
        MySQL.query.await([[INSERT INTO friends (identifier, friend_identifier, status) VALUES (?, ?, 'accepted'), (?, ?, 'accepted')
            ON DUPLICATE KEY UPDATE status = 'accepted']], { player.identifier, target.identifier, target.identifier, player.identifier })
        TriggerClientEvent('ranked:setInboundFriendAccepted', source, friendData(target))
        if other then TriggerClientEvent('ranked:setOutboundFriendAccepted', other.source, me) end
        return 'accepted'
    end
    MySQL.query.await("INSERT INTO friends (identifier, friend_identifier, status) VALUES (?, ?, 'pending') ON DUPLICATE KEY UPDATE status = status", { player.identifier, target.identifier })
    TriggerClientEvent('ranked:addOutgoingFriendRequest', source, friendData(target))
    if other then TriggerClientEvent('ranked:addIncomingFriendRequest', other.source, me) end
    return 'sent'
end)

lib.callback.register('ranked:server:acceptFriendRequest', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    local pendingRow = MySQL.scalar.await("SELECT 1 FROM friends WHERE identifier = ? AND friend_identifier = ? AND status = 'pending'", { target.identifier, player.identifier })
    if not pendingRow then return false, 'That request no longer exists.' end
    MySQL.query.await([[INSERT INTO friends (identifier, friend_identifier, status) VALUES (?, ?, 'accepted'), (?, ?, 'accepted')
        ON DUPLICATE KEY UPDATE status = 'accepted']], { player.identifier, target.identifier, target.identifier, player.identifier })
    local data = friendData(target)
    local other = core:GetPlayerByIdentifier(target.identifier)
    if other then TriggerClientEvent('ranked:setOutboundFriendAccepted', other.source, friendData(selfRow(player))) end
    TriggerClientEvent('ranked:setInboundFriendAccepted', source, data)
    return data
end)

lib.callback.register('ranked:server:denyFriendRequest', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    MySQL.update.await("DELETE FROM friends WHERE identifier = ? AND friend_identifier = ? AND status = 'pending'", { target.identifier, player.identifier })
    local other = core:GetPlayerByIdentifier(target.identifier)
    if other then TriggerClientEvent('ranked:removeOutgoingFriendRequest', other.source, player.userId) end
    TriggerClientEvent('ranked:removeIncomingFriendRequest', source, target.userId)
    return true
end)

local function deleteFriendship(a, b)
    MySQL.update.await('DELETE FROM friends WHERE (identifier = ? AND friend_identifier = ?) OR (identifier = ? AND friend_identifier = ?)', { a, b, b, a })
end

lib.callback.register('ranked:server:removeFriend', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    deleteFriendship(player.identifier, target.identifier)
    local other = core:GetPlayerByIdentifier(target.identifier)
    if other then TriggerClientEvent('ranked:removeFriend', other.source, player.userId) end
    TriggerClientEvent('ranked:removeFriend', source, target.userId)
    return true
end)

lib.callback.register('ranked:server:revokeFriendRequest', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    MySQL.update.await("DELETE FROM friends WHERE identifier = ? AND friend_identifier = ? AND status = 'pending'", { player.identifier, target.identifier })
    local other = core:GetPlayerByIdentifier(target.identifier)
    if other then TriggerClientEvent('ranked:removeIncomingFriendRequest', other.source, player.userId) end
    TriggerClientEvent('ranked:removeOutgoingFriendRequest', source, target.userId)
    return true
end)

lib.callback.register('ranked:server:blockUser', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    if target.identifier == player.identifier then return false, 'You cannot block yourself.' end
    MySQL.query.await('INSERT IGNORE INTO user_blocks (identifier, blocked_identifier) VALUES (?, ?)', { player.identifier, target.identifier })
    deleteFriendship(player.identifier, target.identifier)
    local other = core:GetPlayerByIdentifier(target.identifier)
    if other then TriggerClientEvent('ranked:blockedByUser', other.source, player.userId) end
    return friendData(target)
end)

lib.callback.register('ranked:server:unblockUser', function(source, userId)
    local player = core:GetPlayer(source)
    local target = userByUserId(userId)
    if not player or not target then return false, 'User not found.' end
    MySQL.update.await('DELETE FROM user_blocks WHERE identifier = ? AND blocked_identifier = ?', { player.identifier, target.identifier })
    return true
end)

local function friendSources(identifier)
    local rows = MySQL.query.await("SELECT friend_identifier FROM friends WHERE identifier = ? AND status = 'accepted'", { identifier }) or {}
    local list = {}
    for _, row in ipairs(rows) do
        local other = core:GetPlayerByIdentifier(row.friend_identifier)
        if other then list[#list + 1] = other.source end
    end
    return list
end

RegisterNetEvent('core:server:onPlayerLoadedInternal', function()
    local src = source
    SetTimeout(2000, function()
        local player = core:GetPlayer(src)
        if not player then return end
        if (player.metadata and player.metadata.presence) ~= 'invisible' then
            for _, other in ipairs(friendSources(player.identifier)) do
                TriggerClientEvent('ranked:setFriendOnline', other, player.userId)
            end
        end
        Ranked.NotifyReconnect(src, player.identifier)
    end)
end)

AddEventHandler('playerDropped', function()
    local src = source
    local player = core:GetPlayer(src)
    if pendingOf[src] then Ranked.CancelPending(pendingOf[src], src) end
    removeFromParty(src)
    invites[src], joinRequests[src] = nil, nil
    if player then
        for _, other in ipairs(friendSources(player.identifier)) do
            TriggerClientEvent('ranked:setFriendOffline', other, player.userId)
        end
    end
end)

---------------------------------------------------------------------------
-- Commands and exports
---------------------------------------------------------------------------

for _, name in ipairs({ 'queue', 'ranked', 'hopouts' }) do
    RegisterCommand(name, function(source)
        if source > 0 then
            local ok, err = Ranked.EnterLobby(source)
            if not ok and err then notify(source, 'error', err) end
        end
    end, false)
end

exports('EnterRankedLobby', Ranked.EnterLobby)
exports('StartLobby', Ranked.EnterLobby)
exports('LeaveParty', function(src) Ranked.LeaveLobby(src, false) end)
exports('GetPlayerParty', function(src)
    local party = parties[partyOf[src] or -1]
    if not party then return nil end
    return { id = 'party:' .. party.id, leader = party.leader, members = partyMembers(party), mode = party.mode }
end)
exports('SetLobbyWeapon', function(src, model)
    local party = parties[partyOf[src] or -1]
    if not party or not party.players[src] then return false end
    party.players[src].lobbyWeapon = model or false
    broadcast(party, 'ranked:setLobbyDisplayWeapon', src, model or false)
    return true
end)
exports('GetPresence', function(src)
    local player = core:GetPlayer(src)
    if not player then return nil end
    local isOnline, activity, presence = presenceOf(player.identifier)
    return { userId = player.userId, isOnline = isOnline, activity = activity, presence = player.metadata and player.metadata.presence or 'online', status = presence }
end)
exports('GetFriendsData', Ranked.FriendsData)
exports('GetFriendSources', function(src)
    local player = core:GetPlayer(src)
    return player and friendSources(player.identifier) or {}
end)
exports('AreFriends', function(a, b)
    local pa, pb = core:GetPlayer(a), core:GetPlayer(b)
    return pa and pb and Ranked.AreFriends(pa.identifier, pb.identifier) or false
end)
exports('GetLobbyMaps', function()
    local list, seen = {}, {}
    for _, pool in pairs(mapPools) do
        for _, map in ipairs(pool) do
            if not seen[map.mapName] then
                seen[map.mapName] = true
                local data = Ranked.GetMapData(map.mapName)
                local capacity = data and data.teamSpawns and data.teamSpawns[1] and data.teamSpawns[1].players and #data.teamSpawns[1].players or 5
                list[#list + 1] = { id = map.mapName, label = map.label, image = map.imagePath, capacity = capacity }
            end
        end
    end
    table.sort(list, function(a, b) return a.label < b.label end)
    return list
end)
