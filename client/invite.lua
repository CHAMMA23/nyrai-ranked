local config = require 'config.shared'
local ui = exports.ui
local pending
local generation = 0

function HidePartyInvite()
    generation = generation + 1
    pending = nil
    ui:setPartyInvite(nil)
end

local function respond(accept)
    if not pending then
        return
    end
    local item = pending
    TriggerServerEvent('ranked:server:' .. (accept and item.serverAccept or item.serverDeny), item.userId)
    HidePartyInvite()
end
local acceptKey = lib.addKeybind({
    name = 'acceptpartyinvite',
    description = 'Accept party invitation or join request',
    defaultKey = 'Y',
    onPressed = function()
        respond(true)
    end,
})
local denyKey = lib.addKeybind({
    name = 'denypartyinvite',
    description = 'Decline party invitation or join request',
    defaultKey = 'N',
    onPressed = function()
        respond(false)
    end,
})

local function show(kind, userId, username, avatar)
    generation = generation + 1
    local current = generation
    local joining = kind == 'party_join_request'
    local item = {
        id = kind,
        userId = userId,
        username = username,
        avatar = avatar,
        message = joining and 'Wants to join your party' or 'Invited you to their party',
        action = kind,
        payload = userId,
        acceptAction = joining and 'acceptRankedPartyJoinRequest' or 'acceptPartyInvite',
        denyAction = joining and 'rejectRankedPartyJoinRequest' or 'rejectPartyInvite',
        serverAccept = joining and 'acceptPartyJoinRequest' or 'acceptPartyInvite',
        serverDeny = joining and 'rejectPartyJoinRequest' or 'rejectPartyInvite',
        lifetime = config.partyInviteExpiryMsec,
    }
    pending = item
    ui:addRankedNotification(item)
    ui:setPartyInvite({
        id = userId,
        username = username,
        avatar = avatar,
        payload = userId,
        title = joining and 'REQUEST TO JOIN' or 'PARTY INVITE',
        message = ('%s %s.'):format(
            username,
            joining and 'wants to join your party' or 'invited you to their party'
        ),
        acceptAction = item.acceptAction,
        denyAction = item.denyAction,
        expiresInSeconds = config.partyInviteTimeMsec // 1000,
        acceptKey = acceptKey.currentKey,
        denyKey = denyKey.currentKey,
    })
    SetTimeout(config.partyInviteTimeMsec, function()
        if current == generation then
            HidePartyInvite()
        end
    end)
end
RegisterNetEvent('ranked:setPartyInvite', function(id, name, avatar)
    show('party_invite', id, name, avatar)
end)
RegisterNetEvent('ranked:setPartyJoinRequest', function(id, name, avatar)
    show('party_join_request', id, name, avatar)
end)
RegisterNetEvent('ranked:partyOfferResolved', function(kind, userId)
    ui:removeRankedNotification({ id = kind, userId = userId })
    if pending and pending.id == kind and pending.userId == userId then
        HidePartyInvite()
    end
end)
