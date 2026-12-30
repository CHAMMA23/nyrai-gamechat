-- NYRA-I Gamechat Server
-- Commands typed in chat are executed by the client's own ExecuteCommand (subject to the
-- player's ACEs); the server never executes chat text.
local core = exports.core
local Guard = require '@core.modules.guard'
local chatStyle = require '@core.modules.chat-style'

local MAX_LENGTH = 256
local nextMsgId = 0
local mutedUntil = {}

local defaultSuggestions = {
    { name = '/leave', help = 'Leave current game mode or activity and return to lobby' },
    { name = '/spawn', help = 'Teleport to sanctuary lobby spawn' },
    { name = '/lobby', help = 'Teleport to sanctuary lobby spawn' },
    { name = '/tospawn', help = 'Teleport to sanctuary lobby spawn' },
    { name = '/coords', help = 'Display current coordinates and heading' },
    { name = '/debuginfo', help = 'Display player debug state (bucket, pvp, loaded)' },
    { name = '/revive', help = 'Revive yourself (lobby only)' },
}

local staffSuggestions = {
    { name = '/revive', help = 'Revive yourself or a player', params = { { name = 'id', help = 'Player ID (optional)' } } },
    { name = '/addcoins', help = 'Add coins to a player', params = { { name = 'id', help = 'Player ID' }, { name = 'amount', help = 'Amount' } } },
    { name = '/gang', help = 'Manage gangs', params = { { name = 'action', help = 'create|delete|tier|strike|coins|owner|order' } } },
    { name = '/creatorcode', help = 'Manage creator codes', params = { { name = 'action', help = 'add|remove' } } },
    { name = '/mute', help = 'Mute a player in chat', params = { { name = 'id', help = 'Player ID' }, { name = 'minutes', help = 'Minutes' } } },
    { name = '/unmute', help = 'Unmute a player', params = { { name = 'id', help = 'Player ID' } } },
}

local function newId()
    nextMsgId = nextMsgId + 1
    return nextMsgId
end

local function filter(text)
    if GetResourceState('profanity') ~= 'started' then return text end
    local ok, result = pcall(function() return exports.profanity:Filter(text) end)
    return ok and type(result) == 'string' and result or text
end

local function staffLabel(source)
    if GetResourceState('admin') ~= 'started' then return nil end
    local ok, label = pcall(function() return exports.admin:GetStaffLabel(source) end)
    return ok and type(label) == 'table' and label or nil
end

local function gangLabel(source)
    local gang = Player(source).state.gang
    return type(gang) == 'table' and gang.tag and { text = gang.tag, color = gang.color or '#2cb2c7' } or nil
end

local function basePayload(source, player, modeId, text)
    local style = chatStyle.resolve(source, player)
    return {
        id = newId(),
        userId = player.userId,
        authorId = player.userId,
        username = player.username,
        avatar = core:GetAvatar(player),
        modeId = modeId,
        text = text,
        message = text,
        nameColor = style.nameColor,
        textColor = style.textColor,
        chatTag = style.chatTag,
        gangLabel = gangLabel(source),
        staffLabel = staffLabel(source),
        timestamp = os.time() * 1000,
        time = os.date('%H:%M'),
    }
end

local function systemMessage(target, text)
    TriggerClientEvent('gamechat:addMessage', target, {
        id = newId(),
        userId = 0,
        username = 'System',
        modeId = 'global_chat',
        text = text,
        message = text,
        staffLabel = { text = 'SYSTEM', color = '#ef4444' },
        timestamp = os.time() * 1000,
    })
end

--- Ranked party for `source`: { id, members = { src... } } or nil.
local function partyOf(source)
    if GetResourceState('ranked') ~= 'started' then return nil end
    local ok, party = pcall(function() return exports.ranked:GetPlayerParty(source) end)
    return ok and type(party) == 'table' and party or nil
end

--- Match info for `source`: { matchId, team, teamMembers = {}, members = {} } or nil.
local function matchOf(source)
    for _, resource in ipairs({ 'ranked', 'hopouts', 'gamemodes' }) do
        if GetResourceState(resource) == 'started' then
            local ok, match = pcall(function() return exports[resource]:GetPlayerMatchChat(source) end)
            if ok and type(match) == 'table' then return match end
        end
    end
    return nil
end

local function modesFor(source)
    local modes = { { id = 'global_chat', name = 'GLOBAL', label = 'GLOBAL' } }
    local match = matchOf(source)
    if match then
        modes[#modes + 1] = { id = 'game', name = 'GAME', label = 'GAME', scopeId = match.matchId }
        if match.team then
            modes[#modes + 1] = { id = 'team', name = 'TEAM', label = 'TEAM', scopeId = ('%s:%s'):format(match.matchId, match.team) }
        end
    end
    local party = partyOf(source)
    if party and party.members and #party.members > 1 then
        modes[#modes + 1] = { id = 'party', name = 'PARTY', label = 'PARTY', scopeId = party.id }
    end
    local bucket = GetPlayerRoutingBucket(source)
    if bucket ~= 0 and not match then
        modes[#modes + 1] = { id = 'local_chat', name = 'LOCAL', label = 'LOCAL', scopeId = bucket }
    end
    -- In a match the game channel comes first so the input defaults to it.
    if match then
        table.sort(modes, function(a, b)
            local order = { game = 1, team = 2, party = 3, global_chat = 4, local_chat = 5 }
            return (order[a.id] or 9) < (order[b.id] or 9)
        end)
    end
    return modes
end

local function sendTo(targets, payload)
    for _, target in ipairs(targets) do
        TriggerClientEvent('gamechat:addMessage', target, payload)
    end
end

RegisterNetEvent('gamechat:server:messageRequest', function(data)
    local src = source
    local player = core:GetPlayer(src)
    if not player or type(data) ~= 'table' then return end

    if not Guard.rateLimit(src, 'chat', 4, 4000) then
        systemMessage(src, 'You are sending messages too quickly.')
        return
    end
    if mutedUntil[player.identifier] and os.time() < mutedUntil[player.identifier] then
        systemMessage(src, ('You are muted for %s more seconds.'):format(mutedUntil[player.identifier] - os.time()))
        return
    end

    local text = Guard.text(data.text, 1, MAX_LENGTH)
    if not text or text:sub(1, 1) == '/' then return end
    text = filter(text)

    local modeId = type(data.modeId) == 'string' and data.modeId or 'global_chat'
    local payload = basePayload(src, player, modeId, text)

    if modeId == 'party' then
        local party = partyOf(src)
        if not party or not party.members then return systemMessage(src, 'You are not in a party.') end
        payload.scopeId = party.id
        sendTo(party.members, payload)
    elseif modeId == 'game' or modeId == 'team' then
        local match = matchOf(src)
        if not match then return systemMessage(src, 'You are not in a match.') end
        if modeId == 'team' then
            if not match.team then return end
            payload.scopeId = ('%s:%s'):format(match.matchId, match.team)
            sendTo(match.teamMembers or { src }, payload)
        else
            payload.scopeId = match.matchId
            sendTo(match.members or { src }, payload)
        end
    elseif modeId == 'local_chat' then
        local bucket = GetPlayerRoutingBucket(src)
        payload.scopeId = bucket
        for _, playerId in ipairs(GetPlayers()) do
            local target = tonumber(playerId)
            if GetPlayerRoutingBucket(target) == bucket then
                TriggerClientEvent('gamechat:addMessage', target, payload)
            end
        end
    else
        payload.modeId = 'global_chat'
        TriggerClientEvent('gamechat:addMessage', -1, payload)
    end
end)

local function isBlocked(identifierA, identifierB)
    return MySQL.scalar.await([[
        SELECT 1 FROM user_blocks WHERE (identifier = ? AND blocked_identifier = ?) OR (identifier = ? AND blocked_identifier = ?) LIMIT 1
    ]], { identifierA, identifierB, identifierB, identifierA }) ~= nil
end

lib.callback.register('gamechat:server:sendDirectMessage', function(source, data)
    local player = core:GetPlayer(source)
    if not player then return { success = false, message = 'Player not loaded.' } end
    if type(data) ~= 'table' then return { success = false, message = 'Invalid message.' } end
    if not Guard.rateLimit(source, 'dm', 5, 5000) then return { success = false, message = 'You are sending messages too quickly.' } end
    if mutedUntil[player.identifier] and os.time() < mutedUntil[player.identifier] then
        return { success = false, message = 'You are muted.' }
    end
    local text = Guard.text(data.text, 1, MAX_LENGTH)
    if not text then return { success = false, message = 'Messages are 1-256 characters.' } end
    local target = core:GetPlayerByUserId(data.userId)
    if not target then return { success = false, message = 'That player is offline.' } end
    if target.identifier == player.identifier then return { success = false, message = 'You cannot message yourself.' } end
    if isBlocked(player.identifier, target.identifier) then return { success = false, message = 'You cannot message this player.' } end

    text = filter(text)
    local payload = basePayload(source, player, 'whisper', text)
    payload.whisperPeerId = player.userId
    payload.whisperPeerUsername = player.username
    payload.whisperPeerAvatar = core:GetAvatar(player)
    payload.whisperDirection = 'from'
    TriggerClientEvent('gamechat:addMessage', target.source, payload)

    local echo = {}
    for k, v in pairs(payload) do echo[k] = v end
    echo.id = newId()
    echo.whisperPeerId = target.userId
    echo.whisperPeerUsername = target.username
    echo.whisperPeerAvatar = core:GetAvatar(target)
    echo.whisperDirection = 'to'
    TriggerClientEvent('gamechat:addMessage', source, echo)
    return { success = true, message = 'Message sent.' }
end)

local function suggestionsFor(source)
    local list = {}
    for _, s in ipairs(defaultSuggestions) do list[#list + 1] = s end
    if Guard.isStaff(source) then
        for _, s in ipairs(staffSuggestions) do list[#list + 1] = s end
    end
    return list
end

lib.callback.register('gamechat:server:getAllowedModes', function(source)
    if not Guard.rateLimit(source, 'chatModes', 10, 5000) then return nil end
    return modesFor(source)
end)

RegisterNetEvent('core:server:onPlayerLoadedInternal', function()
    local src = source
    SetTimeout(1500, function()
        if GetPlayerPing(src) > 0 then
            TriggerClientEvent('gamechat:addSuggestions', src, suggestionsFor(src))
        end
    end)
end)

RegisterCommand('mute', function(source, args)
    if not Guard.hasPermission(source, 'admin.mute') then return end
    local target = core:GetPlayer(tonumber(args[1]))
    local minutes = Guard.toInt(args[2] or 10, 1, 10080) or 10
    if not target then return end
    mutedUntil[target.identifier] = os.time() + minutes * 60
    systemMessage(target.source, ('You have been muted for %s minutes.'):format(minutes))
    if source > 0 then core:Notify(source, 'success', ('%s muted for %s minutes.'):format(target.username, minutes)) end
end, false)

RegisterCommand('unmute', function(source, args)
    if not Guard.hasPermission(source, 'admin.mute') then return end
    local target = core:GetPlayer(tonumber(args[1]))
    if not target then return end
    mutedUntil[target.identifier] = nil
    systemMessage(target.source, 'You have been unmuted.')
end, false)

exports('MutePlayer', function(source, minutes)
    local player = core:GetPlayer(source)
    if not player then return false end
    mutedUntil[player.identifier] = os.time() + (tonumber(minutes) or 10) * 60
    return true
end)

exports('SendSystemMessage', function(target, text)
    if type(text) == 'string' then systemMessage(target, text) end
end)
