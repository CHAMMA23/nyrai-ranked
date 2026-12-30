exports('stopEmote', function()
    local ped = exports.ranked:getPodiumPed()
    exports.shop:stopPedEmote(ped or cache.ped)
end)
