-- Copyright (c) 2026 FichteFoll <fichtefoll2@googlemail.com>
-- SPDX-License-Identifier: MIT

-- Resolves titles of remote URLs with yt-dlp,
-- found and invoked the way mpv's ytdl_hook does it.

local msg = require("mp.msg")
local utils = require("mp.utils")

local ytdl = {}

-- Unlike ytdl_hook, without youtube-dl,
-- which rejects `--ignore-no-formats-error` and `--extractor-args`.
local DEFAULT_PATHS = {"yt-dlp", "yt-dlp_x86"}

-- What `default` in `ytdl_extractor_args` expands to.
-- Only the title is needed, so these skip the YouTube requests that only serve
-- formats and other metadata.
-- Measured with yt-dlp 2026.12.12 for one watch URL, without cookies:
--   no extractor args                                  2.9-3.2 s
--   skip=hls,dash,translated_subs                      2.6-2.9 s
--   + player_skip=js, which skips the JS challenge     2.0-2.4 s
--   + player_skip=configs                              1.7-1.8 s
--   + player_skip=initial_data, the `next` request     1.6-2.0 s
-- The title comes from the player response.
-- `initial_data` only adds metadata such as the heatmap, chapters and the channel.
-- The webpage is not skipped:
-- without it, YouTube answers the player request with "Sign in to confirm you're not a bot".
-- Then only the `next` request yields a title, the localized one instead of the original,
-- and with `initial_data` skipped as well, only yt-dlp's generic title remains.
-- Thumbnails cost nothing, because their URLs are built from templates.
-- Pinning `player_client` saved another 0.2 s,
-- but yt-dlp rotates the clients that work too often for a default.
-- With `--ignore-no-formats-error`, age-gated, members-only, geo-blocked,
-- ended-live and upcoming videos still yield their titles,
-- while private, removed and non-existent ones yield yt-dlp's generic title.
-- yt-dlp keeps only the last `--extractor-args` per extractor key,
-- so a `youtube:` entry in `ytdl-raw-options` replaces this one.
local DEFAULT_EXTRACTOR_ARGS = {
    "youtube:player_skip=configs,js,initial_data;skip=hls,dash,translated_subs",
}

-- Candidates whose run failed because they could not be started.
---@type table<string, true>
local missing = {}

-- Whether the absence of every candidate has been warned about since one was last found.
local warned_none = false

-- Whether YouTube's bot check has been warned about in this session.
local warned_bot_check = false

---@return boolean
local function is_windows()
    return mp.get_property_native("platform") == "windows"
end

---Read `ytdl_path` from ytdl_hook's config file,
---with the same line rules as `mp.options`.
---@return string?
local function ytdl_path_from_conf()
    local conf = mp.find_config_file("script-opts/ytdl_hook.conf")
    local f = conf and io.open(conf, "r")
    if not f then
        return nil
    end
    local value
    for line in f:lines() do
        line = line:gsub("\r$", "")
        if line:sub(1, 1) ~= "#" then
            local v = line:match("^ytdl_path=(.*)$")
            if v then
                value = v
            end
        end
    end
    f:close()
    return value
end

---ytdl_hook's `ytdl_path` option, read anew on each call,
---so that changes to `script-opts` apply.
---`options.read_options` is not used for this,
---because it warns about every other ytdl_hook option the user has set.
---@return string
local function ytdl_path_option()
    local script_opts = mp.get_property_native("options/script-opts", {})
    return script_opts["ytdl_hook-ytdl_path"] or ytdl_path_from_conf() or ""
end

---@return string[]
local function candidates()
    local separator = is_windows() and ";" or ":"
    ---@type string[]
    local paths = {}
    for path in ytdl_path_option():gmatch("[^" .. separator .. "]+") do
        paths[#paths + 1] = path
    end
    if #paths == 0 then
        return DEFAULT_PATHS
    end
    return paths
end

---@return string? executable nil when every candidate is known to be missing
local function executable()
    -- Read natively: `mp.get_property` formats `user-data` values as JSON, so strings come quoted.
    local hook_path = mp.get_property_native("user-data/mpv/ytdl/path", "")
    if type(hook_path) == "string" and hook_path ~= "" and not missing[hook_path] then
        return hook_path
    end

    -- Like ytdl_hook: per candidate, prefer a copy in the config directories over the bare name.
    for _, path in ipairs(candidates()) do
        local suffix = (is_windows() and not path:lower():match("%.exe$")) and ".exe" or ""
        local exe = mp.find_config_file(path .. suffix) or path
        if not missing[exe] then
            return exe
        end
    end
    return nil
end

---@param data any parsed JSON of one URL
---@return string?
local function title_of(data)
    -- For `_type == "playlist"`, the playlist's title is used unchanged.
    if type(data) ~= "table" or type(data.title) ~= "string" or data.title == "" then
        return nil
    end
    -- yt-dlp's generic title, which `--ignore-no-formats-error` lets through.
    if type(data.extractor) == "string" and type(data.id) == "string"
        and data.title == (data.extractor:gsub(":", "-")) .. " video #" .. data.id then
        return nil
    end
    return data.title
end

---@param text string
---@return string[] lines without a trailing `\r`, empty lines dropped
local function lines_of(text)
    ---@type string[]
    local lines = {}
    for line in text:gmatch("[^\n]+") do
        line = line:gsub("\r$", "")
        if line ~= "" then
            lines[#lines + 1] = line
        end
    end
    return lines
end

---Match the output of one `-J` run to its URLs.
---With several URLs, `-J` prints one line per URL in input order, with `null` for a failure,
---and flushes each line, so a run killed by the timeout keeps its finished lines.
---yt-dlp exits with status 1 if any URL failed, so the status says nothing about a single URL.
---yt-dlp's warnings name no URL, so the extractor's own ones, such as YouTube's bot check,
---are kept for the whole run instead of being matched to a URL.
---@param keys string[]
---@param stdout string
---@param stderr string
---@return RunOutcome outcome keys without a usable line are left out
local function outcome_of(keys, stdout, stderr)
    ---@type string[]
    local errors = {}
    ---@type string[]
    local notes = {}
    ---@type table<string, true>
    local noted = {}
    ---@type string?
    local first_non_warning
    for _, line in ipairs(lines_of(stderr)) do
        if line:find("^WARNING: %[") then
            if not noted[line] then
                noted[line] = true
                notes[#notes + 1] = "yt-dlp " .. line
            end
        elseif not line:find("^WARNING:") then
            if line:find("^ERROR:") then
                errors[#errors + 1] = line
            end
            first_non_warning = first_non_warning or line
        end
    end
    -- The n-th `null` line takes the n-th `ERROR:` line, which is best-effort and only affects logging.
    local next_error = 1
    ---@type table<string, KeyOutcome>
    local outcomes = {}
    for i, line in ipairs(lines_of(stdout)) do
        local key = keys[i]
        if not key then
            break
        end
        if line == "null" then
            if errors[next_error] then
                outcomes[key] = {detail = errors[next_error]}
                next_error = next_error + 1
            end
        else
            -- A line that does not parse, such as one truncated by a kill, fails with the run's reason.
            local data = utils.parse_json(line)
            if type(data) == "table" then
                outcomes[key] = {title = title_of(data)}
            end
        end
    end
    -- With warnings enabled, the first stderr line is no longer the one that explains a failure.
    return {keys = outcomes, detail = first_non_warning, notes = notes}
end

---Warn once per session when YouTube's bot check keeps titles from being resolved.
---@param outcome RunOutcome
local function warn_bot_check(outcome)
    if warned_bot_check then
        return
    end
    for _, note in ipairs(outcome.notes or {}) do
        if note:find("not a bot", 1, true) then
            msg.warn("YouTube asks to sign in to confirm that yt-dlp is not a bot, so its titles are not resolved; "
                .. "yt-dlp's FAQ explains how to pass cookies, for example through ytdl-raw-options")
            warned_bot_check = true
            return
        end
    end
end

---Batching saves the startup of about 0.5 s of CPU per process,
---while yt-dlp resolves the URLs of one process one after another.
---@param exe string
---@param base_args string[] the arguments before `--`
---@param batch_size integer
---@return Runner
local function runner(exe, base_args, batch_size)
    return {
        batch_size = batch_size,
        args = function(keys)
            -- Copied, because `base_args` is shared by every run of this runner.
            -- Not via `table.unpack`, which LuaJIT lacks.
            local args = {}
            for i, arg in ipairs(base_args) do
                args[i] = arg
            end
            args[#args + 1] = "--"
            for _, key in ipairs(keys) do
                args[#args + 1] = (key:gsub("^ytdl://", ""))
            end
            return args
        end,
        parse = function(keys, stdout, result)
            -- Each retry memoizes one more candidate as missing, so retries are bounded.
            if result.error_string == "init" then
                msg.verbose("yt-dlp candidate " .. exe .. " could not be started; trying the next one")
                missing[exe] = true
                return {retry = true}
            end
            local outcome = outcome_of(keys, stdout, result.stderr or "")
            warn_bot_check(outcome)
            return outcome
        end,
    }
end

---Append `--extractor-args <entry>` to `args` for every entry of `value`,
---expanding the token `default` to `DEFAULT_EXTRACTOR_ARGS`.
---@param args string[]
---@param value string whitespace-separated `IE_KEY:ARGS` entries
local function append_extractor_args(args, value)
    for token in value:gmatch("%S+") do
        local entries = token == "default" and DEFAULT_EXTRACTOR_ARGS or {token}
        for _, entry in ipairs(entries) do
            args[#args + 1] = "--extractor-args"
            args[#args + 1] = entry
        end
    end
end

---Whether `filename` is a URL that ytdl_hook would handle.
---@param filename string
---@return boolean
function ytdl.matches(filename)
    local is_url = filename:find("^https?://") ~= nil or filename:find("^ytdl://") ~= nil
    return is_url and mp.get_property_bool("ytdl") == true
end

---Look up the executable and build the URL-independent arguments once, for one scheduling pass.
---@param opts Options
---@return JobFactory
function ytdl.prepare(opts)
    local exe = executable()
    msg.debug("yt-dlp executable: " .. (exe or "none left to try"))
    if not exe then
        if not warned_none then
            msg.warn("no yt-dlp executable can be started; skipping remote entries")
            warned_none = true
        end
        return function() return nil end
    end
    warned_none = false
    -- Format and subtitle arguments are omitted, because only the title is needed.
    -- `--ignore-no-formats-error` yields the title of a video without playable formats,
    -- such as an age-gated, members-only, geo-blocked or upcoming one,
    -- and of one whose formats all need the JS challenge that `player_skip=js` skips.
    -- The extractor args come before the raw options,
    -- so that an `extractor-args` raw option for the same extractor wins.
    -- Warnings are kept, because they explain generic titles, such as YouTube's bot check.
    local base_args = {exe, "--flat-playlist", "--no-playlist", "-J",
        "--ignore-no-formats-error"}
    append_extractor_args(base_args, opts.ytdl_extractor_args)
    local raw_options = mp.get_property_native("options/ytdl-raw-options", {})
    for key, value in pairs(raw_options) do
        base_args[#base_args + 1] = "--" .. key
        -- ytdl_hook passes an empty value only for `proxy`.
        if value ~= "" or key == "proxy" then
            base_args[#base_args + 1] = value
        end
    end
    local job_runner = runner(exe, base_args, math.max(1, opts.ytdl_batch_size))
    return function(filename) return {key = filename, runner = job_runner} end
end

return ytdl
