exports('toggleChatVisibility', function(mode)
    if mode then
        exports.gamechat:setChatState(mode, false)
    else
        exports.gamechat:restoreChatState()
    end
end)
