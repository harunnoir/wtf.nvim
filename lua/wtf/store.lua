--- Persistent, inspectable JSON storage for conversations.
---
--- Layout:
---   <root>/index.json
---   <root>/conversations/<project-id>/<conversation-id>.json
---
--- Conversation files are the source of truth. index.json is a rebuildable
--- lookup cache so a damaged index can never lose conversations.
local M = {}

local uv = vim.uv or vim.loop
local config = require("wtf.config")

local root = nil
local tmp_counter = 0
local warned = {}

M.VALID_STATUS = {
  active = true,
  stale = true,
  archived = true,
  orphaned = true,
}

local function warn_once(message)
  if warned[message] then
    return
  end
  warned[message] = true
  vim.notify(message, vim.log.levels.WARN, { title = "Wtf" })
end

local function dirname(path)
  return vim.fs.dirname(path)
end

local function basename(path)
  local name = vim.fs.basename(path)
  if name == nil or name == "" then
    return path
  end
  return name
end

local function join(...)
  return vim.fs.joinpath(...)
end

local function sha256(text)
  return vim.fn.sha256(text)
end

--- Normalize a path to an absolute, forward-slash path. Existing paths are
--- resolved through symlinks so project identity and file identity stay stable.
---@param path string|nil
---@return string|nil
function M.normalize_path(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  abs = vim.fs.normalize(abs)
  local real = uv.fs_realpath(abs)
  if real then
    abs = vim.fs.normalize(real)
  end
  if #abs > 1 and abs:sub(-1) == "/" then
    abs = abs:sub(1, -2)
  end
  return abs
end

--- Absolute file path for a normal file buffer, or nil for special/unnamed buffers.
---@param buf integer
---@return string|nil
function M.buffer_path(buf)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local buftype = vim.bo[buf].buftype
  if buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return M.normalize_path(name)
end

--- Return "<dev>:<ino>" for an existing file, or nil.
---@param path string
---@return string|nil
function M.file_id(path)
  local stat = uv.fs_stat(path)
  if not stat or not stat.ino or stat.ino == 0 then
    return nil
  end
  return tostring(stat.dev or 0) .. ":" .. tostring(stat.ino)
end

local function is_within(root_path, dir)
  if dir == root_path then
    return true
  end
  if root_path == "/" then
    return dir:sub(1, 1) == "/"
  end
  return dir:sub(1, #root_path + 1) == root_path .. "/"
end

--- Find the project root for a file (or a directory when given one).
--- Uses the nearest VCS root, then the current working directory when the file
--- lives inside it, then the file's own directory.
---@param path string|nil
---@return { id: string, root: string, name: string }
function M.project_for(path)
  local abs = path and M.normalize_path(path) or nil
  local start_dir
  if abs then
    local stat = uv.fs_stat(abs)
    if stat and stat.type == "directory" then
      start_dir = abs
    else
      start_dir = dirname(abs)
    end
  else
    start_dir = M.normalize_path(uv.cwd()) or vim.fs.normalize(uv.cwd())
  end

  local real_start = uv.fs_realpath(start_dir)
  if real_start then
    start_dir = vim.fs.normalize(real_start)
  end

  local found = nil
  local dir = start_dir
  while dir and dir ~= "" do
    for _, marker in ipairs({ ".git", ".hg", ".svn" }) do
      if uv.fs_stat(join(dir, marker)) then
        found = dir
        break
      end
    end
    if found then
      break
    end
    local parent = dirname(dir)
    if not parent or parent == dir then
      break
    end
    dir = parent
  end

  if not found then
    local cwd = M.normalize_path(uv.cwd())
    if cwd and is_within(cwd, start_dir) then
      found = cwd
    else
      found = start_dir
    end
  end

  found = vim.fs.normalize(found)
  local id = "p_" .. sha256(found):sub(1, 16)
  return { id = id, root = found, name = basename(found) }
end

local function ensure_dir(path)
  local stat = uv.fs_stat(path)
  if stat and stat.type == "directory" then
    return true
  end
  local ok, result = pcall(vim.fn.mkdir, path, "p")
  return (ok and result == 1) or (uv.fs_stat(path) ~= nil)
end

--- (Re)configure storage from the active configuration.
function M.configure()
  local configured = config.options.storage_dir
  if type(configured) == "string" then
    root = M.normalize_path(vim.fn.expand(configured)) or vim.fs.normalize(configured)
  else
    root = M.normalize_path(join(vim.fn.stdpath("data"), "wtf"))
  end
  ensure_dir(root)
  ensure_dir(join(root, "conversations"))
  warned = {}
end

local function ensure_configured()
  if not root then
    M.configure()
  end
end

function M.root()
  ensure_configured()
  return root
end

local function conversations_dir()
  ensure_configured()
  return join(root, "conversations")
end

local function project_dir(project_id)
  return join(conversations_dir(), project_id)
end

local function conversation_path(project_id, id)
  return join(project_dir(project_id), id .. ".json")
end

--- Generate a collision-resistant, filesystem-safe conversation id.
function M.new_id()
  tmp_counter = tmp_counter + 1
  local seed = table.concat({
    tostring(os.time()),
    tostring(uv.hrtime()),
    tostring(vim.fn.getpid()),
    tostring(tmp_counter),
    tostring({}),
    tostring(math.random(1000000)),
  }, ":")
  local suffix = sha256(seed):sub(1, 12)
  return "c_" .. os.date("%Y%m%d%H%M%S", os.time()) .. "_" .. suffix
end

local function encode_json(value)
  local ok, encoded = pcall(vim.json.encode, value, { indent = "  " })
  if ok and type(encoded) == "string" then
    return encoded .. "\n"
  end
  return vim.json.encode(value)
end

local function read_file(path)
  local fd, err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, err
  end
  local stat, stat_err = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil, stat_err
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data then
    if stat.size == 0 then
      return ""
    end
    return nil, read_err
  end
  return data
end

--- Write a file atomically: temp file in the same directory, fsync, rename.
---@param path string
---@param content string
---@return boolean|nil, string|nil
function M.write_atomic(path, content)
  local dir = dirname(path)
  if not ensure_dir(dir) then
    return nil, "could not create directory " .. tostring(dir)
  end
  tmp_counter = tmp_counter + 1
  local tmp = string.format("%s.tmp.%d.%d", path, vim.fn.getpid(), tmp_counter)
  local fd, open_err = uv.fs_open(tmp, "w", 384) -- 0600
  if not fd then
    return nil, "could not open temp file: " .. tostring(open_err)
  end

  local offset = 0
  while offset < #content do
    local written, write_err = uv.fs_write(fd, content:sub(offset + 1), offset)
    if not written then
      uv.fs_close(fd)
      uv.fs_unlink(tmp)
      return nil, "could not write file: " .. tostring(write_err)
    end
    offset = offset + written
  end

  pcall(uv.fs_fsync, fd)
  uv.fs_close(fd)

  local renamed, rename_err = uv.fs_rename(tmp, path)
  if not renamed then
    uv.fs_unlink(tmp)
    return nil, "could not replace file: " .. tostring(rename_err)
  end
  return true
end

local function valid_id(id)
  return type(id) == "string" and id:match("^[%w_%-]+$") ~= nil
end

local function summary(conv)
  return {
    project = conv.project,
    file = conv.file,
    status = conv.status,
    updated_at = conv.updated_at,
  }
end

local function title_for(messages)
  for _, message in ipairs(messages) do
    if message.role == "user" then
      local title = message.content:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
      if #title > 72 then
        title = title:sub(1, 71) .. "…"
      end
      return title
    end
  end
  return "Untitled conversation"
end

local function sanitize_context(value)
  local result = {}
  if type(value) == "table" then
    for _, line in ipairs(value) do
      if type(line) == "string" then
        result[#result + 1] = line
      end
    end
  end
  return result
end

local function optional_number(value)
  if type(value) == "number" then
    return value
  end
  return nil
end

local function sanitize_anchor(anchor)
  if type(anchor) ~= "table" then
    return nil
  end
  local start_line = optional_number(anchor.start_line)
  local end_line = optional_number(anchor.end_line)
  if not start_line or not end_line then
    return nil
  end
  local source = anchor.source
  if type(source) ~= "string" then
    source = anchor.original_snippet
  end
  if type(source) ~= "string" then
    return nil
  end
  local original_snippet = anchor.original_snippet
  if type(original_snippet) ~= "string" then
    original_snippet = source
  end
  local fingerprint = anchor.fingerprint
  if type(fingerprint) ~= "string" or fingerprint == "" then
    fingerprint = sha256(source)
  end
  local selection = anchor.selection
  if selection ~= "line" and selection ~= "char" and selection ~= "block" then
    selection = "line"
  end
  local context = type(anchor.context) == "table" and anchor.context or {}
  return {
    start_line = math.floor(start_line),
    end_line = math.floor(end_line),
    original_snippet = original_snippet,
    source = source,
    fingerprint = fingerprint,
    selection = selection,
    context = {
      before = sanitize_context(context.before),
      after = sanitize_context(context.after),
    },
  }
end

local function sanitize_loaded(conv, path)
  if type(conv) ~= "table" then
    return nil, "conversation is not a JSON object"
  end
  if not valid_id(conv.id) then
    return nil, "invalid conversation id"
  end
  if type(conv.file) ~= "string" or conv.file == "" then
    return nil, "invalid conversation file path"
  end
  if not M.VALID_STATUS[conv.status] then
    return nil, "invalid conversation status"
  end
  local anchor = sanitize_anchor(conv.anchor)
  if not anchor then
    return nil, "invalid conversation anchor"
  end
  if type(conv.messages) ~= "table" then
    return nil, "invalid conversation messages"
  end

  local messages = {}
  for _, message in ipairs(conv.messages) do
    if type(message) ~= "table" or (message.role ~= "user" and message.role ~= "assistant") or type(message.content) ~= "string" then
      return nil, "invalid message in conversation"
    end
    messages[#messages + 1] = {
      role = message.role,
      content = message.content,
      created_at = optional_number(message.created_at) or 0,
    }
  end

  local project = conv.project
  if type(project) ~= "string" or not valid_id(project) then
    project = M.project_for(conv.file).id
  end
  local project_root = conv.project_root
  if type(project_root) ~= "string" or project_root == "" then
    project_root = M.project_for(conv.file).root
  end

  return {
    version = 1,
    id = conv.id,
    title = type(conv.title) == "string" and conv.title ~= "" and conv.title or title_for(messages),
    project = project,
    project_root = project_root,
    file = conv.file,
    file_id = type(conv.file_id) == "string" and conv.file_id or nil,
    filetype = type(conv.filetype) == "string" and conv.filetype or "",
    status = conv.status,
    created_at = optional_number(conv.created_at) or 0,
    updated_at = optional_number(conv.updated_at) or 0,
    archived_at = optional_number(conv.archived_at),
    anchor = anchor,
    messages = messages,
    _path = path,
  }
end

local function read_conversation_file(path)
  local data, read_err = read_file(path)
  if not data then
    return nil, "could not read " .. tostring(path) .. ": " .. tostring(read_err)
  end
  local ok, decoded = pcall(vim.json.decode, data)
  if not ok then
    return nil, "malformed JSON in " .. tostring(path) .. ": " .. tostring(decoded)
  end
  return sanitize_loaded(decoded, path)
end

local function strip_internal(conv)
  local copy = vim.deepcopy(conv)
  copy._path = nil
  return copy
end

local function list_subdirs(path)
  local result = {}
  local handle = uv.fs_scandir(path)
  if not handle then
    return result
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "directory" or (kind == nil and uv.fs_stat(join(path, name)) and uv.fs_stat(join(path, name)).type == "directory") then
      result[#result + 1] = name
    end
  end
  table.sort(result)
  return result
end

local function list_json_files(path)
  local result = {}
  local handle = uv.fs_scandir(path)
  if not handle then
    return result
  end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:match("%.json$") and not name:match("%.tmp%.") and (kind == "file" or kind == nil) then
      result[#result + 1] = name
    end
  end
  table.sort(result)
  return result
end

local function index_path()
  return join(root, "index.json")
end

local function write_index(index)
  local ok, err = M.write_atomic(index_path(), encode_json(index))
  if not ok then
    warn_once("Wtf: could not update index.json: " .. tostring(err))
    return nil, err
  end
  return true
end

local function build_index()
  local index = { version = 1, projects = {}, conversations = {} }
  local croot = conversations_dir()
  for _, project_id in ipairs(list_subdirs(croot)) do
    local pdir = join(croot, project_id)
    for _, filename in ipairs(list_json_files(pdir)) do
      local path = join(pdir, filename)
      local conv, err = read_conversation_file(path)
      if conv then
        conv.project = project_id
        index.conversations[conv.id] = summary(conv)
        index.projects[project_id] = {
          root = conv.project_root,
          name = basename(conv.project_root),
        }
      else
        warn_once("Wtf: skipped unreadable conversation file " .. path .. " (" .. tostring(err) .. ")")
      end
    end
  end
  return index
end

--- Rebuild index.json from conversation files.
function M.rebuild_index()
  ensure_configured()
  local index = build_index()
  write_index(index)
  return index
end

local function valid_index(index)
  return type(index) == "table"
    and type(index.projects) == "table"
    and type(index.conversations) == "table"
end

--- Load index.json, rebuilding it when missing or malformed.
function M.load_index()
  ensure_configured()
  local path = index_path()
  if uv.fs_stat(path) then
    local data = read_file(path)
    if data then
      local ok, decoded = pcall(vim.json.decode, data)
      if ok and valid_index(decoded) then
        return decoded
      end
    end
  end
  return M.rebuild_index()
end

local function find_conversation_file(id)
  if not valid_id(id) then
    return nil
  end
  local croot = conversations_dir()
  for _, project_id in ipairs(list_subdirs(croot)) do
    local path = join(croot, project_id, id .. ".json")
    if uv.fs_stat(path) then
      return path, project_id
    end
  end
  return nil
end

--- Load a conversation by id.
---@param id string
---@return table|nil, string|nil
function M.load_conversation(id)
  ensure_configured()
  if not valid_id(id) then
    return nil, "invalid conversation id"
  end
  local index = M.load_index()
  local entry = index.conversations[id]
  if entry and type(entry.project) == "string" then
    local path = conversation_path(entry.project, id)
    if uv.fs_stat(path) then
      local conv, err = read_conversation_file(path)
      if not conv then
        return nil, err
      end
      conv.project = entry.project
      return conv
    end
  end
  -- Index may be stale; fall back to a bounded scan of conversation folders.
  local path, project_id = find_conversation_file(id)
  if not path then
    return nil, "conversation not found"
  end
  local conv, err = read_conversation_file(path)
  if not conv then
    return nil, err
  end
  conv.project = project_id
  return conv
end

--- Save a conversation and update the index.
---@param conv table
---@return boolean|nil, string|nil
function M.save_conversation(conv)
  ensure_configured()
  if type(conv) ~= "table" or not valid_id(conv.id) then
    return nil, "invalid conversation id"
  end
  if type(conv.file) ~= "string" or conv.file == "" then
    return nil, "invalid conversation file path"
  end
  if not M.VALID_STATUS[conv.status] then
    return nil, "invalid conversation status"
  end
  if type(conv.project) ~= "string" or not valid_id(conv.project) then
    conv.project = M.project_for(conv.file).id
  end
  if type(conv.project_root) ~= "string" or conv.project_root == "" then
    conv.project_root = M.project_for(conv.file).root
  end

  local previous_path = conv._path
  local clean = strip_internal(conv)
  local path = conversation_path(conv.project, conv.id)
  local ok, err = M.write_atomic(path, encode_json(clean))
  if not ok then
    return nil, err
  end
  conv._path = path
  if previous_path and previous_path ~= path then
    pcall(uv.fs_unlink, previous_path)
  end

  local index = M.load_index()
  index.projects[conv.project] = {
    root = conv.project_root,
    name = basename(conv.project_root),
  }
  index.conversations[conv.id] = summary(conv)
  write_index(index)
  return true
end

--- Permanently delete a conversation file and its index entry.
---@param conv_or_id table|string
---@return boolean|nil, string|nil
function M.delete_conversation(conv_or_id)
  ensure_configured()
  local id = type(conv_or_id) == "table" and conv_or_id.id or conv_or_id
  if not valid_id(id) then
    return nil, "invalid conversation id"
  end
  local index = M.load_index()
  local entry = index.conversations[id]
  local path
  if entry and type(entry.project) == "string" then
    path = conversation_path(entry.project, id)
  else
    local found_path, found_project = find_conversation_file(id)
    path = found_path
    if entry == nil and found_project then
      entry = { project = found_project }
    end
  end
  if path and uv.fs_stat(path) then
    local ok, err = uv.fs_unlink(path)
    if not ok then
      return nil, "could not delete conversation file: " .. tostring(err)
    end
  end
  index.conversations[id] = nil
  if entry and entry.project then
    local still_used = false
    for _, e in pairs(index.conversations) do
      if e.project == entry.project then
        still_used = true
        break
      end
    end
    if not still_used then
      index.projects[entry.project] = nil
      pcall(uv.fs_rmdir, project_dir(entry.project))
    end
  end
  write_index(index)
  return true
end

--- Load and validate all conversations in a project folder.
---@param project_id string
---@return table[]
function M.list_project(project_id)
  ensure_configured()
  local result = {}
  if not valid_id(project_id) then
    return result
  end
  local pdir = project_dir(project_id)
  for _, filename in ipairs(list_json_files(pdir)) do
    local path = join(pdir, filename)
    local conv, err = read_conversation_file(path)
    if conv then
      conv.project = project_id
      result[#result + 1] = conv
    else
      warn_once("Wtf: skipped unreadable conversation file " .. path .. " (" .. tostring(err) .. ")")
    end
  end
  return result
end

--- Load every readable conversation across all projects.
---@return table[]
function M.list_all()
  ensure_configured()
  local result = {}
  for _, project_id in ipairs(list_subdirs(conversations_dir())) do
    vim.list_extend(result, M.list_project(project_id))
  end
  return result
end

local function migrate_conversation(conv, new_path, info, fid)
  local old_project = conv.project
  local old_file = conversation_path(old_project, conv.id)
  conv.file = new_path
  conv.project = info.id
  conv.project_root = info.root
  conv.file_id = fid
  local ok, err = M.save_conversation(conv)
  if not ok then
    return nil, err
  end
  if old_project ~= info.id and old_file then
    pcall(uv.fs_unlink, old_file)
    pcall(uv.fs_rmdir, project_dir(old_project))
  end
  return true
end

--- Move every conversation for old_path to new_path (in-editor rename).
---@param old_path string
---@param new_path string
---@return integer moved, string|nil err
function M.move_file(old_path, new_path)
  ensure_configured()
  local old_abs = M.normalize_path(old_path)
  local new_abs = M.normalize_path(new_path)
  if not old_abs or not new_abs or old_abs == new_abs then
    return 0
  end
  local index = M.load_index()
  local ids = {}
  for id, entry in pairs(index.conversations) do
    if entry.file == old_abs then
      ids[#ids + 1] = id
    end
  end
  if #ids == 0 then
    return 0
  end
  local info = M.project_for(new_abs)
  local fid = M.file_id(new_abs)
  local moved = 0
  for _, id in ipairs(ids) do
    local conv = M.load_conversation(id)
    if conv then
      local ok, err = migrate_conversation(conv, new_abs, info, fid)
      if not ok then
        return moved, err
      end
      moved = moved + 1
    end
  end
  -- Prune projects that lost all conversations.
  local idx = M.load_index()
  for pid, p in pairs(idx.projects) do
    local used = false
    for _, e in pairs(idx.conversations) do
      if e.project == pid then
        used = true
        break
      end
    end
    if not used then
      idx.projects[pid] = nil
      pcall(uv.fs_rmdir, project_dir(pid))
    end
  end
  write_index(idx)
  return moved
end

--- Update the stored file identity after the file is written.
---@param path string
---@return integer updated
function M.update_file_identity(path)
  ensure_configured()
  local abs = M.normalize_path(path)
  if not abs then
    return 0
  end
  local fid = M.file_id(abs)
  local index = M.load_index()
  local updated = 0
  for id, entry in pairs(index.conversations) do
    if entry.file == abs then
      local conv = M.load_conversation(id)
      if conv and conv.file_id ~= fid then
        conv.file_id = fid
        if M.save_conversation(conv) then
          updated = updated + 1
        end
      end
    end
  end
  return updated
end

--- Mark all non-archived conversations for a missing file as orphaned.
---@param path string
---@return table[] ids changed
function M.mark_missing_file(path)
  ensure_configured()
  local abs = M.normalize_path(path)
  local changed = {}
  if not abs or uv.fs_stat(abs) then
    return changed
  end
  local index = M.load_index()
  for id, entry in pairs(index.conversations) do
    if entry.file == abs then
      local conv = M.load_conversation(id)
      if conv and conv.status ~= "archived" and conv.status ~= "orphaned" then
        conv.status = "orphaned"
        if M.save_conversation(conv) then
          changed[#changed + 1] = id
        end
      end
    end
  end
  return changed
end

--- Resolve all conversations associated with a file path.
---
--- Also detects external renames (including directory/project renames) by file
--- identity when the old path no longer exists and the inode now lives at path.
---@param path string
---@return table[]
function M.resolve_file(path)
  ensure_configured()
  local abs = M.normalize_path(path)
  if not abs then
    return {}
  end

  local index = M.load_index()
  local fid = M.file_id(abs)
  local migrated = false
  if fid then
    local info = M.project_for(abs)
    for id, entry in pairs(index.conversations) do
      if entry.file ~= abs and entry.file and not uv.fs_stat(entry.file) then
        local conv = M.load_conversation(id)
        if conv and conv.file_id == fid then
          if migrate_conversation(conv, abs, info, fid) then
            migrated = true
          end
        end
      end
    end
  end
  if migrated then
    index = M.load_index()
  end

  local result = {}
  for id, entry in pairs(index.conversations) do
    if entry.file == abs then
      local conv = M.load_conversation(id)
      if conv then
        result[#result + 1] = conv
      end
    end
  end
  table.sort(result, function(a, b)
    if a.updated_at == b.updated_at then
      return a.id < b.id
    end
    return a.updated_at > b.updated_at
  end)
  return result
end

--- All conversations attached to a file path (without inode migration).
---@param path string
---@return table[]
function M.list_file(path)
  ensure_configured()
  local abs = M.normalize_path(path)
  if not abs then
    return {}
  end
  local index = M.load_index()
  local result = {}
  for id, entry in pairs(index.conversations) do
    if entry.file == abs then
      local conv = M.load_conversation(id)
      if conv then
        result[#result + 1] = conv
      end
    end
  end
  table.sort(result, function(a, b)
    if a.updated_at == b.updated_at then
      return a.id < b.id
    end
    return a.updated_at > b.updated_at
  end)
  return result
end

-- Exposed for tests and diagnostics.
M._read_conversation_file = read_conversation_file
M._encode_json = encode_json
M._conversation_path = conversation_path
M._index_path = index_path

return M
