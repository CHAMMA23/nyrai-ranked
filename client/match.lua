local sharedConfig = require 'config.shared' ---@type RankedSharedConfig

local ui = exports.ui

---@param matchData table
RegisterNetEvent('ranked:showMatchData', function(matchData)
    ui:setMatchAcceptVisible(false)
    ui:setMatchFoundData(matchData)
    ui:setMatchFoundVisible(true)
end)

---@param payload table
RegisterNetEvent('ranked:matchAcceptPhase', function(payload)
    ui:setMatchAcceptData({
        acceptedPlayers = 0,
        totalPlayers = payload.totalPlayers,
        startingSecondsCountdown = payload.countdownSeconds,
    })
    ui:setMatchAcceptVisible(true)
end)

---@param acceptedCount number
RegisterNetEvent('ranked:matchAcceptUpdate', function(acceptedCount)
    ui:setMatchAcceptData({
        acceptedPlayers = acceptedCount,
    })
end)

RegisterNetEvent('ranked:hideMatchData', function()
    ui:setMatchFoundVisible(false)
end)

RegisterNetEvent('ranked:matchAcceptCancelled', function()
    ui:setMatchAcceptVisible(false)
end)

---@param mapBans table<string, RankedMapBanData>
---@param countdownTimeMsec integer?
local function updateMapBanData(mapBans, countdownTimeMsec)
    ---@type RankedMapBanData[]
    local maps = {}

    for _, mapBanData in pairs(mapBans) do
        table.insert(maps, mapBanData)
    end

    table.sort(maps, function(lhs, rhs)
        return lhs.id < rhs.id
    end)

    ui:setMapBanData({
        maps = maps,
        startingSecondsCountdown = countdownTimeMsec,
    })
end

---@param mapBans table<string, RankedMapBanData>
RegisterNetEvent('ranked:matchBanningPhase', function(mapBans)
    ui:setMatchAcceptVisible(false)

    updateMapBanData(mapBans, sharedConfig.matchBanningTimeMsec // 1000)

    ui:setMapBanVisible(true)
end)

---@param mapBans table<string, RankedMapBanData>
RegisterNetEvent('ranked:matchUpdateBanVotes', function(mapBans, isFinished)
    updateMapBanData(mapBans, isFinished and sharedConfig.matchBanFinishTimeMsec // 1000 or nil)
end)

RegisterNetEvent('ranked:matchBanningCancelled', function()
    ui:setMapBanVisible(false)
end)

RegisterNetEvent('ranked:matchBanningFinished', function()
    -- Facechecks skips map voting, so its accept prompt must close here too.
    ui:setMatchAcceptVisible(false)
    ui:setMapBanVisible(false)
    ui:closeRankedMenu()

    DoScreenFadeOut(sharedConfig.switchToGameFadeTimeMsec // 2)
    TriggerEvent('ranked:setInBackground', true)
end)
