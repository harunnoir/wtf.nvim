--- Wtf.nvim: ask educational questions about selected code, keep the answers
--- attached to that code, and come back to them later.
local M = {}

local api = vim.api

local config = require("wtf.config")
local store = require("wtf.store")
local anchor = require("wtf.anchor")
local conversation = require("wtf.conversation")
local ui = require("wtf.ui")

local configured = false
local installed_maps = {}

local function notify(message, level)
  ui.notify(message, level, { title = "Wtf" })
end

local function ensure_setup()
  if not configured then
    M.setup()
  end
end

-- ---------------------------------------------------------------------------
-- Keymaps
-- ---------------------------------------------------------------------------

local function remove_installed_maps()
  for _, item in ipairs(installed_maps) do
    local map = vim.fn.maparg(item.lhs, item.mode, false, true)
    if type(map) == "table" and map.callback == item.callback then
      pcall(vim.keymap.del, item.mode, item.lhs)
    end
  end
  installed_maps = {}
end

local function install_maps()
  local maps = config.options.keymaps or {}
  local specs = {
    { name = "ask", mode = "x", callback = function() M.ask() end, desc = "Wtf: ask about selection" },
    { name = "open", mode = "n", callback = function() M.open() end, desc = "Wtf: open conversation at cursor" },
    { name = "list", mode = "n", callback = function() M.list() end, desc = "Wtf: list conversations" },
  }
  for _, spec in ipairs(specs) do
    local lhs = maps[spec.name]
    if type(lhs) == "string" and lhs ~= "" then
      if vim.fn.maparg(lhs, spec.mode) ~= "" then
        notify(
          string.format("Keymap %s already exists; skipped. Customise keymaps in wtf.setup().", lhs),
          vim.log.levels.INFO
        )
      else
        local ok = pcall(vim.keymap.set, spec.mode, lhs, spec.callback, {
          silent = true,
          desc = spec.desc,
        })
        if ok then
          installed_maps[#installed_maps + 1] = { mode = spec.mode, lhs = lhs, callback = spec.callback }
        end
      end
    end
  end
end

local function ask_key_label()
  local lhs = config.options.keymaps and config.options.keymaps.ask
  if type(lhs) == "string" and lhs ~= "" then
    return lhs
  end
  return ":WtfAsk"
end

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------

--- Configure wtf.nvim. Safe to call again; previous Wtf windows are closed,
--- in-flight requests are cancelled, and tracking is rebuilt from storage.
---@param opts table|nil
function M.setup(opts)
  config.setup(opts)
  conversation.reset()
  store.configure()
  ui.setup()
  anchor.setup()
  remove_installed_maps()
  install_maps()
  configured = true
  M._define_commands()

  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and store.buffer_path(buf) then
      anchor.attach_buffer(buf)
    end
  end
end

-- ---------------------------------------------------------------------------
-- Ask
-- ---------------------------------------------------------------------------

local function open_question_prompt(buf, path, selection)
  local filetype = ""
  if api.nvim_buf_is_valid(buf) then
    filetype = vim.bo[buf].filetype or ""
  end
  if filetype == "" then
    filetype = vim.filetype.match({ filename = path }) or ""
  end
  local label = filetype ~= "" and filetype or vim.fs.basename(path)
  local range_text
  if selection.start_line == selection.end_line then
    range_text = "line " .. tostring(selection.start_line)
  else
    range_text = string.format("lines %d–%d", selection.start_line, selection.end_line)
  end
  local preview = vim.split(selection.original_snippet:gsub("\r\n", "\n"), "\n", { plain = true })
  local created_id = nil

  ui.prompt({
    title = string.format(" Wtf · %s · %s ", label, range_text),
    preview = preview,
    on_submit = function(text)
      if not api.nvim_buf_is_valid(buf) then
        return nil, "The source buffer is no longer available."
      end
      local current = store.buffer_path(buf)
      if current then
        path = current
      end
      local conv, err = conversation.create(buf, path, selection, text)
      if not conv then
        return nil, err
      end
      created_id = conv.id
      return conv
    end,
    after_submit = function()
      if created_id then
        conversation.open(created_id)
      end
    end,
  })
end

--- Ask about the current visual selection. When called programmatically,
--- pass { buf, mode = "v"|"V"|"\22", pos1, pos2 } to skip mode detection.
---@param opts table|nil
---@return table|nil selection
function M.ask(opts)
  ensure_setup()
  opts = opts or {}
  local buf = opts.buf or api.nvim_get_current_buf()
  local mode = opts.mode
  local pos1 = opts.pos1
  local pos2 = opts.pos2

  if not mode then
    local current_mode = vim.fn.mode()
    if current_mode == "v" or current_mode == "V" or current_mode == "\22" then
      mode = current_mode
      pos1 = pos1 or vim.fn.getpos("v")
      pos2 = pos2 or vim.fn.getpos(".")
      -- Leave visual mode before opening the prompt window.
      local esc = api.nvim_replace_termcodes("<Esc>", true, false, true)
      vim.cmd("normal! " .. esc)
    else
      notify("Select some code in visual mode first, then press " .. ask_key_label() .. ".", vim.log.levels.INFO)
      return nil
    end
  end

  local path = store.buffer_path(buf)
  if not path then
    notify("Wtf needs a file-backed buffer. Save this buffer to a file first.", vim.log.levels.WARN)
    return nil
  end

  local selection, err = anchor.capture(buf, mode, pos1, pos2)
  if not selection then
    notify(err or "No selection to ask about.", vim.log.levels.WARN)
    return nil
  end

  open_question_prompt(buf, path, selection)
  return selection
end

-- ---------------------------------------------------------------------------
-- Open / List
-- ---------------------------------------------------------------------------

--- Open the conversation anchored at the cursor, or let the user pick when
--- several active conversations cover that line.
function M.open()
  ensure_setup()
  local buf = api.nvim_get_current_buf()
  local path = store.buffer_path(buf)
  if not path then
    notify("Wtf needs a file-backed buffer to find conversations.", vim.log.levels.INFO)
    return
  end
  anchor.ensure_attached(buf)
  anchor.reconcile_buffer(buf)
  local line = api.nvim_win_get_cursor(0)[1]
  local found = anchor.active_at(buf, line)
  if #found == 0 then
    notify(
      string.format(
        "No conversation here. Select code and press %s to ask, or use :WtfList.",
        ask_key_label()
      ),
      vim.log.levels.INFO
    )
    return
  elseif #found == 1 then
    conversation.open(found[1].id)
  else
    ui.select(" Wtf · conversations at cursor ", found, function(conv)
      conversation.open(conv.id)
    end)
  end
end

local SCOPES = { file = true, project = true, all = true }
local NEXT_SCOPE = { file = "project", project = "all", all = "file" }

local EMPTY_MESSAGES = {
  file = "No conversations in this file yet.",
  project = "No conversations in this project yet.",
  all = "No conversations yet. Select code and press your ask keymap to start one.",
}

--- Open the conversation list. Scope defaults to the current file and can be
--- cycled (file -> project -> all) from the list window with `a`.
---@param scope "file"|"project"|"all"|nil
function M.list(scope)
  ensure_setup()
  if scope ~= nil and not SCOPES[scope] then
    notify(string.format("Unknown scope %q (expected file, project, or all).", tostring(scope)), vim.log.levels.WARN)
    return
  end
  local effective = scope or "file"
  local list_state = ui._list_state()
  local path
  if list_state and not list_state.closed then
    -- Toggling scope from inside the list window: keep the source file that
    -- was current when the list opened.
    path = list_state.current_path
  else
    path = store.buffer_path(api.nvim_get_current_buf())
  end
  local entries = conversation.list(effective, path)
  ui.show_list({
    scope = effective,
    entries = entries,
    current_path = path,
    empty_message = EMPTY_MESSAGES[effective],
    on_choose = function(conv)
      conversation.open(conv.id)
    end,
    on_toggle = function()
      M.list(NEXT_SCOPE[effective])
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Archive / Delete
-- ---------------------------------------------------------------------------

local function active_at_cursor()
  local buf = api.nvim_get_current_buf()
  local path = store.buffer_path(buf)
  if not path then
    return nil, "This buffer is not backed by a file."
  end
  anchor.ensure_attached(buf)
  anchor.reconcile_buffer(buf)
  local line = api.nvim_win_get_cursor(0)[1]
  return anchor.active_at(buf, line)
end

--- Resolve the conversation being acted on: the open conversation window,
--- the active conversation at the cursor, or a picker when several overlap.
local function with_target(title, on_id)
  local buf = api.nvim_get_current_buf()
  local view = ui.conversation_for_buffer(buf)
  if view then
    on_id(view.id)
    return
  end
  local found, path_err = active_at_cursor()
  if not found then
    notify(path_err .. " Open a file or a conversation window first.", vim.log.levels.INFO)
    return
  end
  if #found == 0 then
    notify("No active conversation at the cursor. Use :WtfList to see every conversation.", vim.log.levels.INFO)
    return
  end
  if #found == 1 then
    on_id(found[1].id)
    return
  end
  ui.select(title, found, function(conv)
    on_id(conv.id)
  end)
end

--- Confirmation hook for permanent deletion (overridable in tests).
---@param conv table|nil
---@return boolean
function M._confirm_delete(conv)
  local prompt = "Delete this conversation permanently?"
  if conv and conv.title then
    prompt = string.format("Delete this conversation permanently?\n\n%s", conv.title)
  end
  return vim.fn.confirm(prompt, "&Delete\n&Cancel", 2) == 1
end

--- Archive the conversation at the cursor (or in the open conversation
--- window). History is kept; the sign is removed.
function M.archive()
  ensure_setup()
  with_target(" Wtf · archive conversation ", function(id)
    local ok, err = conversation.archive(id)
    if ok then
      notify("Conversation archived.")
    else
      notify(tostring(err or "Could not archive conversation."), vim.log.levels.WARN)
    end
  end)
end

--- Permanently delete the conversation at the cursor (or in the open window)
--- after an explicit confirmation.
function M.delete()
  ensure_setup()
  with_target(" Wtf · delete conversation ", function(id)
    local conv = store.load_conversation(id)
    local confirmed = false
    local ok_confirm, result = pcall(M._confirm_delete, conv)
    confirmed = ok_confirm and result == true
    if not confirmed then
      notify("Delete cancelled.", vim.log.levels.INFO)
      return
    end
    local ok, err = conversation.remove(id)
    if ok then
      notify("Conversation deleted.")
    else
      notify(tostring(err or "Could not delete conversation."), vim.log.levels.WARN)
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Commands
-- ---------------------------------------------------------------------------

local function define_command(name, opts, callback)
  opts.force = true
  api.nvim_create_user_command(name, callback, opts)
end

--- Define user commands. Called from plugin/wtf.lua and setup(); idempotent.
function M._define_commands()
  define_command("WtfAsk", {
    range = true,
    desc = "Wtf: ask about the selected code",
  }, function(args)
    ensure_setup()
    if args.range > 0 then
      M.ask({
        mode = "V",
        pos1 = { 0, args.line1, 1, 0 },
        pos2 = { 0, args.line2, 1, 0 },
      })
    else
      M.ask()
    end
  end)

  define_command("WtfOpen", {
    desc = "Wtf: open the conversation anchored at the cursor",
  }, function()
    ensure_setup()
    M.open()
  end)

  define_command("WtfList", {
    nargs = "?",
    desc = "Wtf: list conversations (file, project, or all)",
    complete = function(arg_lead)
      local result = {}
      for _, scope in ipairs({ "file", "project", "all" }) do
        if scope:sub(1, #arg_lead) == arg_lead then
          result[#result + 1] = scope
        end
      end
      return result
    end,
  }, function(args)
    ensure_setup()
    local scope = args.args ~= "" and args.args or nil
    M.list(scope)
  end)

  define_command("WtfArchive", {
    desc = "Wtf: archive the conversation at the cursor or in the open window",
  }, function()
    ensure_setup()
    M.archive()
  end)

  define_command("WtfDelete", {
    desc = "Wtf: permanently delete the conversation at the cursor or in the open window",
  }, function()
    ensure_setup()
    M.delete()
  end)
end

-- Internal helpers exposed for tests.
M._is_configured = function()
  return configured
end
M._installed_maps = function()
  return vim.deepcopy(installed_maps)
end

return M
