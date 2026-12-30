local config = require 'config.client' ---@type RankedClientConfig

local appearance = exports.appearance
local gamechat = exports.gamechat
local ui = exports.ui

local podiumCamera = 0
local lastCameraTarget = nil
local cameraMoveGeneration = 0
local discoveryOpen = false
local lobbyReturnPosition = nil

---@type RankedServerParty?
local currentParty = nil

local isInBackground = false
Podium.previewPlayers = {}
local hoveredSlot = 0
local function prepareLobbyPed(ped)
    -- Local clones still need script ownership or GTA can release them as ambient peds.
    SetEntityAsMissionEntity(ped, true, true)
    SetEntityVisible(ped, true, false)
    ResetEntityAlpha(ped)
    SetEntityInvincible(ped, true)
    SetEntityCollision(ped, false, false)
    SetPedCanRagdoll(ped, false)
    FreezeEntityPosition(ped, true)
    SetBlockingOfNonTemporaryEvents(ped, true)
end

local function seatOnPlatform(party, player)
    local ped = player.clientPed
    local position = Podium.positions[party.formation][player.podiumIndex]
    SetEntityCoordsNoOffset(ped, position.x, position.y, position.z, false, false, false)
    SetEntityHeading(ped, config.podium.position.w)
    player.seatGeneration = (player.seatGeneration or 0) + 1
    local generation = player.seatGeneration
    CreateThread(function()
        exports.shop:ensureLobbyPose(ped)
        Wait(900) -- Let Cross Arms finish blending before measuring the rendered feet.
        if
            currentParty ~= party
            or isInBackground
            or player.clientPed ~= ped
            or player.seatGeneration ~= generation
            or not DoesEntityExist(ped)
        then
            return
        end
        local left = GetPedBoneCoords(ped, 0x3779, 0.0, 0.0, 0.0)
        local right = GetPedBoneCoords(ped, 0xCC4D, 0.0, 0.0, 0.0)
        local leftToe = GetPedBoneCoords(ped, 0x083C, 0.0, 0.0, 0.0)
        local rightToe = GetPedBoneCoords(ped, 0x512D, 0.0, 0.0, 0.0)
        local root = GetEntityCoords(ped)
        local center = (left + right + leftToe + rightToe) / 4.0
        local soleZ = math.min(left.z, right.z, leftToe.z, rightToe.z) - 0.025
        if soleZ < root.z - 0.25 and soleZ > root.z - 1.6 then
            -- Bone origins sit at the ankles/toe joints. A small rearward bias
            -- puts the visible sole footprint over the pad center rather than its front rim.
            local target = position - vec3(0.0, 0.0, Podium.feetOffset) - Podium.forward * 0.07
            local correction = target - vec3(center.x, center.y, soleZ)
            if #correction < 0.6 then
                local fitted = root + correction
                SetEntityCoordsNoOffset(ped, fitted.x, fitted.y, fitted.z, false, false, false)
            end
        end
        UpdateUiPositions(party)
    end)
end

local function clearPreviewPlayers()
    for _, player in pairs(Podium.previewPlayers) do
        if player.clientPed then
            exports.shop:stopPedEmote(player.clientPed)
            DeletePed(player.clientPed)
            player.clientPed = nil
        end
    end
    Podium.previewPlayers = {}
end
local function placePreviewPlayers(party)
    local occupied = {}
    for _, player in pairs(party.players) do
        occupied[player.podiumIndex] = true
    end
    for index, player in pairs(Podium.previewPlayers) do
        if occupied[index] then
            DeletePed(player.clientPed)
            Podium.previewPlayers[index] = nil
        else
            seatOnPlatform(party, player)
        end
    end
end

---@param party RankedServerParty
local function setupAndAdjustCamera(party)
    if currentParty ~= party or isInBackground then
        return
    end
    local hasPreviousCoords = true

    if podiumCamera == 0 then
        podiumCamera = CreateCam('DEFAULT_SCRIPTED_CAMERA', true)

        SetCamRot(podiumCamera, -4, 0.0, config.podium.position.w + 180.0, 2)
        SetCamFov(podiumCamera, config.podium.fov)
        StopCamShaking(podiumCamera, true)

        RenderScriptCams(true, false, 0, false, false)
        hasPreviousCoords = false
    end

    local fov = discoveryOpen and config.podium.fov * 0.72 or config.podium.fov
    local pitch = discoveryOpen and 0.0 or -4.0
    local camCoords = Podium.cameraCoords[party.formation]

    -- Mode/party events can arrive during the discovery close animation. Do
    -- not restart interpolation when its destination has not changed.
    if
        hasPreviousCoords
        and lastCameraTarget
        and #(lastCameraTarget.coords - camCoords) < 0.0001
        and lastCameraTarget.fov == fov
        and lastCameraTarget.pitch == pitch
    then
        return
    end
    lastCameraTarget = { coords = camCoords, fov = fov, pitch = pitch }
    cameraMoveGeneration += 1
    local generation = cameraMoveGeneration
    if not hasPreviousCoords then
        SetCamFov(podiumCamera, fov)
        SetCamRot(podiumCamera, pitch, 0.0, config.podium.position.w + 180.0, 2)
        SetCamCoord(podiumCamera, camCoords.x, camCoords.y, camCoords.z)
        SetFocusPosAndVel(camCoords.x, camCoords.y, camCoords.z, 0.0, 0.0, 0.0)
    else
        InterpolateCamWithParams(
            podiumCamera,
            camCoords.x,
            camCoords.y,
            camCoords.z,
            pitch,
            0.0,
            config.podium.position.w + 180.0,
            fov,
            650,
            10,
            0,
            2,
            0
        )
    end

    -- We have to wait two frames before GetScreenCoordFromWorldCoord works.
    Citizen.CreateThread(function()
        Wait(0)
        Wait(0)

        if currentParty ~= party or isInBackground or generation ~= cameraMoveGeneration then
            return
        end
        UpdateUiPositions(party)

        while
            currentParty == party
            and not isInBackground
            and generation == cameraMoveGeneration
            and podiumCamera ~= 0
            and IsCamActive(podiumCamera)
            and IsCamInterpolating(podiumCamera)
        do
            UpdateUiPositions(party)
            Wait(0)
        end
        if
            currentParty == party
            and not isInBackground
            and generation == cameraMoveGeneration
            and podiumCamera ~= 0
            and IsCamActive(podiumCamera)
        then
            UpdateUiPositions(party)
        end
    end)
end

---@async
---@param party RankedServerParty
---@param player RankedServerPartyPlayer
local function placeLocalPlayerOnPodium(party, player)
    if not player.clientPed or not DoesEntityExist(player.clientPed) then
        local model = lib.requestModel(player.appearance.model)
        local retained = player.isPreview and Podium.previewPlayers[player.podiumIndex] == player
            or party.players[player.source] == player
        if currentParty ~= party or isInBackground or not retained then
            SetModelAsNoLongerNeeded(model)
            return
        end

        player.clientPed = CreatePed(4, model, 0.0, 0.0, 0.0, 0.0, false, true)
        appearance:setPedAppearance(player.clientPed, player.appearance)
        prepareLobbyPed(player.clientPed)

        SetModelAsNoLongerNeeded(model)
    end

    seatOnPlatform(party, player)
end

---@param partyData RankedServerParty
local function updatePodiumPlayers(partyData)
    if currentParty ~= partyData or isInBackground then
        return
    end

    Podium.reflow()
    for _, player in pairs(partyData.players) do
        placeLocalPlayerOnPodium(partyData, player)
    end

    placePreviewPlayers(partyData)
    setupAndAdjustCamera(partyData)
end

CreateThread(function()
    while true do
        Wait(500)
        if currentParty and not isInBackground and podiumCamera ~= 0 and IsCamActive(podiumCamera) then
            if Podium.reflow() then
                updatePodiumPlayers(currentParty)
            end
            UpdateUiPositions(currentParty)
            for _, player in pairs(currentParty.players) do
                if player.clientPed and DoesEntityExist(player.clientPed) then
                    exports.shop:ensureLobbyPose(player.clientPed)
                else
                    placeLocalPlayerOnPodium(currentParty, player)
                end
            end
            for _, player in pairs(Podium.previewPlayers) do
                if player.clientPed and DoesEntityExist(player.clientPed) then
                    exports.shop:ensureLobbyPose(player.clientPed)
                else
                    placeLocalPlayerOnPodium(currentParty, player)
                end
            end
        end
    end
end)

---@param partyData RankedServerParty
---@param fadeIn boolean
local function setInFocus(partyData, fadeIn)
    SetPlayerControl(cache.playerId, false, 0)

    ui:setWatermarkMicVisible(false)
    ui:setVitalsVisible(false)

    gamechat:toggleChatVisibility('hide')
    gamechat:setChatInputDisabled(true)
    ui:setChatInputVisible(false)

    if fadeIn then
        DoScreenFadeOut(500)
        while not IsScreenFadedOut() do
            Wait(0)
        end

        Wait(500)

        if currentParty ~= partyData then
            return
        end
    end

    if not lobbyReturnPosition then
        lobbyReturnPosition = GetEntityCoords(cache.ped)
        FreezeEntityPosition(cache.ped, true)
        SetEntityVisible(cache.ped, false, false)
        -- The visible lobby uses local clones. Move the network ped away from
        -- the shared sanctuary so other players do not see it at the portal.
        local stage = config.podium.position
        SetEntityCoordsNoOffset(cache.ped, stage.x, stage.y, stage.z - 15.0, false, false, false)
    end
    updatePodiumPlayers(partyData)
    if currentParty ~= partyData or isInBackground then
        return
    end

    ui:openRankedMenu()
    DoScreenFadeIn(500)
end

---@param partyData RankedServerParty
RegisterNetEvent('ranked:initParty', function(partyData)
    clearPreviewPlayers()
    currentParty = partyData
    isInBackground = false
    discoveryOpen = false
    SendPartyLobbyData(currentParty)

    HidePartyInvite()

    setInFocus(currentParty, true)
end)

---@param formation RankedFormation
RegisterNetEvent('ranked:setPartyFormation', function(formation)
    if not currentParty then
        return
    end

    currentParty.formation = formation
    SendPartyLobbyData(currentParty)

    updatePodiumPlayers(currentParty)
end)

---@param mode string
RegisterNetEvent('ranked:setPartyMode', function(mode)
    if not currentParty then
        return
    end

    currentParty.mode = mode
    SendPartyLobbyData(currentParty)

    updatePodiumPlayers(currentParty)
end)

---@param startTime integer
RegisterNetEvent('ranked:setQueueTimer', function(startTime)
    if not currentParty then
        return
    end

    if startTime then
        clearPreviewPlayers()
    end
    currentParty.queueStartTime = startTime
    SendPartyLobbyData(currentParty)
end)

---@param playerSrc Source
RegisterNetEvent('ranked:removePlayerFromParty', function(playerSrc)
    if not currentParty then
        return
    end

    local player = currentParty.players[playerSrc]
    if player then
        if player.clientPed then
            DeleteEntity(player.clientPed)
        end
        currentParty.players[playerSrc] = nil
    end

    SendPartyLobbyData(currentParty)

    updatePodiumPlayers(currentParty)
end)

---@param userId UserID
RegisterNetEvent('ranked:updatePartyLeader', function(userId)
    if not currentParty then
        return
    end

    currentParty.leader = userId
    SendPartyLobbyData(currentParty)
end)

---@param playerSrc Source
---@param index integer
RegisterNetEvent('ranked:updatePlayerPosition', function(playerSrc, index)
    if not currentParty then
        return
    end

    currentParty.players[playerSrc]?.podiumIndex = index
    SendPartyLobbyData(currentParty)
    updatePodiumPlayers(currentParty)
end)

---@param playerSrc Source
---@param rank string
RegisterNetEvent('ranked:setPlayerRank', function(playerSrc, rank)
    if not currentParty then
        return
    end

    currentParty.players[playerSrc]?.rank = rank

    SendPartyLobbyData(currentParty)
end)

---@param playerSrc Source
---@param components table
---@param props table
RegisterNetEvent('ranked:updatePlayerAppearance', function(playerSrc, components, props)
    if not currentParty then
        return
    end

    local player = currentParty.players[playerSrc]
    if not player or not player.appearance then
        return
    end

    player.appearance.components = components
    player.appearance.props = props

    if player.clientPed then
        appearance:setPedComponents(player.clientPed, components)
        appearance:setPedProps(player.clientPed, props)
    end
end)

---@type GameModeData[]
RegisterNetEvent('ranked:setGameModes', function(gameModes)
    ui:setRankedGameModes(gameModes)
end)

---@param partyData RankedServerParty
---@param keepCamera boolean
local function removeFocus(partyData, keepCamera)
    discoveryOpen = false
    clearPreviewPlayers()
    exports.shop:forceStopPreview(true)
    for _, player in pairs(partyData.players) do
        if player.clientPed then
            exports.shop:stopPedEmote(player.clientPed)
            DeletePed(player.clientPed)
            player.clientPed = nil
        end
    end

    if keepCamera and podiumCamera ~= 0 then
        SetCamActive(podiumCamera, true)
        RenderScriptCams(true, false, 0, false, false)
    end

    if not keepCamera then
        DestroyCam(podiumCamera, false)
        podiumCamera = 0

        RenderScriptCams(false, false, 0, false, false)
        ClearFocus()
    end

    lastCameraTarget = nil
    cameraMoveGeneration += 1

    if lobbyReturnPosition then
        local position = lobbyReturnPosition
        lobbyReturnPosition = nil
        SetEntityCoordsNoOffset(cache.ped, position.x, position.y, position.z, false, false, false)
        SetEntityVisible(cache.ped, true, false)
        FreezeEntityPosition(cache.ped, false)
    end
    SetPlayerControl(cache.playerId, true, 0)

    ui:closeRankedMenu()
end

---@param partyData RankedServerParty
---@param disablePlayerReset boolean
---@param isLobbySwitch boolean
local function destroyParty(partyData, disablePlayerReset, isLobbySwitch)
    currentParty = nil
    ui:setRankedPartyData({
        leader = false,
        users = {},
        game = {
            formation = 'solo',
            mode = 'hopouts',
            inQueue = false,
            currentTime = 0,
            estimatedTime = 0,
        },
    })
    if isLobbySwitch then
        DoScreenFadeOut(1)
    else
        DoScreenFadeIn(0)
    end

    removeFocus(partyData, isLobbySwitch)

    if not disablePlayerReset and not isInBackground then
        TriggerEvent('core:client:teleportToSpawn')

        gamechat:toggleChatVisibility()
        gamechat:setChatInputDisabled(false)

        ui:setWatermarkMicVisible(true)
        ui:setVitalsVisible(true)
    end

    ui:setMapBanVisible(false)
    ui:setMatchAcceptVisible(false)
    ui:setMatchFoundVisible(false)

    currentParty = nil
    isInBackground = false
end

RegisterNetEvent('ranked:setInBackground', function(inBackground)
    if inBackground then
        ui:setMatchAcceptVisible(false)
        ui:setMapBanVisible(false)
        ui:setMatchFoundVisible(false)
    end
    if not currentParty or isInBackground == inBackground then
        return
    end

    isInBackground = inBackground

    if isInBackground then
        removeFocus(currentParty, false)
        gamechat:toggleChatVisibility()
        gamechat:setChatInputDisabled(false)
    else
        setInFocus(currentParty, false)
    end
end)

---@param disablePlayerReset boolean
---@param isLobbySwitch boolean
RegisterNetEvent('ranked:destroyParty', function(disablePlayerReset, isLobbySwitch)
    if currentParty then
        destroyParty(currentParty, disablePlayerReset, isLobbySwitch)
    end
end)

---@param party RankedServerParty
---@param player RankedServerPartyPlayer
local function displayConnectParticles(party, player)
    if isInBackground then
        return
    end

    lib.requestNamedPtfxAsset('scr_as_trans')

    local position = Podium.positions[party.formation][player.podiumIndex]
    local particles = {}

    for particleCount = 1, 4 do
        UseParticleFxAsset('scr_as_trans')
        local particle = StartParticleFxLoopedAtCoord(
            'scr_as_trans_smoke',
            position.x,
            position.y,
            position.z + ((particleCount - 1) * 0.5) - 0.9,
            0.0,
            0.0,
            0.0,
            0.4,
            false,
            false,
            false,
            false
        )
        SetParticleFxLoopedColour(particle, 49 / 255, 199 / 255, 44 / 255, false)
        table.insert(particles, particle)
    end

    Wait(250)
    for _, particle in pairs(particles) do
        StopParticleFxLooped(particle, false)
    end

    RemoveNamedPtfxAsset('scr_as_trans')
end

---@param active boolean
AddEventHandler('shop:inPreview', function(active)
    if not currentParty or isInBackground then
        return
    end

    if not podiumCamera or not DoesCamExist(podiumCamera) then
        return
    end

    if active then
        SetCamActive(podiumCamera, false)
    else
        -- Locker changes the gameplay ped, while the lobby displays a separate
        -- local ped. Refresh that copy before showing its camera again.
        local own = currentParty.players[cache.serverId]
        local latest = own and appearance:getPedAppearance(cache.ped)
        if latest then
            if own.clientPed and DoesEntityExist(own.clientPed) and own.appearance.model ~= latest.model then
                exports.shop:stopPedEmote(own.clientPed)
                DeletePed(own.clientPed)
                own.clientPed = nil
            end
            own.appearance = latest
            if own.clientPed and DoesEntityExist(own.clientPed) then
                appearance:setPedAppearance(own.clientPed, latest)
            else
                own.clientPed = nil
            end
            placeLocalPlayerOnPodium(currentParty, own)
        end
        SetCamActive(podiumCamera, true)
        RenderScriptCams(true, false, 0, false, false)
        local coords = GetCamCoord(podiumCamera)
        SetFocusPosAndVel(coords.x, coords.y, coords.z, 0.0, 0.0, 0.0)
    end
end)

---@param playerSrc Source
---@param invitedPlayer RankedServerPartyPlayer
RegisterNetEvent('ranked:addPlayerToParty', function(playerSrc, invitedPlayer)
    if not currentParty then
        return
    end

    clearPreviewPlayers()
    currentParty.players[playerSrc] = invitedPlayer
    SendPartyLobbyData(currentParty)

    updatePodiumPlayers(currentParty)
    displayConnectParticles(currentParty, invitedPlayer)
end)

---@param resourceName string
AddEventHandler('onResourceStop', function(resourceName)
    if resourceName == cache.resource and currentParty then
        destroyParty(currentParty, false, false)
    end
end)

-- Refresh public artwork without recreating the podium ped or camera.
RegisterNetEvent('ranked:updatePlayerProfile', function(playerSrc, profile)
    local player = currentParty and currentParty.players[playerSrc]
    if not player then
        return
    end
    player.avatar, player.banner, player.username = profile.avatar, profile.banner, profile.username
    SendPartyLobbyData(currentParty)
end)

exports('getPodiumCamera', function()
    if currentParty and not isInBackground and podiumCamera ~= 0 then
        return podiumCamera
    end
end)

exports('setLobbyDiscovery', function(open)
    if not currentParty or isInBackground or podiumCamera == 0 then
        return false
    end
    local requested = open == true
    if requested == discoveryOpen then
        return true
    end
    discoveryOpen = requested
    setupAndAdjustCamera(currentParty)
    return true
end)

-- Visual-only clones: never inserted into the network party or matchmaking.
RegisterCommand('lobbybots', function(_, args)
    local count = args[1] == 'clear' and 0 or tonumber(args[1] or '4')
    if not count or count % 1 ~= 0 or count < 0 or count > 4 then
        ui:notify({ type = 'error', text = 'Use /lobbybots 1-4, or /lobbybots clear.' })
        return
    end
    if not currentParty or isInBackground or currentParty.queueStartTime then
        ui:notify({ type = 'error', text = 'Open the Play lobby and leave the queue first.' })
        return
    end
    clearPreviewPlayers()
    local own = currentParty.players[cache.serverId]
    local sourcePed = own and own.clientPed
    if count > 0 and (not sourcePed or not DoesEntityExist(sourcePed)) then
        return
    end
    local occupied, added = {}, 0
    for _, player in pairs(currentParty.players) do
        occupied[player.podiumIndex] = true
    end
    for index = 1, 5 do
        if not occupied[index] and added < count then
            -- The second argument is isNetwork, not a heading. A numeric heading
            -- creates a networked ped that server entity lockdown can remove.
            local ped = ClonePed(sourcePed, false, true, false)
            if ped and ped ~= 0 then
                prepareLobbyPed(ped)
                added = added + 1
                Podium.previewPlayers[index] = {
                    clientPed = ped,
                    podiumIndex = index,
                    source = -index,
                    userId = -index,
                    username = 'Preview ' .. added,
                    rank = own.rank or 'copper I',
                    avatar = own.avatar,
                    appearance = own.appearance,
                    isPreview = true,
                }
            end
        end
    end
    placePreviewPlayers(currentParty)
    SendPartyLobbyData(currentParty)
    UpdateUiPositions(currentParty)
    ui:notify({
        type = 'inform',
        text = added == 0 and 'Lobby previews cleared.'
            or ('Showing %d local preview players. /lobbybots clear removes them.'):format(added),
    })
end, false)

RegisterNetEvent('ranked:setLobbyDisplayWeapon', function(source, model)
    local player = currentParty and currentParty.players[source]
    if not player then
        return
    end
    player.lobbyWeapon = model
    if player.clientPed and DoesEntityExist(player.clientPed) then
        exports.shop:stopPedEmote(player.clientPed)
        RemoveAllPedWeapons(player.clientPed, true)
    end
end)

exports('getLobbyWeapon', function(ped)
    if currentParty and not isInBackground then
        for _, player in pairs(currentParty.players) do
            if player.clientPed == ped then
                return player.lobbyWeapon or false
            end
        end
    end
    return false
end)

exports('getPodiumPed', function()
    local own = currentParty and not isInBackground and currentParty.players[cache.serverId]
    return own and own.clientPed
end)
exports('isLobbyPed', function(ped)
    if not currentParty or isInBackground then
        return false
    end
    for _, player in pairs(currentParty.players) do
        if player.clientPed == ped then
            return true
        end
    end
    for _, player in pairs(Podium.previewPlayers) do
        if player.clientPed == ped then
            return true
        end
    end
    return false
end)
AddEventHandler('ranked:playEmoteSlot', function(index)
    exports.shop:playEmoteSlot(index)
end)
exports('refreshLobbyPositions', function()
    if not currentParty or isInBackground or podiumCamera == 0 or not IsCamActive(podiumCamera) then
        return false
    end
    UpdateUiPositions(currentParty)
    return true
end)
exports('setLobbyHover', function(index)
    hoveredSlot = index
    return true
end)
exports('getLobbySceneState', function()
    local pads, occupied = {}, {}
    if currentParty then
        for _, player in pairs(currentParty.players) do
            occupied[player.podiumIndex] = true
        end
        for index in pairs(Podium.previewPlayers) do
            occupied[index] = true
        end
    end
    for index, p in ipairs(Podium.uiPositions or {}) do
        pads[#pads + 1] = {
            index = index,
            headY = p.y,
            feetX = p.feetX,
            feetY = p.feetY,
            platformWidth = p.platformWidth,
            occupied = occupied[index] == true,
        }
    end
    return {
        pads = pads,
        hovered = hoveredSlot,
        visible = currentParty ~= nil and not discoveryOpen and not isInBackground,
    }
end)

exports('GetVoicePeers', function()
    if not currentParty or isInBackground then
        return nil
    end
    local all, peers = {}, {}
    for src in pairs(currentParty.players) do
        all[#all + 1] = tonumber(src)
        if tonumber(src) ~= cache.serverId then
            peers[#peers + 1] = tonumber(src)
        end
    end
    return { all = all, peers = peers }, {}
end)
exports('TogglePartyMute', function(userId)
    if not currentParty then
        return false
    end
    for src, player in pairs(currentParty.players) do
        if player.userId == tonumber(userId) and tonumber(src) ~= cache.serverId then
            exports['pma-voice']:toggleMutePlayer(tonumber(src))
            local muted = exports['pma-voice']:getMutedPlayers()[tonumber(src)] == true
            TriggerEvent('hopouts:voiceMuteChanged', tonumber(src), muted)
            player.isMuted = muted
            SendPartyLobbyData(currentParty)
            return muted
        end
    end
    return false
end)
RegisterNetEvent('ranked:setTalking', function(src, talking)
    local player = currentParty and currentParty.players[src]
    if player then
        player.isTalking = talking == true
        SendPartyLobbyData(currentParty)
    end
end)
CreateThread(function()
    local previous
    while true do
        if currentParty and not isInBackground then
            local native = MumbleIsPlayerTalking(cache.playerId)
            local talking = native == true or native == 1
            if previous ~= talking then
                TriggerServerEvent('ranked:server:setTalking', talking)
                previous = talking
            end
        else
            previous = nil
        end
        Wait(150)
    end
end)
