--- Minimal test harness and helpers for wtf.nvim's headless test suite.
local H = {}

local uv = vim.uv or vim.loop
local api = vim.api

H.root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

-- ---------------------------------------------------------------------------
-- Assertions
-- ---------------------------------------------------------------------------

local function fmt(value)
  if type(value) == "string" then
    return string.format("%q", value)
  end
  return vim.inspect(value):gsub("\n%s*", " ")
end

function H.fail(message, level)
  error(message, (level or 1) + 1)
end

function H.truthy(value, message)
  if not value then
    H.fail((message or "expected a truthy value") .. ", got " .. fmt(value), 2)
  end
  return value
end

function H.falsy(value, message)
  if value then
    H.fail((message or "expected a falsy value") .. ", got " .. fmt(value), 2)
  end
end

function H.eq(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    H.fail(
      (message or "values differ") .. "\n  expected: " .. fmt(expected) .. "\n  actual:   " .. fmt(actual),
      2
    )
  end
end

function H.neq(actual, unexpected, message)
  if vim.deep_equal(actual, unexpected) then
    H.fail((message or "values should differ") .. ", both are " .. fmt(actual), 2)
  end
end

function H.contains(haystack, needle, message)
  if type(haystack) ~= "string" then
    H.fail((message or "expected a string") .. ", got " .. fmt(haystack), 2)
  end
  if not haystack:find(needle, 1, true) then
    H.fail(
      (message or "substring not found") .. "\n  needle:   " .. fmt(needle) .. "\n  haystack: " .. fmt(haystack),
      2
    )
  end
end

function H.not_contains(haystack, needle, message)
  if type(haystack) == "string" and haystack:find(needle, 1, true) then
    H.fail((message or "unexpected substring") .. "\n  needle:   " .. fmt(needle) .. "\n  haystack: " .. fmt(haystack), 2)
  end
end

function H.match(value, pattern, message)
  if type(value) ~= "string" or not value:match(pattern) then
    H.fail((message or "pattern did not match") .. "\n  pattern: " .. fmt(pattern) .. "\n  value:   " .. fmt(value), 2)
  end
end

function H.nil_value(value, message)
  if value ~= nil then
    H.fail((message or "expected nil") .. ", got " .. fmt(value), 2)
  end
end

function H.error_matches(fn, pattern, message)
  local ok, err = pcall(fn)
  if ok then
    H.fail((message or "expected an error") .. ", but call succeeded", 2)
  end
  H.match(tostring(err), pattern, message or "error message mismatch")
  return err
end

-- ---------------------------------------------------------------------------
-- Test registry
-- ---------------------------------------------------------------------------

H.tests = {}

function H.test(name, fn)
  H.tests[#H.tests + 1] = { name = name, fn = fn }
end

-- ---------------------------------------------------------------------------
-- Notifications (captured so tests can assert on them quietly)
-- ---------------------------------------------------------------------------

H.notifications = {}
vim.notify = function(message, level, opts)
  H.notifications[#H.notifications + 1] = {
    message = tostring(message),
    level = level or vim.log.levels.INFO,
    opts = opts,
  }
end

function H.clear_notices()
  H.notifications = {}
end

function H.notices_matching(plain)
  local found = {}
  for _, n in ipairs(H.notifications) do
    if n.message:find(plain, 1, true) then
      found[#found + 1] = n
    end
  end
  return found
end

function H.has_notice(plain)
  return #H.notices_matching(plain) > 0
end

function H.dump_notices()
  local lines = {}
  for _, n in ipairs(H.notifications) do
    lines[#lines + 1] = string.format("[%s] %s", tostring(n.level), n.message)
  end
  return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- Temporary files and buffers
-- ---------------------------------------------------------------------------

H.tmpdirs = {}

function H.tmpdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local real = uv.fs_realpath(dir) or dir
  local normalized = vim.fs.normalize(real)
  H.tmpdirs[#H.tmpdirs + 1] = normalized
  return normalized
end

function H.write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local ok = vim.fn.writefile(lines or {}, path)
  assert(ok == 0, "could not write " .. path)
end

function H.read_file(path)
  return vim.fn.readfile(path)
end

--- Create a temporary project directory with a .git marker and files.
---@param files table<string, string[]>|nil relative path -> lines
---@return string root, table<string, string> paths
function H.project(files)
  local dir = H.tmpdir()
  vim.fn.mkdir(dir .. "/.git", "p")
  local paths = {}
  for rel, lines in pairs(files or {}) do
    local p = dir .. "/" .. rel
    H.write_file(p, lines)
    paths[rel] = p
  end
  return dir, paths
end

--- Write a file (unless lines is nil) and open it with :edit.
---@return integer buf
function H.open_file(path, lines)
  if lines ~= nil then
    H.write_file(path, lines)
  end
  vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  return api.nvim_get_current_buf()
end

function H.buf_lines(buf)
  buf = buf or 0
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

function H.buf_text(buf)
  return table.concat(H.buf_lines(buf), "\n")
end

function H.set_lines(buf, first, last, lines)
  api.nvim_buf_set_lines(buf or 0, first, last, true, lines)
end

function H.cursor(line, col)
  api.nvim_win_set_cursor(0, { line, col or 0 })
end

-- ---------------------------------------------------------------------------
-- Mock HTTP server (python3 stdlib) with a request log
-- ---------------------------------------------------------------------------

H._server = nil

function H.start_server()
  if H._server then
    return H._server
  end
  local logdir = H.tmpdir()
  local logfile = logdir .. "/requests.jsonl"
  H.write_file(logfile, {})
  local script = H.root .. "/tests/mock_server.py"
  local state = { port = nil, out = "", err = "", exited = false, code = nil }
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)
  local handle, pid = uv.spawn("python3", {
    args = { script, logfile },
    stdio = { nil, stdout, stderr },
  }, function(code, signal)
    state.exited = true
    state.code = code
    state.signal = signal
  end)
  if not handle then
    H.fail("could not spawn mock server (python3 missing?)")
  end
  stdout:read_start(function(_, data)
    if data then
      state.out = state.out .. data
      local port = state.out:match("^(%d+)")
      if port and not state.port then
        state.port = tonumber(port)
      end
    end
  end)
  stderr:read_start(function(_, data)
    if data then
      state.err = state.err .. data
    end
  end)
  vim.wait(5000, function()
    return state.port ~= nil or state.exited
  end, 5)
  if not state.port then
    H.fail("mock server failed to start: " .. state.err .. " " .. state.out)
  end
  H._server = {
    state = state,
    handle = handle,
    stdout = stdout,
    stderr = stderr,
    logfile = logfile,
    tmp = logdir,
  }
  H.clear_requests()
  return H._server
end

function H.stop_server()
  local s = H._server
  if not s then
    return
  end
  H._server = nil
  if not s.state.exited then
    pcall(s.handle.kill, s.handle, "sigterm")
    vim.wait(2000, function()
      return s.state.exited
    end, 5)
  end
  pcall(s.handle.close, s.handle)
  pcall(s.stdout.close, s.stdout)
  pcall(s.stderr.close, s.stderr)
end

function H.server_url()
  local s = H._server
  if not s then
    H.fail("mock server is not running")
  end
  return "http://127.0.0.1:" .. tostring(s.state.port)
end

function H.clear_requests()
  local s = H._server
  if s then
    H.write_file(s.logfile, {})
  end
end

function H.requests()
  local s = H._server
  if not s then
    return {}
  end
  local result = {}
  local ok, lines = pcall(vim.fn.readfile, s.logfile)
  if not ok then
    return result
  end
  for _, line in ipairs(lines) do
    if line ~= "" then
      local decoded_ok, decoded = pcall(vim.json.decode, line)
      if decoded_ok and type(decoded) == "table" then
        result[#result + 1] = decoded
      end
    end
  end
  return result
end

function H.requests_where(predicate)
  local result = {}
  for _, req in ipairs(H.requests()) do
    if predicate(req) then
      result[#result + 1] = req
    end
  end
  return result
end

function H.requests_ending(suffix)
  return H.requests_where(function(req)
    return req.path:sub(-#suffix) == suffix
  end)
end

function H.wait_for_request(predicate, timeout)
  local ok = vim.wait(timeout or 5000, function()
    return #H.requests_where(predicate) > 0
  end, 10)
  if not ok then
    H.fail("timed out waiting for mock server request")
  end
  return H.requests_where(predicate)
end

-- ---------------------------------------------------------------------------
-- Environment and wtf setup
-- ---------------------------------------------------------------------------

local ENV_KEYS = {
  "OPENAI_API_KEY",
  "GH_COPILOT_TOKEN",
  "GITHUB_COPILOT_TOKEN",
  "GITHUB_TOKEN",
  "CODESPACES",
  "XDG_CONFIG_HOME",
  "XDG_DATA_HOME",
  "XDG_STATE_HOME",
  "XDG_CACHE_HOME",
  "HOME",
  "LOCALAPPDATA",
}
local env_snapshot = {}
for _, key in ipairs(ENV_KEYS) do
  env_snapshot[key] = vim.env[key]
end

function H.restore_env()
  for key, value in pairs(env_snapshot) do
    vim.env[key] = value
  end
end

--- Deep-merge overrides, treating vim.NIL as an explicit "unset this key".
local function merge_with_nils(base, overrides)
  local clean = vim.deepcopy(overrides or {})
  local removals = {}
  local function walk(tbl, path)
    for key, value in pairs(tbl) do
      if value == vim.NIL then
        removals[#removals + 1] = { path = vim.deepcopy(path), key = key }
      elseif type(value) == "table" then
        local child = vim.deepcopy(path)
        child[#child + 1] = key
        walk(value, child)
      end
    end
  end
  walk(clean, {})
  local function strip(tbl)
    for key, value in pairs(tbl) do
      if value == vim.NIL then
        tbl[key] = nil
      elseif type(value) == "table" then
        strip(value)
      end
    end
  end
  strip(clean)
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(base), clean)
  for _, item in ipairs(removals) do
    local target = merged
    for _, key in ipairs(item.path) do
      target = target[key]
    end
    if type(target) == "table" then
      target[item.key] = nil
    end
  end
  return merged
end

H.merge = merge_with_nils

function H.default_options(overrides)
  local opts = {
    storage_dir = H.tmpdir(),
    provider = "openai",
    providers = {
      openai = {
        endpoint = H.server_url() .. "/ok/v1",
        api_key = "sk-test-openai-secret",
        model = "mock-model",
        timeout = 10,
      },
    },
  }
  if overrides then
    opts = merge_with_nils(opts, overrides)
  end
  return opts
end

function H.setup(overrides)
  local wtf = require("wtf")
  local opts = H.default_options(overrides)
  wtf.setup(opts)
  return opts
end

-- ---------------------------------------------------------------------------
-- UI interaction helpers
-- ---------------------------------------------------------------------------

function H.press(mode, lhs)
  local map = vim.fn.maparg(lhs, mode, false, true)
  if type(map) ~= "table" or type(map.callback) ~= "function" then
    H.fail(string.format("no Lua mapping for %s in mode %s (current buffer %s)", lhs, mode, tostring(api.nvim_get_current_buf())))
  end
  return map.callback()
end

--- Replace the prompt buffer's contents and submit with <C-s> (insert mode).
function H.submit_prompt(text)
  local ui = require("wtf.ui")
  local pv = ui._prompt_state()
  if not (pv and not pv.closed and api.nvim_buf_is_valid(pv.buf)) then
    H.fail("question prompt is not open")
  end
  api.nvim_buf_set_lines(pv.buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
  if api.nvim_win_is_valid(pv.win) and api.nvim_get_current_win() ~= pv.win then
    api.nvim_set_current_win(pv.win)
  end
  H.press("i", "<C-s>")
end

function H.current_conversation_view()
  local ui = require("wtf.ui")
  local win = api.nvim_get_current_win()
  for _, view in pairs(ui._conversation_views()) do
    if view.win == win and not view.closed then
      return view
    end
  end
  return nil
end

function H.current_conversation_id()
  local view = H.current_conversation_view()
  return view and view.id or nil
end

function H.wait_until(predicate, timeout, what)
  local ok = vim.wait(timeout or 5000, predicate, 10)
  if ok ~= true then
    error("timed out waiting for " .. (what or "condition") .. "\nnotifications:\n" .. H.dump_notices(), 2)
  end
end

--- Wait for a conversation's trailing user message to be answered.
function H.wait_for_answer(id, timeout)
  local conversation = require("wtf.conversation")
  local store = require("wtf.store")
  local result = nil
  H.wait_until(function()
    if conversation.is_pending(id) then
      return false
    end
    local conv = store.load_conversation(id)
    if conv and #conv.messages > 0 and conv.messages[#conv.messages].role == "assistant" then
      result = conv
      return true
    end
    return false
  end, timeout or 5000, "answer for " .. tostring(id))
  return result
end

function H.wait_for_failure(id, timeout)
  local conversation = require("wtf.conversation")
  H.wait_until(function()
    if conversation.is_pending(id) then
      return false
    end
    local state = conversation._state()
    return state.failures[id] ~= nil
  end, timeout or 5000, "failure state for " .. tostring(id))
  return conversation._state().failures[id]
end

--- Run the complete ask flow for an existing buffer:
--- calls wtf.ask with a linewise selection, submits the prompt and returns
--- the conversation id (does not wait for the answer).
function H.ask_lines(buf, start_line, end_line, question)
  local wtf = require("wtf")
  local ui = require("wtf.ui")
  vim.api.nvim_set_current_buf(buf)
  local selection = wtf.ask({
    mode = "V",
    pos1 = { 0, start_line, 1, 0 },
    pos2 = { 0, end_line, 1, 0 },
  })
  if not selection then
    H.fail("ask did not open a prompt; notices:\n" .. H.dump_notices())
  end
  H.submit_prompt(question)
  local view = H.current_conversation_view()
  if not view then
    -- The conversation window may not be focused; find the newest view.
    local best = nil
    for _, v in pairs(ui._conversation_views()) do
      if not v.closed then
        best = v
      end
    end
    view = best
  end
  if not view then
    H.fail("conversation window did not open; notices:\n" .. H.dump_notices())
  end
  return view.id, selection
end

--- Convenience: ask and wait for the answer to arrive.
function H.ask_and_wait(buf, start_line, end_line, question, timeout)
  local id = H.ask_lines(buf, start_line, end_line, question)
  local conv = H.wait_for_answer(id, timeout)
  return id, conv
end

--- Save a conversation with an anchor captured from the current buffer and
--- start tracking it, without sending any request.
function H.track_selection(buf, path, start_line, end_line, opts)
  opts = opts or {}
  local anchor = require("wtf.anchor")
  local store = require("wtf.store")
  local selection = anchor.capture(buf, "V", { 0, start_line, 1, 0 }, { 0, end_line, 1, 0 })
  assert(selection, "selection capture failed")
  local info = store.project_for(path)
  local now = os.time()
  local conv = {
    version = 1,
    id = store.new_id(),
    title = opts.title or "Test conversation",
    project = info.id,
    project_root = info.root,
    file = path,
    file_id = store.file_id(path),
    filetype = opts.filetype or "lua",
    status = "active",
    created_at = now,
    updated_at = now,
    anchor = selection,
    messages = {
      { role = "user", content = opts.question or "Explain this code.", created_at = now },
      { role = "assistant", content = opts.answer or "It does the thing.", created_at = now },
    },
  }
  assert(store.save_conversation(conv))
  anchor.track(buf, conv)
  return conv, selection
end

function H.sign_marks(buf)
  local anchor = require("wtf.anchor")
  return api.nvim_buf_get_extmarks(buf, anchor._ns_sign, 0, -1, { details = true })
end

function H.sign_rows(buf)
  local rows = {}
  for _, mark in ipairs(H.sign_marks(buf)) do
    rows[#rows + 1] = mark[2] + 1 -- 1-based line number
  end
  table.sort(rows)
  return rows
end

function H.status_of(id)
  local store = require("wtf.store")
  local conv = store.load_conversation(id)
  return conv and conv.status or nil
end

function H.reconcile(buf)
  local anchor = require("wtf.anchor")
  anchor.reconcile_buffer(buf)
end

-- ---------------------------------------------------------------------------
-- Lifecycle around each test
-- ---------------------------------------------------------------------------

local ORIGINAL_CONFIRM = nil

function H.before_each()
  local wtf = require("wtf")
  local ui = require("wtf.ui")
  if ORIGINAL_CONFIRM == nil then
    ORIGINAL_CONFIRM = wtf._confirm_delete
  end
  wtf._confirm_delete = ORIGINAL_CONFIRM
  H.restore_env()
  H.notifications = {}
  H.tmpdirs = {}
  vim.o.hidden = true
  vim.o.swapfile = false
  vim.o.more = false
  vim.o.report = 10000
  vim.o.shortmess = vim.o.shortmess .. "I"
  H.start_server()
  wtf.setup(H.default_options())
  H.clear_requests()
  H.clear_notices()
end

function H.after_each()
  local wtf = require("wtf")
  -- Cancel requests and close all Wtf windows before tearing down buffers.
  pcall(wtf.setup, {
    storage_dir = H.tmpdir(),
    provider = "openai",
    providers = { openai = { api_key = "x", endpoint = "http://127.0.0.1:1/v1", timeout = 1 } },
  })
  if ORIGINAL_CONFIRM ~= nil then
    wtf._confirm_delete = ORIGINAL_CONFIRM
  end
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  pcall(vim.cmd, "silent! only!")
  pcall(vim.cmd, "silent! enew!")
  H.stop_server()
  H.restore_env()
  for _, dir in ipairs(H.tmpdirs) do
    pcall(vim.fn.delete, dir, "rf")
  end
  H.tmpdirs = {}
end

return H
