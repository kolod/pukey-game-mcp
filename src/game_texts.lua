-- Texts drawn by the game itself, used only to recognise its screens and buttons.
-- Each entry lists the known translations. All of them are tried, so no language setting is
-- needed. Case and extra whitespace are ignored; otherwise the whole text has to match.
return {
    -- Confirmation button of common dialogs and tutorials.
    ok = {"OK", "确定", "确认"},
    -- Right-hand button of a drink offer.
    lock_in = {"就是它了", "Lock In"},
    -- Right-hand button of a rule offer.
    accept = {"接受", "Accept"},
    -- Room interaction that starts a conversation with the bartender.
    talk = {"交谈", "Talk", "話す"},
    -- Room interaction that leads back to the bar, for example after a draw.
    return_to_bar = {"返回吧台", "Return to the Bar", "バーへ戻る"},
    -- Note on a card that cannot be played; dropped from the card preview.
    -- TODO: add the English text once it has been seen in the game.
    card_unusable = {"无法使用"},
    -- Editor placeholder left in the second rule label when there is no second rule.
    -- TODO: add the English text once it has been seen in the game.
    empty_label = {"文本块"},
}
