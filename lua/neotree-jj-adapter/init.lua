local M = {}

---@class NeotreeJjAdapterOptions
---@field prefer "auto"|"jj"|"git"|nil When to use jj vs git.
---  - auto: jj when workspace has no `.git`, or colocated but git discovery fails;
---          colocated + discoverable git → git
---  - jj: always prefer jj when a `.jj` root exists
---  - git: only use jj when git worktree discovery fails
---@field enabled boolean|nil
---@field watch boolean|nil Watch `.jj/working_copy` and fire GIT_EVENT on changes (default true)

local defaults = {
  prefer = "auto",
  enabled = true,
  watch = true,
}

---@type NeotreeJjAdapterOptions
local config = vim.deepcopy(defaults)

local patched = false

---Original neo-tree.git functions (kept local — not hung on neo-tree's module).
local orig = {
  find_worktree_info = nil, ---@type function?
  status = nil, ---@type function?
  status_async = nil, ---@type function?
}

---@type table<string, integer>
local generations = {}

---@type table<string, string>
local raw_cache = {}

---Required neo-tree surface for this adapter.
---@return boolean ok
---@return string? err
local function check_compatibility()
  local ok_git, git = pcall(require, "neo-tree.git")
  if not ok_git or type(git) ~= "table" then
    return false, "neo-tree.git module not available"
  end
  for _, name in ipairs({ "find_worktree_info", "status", "status_async" }) do
    if type(git[name]) ~= "function" then
      return false, ("neo-tree.git.%s missing — incompatible neo-tree version"):format(name)
    end
  end
  if type(git.worktrees) ~= "table" then
    return false, "neo-tree.git.worktrees missing — incompatible neo-tree version"
  end

  local ok_events, events = pcall(require, "neo-tree.events")
  if not ok_events or not events.GIT_STATUS_CHANGED or not events.GIT_EVENT then
    return false, "neo-tree.events GIT_STATUS_CHANGED/GIT_EVENT missing"
  end

  return true
end

---@param path string?
---@return string? worktree_root
local function git_worktree(path)
  local jj = require("neotree-jj-adapter.jj")
  local dir = jj.as_directory(path)
  return orig.find_worktree_info(dir)
end

---Decide whether this path should be served by jj instead of git.
---@param path string?
---@return string? jj_root
local function should_use_jj(path)
  local jj = require("neotree-jj-adapter.jj")
  local jj_root = jj.find_root(path)
  if not jj_root then
    return nil
  end

  if config.prefer == "jj" then
    return jj_root
  end

  local dir = jj.as_directory(path) or jj_root

  if config.prefer == "git" then
    if git_worktree(dir) then
      return nil
    end
    return jj_root
  end

  -- auto: prefer git when colocated and discoverable; otherwise jj
  if jj.has_git_dir(jj_root) and git_worktree(dir) then
    return nil
  end
  return jj_root
end

---@param path string?
---@param jj_root string
---@param status_opts { paths?: string[] }?
---@return string[]?
local function scoped_paths(path, jj_root, status_opts)
  if status_opts and status_opts.paths and #status_opts.paths > 0 then
    return status_opts.paths
  end

  local ok, nt = pcall(require, "neo-tree")
  local nt_config = ok and nt.config or nil
  if nt_config and nt_config.git_status_scope_to_path and path and path ~= jj_root then
    return { path }
  end
  return nil
end

---@param jj_root string
local function ensure_watch(jj_root)
  if config.watch == false then
    return
  end

  local git = require("neo-tree.git")
  local worktree = git.worktrees[jj_root]
  if not worktree then
    return
  end

  local ok_cfg, nt = pcall(require, "neo-tree")
  local use_watcher = ok_cfg
    and nt.config
    and nt.config.filesystem
    and nt.config.filesystem.use_libuv_file_watcher
  if not use_watcher then
    return
  end

  local ok_watch, fs_watch = pcall(require, "neo-tree.sources.filesystem.lib.fs_watch")
  if not ok_watch then
    return
  end

  local jj = require("neotree-jj-adapter.jj")
  local events = require("neo-tree.events")
  local watch_path = jj.watch_dir(jj_root)

  -- Same reference-counting pattern as neo-tree.git.watch: re-watch on each refresh.
  worktree.watcher = fs_watch.watch_folder(watch_path, function(err, fname)
    if err then
      return
    end
    if fname and vim.endswith(fname, ".lock") then
      return
    end
    vim.schedule(function()
      events.fire_event(events.GIT_EVENT)
    end)
  end)
  if fs_watch.updated_watched then
    fs_watch.updated_watched()
  end
end

---@param jj_root string
---@param git_status table<string, string|string[]>
local function apply_status(jj_root, git_status)
  local git = require("neo-tree.git")
  local events = require("neo-tree.events")

  local worktree = git.worktrees[jj_root]
  if not worktree then
    git._upward_worktree_cache = setmetatable({}, { __mode = "kv" })
    worktree = {
      git_dir = jj_root .. "/.jj",
      status_diff = {},
      status_progress = {},
    }
    git.worktrees[jj_root] = worktree
  end

  worktree.status = git_status
  -- Claim all status phases. jj only supplies tracked WC changes; without
  -- ignored/untracked marked complete, neo-tree's filesystem scan falls back
  -- to `git ls-files --ignored`, which asserts when there is no .git
  -- (neo-tree >= ~3.41 / after the ls-files ignored resolver change).
  worktree.status_progress.tracked = true
  worktree.status_progress.ignored = true
  worktree.status_progress.untracked = true
  ensure_watch(jj_root)

  vim.schedule(function()
    events.fire_event(events.GIT_STATUS_CHANGED, {
      git_root = jj_root,
      git_status = git_status,
    })
  end)
end

---@param jj_root string
---@return boolean
local function has_cached_status(jj_root)
  local git = require("neo-tree.git")
  local wt = git.worktrees[jj_root]
  return wt ~= nil and wt.status ~= nil
end

---@param jj_root string
---@param path string?
---@param skip_bubbling boolean?
---@param status_opts { paths?: string[] }?
---@return table<string, string|string[]>?
---@return string? root
local function status_sync(jj_root, path, skip_bubbling, status_opts)
  local jj = require("neotree-jj-adapter.jj")
  local paths = scoped_paths(path, jj_root, status_opts)
  local changes, err, raw = jj.get_changes(jj_root, { paths = paths })
  if not changes then
    require("neo-tree.log").debug("neotree-jj-adapter: " .. (err or "jj diff failed"))
    return nil, nil
  end

  if raw and raw == raw_cache[jj_root] and has_cached_status(jj_root) then
    local git = require("neo-tree.git")
    return git.worktrees[jj_root].status, jj_root
  end
  raw_cache[jj_root] = raw or ""

  local git_status = jj.to_git_status(changes)
  if not skip_bubbling then
    jj.bubble_status(git_status, jj_root)
  end
  apply_status(jj_root, git_status)
  return git_status, jj_root
end

---@param jj_root string
---@param path string?
---@param status_opts { paths?: string[] }?
---@param callback fun(root: string?)
local function status_async(jj_root, path, status_opts, callback)
  local jj = require("neotree-jj-adapter.jj")
  local utils = require("neo-tree.utils")
  local log = require("neo-tree.log")

  generations[jj_root] = (generations[jj_root] or 0) + 1
  local gen = generations[jj_root]
  local paths = scoped_paths(path, jj_root, status_opts)

  local event_id = "jj_status_async@" .. jj_root
  utils.debounce(event_id, function()
    jj.get_changes_async(jj_root, { paths = paths }, function(changes, err, raw)
      vim.schedule(function()
        if gen ~= generations[jj_root] then
          -- Stale async result; a newer refresh is in flight / completed.
          return
        end
        if not changes then
          log.debug("neotree-jj-adapter async: " .. (err or "jj diff failed"))
          callback(nil)
          return
        end
        if raw and raw == raw_cache[jj_root] and has_cached_status(jj_root) then
          callback(jj_root)
          return
        end
        raw_cache[jj_root] = raw or ""

        local git_status = jj.to_git_status(changes)
        jj.bubble_status(git_status, jj_root)
        apply_status(jj_root, git_status)
        callback(jj_root)
      end)
    end)
  end, 1000, utils.debounce_strategy.CALL_FIRST_AND_LAST, utils.debounce_action.START_ASYNC_JOB)
end

local function patch_neo_tree_git()
  if patched then
    return
  end

  local git = require("neo-tree.git")

  orig.find_worktree_info = git.find_worktree_info
  orig.status = git.status
  orig.status_async = git.status_async

  git.find_worktree_info = function(path, callback)
    local jj = require("neotree-jj-adapter.jj")
    -- neo-tree often passes file paths (e.g. FS/GIT events); git -C <file> fails.
    local dir = path and jj.as_directory(path) or path
    local jj_root = should_use_jj(dir)
    if jj_root then
      local git_dir = jj_root .. "/.jj"
      if callback then
        vim.schedule(function()
          callback(jj_root, git_dir, nil)
        end)
        return
      end
      return jj_root, git_dir, nil
    end
    return orig.find_worktree_info(dir, callback)
  end

  git.status = function(path, base_lookup, skip_bubbling, status_opts)
    local jj = require("neotree-jj-adapter.jj")
    path = path or vim.uv.cwd()
    local dir = jj.as_directory(path) or path
    local jj_root = should_use_jj(dir)
    if jj_root then
      return status_sync(jj_root, path, skip_bubbling, status_opts)
    end
    return orig.status(dir, base_lookup, skip_bubbling, status_opts)
  end

  git.status_async = function(path, base_lookup, opts, callback)
    callback = callback or function() end
    local jj = require("neotree-jj-adapter.jj")
    local dir = path and jj.as_directory(path) or path

    local function dispatch()
      local jj_root = should_use_jj(dir)
      if jj_root then
        status_async(jj_root, path, nil, callback)
        return
      end
      return orig.status_async(dir, base_lookup, opts, callback)
    end

    -- status_async can be called by a filesystem scan fast event. Git
    -- worktree discovery uses systemlist, so route selection must run later.
    vim.schedule(dispatch)
  end

  patched = true
end

---@param opts NeotreeJjAdapterOptions?
function M.setup(opts)
  config = vim.tbl_deep_extend("force", defaults, opts or {})
  if not config.enabled then
    return
  end
  if vim.fn.executable("jj") ~= 1 then
    vim.notify("neotree-jj-adapter: jj not found on PATH; adapter disabled", vim.log.levels.WARN)
    return
  end

  local ok, err = check_compatibility()
  if not ok then
    vim.notify("neotree-jj-adapter: " .. (err or "incompatible"), vim.log.levels.ERROR)
    return
  end

  patch_neo_tree_git()
end

function M.config()
  return config
end

---Test helper: reset caches (not needed in normal use).
function M._reset_caches()
  generations = {}
  raw_cache = {}
end

return M
