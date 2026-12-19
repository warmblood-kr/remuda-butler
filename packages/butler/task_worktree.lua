local function git(dir, ...)
  -- Explicit local operator action only. No shell, hooks, credential or prompt input.
  local result = remuda.process.run({cwd=dir, timeout=0.8, env={GIT_TERMINAL_PROMPT="0",
    GIT_OPTIONAL_LOCKS="0"}, argv={"git","-c","core.fsmonitor=false","-c","core.hooksPath=/dev/null",...}})
  assert(result.code == 0 and not result.timed_out and not result.truncated,
    "Cannot verify the local Git workspace. Check its path and permissions.")
  return (result.stdout:gsub("[\r\n]+$", ""))
end

local generated = {[".codex/config.toml"]=true, [".codex/rules/remuda.rules"]=true,
  [".claude/settings.local.json"]=true}

local function fingerprint(dir, status)
  local paths = {}
  for line in status:gmatch("[^\r\n]+") do
    if line:sub(1,1) ~= "#" then
      local name = line:match("^%? (.+)$")
      assert(generated[name], "Review uncommitted or untracked work first")
      paths[#paths+1] = name
    end
  end
  if #paths == 0 then return "" end
  return table.concat(paths," ") .. ":" .. git(dir,"hash-object","--no-filters","--",table.unpack(paths))
end

local function snapshot(dir)
  return fingerprint(dir,git(dir,"status","--porcelain=v2","--untracked-files=all"))
end

local function inspect(dir, expected)
  assert(dir and not dir:find("%c"), "Choose a workspace")
  local paths = git(dir,"rev-parse","--show-toplevel","--absolute-git-dir")
  local root, metadata = paths:match("^([^\r\n]+)\r?\n([^\r\n]+)$")
  assert(root and root == dir, "Select the canonical Git worktree root")
  local status = git(dir,"status","--porcelain=v2","--branch","--untracked-files=all")
  local head, branch = status:match("^# branch.oid (%x+)\r?\n# branch.head ([^\r\n]+)")
  assert(head and fingerprint(dir,status) == (expected or ""), "Review uncommitted or untracked work first")
  return {dir=root,git_dir=metadata,head=head,branch=branch}
end

local function check_workspace(c)
  local now = inspect(c.dir,c.generated)
  assert(c.head == now.head and c.branch == now.branch and c.git_dir == now.git_dir,
    "Workspace changed since preview. Review and prepare again.")
end

local function exclusive(c, run)
  for _,session in ipairs(remuda.ls()) do
    local cwd = session.cwd or session.workdir or ""
    if session.alive and (not run or session.name ~= run.alias) then
      assert(cwd ~= c.dir and cwd:sub(1,#c.dir+1) ~= c.dir .. "/", "Shared workspace")
    end
  end
  for _,agent in pairs(remuda._butler_bus.agents) do
    if not run or agent.id ~= run.member then
      local dir = agent.cwd or ""
      assert(dir ~= c.dir and dir:sub(1,#c.dir+1) ~= c.dir .. "/", "Shared workspace")
    end
  end
  assert(git(c.dir,"ls-files","--others","--ignored","--exclude-standard") == "", "Preserve ignored files first")
end

remuda.butler.task_worktree = {snapshot=snapshot, git=git, inspect=inspect, check=check_workspace, exclusive=exclusive}
