local M = {}

---Map jj status chars to neo-tree porcelain-like codes.
---U (conflict) → UU so neo-tree's conflict highlighter kicks in.
---@type table<string, string>
local STATUS_MAP = {
  A = ".A",
  M = ".M",
  D = ".D",
  R = ".R",
  C = ".C", -- copied
  U = "UU", -- conflict (from target.conflict())
}

---Priority used when bubbling directory status (mirrors neo-tree's git parser).
local STATUS_PRIORITY = "U?MADTRC."

---Emit one line per changed path: status char + path.
---Conflicts override the normal status char with U.
M.DIFF_TEMPLATE = 'if(target.conflict(), "U", status_char) ++ " " ++ path ++ "\\n"'

---@param path string?
---@return string?
function M.as_directory(path)
  if not path or path == "" then
    return vim.uv.cwd()
  end
  local stat = vim.uv.fs_stat(path)
  if stat and stat.type == "directory" then
    return path
  end
  return vim.fs.dirname(path)
end

---@param root string
---@param args string[]
---@param opts { sync?: boolean, cwd?: string, on_exit?: fun(code: integer, stdout: string, stderr: string) }?
---@return string[]? lines
---@return string? err
---@return string? raw
function M.run(root, args, opts)
  opts = opts or {}
  local cmd = { "jj", "--no-pager" }
  if root and root ~= "" then
    cmd[#cmd + 1] = "-R"
    cmd[#cmd + 1] = root
  end
  vim.list_extend(cmd, args)

  local system_opts = { text = true, cwd = opts.cwd }

  if opts.sync ~= false and not opts.on_exit then
    local result = vim.system(cmd, system_opts):wait()
    local stdout = result.stdout or ""
    if result.code ~= 0 then
      return nil, vim.trim(result.stderr or stdout or "jj command failed"), stdout
    end
    return vim.split(stdout, "\n", { trimempty = true }), nil, stdout
  end

  vim.system(cmd, system_opts, function(result)
    if opts.on_exit then
      opts.on_exit(result.code, result.stdout or "", result.stderr or "")
    end
  end)
end

---@param path string?
---@return string?
function M.find_root(path)
  path = path or vim.uv.cwd()
  if not path or path == "" then
    return nil
  end

  local root = vim.fs.root(path, { ".jj" })
  if root then
    return root
  end

  if vim.fn.executable("jj") ~= 1 then
    return nil
  end

  local lines = M.run("", { "root" }, { sync = true, cwd = M.as_directory(path) })
  if not lines or not lines[1] or lines[1] == "" then
    return nil
  end
  return lines[1]
end

---@param root string
---@return boolean
function M.has_git_dir(root)
  return vim.uv.fs_stat(root .. "/.git") ~= nil
end

---Directory to watch for jj WC metadata changes (jj new/undo/etc).
---@param root string
---@return string
function M.watch_dir(root)
  local working_copy = root .. "/.jj/working_copy"
  if vim.uv.fs_stat(working_copy) then
    return working_copy
  end
  return root .. "/.jj"
end

---@param root string
---@param lines string[]
---@return table<string, string>
function M.parse_status_lines(root, lines)
  local changes = {}
  for _, line in ipairs(lines) do
    local status, rel = line:match("^([AMDCRU]) (.*)$")
    if status and rel and rel ~= "" then
      -- Ignore summary-style rename braces if a caller still uses --summary
      if not rel:find("{", 1, true) then
        local abs = vim.fs.joinpath(root, rel)
        if vim.fs.normalize then
          abs = vim.fs.normalize(abs)
        end
        changes[abs] = status
      end
    end
  end
  return changes
end

---@param root string
---@param opts { paths?: string[] }?
---@return string[] args
local function diff_args(opts)
  opts = opts or {}
  local args = { "diff", "-T", M.DIFF_TEMPLATE }
  if opts.paths and #opts.paths > 0 then
    args[#args + 1] = "--"
    for _, path in ipairs(opts.paths) do
      args[#args + 1] = path
    end
  end
  return args
end

---@param root string
---@param opts { paths?: string[] }?
---@return table<string, string>? changes
---@return string? err
---@return string? raw
function M.get_changes(root, opts)
  local lines, err, raw = M.run(root, diff_args(opts), { sync = true })
  if not lines then
    return nil, err, raw
  end
  return M.parse_status_lines(root, lines), nil, raw
end

---@param root string
---@param opts { paths?: string[] }?
---@param on_done fun(changes: table<string, string>?, err: string?, raw: string?)
function M.get_changes_async(root, opts, on_done)
  if type(opts) == "function" then
    -- Back-compat: get_changes_async(root, on_done)
    on_done = opts
    opts = nil
  end
  M.run(root, diff_args(opts), {
    on_exit = function(code, stdout, stderr)
      if code ~= 0 then
        on_done(nil, vim.trim(stderr ~= "" and stderr or stdout), stdout)
        return
      end
      local lines = vim.split(stdout, "\n", { trimempty = true })
      on_done(M.parse_status_lines(root, lines), nil, stdout)
    end,
  })
end

---Convert jj single-letter statuses into neo-tree porcelain-like codes.
---@param changes table<string, string>
---@return table<string, string|string[]>
function M.to_git_status(changes)
  ---@type table<string, string|string[]>
  local git_status = {}
  for path, status in pairs(changes) do
    git_status[path] = STATUS_MAP[status] or ("." .. status)
  end
  return git_status
end

---Bubble file statuses up to parent directories so collapsed folders show marks.
---@param git_status table<string, string|string[]>
---@param root string
function M.bubble_status(git_status, root)
  ---@type table<string, string[]>
  local buckets = {}
  for i = 1, #STATUS_PRIORITY do
    buckets[STATUS_PRIORITY:sub(i, i)] = {}
  end

  local paths = {}
  for path, code in pairs(git_status) do
    local letter = type(code) == "table" and code[1] or tostring(code)
    letter = letter:gsub("%.", "")
    letter = letter:sub(1, 1)
    if letter ~= "" and buckets[letter] then
      paths[#paths + 1] = path
      buckets[letter][#buckets[letter] + 1] = #paths
    end
  end

  ---@type table<string, string[]>
  local parent_statuses = {}
  local root_prefix = root
  if not vim.endswith(root_prefix, "/") then
    root_prefix = root_prefix .. "/"
  end

  for i = 1, #STATUS_PRIORITY do
    local letter = STATUS_PRIORITY:sub(i, i)
    for _, index in ipairs(buckets[letter]) do
      local path = paths[index]
      local parent = vim.fs.dirname(path)
      while parent and parent ~= root and vim.startswith(parent .. "/", root_prefix) do
        if parent_statuses[parent] ~= nil then
          break
        end
        parent_statuses[parent] = { letter }
        parent = vim.fs.dirname(parent)
      end
    end
  end

  for parent, status in pairs(parent_statuses) do
    git_status[parent] = status
  end

  return git_status
end

return M
