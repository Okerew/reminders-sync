local M = {}

local REMINDERS_DIR = vim.fn.expand("$HOME/.reminders")
local REMINDERS_BIN = "reminders"

-- Each list maps to a file: $HOME/.reminders/<ListName>.md
-- File format:
--
--   # ListName
--
--   - [ ] Buy milk
--   - [x] Write README
--     > Remember to include the installation section
--     > (second line of note)
--   - [ ] Go to the grocery store ! 2026-05-01 09:00
--   - [ ] Something vague ! tomorrow 9am
--
-- Lines indented with two spaces and starting with "> " are note
-- lines belonging to the reminder directly above them.
--
-- A due date is written at the end of the title line after " ! ".
-- The value is passed verbatim to --due-date so natural strings like
-- "tomorrow 9am" or "2026-05-01 09:00" both work.

local function ensure_dir()
    if vim.fn.isdirectory(REMINDERS_DIR) == 0 then
        vim.fn.mkdir(REMINDERS_DIR, "p")
    end
end

local function list_file(list_name)
    local safe = list_name:gsub("[/\\]", "_")
    return REMINDERS_DIR .. "/" .. safe .. ".md"
end

local function run(cmd)
    local handle = io.popen(cmd .. " 2>/dev/null")
    if not handle then return nil end
    local out = handle:read("*a")
    handle:close()
    return out
end

local function get_lists()
    local out = run(REMINDERS_BIN .. " show-lists")
    if not out then return {} end
    local lists = {}
    for line in out:gmatch("[^\n]+") do
        local name = line:match("^%s*(.-)%s*$")
        if name and name ~= "" then
            table.insert(lists, name)
        end
    end
    return lists
end

-- Returns { { title, notes, completed, externalId, dueDate } }
-- externalId is stable across sessions and is what we use as identity.
-- dueDate is an ISO-8601 string or "" when absent.
local function get_reminders(list_name)
    local items = {}

    local function fetch(extra_flags)
        local cmd = REMINDERS_BIN
            .. " show "
            .. vim.fn.shellescape(list_name)
            .. " --format json"
            .. (extra_flags or "")
        local out = run(cmd)
        if not out or out == "" then return end
        local ok, parsed = pcall(vim.fn.json_decode, out)
        if not ok or type(parsed) ~= "table" then return end
        for _, r in ipairs(parsed) do
            table.insert(items, {
                title      = r.title or "",
                notes      = r.notes or "",
                completed  = extra_flags ~= nil,
                externalId = r.externalId or r.id or "",
                dueDate    = r.dueDate or "",
            })
        end
    end

    fetch()
    fetch(" --only-completed")
    return items
end

-- Get the numeric display index of a reminder by externalId so we can
-- pass it to delete/complete/edit. Returns nil if not found.
local function get_index_by_id(list_name, ext_id, only_completed)
    local flag = only_completed and " --only-completed" or ""
    local out = run(
        REMINDERS_BIN
        .. " show "
        .. vim.fn.shellescape(list_name)
        .. " --format json"
        .. flag
    )
    if not out or out == "" then return nil end
    local ok, parsed = pcall(vim.fn.json_decode, out)
    if not ok or type(parsed) ~= "table" then return nil end

    -- The plain-text show gives us positional indices; json gives us ids.
    -- We match by position in the json array -> same position in plain text.
    local plain = run(
        REMINDERS_BIN
        .. " show "
        .. vim.fn.shellescape(list_name)
        .. flag
    )
    if not plain then return nil end
    local plain_indices = {}
    for line in plain:gmatch("[^\n]+") do
        local idx = line:match("^(%d+):")
        if idx then
            table.insert(plain_indices, tonumber(idx))
        end
    end

    for pos, r in ipairs(parsed) do
        local rid = r.externalId or r.id or ""
        if rid == ext_id then
            return plain_indices[pos]
        end
    end
    return nil
end

-- Normalise a dueDate coming from the CLI JSON into something stable
-- enough for diffing. The CLI returns strings like
-- "2025-06-01T09:00:00+02:00"; we strip sub-minute parts so that a
-- round-trip through the file doesn't cause a spurious edit on every push.
local function normalise_due(raw)
    if not raw or raw == "" then return "" end
    -- Keep YYYY-MM-DDTHH:MM, drop seconds / timezone
    return raw:match("^(%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d)") or raw
end

local function write_list_file(list_name, items)
    local path = list_file(list_name)
    local lines = { "# " .. list_name, "" }
    for _, item in ipairs(items) do
        local box = item.completed and "[x]" or "[ ]"
        local due = ""
        if item.dueDate and item.dueDate ~= "" then
            -- Store the normalised form so round-trips stay clean
            due = " ! " .. normalise_due(item.dueDate)
        end
        table.insert(lines, "- " .. box .. " " .. item.title .. due)
        if item.notes and item.notes ~= "" then
            for note_line in (item.notes .. "\n"):gmatch("([^\n]*)\n") do
                table.insert(lines, "  > " .. note_line)
            end
        end
    end
    local f = io.open(path, "w")
    if not f then
        vim.notify(
            "[reminders-sync] Cannot write " .. path,
            vim.log.levels.ERROR
        )
        return
    end
    f:write(table.concat(lines, "\n") .. "\n")
    f:close()

    -- Reload any buffer that has this file open so edits are visible
    -- without the user having to :e manually.
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) then
            local buf_name = vim.api.nvim_buf_get_name(buf)
            if buf_name == path then
                vim.api.nvim_buf_call(buf, function()
                    vim.cmd("silent! checktime")
                end)
            end
        end
    end
end

-- Parse a .md file -> { { title, notes, completed, dueDate } }
local function read_list_file(path)
    local items = {}
    local f = io.open(path, "r")
    if not f then return items end
    local current = nil
    for line in f:lines() do
        local completed, rest =
            line:match("^%s*%-%s+%[([x ])%]%s+(.*)")
        if rest then
            -- Split title and optional due date on " ! "
            local title, due = rest:match("^(.-)%s+!%s+(.+)$")
            if not title then
                title = rest
                due   = ""
            end
            current = {
                title     = title:match("^%s*(.-)%s*$"),
                notes     = "",
                completed = completed == "x",
                dueDate   = due or "",
            }
            table.insert(items, current)
        else
            local note_line = line:match("^  > (.*)")
            if note_line and current then
                if current.notes == "" then
                    current.notes = note_line
                else
                    current.notes = current.notes .. "\n" .. note_line
                end
            end
        end
    end
    f:close()
    return items
end

local function find_index_by_title(list_name, title, only_completed)
    local flag = only_completed and " --only-completed" or ""
    local json_out = run(
        REMINDERS_BIN
        .. " show "
        .. vim.fn.shellescape(list_name)
        .. " --format json"
        .. flag
    )
    if not json_out or json_out == "" then return nil end
    local ok, parsed = pcall(vim.fn.json_decode, json_out)
    if not ok or type(parsed) ~= "table" then return nil end

    local plain = run(
        REMINDERS_BIN
        .. " show "
        .. vim.fn.shellescape(list_name)
        .. flag
    )
    if not plain then return nil end
    local plain_indices = {}
    for line in plain:gmatch("[^\n]+") do
        local idx = line:match("^(%d+):")
        if idx then
            table.insert(plain_indices, tonumber(idx))
        end
    end

    for pos, r in ipairs(parsed) do
        if (r.title or "") == title then
            return plain_indices[pos]
        end
    end
    return nil
end

-- Diff file_items vs live_items and only touch what actually changed.
-- Matching is done by title (closest stable identity we have without ids
-- in the file format). On conflict the file wins.
local function push_file(path)
    local list_name = vim.fn.fnamemodify(path, ":t:r")
    local file_items = read_list_file(path)
    local live_items = get_reminders(list_name)

    -- Index live items by title for O(1) lookup
    local live_by_title = {}
    for _, item in ipairs(live_items) do
        live_by_title[item.title] = item
    end
    local file_by_title = {}
    for _, item in ipairs(file_items) do
        file_by_title[item.title] = item
    end

    -- 1. Delete reminders that are in live but not in file
    for _, live in ipairs(live_items) do
        if not file_by_title[live.title] then
            local idx = get_index_by_id(
                list_name, live.externalId, live.completed
            )
            if idx then
                run(REMINDERS_BIN
                    .. " delete "
                    .. vim.fn.shellescape(list_name)
                    .. " " .. idx)
            end
        end
    end

    -- 2. Add reminders that are in file but not in live
    for _, fi in ipairs(file_items) do
        if not live_by_title[fi.title] then
            local add_cmd = REMINDERS_BIN
                .. " add "
                .. vim.fn.shellescape(list_name)
                .. " "
                .. vim.fn.shellescape(fi.title)
            if fi.notes and fi.notes ~= "" then
                add_cmd = add_cmd
                    .. " --notes "
                    .. vim.fn.shellescape(fi.notes)
            end
            if fi.dueDate and fi.dueDate ~= "" then
                add_cmd = add_cmd
                    .. " --due-date "
                    .. vim.fn.shellescape(fi.dueDate)
            end
            run(add_cmd)
            if fi.completed then
                -- Use JSON-based lookup so notes on adjacent items don't
                -- bleed; plain-text scraping was the source of the bug.
                local idx = find_index_by_title(list_name, fi.title, false)
                if idx then
                    run(REMINDERS_BIN
                        .. " complete "
                        .. vim.fn.shellescape(list_name)
                        .. " " .. idx)
                end
            end
        end
    end

    -- 3. For reminders present in both, sync completion state, notes, and due date only when they actually differ
    for _, fi in ipairs(file_items) do
        local live = live_by_title[fi.title]
        if live then
            if fi.completed ~= live.completed then
                local idx = get_index_by_id(
                    list_name, live.externalId, live.completed
                )
                if idx then
                    local verb = fi.completed
                        and " complete "
                        or " uncomplete "
                    run(REMINDERS_BIN
                        .. verb
                        .. vim.fn.shellescape(list_name)
                        .. " " .. idx)
                end
                live.completed = fi.completed
            end

            local live_notes = live.notes or ""
            local file_notes = fi.notes or ""
            local live_due   = normalise_due(live.dueDate or "")
            local file_due   = normalise_due(fi.dueDate or "")

            if file_notes ~= live_notes or file_due ~= live_due then
                local idx = get_index_by_id(
                    list_name, live.externalId, live.completed
                )
                if idx then
                    if file_due ~= live_due then
                        -- edit doesn't support --due-date so we
                        -- delete and re-add to change it
                        run(REMINDERS_BIN
                            .. " delete "
                            .. vim.fn.shellescape(list_name)
                            .. " " .. idx)
                        local add_cmd = REMINDERS_BIN
                            .. " add "
                            .. vim.fn.shellescape(list_name)
                            .. " "
                            .. vim.fn.shellescape(fi.title)
                        if file_notes ~= "" then
                            add_cmd = add_cmd
                                .. " --notes "
                                .. vim.fn.shellescape(file_notes)
                        end
                        if file_due ~= "" then
                            add_cmd = add_cmd
                                .. " --due-date "
                                .. vim.fn.shellescape(fi.dueDate)
                        end
                        run(add_cmd)
                        if fi.completed then
                            -- Same fix: use JSON title lookup, not plain
                            -- text scraping, to avoid notes bleed.
                            local new_idx = find_index_by_title(
                                list_name, fi.title, false
                            )
                            if new_idx then
                                run(REMINDERS_BIN
                                    .. " complete "
                                    .. vim.fn.shellescape(list_name)
                                    .. " " .. new_idx)
                            end
                        end
                    else
                        -- notes-only change, edit is fine here
                        run(REMINDERS_BIN
                            .. " edit "
                            .. vim.fn.shellescape(list_name)
                            .. " " .. idx
                            .. " "
                            .. vim.fn.shellescape(fi.title)
                            .. " --notes "
                            .. vim.fn.shellescape(file_notes))
                    end
                end
            end
        end
    end

    vim.notify(
        "[reminders-sync] Pushed '" .. list_name .. "'",
        vim.log.levels.INFO
    )
end

local function pull_all()
    ensure_dir()
    local lists = get_lists()
    for _, name in ipairs(lists) do
        local items = get_reminders(name)
        write_list_file(name, items)
    end
    vim.notify(
        "[reminders-sync] Pulled " .. #lists .. " list(s)",
        vim.log.levels.INFO
    )
end

local function setup_autosave_hook()
    vim.api.nvim_create_autocmd("BufWritePost", {
        pattern = REMINDERS_DIR .. "/*.md",
        callback = function(ev)
            push_file(ev.match)
        end,
        desc = "Push reminder file to macOS Reminders on save",
    })
end

function M.setup(opts)
    opts = opts or {}
    if opts.dir then
        REMINDERS_DIR = vim.fn.expand(opts.dir)
    end
    if opts.bin then
        REMINDERS_BIN = opts.bin
    end

    ensure_dir()
    setup_autosave_hook()

    vim.api.nvim_create_user_command("AppleRemindersSyncPull", function()
        pull_all()
    end, { desc = "Pull all macOS Reminders lists to .reminders/" })
end

return M
