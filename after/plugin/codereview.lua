-- TLDR:
-- :GitReview - show commits since master/main merge-base.
-- :GitReview! - convert the current window to code review diff against merge-base,
-- includes uncommitted changes as well.
-- <leader>gf on the hunk takes you to the file in a right split
-- :Er - back to git root
-- ]f and [f to do next file & previous file
-- ]cc and [c to do next change & previous change
-- :GitComment [msg] - append review comment for selected line(s) or file to git_comments.md

local function open_review_panel(branch, cmd_fn)
    local function merge_base(ref)
        local r = vim.system({ "git", "merge-base", ref, "HEAD" }, { text = true }):wait()
        if r.code == 0 then
            return (r.stdout or ""):gsub("%s+$", "")
        end
    end

    local mb
    if branch ~= "" then
        mb = merge_base(branch)
    else
        mb = merge_base("master") or merge_base("main")
    end

    if not mb or mb == "" then
        vim.notify("GitReview: no merge-base found; showing HEAD changes", vim.log.levels.WARN)
        mb = "HEAD"
    end

    local prev_win = vim.api.nvim_get_current_win()
    local prev_tab = vim.api.nvim_get_current_tabpage()

    vim.cmd(cmd_fn(mb))

    -- If Fugitive opened a new window, close the old one
    if vim.api.nvim_get_current_tabpage() == prev_tab then
        local cur_win = vim.api.nvim_get_current_win()
        if cur_win ~= prev_win and vim.api.nvim_win_is_valid(prev_win) then
            vim.api.nvim_win_close(prev_win, true)
        end
    end
end

-- Command to review commits against merge-base, or diffs with bang. Occupies the whole window closing the base pane.
vim.api.nvim_create_user_command("GitReview", function(opts)
    open_review_panel(opts.args, function(base)
        if opts.bang then
            return "Git diff " .. base
        end
        return "Git log " .. base .. "..HEAD"
    end)
end, { nargs = "*", bang = true, desc = "Code review commits vs master/main or custom branch; use ! for diff" })

-- Command to compare commits against merge-base to review code. Occupies the whole window closing the base pane.
vim.api.nvim_create_user_command("Log", function(opts)
    open_review_panel(opts.args, function(base)
        return "Git log " .. base .. "..HEAD"
    end)
end, { nargs = "*", desc = "Code review commits vs master/main or custom branch" })

-- Opens the window on the right if it exists, if not makes a new one
local function open_right_or_vsplit(cmd)
    local cur = vim.api.nvim_get_current_win()
    local cur_pos = vim.api.nvim_win_get_position(cur)

    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if win ~= cur then
            local pos = vim.api.nvim_win_get_position(win)
            if pos[1] == cur_pos[1] and pos[2] > cur_pos[2] then
                vim.api.nvim_set_current_win(win)
                vim.cmd(cmd)
                return
            end
        end
    end
    vim.cmd("rightbelow " .. cmd:gsub("^edit", "vsplit", 1))
    vim.cmd("vertical resize " .. math.floor(vim.o.columns * 0.6))
end

-- Some sorcery to jump from a fugitive diff to the actual file
local function resolve_diff_location(buf, line1, line2)
    local function getline(i)
        return vim.api.nvim_buf_get_lines(buf, i - 1, i, false)[1]
    end

    local path, hunk_line, new_start

    -- Search upwards for hunk header and diff header
    for i = line1, 1, -1 do
        local l = getline(i)
        if not l then break end

        if not hunk_line and not path then
            local ns = l:match("^@@ %-%d+,?%d* %+(%d+),?%d* @@")
            if ns then
                hunk_line = i
                new_start = tonumber(ns)
            end
        end

        if not path then
            path = l:match("^diff %-%-git a/.- b/(.+)$")
        end

        if path and hunk_line then break end
    end

    if not path then return nil end
    if not hunk_line or line1 < hunk_line then
        return { path = path }
    end

    local min_line, max_line
    local function record(lnum)
        if not min_line or lnum < min_line then min_line = lnum end
        if not max_line or lnum > max_line then max_line = lnum end
    end

    if line1 == hunk_line then
        record(new_start)
    end

    local new_line = new_start
    for i = hunk_line + 1, line2 do
        local l = getline(i) or ""
        local c = l:sub(1, 1)

        if c == " " or c == "+" then
            if i >= line1 then record(new_line) end
            new_line = new_line + 1
        elseif c == "-" then
            if i >= line1 then record(new_line) end
        elseif l:match("^@@") then
            if i >= line1 then record(new_start) end
        end
    end

    return {
        path = path,
        start_line = min_line,
        end_line = max_line,
    }
end

local function resolve_comment_target(buf, opts)
    local has_range = opts.range > 0
    local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
    local line1 = has_range and opts.line1 or cursor_line
    local line2 = has_range and opts.line2 or cursor_line

    local buf_name = vim.api.nvim_buf_get_name(buf)
    local fug_path = buf_name:match("^fugitive://.-/%.git//[^/]+/(.+)$")
    if fug_path then
        local target = { path = fug_path }
        if has_range then
            target.start_line = line1
            target.end_line = line2
        end
        return target
    end

    local diff_loc = resolve_diff_location(buf, line1, line2)
    if diff_loc then
        if not has_range then
            diff_loc.start_line = nil
            diff_loc.end_line = nil
        end
        return diff_loc
    end

    if buf_name == "" or vim.bo[buf].buftype ~= "" or vim.startswith(buf_name, "fugitive://") then
        return nil, "GitComment: no file or diff found in current buffer"
    end

    local target = { path = vim.fn.expand("%:.") }
    if has_range then
        target.start_line = line1
        target.end_line = line2
    end
    return target
end

local function append_git_comment(target, comment)
    local header = "@" .. target.path
    if target.start_line then
        if target.end_line and target.end_line ~= target.start_line then
            header = ("%s:%d-%d"):format(header, target.start_line, target.end_line)
        else
            header = ("%s:%d"):format(header, target.start_line)
        end
    end

    local comments_file = "git_comments.md"
    local existing = {}
    if vim.uv.fs_stat(comments_file) then
        local ok, lines = pcall(vim.fn.readfile, comments_file)
        if ok and type(lines) == "table" then
            existing = lines
        end
    end

    -- Trim trailing empty lines before adding a single blank separator
    while #existing > 0 and existing[#existing] == "" do
        table.remove(existing)
    end
    if #existing > 0 then
        table.insert(existing, "")
    end

    local first = true
    for line in (comment .. "\n"):gmatch("(.-)\n") do
        if first then
            table.insert(existing, header .. " - " .. line)
            first = false
        else
            table.insert(existing, line)
        end
    end

    vim.fn.writefile(existing, comments_file)
    vim.notify("GitComment: saved " .. header .. " to git_comments.md", vim.log.levels.INFO)
end

vim.api.nvim_create_user_command("GitComment", function(opts)
    local buf = vim.api.nvim_get_current_buf()
    local target, err = resolve_comment_target(buf, opts)
    if not target then
        vim.notify(err, vim.log.levels.WARN)
        return
    end

    local comment = vim.trim(opts.args or "")
    if comment ~= "" then
        append_git_comment(target, comment)
        return
    end

    vim.ui.input({ prompt = "GitComment: " }, function(input)
        local text = vim.trim(input or "")
        if text == "" then return end
        append_git_comment(target, text)
    end)
end, {
    nargs = "*",
    range = true,
    desc = "Append a code review comment to git_comments.md",
})

vim.keymap.set("n", "<leader>gf", function()
    local buf = vim.api.nvim_get_current_buf()
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    local loc = resolve_diff_location(buf, cur, cur)
    if not loc then return end
    if not loc.start_line then
        vim.cmd("edit " .. vim.fn.fnameescape(loc.path))
        return
    end
    open_right_or_vsplit(("edit +%d %s"):format(math.max(1, loc.start_line), vim.fn.fnameescape(loc.path)))
end, { silent = true })

vim.keymap.set("n", "]f", function()
    vim.fn.search("^diff --git", "W")
end, { desc = "Next file in diff" })

vim.keymap.set("n", "[f", function()
    vim.fn.search("^diff --git", "bW")
end, { desc = "Previous file in diff" })
