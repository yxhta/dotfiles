-- Keys use tmux/tmux.conf's ctrl+s prefix. Unlike tmux, prefix shift+hjkl moves panes,
-- and resizing lives in the resize mode (prefix r).
local terminal = "com.superlogical.terminal"
local dirs = {
  { "h", "left" },
  { "j", "down" },
  { "k", "up" },
  { "l", "right" },
}

-- Rex API calls return nil and a message on failure; raise it so the action reports it.
local function must(value, err)
  if err ~= nil then
    error(err, 0)
  end
  return value
end

-- process, not pwd: pwd is empty unless the program reports it (OSC 7).
local function caller_cwd(ctx)
  local p = rex.block.call(terminal, "process", { block_id = ctx.block_id })
  return p and p.foreground and p.foreground.cwd
end

-- Opens a focused floating terminal in the calling pane's directory, like tmux display-popup,
-- and returns to the calling pane when the command exits; Rex otherwise focuses a neighbor.
local function float(name, title, command)
  rex.action({
    name = name,
    title = title,
    run = function(ctx)
      -- trap: closing the pane (cmd+w) sends HUP; || true: a failing command keeps the float open.
      local script = 'back() { rex focus "$0" || true; }; trap "back; exit" HUP TERM; "$@"; back'
      local options = { cwd = caller_cwd(ctx), command = { "sh", "-c", script, ctx.block_id, unpack(command) } }
      local layer = must(rex.session.new_layer({
        bounds = { 0.1, 0.1, 0.8, 0.8 },
        layout = rex.layout.block({ flavor = terminal .. ".shell", label = name, options = options }),
      }))
      rex.session.focus_block({ block_id = layer.block_ids[1] })
      return layer
    end,
  })
end

float("float_shell", "Open Floating Shell", { os.getenv("SHELL") or "/bin/zsh", "-l" })
float("float_lazygit", "Open Lazygit", { "lazygit" })

local function git(dir, ...)
  local r = must(rex.exec({ "git", "-C", dir, ... }, { timeout = 20 }))
  if not r.ok then
    error((r.stderr:gsub("%s+$", "")), 0)
  end
  return (r.stdout:gsub("%s+$", ""))
end

-- { path, branch? } for each worktree of the repository at main; branch is nil when detached.
local function list_worktrees(main)
  local list, entry = {}, nil
  for line in (git(main, "worktree", "list", "--porcelain") .. "\n"):gmatch("([^\n]*)\n") do
    local path = line:match("^worktree (.+)")
    if path then
      entry = { path = path }
      table.insert(list, entry)
    elseif entry and not entry.branch then
      entry.branch = line:match("^branch refs/heads/(.+)")
    end
  end
  return list
end

-- Picks a worktree of the calling pane's repository, or creates one for a typed branch name
-- under ~/.worktrees/<repo>/, then opens it as a tab. branch= skips the picker.
rex.action({
  name = "worktree",
  title = "Open or Create Worktree",
  args = { branch = "string?" },
  run = function(ctx, args)
    local cwd = caller_cwd(ctx) or error("the focused pane reports no working directory", 0)
    local main = git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"):gsub("/%.git$", "")
    local repo = main:match("[^/]+$")
    local worktrees = list_worktrees(main)

    local path, branch = nil, args.branch
    if branch == nil then
      local items = {}
      for _, w in ipairs(worktrees) do
        table.insert(items, { id = w.path, title = w.branch or "(detached)", subtitle = w.path, icon = "branch" })
      end
      local choice, why = rex.ui.pick({
        title = repo .. " worktrees",
        placeholder = "Filter, or type a new branch name",
        items = items,
        allow_other = true,
      })
      if choice == nil then
        if why == "cancelled" then
          return
        end
        error("worktree picker: " .. why, 0)
      end
      if type(choice) == "table" then
        branch = choice.text
      else
        path = choice
      end
    end

    if path == nil then
      branch = branch:match("^%s*(.-)%s*$")
      if branch == "" then
        return
      end
      for _, w in ipairs(worktrees) do
        if w.branch == branch then
          path = w.path
        end
      end
    end
    if path == nil then
      local slug = branch:gsub("[^%w._-]+", "-"):gsub("^-+", ""):gsub("-+$", "")
      path = os.getenv("HOME") .. "/.worktrees/" .. repo .. "/" .. slug
      local exists = rex.exec({ "git", "-C", main, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch })
      if exists and exists.ok then
        git(cwd, "worktree", "add", path, branch)
      else
        git(cwd, "worktree", "add", "-b", branch, path, "HEAD")
      end
    end

    -- Tabs are matched by label (the worktree's directory name), so two repositories
    -- with same-named worktrees in one session share a tab.
    local name = path:match("[^/]+$")
    for _, w in ipairs(must(rex.session.view({})).windows or {}) do
      if w.label == name then
        must(rex.session.focus_window({ window_id = w.window_id }))
        return { window_id = w.window_id }
      end
    end
    local w = must(rex.session.new_window({
      window_label = name,
      layout = rex.layout.block({ flavor = terminal .. ".shell", options = { cwd = path } }),
    }))
    return { window_id = w.window_id }
  end,
})

rex.bind("cmd+d", "pane.split", { direction = "right" })
rex.bind("cmd+shift+d", "pane.split", { direction = "down" })
rex.bind("cmd+shift+w", "pane.close")
rex.bind("cmd+shift+enter", "pane.zoom")
for _, d in ipairs(dirs) do
  rex.bind("cmd+alt+" .. d[2], "pane.focus", { direction = d[2] })
  rex.bind("cmd+alt+shift+" .. d[2], "pane.move", { direction = d[2] })
end
rex.bind("cmd+shift+]", "client.tab.next")
rex.bind("cmd+shift+[", "client.tab.previous")
rex.bind("cmd+alt+]", "session.next")
rex.bind("cmd+alt+[", "session.previous")
rex.bind("cmd+b", "client.sidebar.toggle")

rex.bind("ctrl+s>ctrl+s", "pane.send_key", { key = "ctrl+s" })
rex.bind("ctrl+s>\\", "pane.split", { direction = "right" })
rex.bind("ctrl+s>-", "pane.split", { direction = "down" })
for _, d in ipairs(dirs) do
  rex.bind("ctrl+s>" .. d[1], "pane.focus", { direction = d[2] })
  rex.bind("ctrl+s>shift+" .. d[1], "pane.move", { direction = d[2] })
end
rex.bind("ctrl+s>q", "pane.close")
rex.bind("ctrl+s>z", "pane.zoom")
rex.bind("ctrl+s>t", "float_shell")
rex.bind("ctrl+s>g", "float_lazygit")
rex.bind("ctrl+s>f", "pane.view_activity")
rex.bind("ctrl+s>[", "pane.copy_mode.enter")
rex.bind("ctrl+s>shift+o", "worktree")
rex.bind("ctrl+s>shift+g", "worktree")
rex.bind("ctrl+s>b", "pane.move_to_new_tab")
rex.bind("ctrl+s>c", "client.tab.new")
rex.bind("ctrl+s>,", "client.tab.rename")
rex.bind("ctrl+s>ctrl+j", "client.tab.next")
rex.bind("ctrl+s>ctrl+k", "client.tab.previous")
rex.bind("ctrl+s>n", "client.tab.next")
rex.bind("ctrl+s>p", "client.tab.previous")
for i = 1, 9 do
  rex.bind("ctrl+s>" .. i, "client.tab.goto", { index = i })
end
rex.bind("ctrl+s>s", "session.switch")
rex.bind("ctrl+s>w", "pane.go_to")
rex.bind("ctrl+s>shift+n", "session.new")
rex.bind("ctrl+s>shift+w", "session.rename")
rex.bind("ctrl+s>shift+r", "session.rename")
rex.bind("ctrl+s>shift+d", "session.close")
rex.bind("ctrl+s>d", "client.visibility.toggle")

rex.mode("resize", { exclusive = true })
rex.bind("ctrl+s>r", "client.mode.enter", { name = "resize" })
for _, d in ipairs(dirs) do
  rex.bind("resize/" .. d[1], "pane.resize", { direction = d[2] })
  rex.bind("resize/shift+" .. d[1], "pane.resize", { direction = d[2], amount = 15 })
end
rex.bind("resize/=", "pane.balance")
rex.bind("resize/enter", "client.mode.exit")
