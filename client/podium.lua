local config = require 'config.client' ---@type RankedClientConfig
local layout = json.decode(LoadResourceFile('ranked', 'config/podium-layout.json'))
local forward = vec3(
    math.cos(math.rad(config.podium.position.w + 90.0)),
    math.sin(math.rad(config.podium.position.w + 90.0)),
    0.0
)
local right =
    vec3(math.cos(math.rad(config.podium.position.w)), math.sin(math.rad(config.podium.position.w)), 0.0)
local up = vec3(0.0, 0.0, 1.0)
local pitch = math.rad(-4.0)
local viewForward = forward * -math.cos(pitch) + up * math.sin(pitch)
local viewUp = forward * math.sin(pitch) + up * math.cos(pitch)
local tangent = math.tan(math.rad(config.podium.fov * 0.5))
local feetOffset = 0.95
local floorZ = config.podium.position.z - feetOffset

Podium = {
    layout = layout,
    forward = forward,
    right = right,
    positions = {},
    edges = {},
    cameraCoords = {},
    feetOffset = feetOffset,
}

-- Anchor the camera to the original stage, not the recalibrated peds: moving
-- the camera after fitting the peds would invalidate their screen positions.
for formation, offsets in pairs(config.podium.offsets) do
    local sum = vec3(0.0, 0.0, 0.0)
    for _, offset in ipairs(offsets) do
        sum = sum + config.podium.position.xyz + forward * offset.forward + right * offset.right
    end
    Podium.cameraCoords[formation] = sum / #offsets
        + forward * (config.podium.distance + #offsets * 0.2)
        + up * 0.5
        + right * 0.6
end

function Podium.reflow()
    local width, height = GetActiveScreenResolution()
    if not width or not height or width <= 0 or height <= 0 then
        return false
    end
    local aspect = width / height
    if Podium.aspect == aspect then
        return false
    end
    Podium.aspect = aspect
    for formation, origin in pairs(Podium.cameraCoords) do
        local function onFloor(x, y)
            local ray = viewForward
                - right * ((x - 0.5) * 2.0 * tangent * aspect)
                + viewUp * ((0.5 - y) * 2.0 * tangent)
            return origin + ray * ((floorZ - origin.z) / ray.z)
        end
        Podium.positions[formation], Podium.edges[formation] = {}, {}
        for index, slot in ipairs(layout) do
            Podium.positions[formation][index] = onFloor(slot.feetX, slot.feetY) + up * feetOffset
            Podium.edges[formation][index] = onFloor(slot.feetX + slot.platformWidth * 0.5, slot.feetY)
        end
    end
    return true
end
Podium.reflow()
