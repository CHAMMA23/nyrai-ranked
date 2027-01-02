-- NYRA-I Hopouts match engine (ranked queue, custom lobbies, dev test games).
-- Damage is authoritative here: the hopouts client sets weapon damage to ~0 and applies
-- whatever this file sends through `hopouts:applyDamage`.
local core = exports.core
local ranks = require '@core.modules.ranks'
local defaultMaps = require 'server.maps'

Ranked = Ranked or {}
local Ranked = Ranked

local hopoutsShared, hopoutsServer = {}, {}
pcall(function() hopoutsShared = require '@hopouts.config.shared' end)
pcall(function() hopoutsServer = require '@hopouts.config.server' end)

local cfg = {
    roundsToWin = hopoutsServer.roundsToWin or 5,
    rankedWinCoins = hopoutsServer.rankedWinCoins or 100,
    switchAfterRound = hopoutsServer.switchAfterRound or 5,
    reconnectGraceMsec = hopoutsServer.reconnectGraceMsec or 90000,
    abandonCooldownSeconds = hopoutsServer.abandonCooldownSeconds or 600,
    abandonExtraEloLoss = hopoutsServer.abandonExtraEloLoss or 25,
    surrenderVoteMsec = hopoutsServer.surrenderVoteMsec or 30000,
    surrenderCooldownMsec = hopoutsServer.surrenderCooldownMsec or 120000,
    maxMatches = hopoutsServer.maxMatches or 100,
    vehicleModels = hopoutsServer.vehicleModels or { 'issi7', 'kuruma', 'issi7' },
    pistolName = hopoutsShared.pistolName or 'WEAPON_NVMCOMBATPISTOL',
    rifleName = hopoutsShared.rifleName or 'WEAPON_NVMCARBINERIFLE',
    meleeName = hopoutsShared.meleeName or 'WEAPON_NVMSTONEHATCHET',
    smokeName = hopoutsShared.smokeGrenadeName or 'WEAPON_SMOKEGRENADENVM',
    smokeCount = hopoutsShared.smokeGrenadeCount or 1,
    pistolOnlyRounds = hopoutsShared.pistolOnlyRounds or { 1, 6 },
    teammateColors = hopoutsShared.teammateColors or { 'Green', 'Blue', 'Purple', 'Orange', 'Pink' },
    countdownMsec = 3800,
    roundLiveMsec = 180000,
    scoreboardMsec = 8000,
    endScreenMsec = 12000,
}
Ranked.Config = cfg

local TEAMS = { 'Red', 'Blue' }
local SPAWN_COORDS = vector4(-6200.5, -5206.3, 936.25, 0.0)

local matches = {}          -- [matchId] = match
local matchOfSource = {}    -- [src] = matchId
local abandoned = {}        -- [identifier] = { matchId, expiresAt, oldSource }
local lastHit = {}          -- [victimSrc] = { src, at, headshot }
local lastShot = {}         -- [attackerSrc] = gameTimer
local nextMatchId = 1

Ranked.Matches = matches

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

function Ranked.GetMapData(name)
    return (hopoutsShared.maps and hopoutsShared.maps[name]) or defaultMaps[name]
end

local function online(src)
    return src and src > 0 and GetPlayerPing(src) > 0
end

local function netTime(src)
    return core:GetPlayerNetworkTime(src)
end

local function each(match, fn)
    for _, p in ipairs(match.players) do
        if not p.disconnected and online(p.source) then fn(p) end
    end
end

local function playerBySource(match, src)
    for _, p in ipairs(match.players) do
        if p.source == src then return p end
    end
end

local function teamMembers(match, team)
    local list = {}
    for _, p in ipairs(match.players) do
        if p.team == team then list[#list + 1] = p end
    end
    return list
end

local function opponentOf(team)
    return team == 'Red' and 'Blue' or 'Red'
end

local function isPistolRound(round)
    for _, r in ipairs(cfg.pistolOnlyRounds) do
        if r == round then return true end
    end
    return false
end

local function resetPlayerState(src, inMatch)
    local state = Player(src).state
    state:set('adminFrozen', false, true)
    state:set('isDead', false, true)
    state:set('pvpAllowed', inMatch, true)
    state:set('inSafezone', not inMatch, true)
    state:set('activityOwner', inMatch and 'hopouts' or nil, true)
end

local function voicePeers(match)
    local all = {}
    for _, p in ipairs(match.players) do all[#all + 1] = p.source end
    for _, p in ipairs(match.players) do
        if online(p.source) then
            local peers = {}
            for _, other in ipairs(match.players) do
                if other.team == p.team and other.source ~= p.source then peers[#peers + 1] = other.source end
            end
            TriggerClientEvent('hopouts:voicePeers', p.source, { matchId = match.id, all = all, peers = peers })
            Player(p.source).state:set('radioChannel', match.id * 10 + (p.team == 'Red' and 1 or 2), true)
        end
    end
end

local function buildInitData(match)
    local players = {}
    for _, p in ipairs(match.players) do
        players[#players + 1] = {
            source = p.source,
            userId = p.userId,
            name = p.name,
            teamName = p.team,
            colorName = p.colorName,
            avatar = p.avatar,
            callingCard = p.callingCard,
            rank = p.eloBefore,
            disconnected = p.disconnected == true,
        }
    end
    return {
        mapName = match.mapName,
        map = match.mapData,
        teams = TEAMS,
        players = players,
        isLobby = match.isLobby,
        war = nil,
        facechecks = not match.mapData.isHopouts,
    }
end

-- The player's equipped locker skin for a base weapon (shop decides ownership), else the base.
local function skinFor(src, name)
    if GetResourceState('shop') ~= 'started' then return name end
    local ok, resolved = pcall(function() return exports.shop:ResolveWeaponSkin(src, name) end)
    return ok and type(resolved) == 'string' and resolved or name
end

local function weaponsFor(src)
    return skinFor(src, cfg.pistolName), skinFor(src, cfg.rifleName), skinFor(src, cfg.meleeName)
end

local function sendInit(match, p)
    local spawns = match.mapData.teamSpawns
    local side = match.sides[p.team]
    local spawn = spawns and spawns[side] and spawns[side].players[1] or SPAWN_COORDS
    TriggerClientEvent('core:client:syncNetworkTime', p.source, GetGameTimer())
    local pistol, rifle, melee = weaponsFor(p.source)
    TriggerClientEvent('hopouts:initGame', p.source, buildInitData(match), spawn, pistol, rifle, match.id, melee)
end

---------------------------------------------------------------------------
-- Match creation
---------------------------------------------------------------------------

--- teams = { Red = { { source, player, elo }... }, Blue = {...} }
--- options = { mode, statMode, formation, mapName, isLobby, lobbyId, ranked }
function Ranked.StartMatch(teams, options)
    local count = 0
    for _ in pairs(matches) do count = count + 1 end
    if count >= cfg.maxMatches then return nil, 'All match servers are busy. Try again shortly.' end

    local mapData = Ranked.GetMapData(options.mapName)
    if not mapData or not mapData.teamSpawns then return nil, 'That map is not available.' end

    local matchId = nextMatchId
    nextMatchId = nextMatchId + 1

    local match = {
        id = matchId,
        bucket = 2000 + matchId,
        mode = options.mode or 'hopouts',
        statMode = options.statMode or 'hopouts',
        formation = options.formation or 'solo',
        mapName = options.mapName,
        mapData = mapData,
        isLobby = options.isLobby == true,
        lobbyId = options.lobbyId,
        ranked = options.ranked ~= false and not options.isLobby,
        players = {},
        score = { Red = 0, Blue = 0 },
        sides = { Red = 1, Blue = 2 },
        currentRound = 1,
        roundActive = false,
        vehicles = {},
        startedAt = os.time(),
        surrender = {},
        double = {},
    }

    for _, team in ipairs(TEAMS) do
        for index, entry in ipairs(teams[team] or {}) do
            local player = entry.player or core:GetPlayer(entry.source)
            if player then
                local meta = player.metadata or {}
                match.players[#match.players + 1] = {
                    source = entry.source,
                    identifier = player.identifier,
                    userId = player.userId,
                    name = player.username,
                    avatar = core:GetAvatar(player),
                    callingCard = meta.calling_card or meta.callingCard or '',
                    team = team,
                    colorName = cfg.teammateColors[((index - 1) % #cfg.teammateColors) + 1],
                    eloBefore = entry.elo or core:GetElo(player.identifier, match.statMode),
                    kills = 0, deaths = 0, damage = 0, headshots = 0, assists = 0,
                    round = { kills = 0, damage = 0 },
                    alive = false,
                }
            end
        end
    end
    if #match.players == 0 then return nil, 'No players available.' end

    matches[matchId] = match
    for _, p in ipairs(match.players) do
        matchOfSource[p.source] = matchId
        core:SetPlayerRoutingBucket(p.source, match.bucket)
        resetPlayerState(p.source, true)
        sendInit(match, p)
    end
    voicePeers(match)

    SetTimeout(1200, function() Ranked.StartRound(match) end)
    core:Log('SUCCESS', ('Hopouts match #%s (%s, %s) started on "%s" with %s players'):format(matchId, match.mode, match.formation, match.mapName, #match.players))
    return matchId
end

---------------------------------------------------------------------------
-- Rounds
---------------------------------------------------------------------------

local function clearVehicles(match)
    for _, veh in ipairs(match.vehicles) do
        if DoesEntityExist(veh) then DeleteEntity(veh) end
    end
    match.vehicles = {}
end

local function startCountdown(match)
    if not matches[match.id] or not match.roundActive or match.countdownStarted then return end
    match.countdownStarted = true
    each(match, function(p)
        TriggerClientEvent('hopouts:countdown', p.source, match.id, match.currentRound, netTime(p.source) + cfg.countdownMsec)
    end)
    SetTimeout(cfg.countdownMsec, function()
        if not matches[match.id] or not match.roundActive then return end
        match.roundLiveTime = GetGameTimer()
        match.roundDeadline = match.roundLiveTime + cfg.roundLiveMsec
        each(match, function(p)
            TriggerClientEvent('hopouts:startRound', p.source, netTime(p.source) + cfg.roundLiveMsec, match.zones)
        end)
    end)
end

function Ranked.StartRound(match)
    if not matches[match.id] then return end
    match.roundActive = true
    match.countdownStarted = false
    match.roundLiveTime = nil
    match.roundReady = {}
    clearVehicles(match)

    if match.currentRound == cfg.switchAfterRound + 1 and not match.sidesSwitched then
        match.sidesSwitched = true
        match.sides.Red, match.sides.Blue = match.sides.Blue, match.sides.Red
        each(match, function(p)
            TriggerClientEvent('uis:notify', p.source, { type = 'inform', text = 'Switching sides!' })
        end)
    end

    local mapData = match.mapData
    local spawns = mapData.teamSpawns
    local teamVehicles = { Red = {}, Blue = {} }
    if mapData.isHopouts then
        for _, team in ipairs(TEAMS) do
            local side = spawns[match.sides[team]]
            for index, pos in ipairs(side and side.vehicles or {}) do
                local model = cfg.vehicleModels[((index - 1) % #cfg.vehicleModels) + 1]
                local veh = CreateVehicleServerSetter(joaat(model), 'automobile', pos.x, pos.y, pos.z, pos.w)
                if veh and DoesEntityExist(veh) then
                    SetEntityRoutingBucket(veh, match.bucket)
                    match.vehicles[#match.vehicles + 1] = veh
                    teamVehicles[team][#teamVehicles[team] + 1] = NetworkGetNetworkIdFromEntity(veh)
                end
            end
        end
    end

    local center = mapData.centerPosition or vector3(0.0, 0.0, 0.0)
    local radius = mapData.initialRadius or 300.0
    local now = GetGameTimer() + cfg.countdownMsec
    match.zones = {
        { position = center, radius = radius * 0.70, duration = 60000, endTime = now + 60000, fixed = false },
        { position = center, radius = radius * 0.40, duration = 60000, endTime = now + 120000, fixed = false },
        { position = center, radius = 15.0, duration = 45000, endTime = now + 165000, fixed = false },
        { position = center, radius = 15.0, duration = 15000, endTime = now + 180000, fixed = true },
    }

    local pistolRound = isPistolRound(match.currentRound)
    local slot = { Red = 0, Blue = 0 }
    for _, p in ipairs(match.players) do
        p.round = { kills = 0, damage = 0 }
        p.alive = false
        if not p.disconnected and online(p.source) then
            p.alive = true
            slot[p.team] = slot[p.team] + 1
            local side = spawns[match.sides[p.team]]
            local list = side and side.players or { SPAWN_COORDS }
            local coords = list[((slot[p.team] - 1) % #list) + 1]
            resetPlayerState(p.source, true)
            -- The client revives, heals (no armour) and teleports itself in hopouts:initRound.
            -- A second teleport from 'core:client:recover' raced it and could leave the ped
            -- frozen (running on the spot) or dead at the old spawn.
            local pistol, rifle, melee = weaponsFor(p.source)
            local loadout = { [melee] = 1, [pistol] = 250 }
            if not pistolRound then loadout[rifle] = 250 end
            if mapData.isHopouts then loadout[cfg.smokeName] = cfg.smokeCount end
            core:RemoveAllWeapons(p.source)
            for name, ammo in pairs(loadout) do core:GiveWeapon(p.source, name, ammo) end
            TriggerClientEvent('hopouts:updatePlayerSpawnLocation', p.source, coords)
            TriggerClientEvent('hopouts:initRound', p.source, 0, match.currentRound, teamVehicles, false, mapData, coords, loadout)
            TriggerClientEvent('uis:equipGrantedWeapon', p.source, pistolRound and pistol or rifle)
        end
    end

    SetTimeout(2500, function()
        if matches[match.id] and match.roundActive and not match.countdownStarted then startCountdown(match) end
    end)
end

function Ranked.OnRoundReady(src, matchId, round)
    local match = matches[matchOfSource[src] or -1]
    if not match or (matchId and match.id ~= matchId) or not match.roundActive then return end
    match.roundReady[src] = true
    for _, p in ipairs(match.players) do
        if p.alive and online(p.source) and not match.roundReady[p.source] then return end
    end
    startCountdown(match)
end

local function scoreboardEntry(p)
    return {
        source = p.source, userId = p.userId, name = p.name, avatar = p.avatar,
        kills = p.kills, deaths = p.deaths, damage = math.floor(p.damage),
        headshotPercent = p.kills > 0 and math.floor(p.headshots / p.kills * 100 + 0.5) or 0,
        ping = online(p.source) and GetPlayerPing(p.source) or 0,
    }
end

-- Keyed by source: the client looks players up by their server id.
local function scoreboardList(match, team)
    local list = {}
    for _, p in ipairs(teamMembers(match, team)) do
        list[p.source] = scoreboardEntry(p)
    end
    return list
end

-- Hold-TAB scoreboard during a live round.
lib.callback.register('hopouts:server:getScoreboardData', function(source)
    local match = matches[matchOfSource[source] or -1]
    if not match then return nil end
    local players = {}
    for _, p in ipairs(match.players) do
        players[p.source] = scoreboardEntry(p)
    end
    return { players = players, scores = { Red = match.score.Red, Blue = match.score.Blue } }
end)

function Ranked.EndRound(match, winner)
    if not match.roundActive then return end
    match.roundActive = false
    match.roundDeadline = nil
    match.score[winner] = match.score[winner] + 1

    local mvp
    for _, p in ipairs(match.players) do
        if not mvp or p.round.kills > mvp.round.kills or (p.round.kills == mvp.round.kills and p.round.damage > mvp.round.damage) then
            mvp = p
        end
    end

    local data = {
        duration = cfg.scoreboardMsec,
        winnerTeamName = winner,
        mvpPlayer = mvp and { name = mvp.name, kills = mvp.round.kills, damage = math.floor(mvp.round.damage), avatar = mvp.avatar, banner = mvp.callingCard } or nil,
        initData = {
            teams = {
                Red = { score = match.score.Red, players = scoreboardList(match, 'Red') },
                Blue = { score = match.score.Blue, players = scoreboardList(match, 'Blue') },
            },
        },
    }
    each(match, function(p)
        TriggerClientEvent('hopouts:increaseRoundsWon', p.source, winner)
        TriggerClientEvent('hopouts:setScoreboardState', p.source, netTime(p.source) + cfg.scoreboardMsec, data)
    end)

    SetTimeout(cfg.scoreboardMsec, function()
        if not matches[match.id] then return end
        if match.score[winner] >= cfg.roundsToWin then
            Ranked.EndMatch(match, winner)
        else
            each(match, function(p) TriggerClientEvent('hopouts:cleanupRound', p.source) end)
            match.currentRound = match.currentRound + 1
            SetTimeout(1000, function() Ranked.StartRound(match) end)
        end
    end)
end

local function aliveCount(match, team)
    local n = 0
    for _, p in ipairs(match.players) do
        if p.team == team and p.alive then n = n + 1 end
    end
    return n
end

local function teamSize(match, team)
    local n = 0
    for _, p in ipairs(match.players) do
        if p.team == team then n = n + 1 end
    end
    return n
end

local function checkEliminations(match)
    if not match.roundActive then return end
    local red, blue = aliveCount(match, 'Red'), aliveCount(match, 'Blue')
    if teamSize(match, 'Red') > 0 and teamSize(match, 'Blue') > 0 then
        if red == 0 and blue == 0 then
            Ranked.EndRound(match, match.lastKillTeam or 'Red')
        elseif red == 0 then
            Ranked.EndRound(match, 'Blue')
        elseif blue == 0 then
            Ranked.EndRound(match, 'Red')
        end
    else
        local team = teamSize(match, 'Red') > 0 and 'Red' or 'Blue'
        if aliveCount(match, team) == 0 then Ranked.EndRound(match, team) end
    end
end

local function onDeath(victimSrc, killerSrc)
    local match = matches[matchOfSource[victimSrc] or -1]
    if not match or not match.roundActive then return end
    local victim = playerBySource(match, victimSrc)
    if not victim or not victim.alive then return end

    local hit = lastHit[victimSrc]
    local headshot = false
    if hit and GetGameTimer() - hit.at < 10000 and playerBySource(match, hit.src) then
        killerSrc, headshot = hit.src, hit.headshot
    end
    lastHit[victimSrc] = nil

    victim.alive = false
    victim.deaths = victim.deaths + 1
    Player(victimSrc).state:set('isDead', true, true)

    local killer = killerSrc and killerSrc ~= victimSrc and playerBySource(match, killerSrc) or nil
    if killer and killer.team ~= victim.team then
        killer.kills = killer.kills + 1
        killer.round.kills = killer.round.kills + 1
        if headshot then killer.headshots = killer.headshots + 1 end
        match.lastKillTeam = killer.team
        each(match, function(p) TriggerClientEvent('hopouts:setPlayerKilled', p.source, victimSrc, killerSrc, 'rifle', headshot) end)
        TriggerEvent('ranked:playerKilled', match.id, killerSrc, victimSrc, headshot)
    else
        each(match, function(p) TriggerClientEvent('hopouts:setPlayerSuicide', p.source, victimSrc) end)
    end
    checkEliminations(match)
end

AddEventHandler('core:server:playerKilled', function(victimSrc, killerSrc)
    onDeath(victimSrc, killerSrc)
end)

-- Round timeout and isDead fallback.
CreateThread(function()
    while true do
        Wait(1000)
        local now = GetGameTimer()
        for _, match in pairs(matches) do
            if match.roundActive and match.roundLiveTime and now > match.roundLiveTime + 4000 then
                for _, p in ipairs(match.players) do
                    if p.alive and Player(p.source).state.isDead then onDeath(p.source, nil) end
                end
            end
            if match.roundActive and match.roundDeadline and now > match.roundDeadline + 1500 then
                local red, blue = aliveCount(match, 'Red'), aliveCount(match, 'Blue')
                local winner
                if red ~= blue then
                    winner = red > blue and 'Red' or 'Blue'
                else
                    local dmg = { Red = 0, Blue = 0 }
                    for _, p in ipairs(match.players) do dmg[p.team] = dmg[p.team] + p.round.damage end
                    winner = dmg.Red >= dmg.Blue and 'Red' or 'Blue'
                end
                Ranked.EndRound(match, winner)
            end
        end
    end
end)

---------------------------------------------------------------------------
-- Server-authoritative weapon damage
---------------------------------------------------------------------------

local defaultCombat = {
    pistol = { damage = 27, headMultiplier = 20, shotSeconds = 0.37, range = 180 },
    rifle = { damage = 27.5, headMultiplier = 1, shotSeconds = 0.135, range = 200 },
}

local typeDamage = {
    pistol = { body = 35, head = 50 },
    rifle = { body = 30, head = 45 },
}

AddEventHandler('weaponDamageEvent', function(sender, data)
    sender = tonumber(sender) -- FiveM passes the sender's net id as a string
    if not sender then return end
    local match = matches[matchOfSource[sender] or -1]
    if not match then return end
    local weapon = core:GetWeaponByHash(data.weaponType)
    if not weapon or (weapon.type ~= 'pistol' and weapon.type ~= 'rifle') then return end
    CancelEvent()

    if not match.roundActive or not match.roundLiveTime then return end
    local netId = data.hitGlobalId or (data.hitGlobalIds and data.hitGlobalIds[1])
    local entity = netId and NetworkGetEntityFromNetworkId(netId) or 0
    if entity == 0 or not DoesEntityExist(entity) or GetEntityType(entity) ~= 1 then return end
    local victimSrc = NetworkGetEntityOwner(entity)
    if not victimSrc or GetPlayerPed(victimSrc) ~= entity then return end

    local attacker, victim = playerBySource(match, sender), playerBySource(match, victimSrc)
    if not attacker or not victim or not attacker.alive or not victim.alive or attacker.team == victim.team then return end

    local combat = weapon.combat or defaultCombat[weapon.type]
    local now = GetGameTimer()
    if lastShot[sender] and now - lastShot[sender] < (combat.shotSeconds * 1000) * 0.6 then return end
    lastShot[sender] = now

    local distance = #(GetEntityCoords(GetPlayerPed(sender)) - GetEntityCoords(entity))
    if distance > (combat.range or 200) * 1.25 then return end

    local headshot = data.hitComponent == 20
    -- Damage is set per weapon type (body 25-45, head 45-50); weapon.combat only supplies fire rate and range.
    local tune = typeDamage[weapon.type]
    local damage = headshot and tune.head or tune.body
    attacker.damage = attacker.damage + damage
    attacker.round.damage = attacker.round.damage + damage
    lastHit[victimSrc] = { src = sender, at = now, headshot = headshot }
    TriggerClientEvent('hopouts:applyDamage', victimSrc, tostring(sender), damage, headshot)
    TriggerClientEvent('hopouts:confirmHit', sender, victimSrc, damage, headshot)
end)

-- Clients still report the damage they received; the server already counted it.
RegisterNetEvent('hopouts:server:syncDamages', function() end)

---------------------------------------------------------------------------
-- Match end, Elo, rewards, rematch
---------------------------------------------------------------------------

local function avgElo(match, team)
    local total, n = 0, 0
    for _, p in ipairs(match.players) do
        if p.team == team then total, n = total + p.eloBefore, n + 1 end
    end
    return n > 0 and total / n or 0
end

local function releasePlayer(match, p, rematch)
    matchOfSource[p.source] = nil
    lastHit[p.source] = nil
    lastShot[p.source] = nil
    if not online(p.source) then return end
    Player(p.source).state:set('radioChannel', 0, true)
    TriggerClientEvent('hopouts:stopGame', p.source, rematch == true)
    if rematch then return end
    core:RemoveAllWeapons(p.source)
    core:SetPlayerRoutingBucket(p.source, 0)
    resetPlayerState(p.source, false)
    TriggerClientEvent('ranked:setInBackground', p.source, false)
    TriggerClientEvent('ranked:destroyParty', p.source, false, false)
    -- Custom lobby matches hand players back to their lobby (ui resource) instead of spawn.
    if type(match.lobbyId) == 'string' and match.lobbyId:find('^lobby:') then return end
    TriggerClientEvent('uis:leftLobby', p.source)
    -- hopouts:stopGame already revives and teleports the player to spawn; a second
    -- teleport here raced it and could leave the player frozen.
end

function Ranked.EndMatch(match, winner, reason)
    if match.ended then return end
    match.ended = true
    match.roundActive = false
    clearVehicles(match)

    local loser = opponentOf(winner)
    local recordPlayers = {}
    for _, p in ipairs(match.players) do
        local won = p.team == winner
        local eloAfter, change = p.eloBefore, 0
        if match.ranked then
            eloAfter, change = core:CalculateElo(p.eloBefore, avgElo(match, won and loser or winner), won, 32)
            if p.abandoned then
                eloAfter = math.max(0, eloAfter - cfg.abandonExtraEloLoss)
                change = eloAfter - p.eloBefore
            end
        end
        p.eloAfter, p.eloChange = eloAfter, change
        recordPlayers[#recordPlayers + 1] = {
            identifier = p.identifier, username = p.name, team = p.team == 'Red' and 'red' or 'blue',
            kills = p.kills, deaths = p.deaths, damage = math.floor(p.damage), headshots = p.headshots, assists = p.assists,
            eloBefore = p.eloBefore, eloAfter = match.ranked and eloAfter or nil, won = won,
        }
        if won and (match.ranked or match.winCoins) and not p.disconnected and online(p.source) then
            core:AddCoins(p.source, match.winCoins or cfg.rankedWinCoins, match.winCoins and 'War victory' or 'Ranked victory')
        end
    end

    if match.ranked or match.isLobby then
        core:RecordMatch({
            runtimeId = match.id,
            mode = match.statMode,
            map = match.mapName,
            mapImage = match.mapData.image,
            formation = match.formation,
            winnerTeam = winner == 'Red' and 'red' or 'blue',
            scoreRed = match.score.Red,
            scoreBlue = match.score.Blue,
            duration = os.time() - match.startedAt,
            players = recordPlayers,
        })
    end

    each(match, function(p)
        local before, after = ranks.progress(p.eloBefore), ranks.progress(p.eloAfter, p.eloChange)
        TriggerClientEvent('hopouts:setMatchEndedData', p.source, {
            won = p.team == winner,
            draw = false,
            eloChange = p.eloChange,
            currentRank = after.currentRank,
            nextRank = after.nextRank,
            currentEloForNextRank = after.currentEloForNextRank,
            totalEloRequiredForNextRank = after.totalEloRequiredForNextRank,
            ratingBefore = p.eloBefore,
            ratingAfter = p.eloAfter,
            rankBefore = before.currentRank,
            rankAfter = after.currentRank,
            reason = reason,
            war = false,
        })
        TriggerClientEvent('hopouts:switchToEndState', p.source, netTime(p.source) + cfg.endScreenMsec)
    end)

    SetTimeout(cfg.endScreenMsec, function()
        local rematch = Ranked.RematchAccepted(match)
        matches[match.id] = nil
        for _, p in ipairs(match.players) do releasePlayer(match, p, rematch) end
        for identifier, entry in pairs(abandoned) do
            if entry.matchId == match.id then abandoned[identifier] = nil end
        end
        TriggerEvent('ranked:matchEnded', match.id, winner, match.lobbyId, match.players)
        if rematch then
            local teams = { Red = {}, Blue = {} }
            for _, p in ipairs(match.players) do
                if online(p.source) then
                    teams[p.team][#teams[p.team] + 1] = { source = p.source, elo = p.eloAfter }
                end
            end
            SetTimeout(1500, function()
                Ranked.StartMatch(teams, { mode = match.mode, statMode = match.statMode, formation = match.formation, mapName = match.mapName, isLobby = match.isLobby, lobbyId = match.lobbyId, ranked = match.ranked })
            end)
        end
        core:Log('SUCCESS', ('Hopouts match #%s finished (%s wins %s-%s)'):format(match.id, winner, match.score[winner], match.score[loser]))
    end)
end

--- A rematch ("double") runs when every connected player voted yes.
function Ranked.RematchAccepted(match)
    local total, yes = 0, 0
    for _, p in ipairs(match.players) do
        if not p.disconnected and online(p.source) then
            total = total + 1
            if match.double[p.source] then yes = yes + 1 end
        end
    end
    return total >= 2 and yes == total
end

lib.callback.register('hopouts:server:requestDouble', function(source, vote)
    local match = matches[matchOfSource[source] or -1]
    if not match or not match.ended then return false end
    local p = playerBySource(match, source)
    if not p then return false end
    match.double[source] = vote == true or vote == 'yes' or nil
    local count = 0
    for _, other in ipairs(teamMembers(match, p.team)) do
        if match.double[other.source] then count = count + 1 end
    end
    each(match, function(other) TriggerClientEvent('hopouts:doubleCount', other.source, p.team, count) end)
    return true
end)

---------------------------------------------------------------------------
-- Surrender votes
---------------------------------------------------------------------------

local function broadcastSurrender(match, team)
    local vote = match.surrender[team]
    for _, p in ipairs(teamMembers(match, team)) do
        if not p.disconnected and online(p.source) then
            if vote and vote.active then
                TriggerClientEvent('hopouts:surrenderVote', p.source, {
                    required = vote.required,
                    numYesVotes = vote.yes,
                    numNoVotes = vote.no,
                    votedYes = vote.votes[p.source] == true,
                    votedNo = vote.votes[p.source] == false,
                    deadline = netTime(p.source) + math.max(0, vote.deadline - GetGameTimer()),
                })
            else
                TriggerClientEvent('hopouts:surrenderVote', p.source, nil)
            end
        end
    end
end

local function closeSurrender(match, team)
    local vote = match.surrender[team]
    if not vote or not vote.active then return end
    vote.active = false
    vote.cooldownUntil = GetGameTimer() + cfg.surrenderCooldownMsec
    broadcastSurrender(match, team)
end

lib.callback.register('hopouts:server:castSurrender', function(source, value)
    local match = matches[matchOfSource[source] or -1]
    if not match or match.ended then return false end
    local p = playerBySource(match, source)
    if not p then return false end
    local team = p.team
    local vote = match.surrender[team]
    local now = GetGameTimer()

    if not vote or not vote.active then
        if vote and vote.cooldownUntil and now < vote.cooldownUntil then return false end
        local connected = 0
        for _, member in ipairs(teamMembers(match, team)) do
            if not member.disconnected then connected = connected + 1 end
        end
        vote = { active = true, votes = {}, yes = 0, no = 0, required = math.max(1, math.ceil(connected * 0.75)), deadline = now + cfg.surrenderVoteMsec }
        match.surrender[team] = vote
        SetTimeout(cfg.surrenderVoteMsec, function()
            if match.surrender[team] == vote then closeSurrender(match, team) end
        end)
    end
    if vote.votes[source] ~= nil then return false end

    local yes = value == true
    vote.votes[source] = yes
    if yes then vote.yes = vote.yes + 1 else vote.no = vote.no + 1 end
    if vote.yes >= vote.required then
        closeSurrender(match, team)
        match.roundActive = false
        Ranked.EndMatch(match, opponentOf(team), 'surrender')
        return true
    end
    broadcastSurrender(match, team)
    return true
end)

---------------------------------------------------------------------------
-- Vote kick (teammates only; the kicked player gets no abandon penalty)
---------------------------------------------------------------------------

local KICK_VOTE_MSEC = 60000

lib.callback.register('hopouts:server:voteToKick', function(source, targetUserId)
    local match = matches[matchOfSource[source] or -1]
    if not match or match.ended then return false, 'You are not in a match' end
    local voter = playerBySource(match, source)
    targetUserId = tonumber(targetUserId)
    if not voter or not targetUserId then return false, 'Player not found' end
    local target
    for _, p in ipairs(match.players) do
        if p.userId == targetUserId then target = p end
    end
    if not target or target.disconnected then return false, 'Player not found' end
    if target.source == source then return false, 'You cannot vote to kick yourself' end
    if target.team ~= voter.team then return false, 'You can only vote to kick teammates' end

    local others = 0
    for _, member in ipairs(teamMembers(match, voter.team)) do
        if not member.disconnected and member.source ~= target.source then others = others + 1 end
    end
    if others < 2 then return false, 'Vote kicks need at least two other teammates' end

    match.kickVotes = match.kickVotes or {}
    local now = GetGameTimer()
    local vote = match.kickVotes[target.source]
    if not vote or now > vote.expires then
        vote = { voters = {}, count = 0, expires = now + KICK_VOTE_MSEC }
        match.kickVotes[target.source] = vote
    end
    if vote.voters[source] then return false, 'You already voted' end
    vote.voters[source] = true
    vote.count = vote.count + 1
    local required = math.ceil(others * 0.75)

    if vote.count < required then
        for _, member in ipairs(teamMembers(match, voter.team)) do
            if not member.disconnected and member.source ~= target.source and online(member.source) then
                TriggerClientEvent('uis:notify', member.source, { type = 'inform', text = ('Vote to kick %s: %d/%d'):format(target.name or 'player', vote.count, required) })
            end
        end
        return true, ('Vote registered (%d/%d)'):format(vote.count, required)
    end

    match.kickVotes[target.source] = nil
    target.abandoned = true -- kicked by the team: no abandon penalty
    core:Log('WARN', ('%s was vote-kicked from match #%s'):format(target.name or target.userId, match.id), target.source)
    if online(target.source) then
        TriggerClientEvent('uis:notify', target.source, { type = 'error', text = 'You were vote-kicked by your team.' })
        core:LeaveActivity(target.source)
    end
    return true, ('%s was kicked'):format(target.name or 'Player')
end)

---------------------------------------------------------------------------
-- Disconnect / reconnect
---------------------------------------------------------------------------

local function applyAbandonPenalty(identifier, statMode)
    local untilTs = os.time() + cfg.abandonCooldownSeconds
    MySQL.update("UPDATE users SET metadata = JSON_SET(COALESCE(NULLIF(metadata, ''), '{}'), '$.rankedTimeoutUntil', ?) WHERE identifier = ?", { untilTs, identifier })
    MySQL.update('UPDATE mode_stats SET elo = GREATEST(0, elo - ?) WHERE identifier = ? AND mode = ?', { cfg.abandonExtraEloLoss, identifier, statMode })
    local player = core:GetPlayerByIdentifier(identifier)
    if player then core:SetMetadata(player.source, 'rankedTimeoutUntil', untilTs) end
end

local function onDropped(src)
    local match = matches[matchOfSource[src] or -1]
    matchOfSource[src] = nil
    lastHit[src], lastShot[src] = nil, nil
    if not match then return end
    local p = playerBySource(match, src)
    if not p then return end
    p.disconnected = true
    each(match, function(other) TriggerClientEvent('hopouts:connectionState', other.source, src, false) end)
    if match.ended then return end
    if p.alive then
        p.alive = false
        checkEliminations(match)
    end

    local connected = 0
    for _, member in ipairs(teamMembers(match, p.team)) do
        if not member.disconnected then connected = connected + 1 end
    end
    if connected == 0 and teamSize(match, opponentOf(p.team)) > 0 then
        p.abandoned = match.ranked
        Ranked.EndMatch(match, opponentOf(p.team), 'forfeit')
        return
    end
    abandoned[p.identifier] = { matchId = match.id, expiresAt = GetGameTimer() + cfg.reconnectGraceMsec, oldSource = src }
end

AddEventHandler('playerDropped', function()
    onDropped(source)
end)

CreateThread(function()
    while true do
        Wait(5000)
        local now = GetGameTimer()
        for identifier, entry in pairs(abandoned) do
            if now > entry.expiresAt then
                abandoned[identifier] = nil
                local match = matches[entry.matchId]
                if match then
                    for _, p in ipairs(match.players) do
                        if p.identifier == identifier then p.abandoned = match.ranked end
                    end
                    if match.ranked then applyAbandonPenalty(identifier, match.statMode) end
                end
            end
        end
    end
end)

function Ranked.NotifyReconnect(src, identifier)
    local entry = abandoned[identifier]
    if entry and matches[entry.matchId] then
        TriggerClientEvent('ranked:notifyReconnect', src)
        return true
    end
    return false
end

function Ranked.Reconnect(src, accepted)
    local player = core:GetPlayer(src)
    if not player then return false end
    local entry = abandoned[player.identifier]
    local match = entry and matches[entry.matchId]
    if not match then return false end
    abandoned[player.identifier] = nil
    if not accepted then
        for _, p in ipairs(match.players) do
            if p.identifier == player.identifier then p.abandoned = match.ranked end
        end
        if match.ranked then applyAbandonPenalty(player.identifier, match.statMode) end
        return true
    end

    local rejoined
    for _, p in ipairs(match.players) do
        if p.identifier == player.identifier then rejoined = p end
    end
    if not rejoined then return false end
    local old = rejoined.source
    rejoined.source, rejoined.disconnected, rejoined.alive = src, false, false
    matchOfSource[src] = match.id
    each(match, function(other)
        if other.source ~= src then
            TriggerClientEvent('hopouts:updatePlayerSource', other.source, old, src)
            TriggerClientEvent('hopouts:connectionState', other.source, src, true)
        end
    end)
    core:SetPlayerRoutingBucket(src, match.bucket)
    resetPlayerState(src, true)
    Player(src).state:set('isDead', true, true)
    sendInit(match, rejoined)
    local restore = { round = match.currentRound, scores = { Red = match.score.Red, Blue = match.score.Blue }, players = {} }
    for _, p in ipairs(match.players) do
        restore.players[tostring(p.source)] = { kills = p.kills, deaths = p.deaths, damage = math.floor(p.damage), alive = p.alive }
    end
    SetTimeout(1500, function()
        if online(src) then TriggerClientEvent('hopouts:restoreRoundState', src, restore) end
    end)
    voicePeers(match)
    return true
end

---------------------------------------------------------------------------
-- Relays (only inside the sender's match)
---------------------------------------------------------------------------

local function relay(src, event, sameTeamOnly, ...)
    local match = matches[matchOfSource[src] or -1]
    if not match then return end
    local sender = playerBySource(match, src)
    local args = { ... }
    each(match, function(p)
        if not sameTeamOnly or p.team == sender.team then
            TriggerClientEvent(event, p.source, table.unpack(args))
        end
    end)
end

local function throttled(src, key, ms)
    local now = GetGameTimer()
    local stamp = 'rl_' .. key
    local last = Ranked[stamp] and Ranked[stamp][src]
    Ranked[stamp] = Ranked[stamp] or {}
    if last and now - last < ms then return true end
    Ranked[stamp][src] = now
    return false
end

RegisterNetEvent('hopouts:server:ready', function() end)

RegisterNetEvent('hopouts:server:roundReady', function(matchId, round)
    Ranked.OnRoundReady(source, tonumber(matchId), round)
end)

RegisterNetEvent('hopouts:server:repairVehicle', function(netId)
    local src = source
    if type(netId) ~= 'number' or throttled(src, 'repair', 2000) then return end
    local veh = NetworkGetEntityFromNetworkId(netId)
    if veh == 0 or GetEntityRoutingBucket(veh) ~= GetPlayerRoutingBucket(src) then return end
    if #(GetEntityCoords(veh) - GetEntityCoords(GetPlayerPed(src))) > 10.0 then return end
    relay(src, 'hopouts:repairVehicle', false, netId)
end)

RegisterNetEvent('hopouts:server:pingLocation', function(coords, vehicle)
    local src = source
    if type(coords) ~= 'vector3' and type(coords) ~= 'table' then return end
    if throttled(src, 'ping', 500) then return end
    local match = matches[matchOfSource[src] or -1]
    local sender = match and playerBySource(match, src)
    if not sender then return end
    each(match, function(p)
        if p.team == sender.team and p.source ~= src then
            TriggerClientEvent('hopouts:pingLocation', p.source, src, coords, vehicle)
        end
    end)
end)

RegisterNetEvent('hopouts:server:createSmoke', function(coords)
    local src = source
    if type(coords) ~= 'vector3' and type(coords) ~= 'table' then return end
    if throttled(src, 'smoke', 3000) then return end
    local pos = vector3(tonumber(coords.x) or 0.0, tonumber(coords.y) or 0.0, tonumber(coords.z) or 0.0)
    if #(pos - GetEntityCoords(GetPlayerPed(src))) > 100.0 then return end
    -- Equipped smoke skin (shop key 'skin:<base>'); unknown or none means the default cloud.
    local player = core:GetPlayer(src)
    local skin = player and player.metadata and player.metadata['skin:' .. cfg.smokeName]
    relay(src, 'hopouts:createSmoke', false, pos, type(skin) == 'string' and skin or nil)
end)

RegisterNetEvent('hopouts:server:victoryEmote', function(emoteIndex)
    local src = source
    if type(emoteIndex) ~= 'number' or throttled(src, 'emote', 1500) then return end
    relay(src, 'hopouts:victoryEmote', false, src, emoteIndex)
end)

RegisterNetEvent('hopouts:server:setTalking', function(talking)
    local src = source
    if throttled(src, 'talk', 100) then return end
    local match = matches[matchOfSource[src] or -1]
    if not match then return end
    each(match, function(p)
        if p.source ~= src then TriggerClientEvent('hopouts:setTalking', p.source, src, talking == true) end
    end)
end)

---------------------------------------------------------------------------
-- Developer tools (nyra-i.dev)
---------------------------------------------------------------------------

local function isDev(src)
    return IsPlayerAceAllowed(src, 'nyra-i.dev') or IsPlayerAceAllowed(src, 'nyra-i.admin')
end

RegisterNetEvent('hopouts:server:startTestGame', function(kind, mapName)
    local src = source
    if not isDev(src) or matchOfSource[src] then return end
    local mapPool = Ranked.MapPool and Ranked.MapPool(kind == 'wingman' and 'ap' or 'hopouts') or {}
    local name = type(mapName) == 'string' and Ranked.GetMapData(mapName) and mapName or (mapPool[1] and mapPool[1].mapName) or 'Little Seoul'
    if Ranked.LeaveLobby then Ranked.LeaveLobby(src, true) end
    Ranked.StartMatch({ Red = { { source = src } }, Blue = {} }, { mode = kind == 'wingman' and 'ap' or 'hopouts', statMode = 'test', mapName = name, ranked = false })
end)

lib.callback.register('hopouts:server:getDebugZones', function(source)
    if not isDev(source) then return {} end
    local match = matches[matchOfSource[source] or -1]
    return match and match.zones or {}
end)

lib.callback.register('hopouts:server:uploadMap', function(source, name, mapConfig)
    if not isDev(source) or type(name) ~= 'string' or not name:match('^[%w _%-]+$') or #name > 48 then return false end
    if type(mapConfig) ~= 'table' or #json.encode(mapConfig) > 200000 then return false end
    local existing = LoadResourceFile(GetCurrentResourceName(), 'data/uploaded-maps.json')
    local maps = existing and json.decode(existing) or {}
    maps[name] = mapConfig
    local ok = SaveResourceFile(GetCurrentResourceName(), 'data/uploaded-maps.json', json.encode(maps, { indent = true }), -1)
    if ok then core:Log('INFO', ('Hopouts map "%s" uploaded'):format(name), source) end
    return ok == true
end)

---------------------------------------------------------------------------
-- Exports
---------------------------------------------------------------------------

function Ranked.GetMatchOf(src)
    return matches[matchOfSource[src] or -1]
end

exports('OnRoundReady', Ranked.OnRoundReady)
--- opts = { ranked = bool, statMode = string, winCoins = number }
exports('StartCustomMatch', function(teamA, teamB, mapName, lobbyId, opts)
    opts = type(opts) == 'table' and opts or {}
    local teams = { Red = {}, Blue = {} }
    for _, src in ipairs(teamA or {}) do teams.Red[#teams.Red + 1] = { source = src } end
    for _, src in ipairs(teamB or {}) do teams.Blue[#teams.Blue + 1] = { source = src } end
    for _, list in pairs(teams) do
        for _, entry in ipairs(list) do
            if matchOfSource[entry.source] then return nil, 'A player is already in a match.' end
        end
    end
    local id, err = Ranked.StartMatch(teams, {
        mode = 'hopouts', statMode = opts.statMode or 'hopouts_lobby', formation = 'custom', mapName = mapName,
        isLobby = opts.ranked ~= true, lobbyId = lobbyId, ranked = opts.ranked == true,
    })
    if id and opts.winCoins then matches[id].winCoins = opts.winCoins end
    return id, err
end)
exports('IsInMatch', function(src) return matchOfSource[src] ~= nil end)
--- Returns matchId, currentRound, mode label for a player in a live match.
exports('GetMatchOfPlayer', function(src)
    local id = matchOfSource[src]
    local match = id and matches[id]
    if not match then return nil end
    return match.id, match.currentRound, match.lobbyId and match.lobbyId:match('^war:') and 'wars' or (match.mode == 'ap' and 'facechecks' or 'hopouts')
end)
--- Voluntary leave (/leave): counts as an abandon immediately, without a reconnect window.
exports('LeaveMatch', function(src)
    local match = matches[matchOfSource[src] or -1]
    if not match then return false end
    local p = playerBySource(match, src)
    onDropped(src)
    if p then
        abandoned[p.identifier] = nil
        if match.ranked and not match.ended and not p.abandoned then
            p.abandoned = true
            applyAbandonPenalty(p.identifier, match.statMode)
        end
    end
    TriggerClientEvent('hopouts:stopGame', src, false)
    return true
end)
exports('GetPlayerMatchChat', function(src)
    local match = matches[matchOfSource[src] or -1]
    if not match then return nil end
    local p = playerBySource(match, src)
    local members, teamList = {}, {}
    for _, other in ipairs(match.players) do
        if not other.disconnected then
            members[#members + 1] = other.source
            if other.team == p.team then teamList[#teamList + 1] = other.source end
        end
    end
    return { matchId = 'hopouts:' .. match.id, team = p.team, teamMembers = teamList, members = members }
end)
exports('GetLiveMatches', function()
    local list = {}
    for id, match in pairs(matches) do
        list[#list + 1] = { id = id, mode = match.mode, map = match.mapName, players = #match.players, score = match.score, bucket = match.bucket, frozen = match.frozen == true }
    end
    return list
end)
exports('GetMatchPlayers', function(id)
    local match = matches[id]
    if not match then return {} end
    local list = {}
    for _, p in ipairs(match.players) do
        list[#list + 1] = { id = p.userId, source = p.source, username = p.name, avatar = p.avatar, team = p.team, kills = p.kills, deaths = p.deaths }
    end
    return list
end)
exports('SetMatchFrozen', function(id, frozen)
    local match = matches[id]
    if not match then return nil end
    match.frozen = frozen == true
    local delay = nil
    if frozen then
        match.frozenAt = GetGameTimer()
    elseif match.frozenAt then
        delay = GetGameTimer() - match.frozenAt
        if match.roundDeadline then match.roundDeadline = match.roundDeadline + delay end
        match.frozenAt = nil
    end
    each(match, function(p) TriggerClientEvent('hopouts:setMatchFrozen', p.source, match.frozen, delay) end)
    return match.frozen
end)
exports('RestartRound', function(id)
    local match = matches[id]
    if not match or match.ended then return false end
    match.roundActive = false
    match.roundDeadline = nil
    for _, p in ipairs(match.players) do
        p.kills, p.deaths, p.damage = p.kills - p.round.kills, p.deaths, p.damage - p.round.damage
    end
    each(match, function(p) TriggerClientEvent('hopouts:cleanupRound', p.source) end)
    SetTimeout(1000, function() Ranked.StartRound(match) end)
    return true
end)
exports('GetMatchCenter', function(id)
    local match = matches[id]
    return match and match.mapData.centerPosition or nil
end)
exports('GetMatchState', function(id)
    local match = matches[id]
    if not match then return nil end
    local remaining = match.roundDeadline and math.max(0, match.roundDeadline - GetGameTimer()) or 0
    return {
        phase = match.ended and 'ending' or (match.roundActive and 'active' or 'scoreboard'),
        stage = '', round = match.currentRound, remaining = remaining, frozen = match.frozen == true,
        scores = { Red = match.score.Red, Blue = match.score.Blue },
    }
end)
exports('GetMatchBucket', function(id)
    return matches[id] and matches[id].bucket or nil
end)
exports('EndMatchForStaff', function(id)
    local match = matches[id]
    if not match or match.ended then return false end
    Ranked.EndMatch(match, match.score.Red >= match.score.Blue and 'Red' or 'Blue', 'staff')
    return true
end)
