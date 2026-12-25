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

-- The calling pane's directory and its repository's main worktree.
local function caller_repo(ctx)
  local cwd = caller_cwd(ctx) or error("the focused pane reports no working directory", 0)
  return cwd, (git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"):gsub("/%.git$", ""))
end

local function new_tab(label, cwd)
  return must(rex.session.new_window({
    window_label = label,
    layout = rex.layout.block({ flavor = terminal .. ".shell", options = { cwd = cwd } }),
  }))
end

-- Tabs are matched by label (the worktree's directory name), so two repositories
-- with same-named worktrees in one session share a tab.
local function open_worktree(path)
  local name = path:match("[^/]+$")
  for _, w in ipairs(must(rex.session.view({})).windows or {}) do
    if w.label == name then
      must(rex.session.focus_window({ window_id = w.window_id }))
      return { window_id = w.window_id }
    end
  end
  return { window_id = new_tab(name, path).window_id }
end

-- Picks a worktree of the calling pane's repository, or creates one for a typed branch name
-- under ~/.worktrees/<repo>/, then opens it as a tab. branch= skips the picker.
rex.action({
  name = "worktree",
  title = "Open or Create Worktree",
  args = { branch = "string?" },
  run = function(ctx, args)
    local cwd, main = caller_repo(ctx)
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

    return open_worktree(path)
  end,
})

local pr_query = [[
query($review: String!, $mine: String!) {
  review: search(type: ISSUE, first: 50, query: $review) { nodes { ...pr } }
  mine: search(type: ISSUE, first: 50, query: $mine) { nodes { ...pr } }
}
fragment pr on PullRequest {
  number title headRefName isDraft isCrossRepository reviewDecision
  author { login }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
}]]
local review_text = { APPROVED = "Approved", CHANGES_REQUESTED = "Changes requested" }
local ci_text = {
  SUCCESS = "CI passed",
  FAILURE = "CI failed",
  ERROR = "CI failed",
  PENDING = "CI running",
  EXPECTED = "CI running",
}

-- Open pull requests of the GitHub repository slug (owner/name), as { review, mine }, each { nodes }.
local function list_pull_requests(slug)
  local search = "repo:" .. slug .. " is:pr is:open sort:updated-desc "
  -- Excluding your own keeps the two lists disjoint; rex.ui.pick rejects duplicate ids.
  local review = search .. "review-requested:@me -author:@me"
  local r = must(rex.exec({
    -- The Rex server's PATH has only the system directories.
    os.getenv("HOME") .. "/.local/share/mise/shims/gh",
    "api",
    "graphql",
    "-f",
    "query=" .. pr_query,
    "-f",
    "review=" .. review,
    "-f",
    "mine=" .. search .. "author:@me",
  }, { timeout = 20 }))
  if not r.ok then
    error("gh: " .. (r.timed_out and "timed out" or r.stderr:gsub("%s+$", "")), 0)
  end
  return must(rex.json.decode(r.stdout)).data
end

local function pull_request_item(pr, icon, request)
  local rollup = pr.commits.nodes[1].commit.statusCheckRollup
  local states = {}
  for _, text in ipairs({
    request or false,
    pr.isDraft and "Draft",
    review_text[pr.reviewDecision] or false,
    rollup and ci_text[rollup.state] or false,
  }) do
    if text then
      table.insert(states, text)
    end
  end
  return {
    id = tostring(pr.number),
    title = "#" .. pr.number .. " " .. pr.title,
    -- author is null once the account is deleted; GitHub shows those as ghost.
    subtitle = pr.headRefName .. " · " .. (pr.author and pr.author.login or "ghost"),
    icon = icon,
    detail = table.concat(states, " · "),
  }
end

-- Picks a pull request awaiting your review or one of your own, then opens its worktree as a tab.
rex.action({
  name = "pull_request",
  title = "Open Pull Request Worktree",
  run = function(ctx)
    local _, main = caller_repo(ctx)
    local origin = git(main, "remote", "get-url", "origin")
    local slug = origin:gsub("%.git$", ""):match("[^/:]+/[^/]+$")
      or error("origin is not a GitHub repository: " .. origin, 0)

    local prs = list_pull_requests(slug)
    local items, by_id = {}, {}
    local function add(list, icon, request)
      for _, pr in ipairs(list) do
        local item = pull_request_item(pr, icon, request)
        table.insert(items, item)
        by_id[item.id] = pr
      end
    end
    add(prs.review.nodes, "person", "Review requested")
    add(prs.mine.nodes, "branch")
    if #items == 0 then
      error("no open pull requests of yours or awaiting your review in " .. slug, 0)
    end

    local id, why = rex.ui.pick({ title = slug .. " pull requests", placeholder = "Filter", items = items })
    if id == nil then
      if why == "cancelled" then
        return
      end
      error("pull request picker: " .. why, 0)
    end

    local pr = by_id[id]
    if not pr.isCrossRepository then
      for _, w in ipairs(list_worktrees(main)) do
        if w.branch == pr.headRefName then
          return open_worktree(w.path)
        end
      end
    end
    -- wt runs the user's worktree hooks, which can outlast an action's 30 s limit;
    -- in the tab they can take their time and their errors stay visible. The label is
    -- wt's default directory name, so a pick after the worktree exists finds this tab.
    local tab = new_tab(main:match("[^/]+$") .. "." .. pr.headRefName:gsub("[/\\]", "-"), main)
    must(rex.block.call(terminal, "write", { block_id = tab.block_ids[1], data = "wt switch pr:" .. id .. "\r" }))
    return { window_id = tab.window_id }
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
rex.bind("ctrl+s>shift+p", "pull_request")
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
