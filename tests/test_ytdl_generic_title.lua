package.path = os.getenv("TP_TESTS") .. "/support/?.lua;" .. package.path
local h = require("harness")

local log = h.capture_log("debug")

local URL = "https://example.invalid/"

h.setup{opts = {range = -1}, entries = {
    h.fixture("titled-1.mkv"),
    URL .. "private/1",
    URL .. "video/2",
    URL .. "bot/3",
    URL .. "bot/4",
}}

local BOT_CHECK = "] yt-dlp WARNING: [youtube] Sign in to confirm you're not a bot."

h.wait_idle(function()
    -- The fake answers `private/*` and `bot/*` with yt-dlp's generic `<extractor> video #<id>` title,
    -- after a warning with the reason.
    h.expect_eq(h.title(1), nil, "title of index 1")
    h.expect_eq(h.title(2), "Remote 2", "title of index 2")
    h.expect_eq(h.title(3), nil, "title of index 3")
    h.expect_eq(h.title(4), nil, "title of index 4")
    for _, path in ipairs{"private/1", "bot/3", "bot/4"} do
        h.expect_eq(h.count_log(log, "v", "no title for " .. URL .. path), 1, "no-title lines of " .. path)
    end
    -- The extractor's warnings are logged once per run, and other warnings not at all.
    h.expect_eq(h.count_log(log, "v", "] yt-dlp WARNING: [example:private] 1: Private video"), 1,
        "private-video lines")
    h.expect_eq(h.count_log(log, "v", BOT_CHECK), 1, "bot-check lines")
    h.expect_eq(h.count_log(log, nil, "Extractor failed to obtain"), 0, "generic-title warning lines")
    h.expect_eq(h.count_log(log, "warn", "not a bot"), 1, "bot-check warnings")

    -- The bot check is warned about once per session, not once per run.
    mp.commandv("loadfile", URL .. "bot/5", "append")
    h.wait_idle(function()
        h.expect_eq(h.count_log(log, "v", BOT_CHECK), 2, "bot-check lines after a second run")
        h.expect_eq(h.count_log(log, "warn", "not a bot"), 1, "bot-check warnings after a second run")
        h.pass()
    end)
end)
