fx_version 'cerulean'
game 'gta5'

name 'ranked'
description 'NYRA-I ranked'
version '1.0.0'

dependencies {
    'ox_lib',
    'core',
}

shared_scripts {
    '@ox_lib/init.lua',
}

server_scripts {
    '@oxmysql/lib/MySQL.lua',
    'server/match.lua',
    'server/main.lua',
}

client_scripts {
    '@core/client/init.lua',
    'client/podium.lua',
    'client/ui.lua',
    'client/invite.lua',
    'client/parties.lua',
    'client/match.lua',
    'client/integration.lua',
}

files {
    'config/**/*.lua',
    'config/**/*.json',
}

lua54 'yes'
use_experimental_fxv2_oal 'yes'
