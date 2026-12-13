package.path = os.getenv("TP_TESTS") .. "/support/?.lua;" .. package.path
local h = require("harness")

local log = h.capture_log("debug")

local URL = "https://example.invalid/"

h.setup{opts = {range = -1}, entries = {
    h.fixture("titled-1.mkv"),
    URL .. "video/1",
    URL .. "crash/2",
    URL .. "video/3",
}}

h.wait_idle(function()
    -- The fake exits at `crash/*` after a warning, so `crash/2` and `video/3` have no output line.
    -- Their reason is the first stderr line that is not a warning.
    h.expect_eq(h.title(1), "Remote 1", "title of index 1")
    local reason = ": exit status 1: ERROR: [generic] 2: crashed"
    h.expect_eq(h.count_log(log, "v", "failed " .. URL .. "crash/2" .. reason), 1, "failed lines of crash/2")
    h.expect_eq(h.count_log(log, "v", "failed " .. URL .. "video/3" .. reason), 1, "failed lines of video/3")
    h.pass()
end)
