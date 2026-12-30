---@type RankedClientPodiumOffsetConfig[]
local defaultPodiumOffset = {
    { forward = 0.0, right = 0.0, uiZ = 0.9 },
    { forward = 0.5, right = 0.8, uiZ = 0.9 },
    { forward = 0.5, right = -0.8, uiZ = 0.9 },
    { forward = 0.0, right = 1.6, uiZ = 0.9 },
    { forward = 0.0, right = -1.6, uiZ = 0.9 },
}

---@type RankedClientConfig
return {
    storePreviewPosition = vector4(-3249.0972, 7420.3379, 984.8470, 239.5870),
    storePreviewCameraOffset = vector3(0.0, 0.0, 0.3),
    previewTimecycleName = 'nvm_preview',
    previewTimecyleVars = {
        { 'light_dir_col_r', 0.0, 1.000 },
        { 'light_dir_col_g', 0.0, 1.000 },
        { 'light_dir_col_b', 0.0, 1.000 },
        { 'light_dir_mult', 0.0, 0.000 },
        { 'light_directional_amb_intensity_mult', 0.200, 0.000 },
        { 'light_directional_amb_bounce_enabled', 0.200, 0.000 },
        { 'light_natural_amb_down_col_r', 0.541, 1.000 },
        { 'light_natural_amb_down_col_g', 0.650, 1.000 },
        { 'light_natural_amb_down_col_b', 1.000, 1.000 },
        { 'light_natural_amb_down_intensity', 0.000, 0.000 },
        { 'light_natural_amb_up_col_r', 1.000, 1.000 },
        { 'light_natural_amb_up_col_g', 0.847, 1.000 },
        { 'light_natural_amb_up_col_b', 0.459, 1.000 },
        { 'light_natural_amb_up_intensity', 0.100, 0.000 },
        { 'light_artificial_int_up_intensity', 0.000, 0.000 },
        { 'postfx_intensity_bloom', 0.000, 0.000 },
        { 'artificial_int_ambient_multiplier', -1.000, 0.000 },
    },
    previewPedSize = 2.0,
    previewVehicleSize = 4.0,
    podium = {
        -- Camera-only stage for frozen local clones, 400 m above the sanctuary.
        -- Physical spawn/creator floors would occlude the native pad artwork.
        position = vector4(-4500.0659, -4500.1006, 1601.0615, 181.2051),
        fov = 25.0,
        distance = 8.3,
        offsets = {
            ['solo'] = defaultPodiumOffset,
            ['duo'] = defaultPodiumOffset,
            ['squad'] = defaultPodiumOffset,
        },
    },
}
