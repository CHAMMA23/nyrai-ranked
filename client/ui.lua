local config = require 'config.client' ---@type RankedClientConfig

local ui = exports.ui

---@param party RankedServerParty
function SendPartyLobbyData(party)
    ---@type RankedServerPartyPlayer[]
    local playersByPodium = {}

    for _, playerData in pairs(party.players) do
        table.insert(playersByPodium, playerData)
    end

    for _, player in pairs(Podium.previewPlayers or {}) do
        table.insert(playersByPodium, player)
    end

    table.sort(playersByPodium, function(lhs, rhs)
        return lhs.podiumIndex < rhs.podiumIndex
    end)

    local inQueue = party.queueStartTime ~= nil

    local currentTime = 0
    if inQueue then
        currentTime = math.max((GetNetworkTime() - party.queueStartTime) // 1000, 0)
    end

    ui:setRankedPartyData({
        id = party.id,
        leader = party.leader,
        game = {
            formation = party.formation,
            mode = party.mode,
            inQueue = inQueue,
            currentTime = currentTime,
            estimatedTime = 120,
        },
        users = playersByPodium,
    })
end

---@param party RankedServerParty
function UpdateUiPositions(party)
    local uiPositions = {}

    for index, position in ipairs(Podium.positions[party.formation]) do
        local root = position
        for _, player in pairs(party.players) do
            if player.podiumIndex == index and player.clientPed and DoesEntityExist(player.clientPed) then
                root = GetEntityCoords(player.clientPed)
                break
            end
        end
        local preview = Podium.previewPlayers and Podium.previewPlayers[index]
        if preview and preview.clientPed and DoesEntityExist(preview.clientPed) then
            root = GetEntityCoords(preview.clientPed)
        end
        local offset = config.podium.offsets[party.formation][index]
        local ok, screenX, screenY = GetScreenCoordFromWorldCoord(root.x, root.y, root.z + offset.uiZ)
        local feetOk, feetX, feetY =
            GetScreenCoordFromWorldCoord(position.x, position.y, position.z - Podium.feetOffset)
        local inviteOk, inviteX, inviteY =
            GetScreenCoordFromWorldCoord(position.x, position.y, position.z + 0.1)
        local edge = Podium.edges[party.formation][index]
        local edgeOk, edgeX = GetScreenCoordFromWorldCoord(edge.x, edge.y, edge.z)
        -- A camera handoff can return invalid projections for a frame. Keep
        -- the last good layout instead of hiding every platform until reopening.
        if ok and feetOk and inviteOk and edgeOk then
            uiPositions[index] = {
                x = screenX,
                y = screenY,
                visible = true,
                feetX = feetX,
                feetY = feetY,
                inviteX = inviteX,
                inviteY = inviteY,
                platformWidth = math.abs(edgeX - feetX) * 2,
            }
        else
            uiPositions[index] = (Podium.uiPositions or {})[index] or Podium.layout[index]
        end
    end

    Podium.uiPositions = uiPositions
    ui:setPartyPositions(uiPositions)
end
