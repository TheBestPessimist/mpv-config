local function trimWhitespaceAndNewlines(text)
    return text:match("^%s*(.-)%s*$")
end

local function removeSurroundingQuotes(text)
    return text:match('^"(.*)"$') or text
end

mp.add_key_binding(nil, "open", function()
    local clipboardText = mp.get_property("clipboard/text", "")
    local pathOrUrl = trimWhitespaceAndNewlines(removeSurroundingQuotes(trimWhitespaceAndNewlines(clipboardText)))

    if pathOrUrl == "" then
        mp.osd_message("Clipboard has no text")
        return
    end

    mp.commandv("loadfile", pathOrUrl, "replace")
    mp.osd_message("Opening " .. pathOrUrl)
end)
