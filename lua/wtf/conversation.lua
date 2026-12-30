--- Conversation lifecycle: creation, follow-ups, provider requests,
--- archiving, deletion, listing, and prompt construction.
local M = {}

local config = require("wtf.config")
local store = require("wtf.store")
local anchor = require("wtf.anchor")
local provider = require("wtf.provider")
local ui = require("wtf.ui")

M.DEFAULT_SYSTEM_PROMPT = [[
You are Wtf.nvim, a patient programming tutor living inside Neovim.

Your job is to help the user understand the selected code, not to rewrite it for them.
- Explain what the code does step by step, focusing on why each part is needed.
- Explain algorithms, data structures, edge cases, and time/space complexity when relevant.
- Trace execution with small examples when that makes the explanation clearer.
- Identify likely logical mistakes by explaining the reasoning, not by silently fixing them.
- Give hints before full solutions when the user is working through a problem.
- Do not rewrite or replace the selected code unless the user explicitly asks you to. When asked for an alternative, explain the idea and show only the smallest example needed.
- It is fine to answer ordinary conversational follow-up questions.
- Use concise Markdown and put code examples in fenced blocks with a language tag.
- You have no tools and cannot edit files. The user only sees the text you write.
]]

local pending = {}
local failures = {}

local function notify(message, level)
  ui.notify(message, level)
end

local function flags_for(id)
  return {
    pending = pending[id] ~= nil,
    failure = failures[id],
  }
end

local function update_ui_for(id, conv)
  if not conv then
    return false
  end
  return ui.update_conversation(conv, flags_for(id))
end

local function cancel_pending_silently(id)
  local entry = pending[id]
  if entry then
    pending[id] = nil
    if entry.handle then
      pcall(entry.handle.cancel)
    end
  end
end

---@param id string
---@return boolean
function M.is_pending(id)
  return pending[id] ~= nil
end

local function truncate_title(text)
  local title = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #title > 72 then
    local cut = vim.fn.strcharpart(title, 0, 71)
    title = cut .. "…"
  end
  if title == "" then
    title = "Untitled conversation"
  end
  return title
end

local function relative_path(conv)
  local file = conv.file or ""
  local root = conv.project_root
  if root and root ~= "" then
    local prefix = root == "/" and "/" or (root .. "/")
    if file:sub(1, #prefix) == prefix then
      return (file:sub(#prefix + 1):gsub("\\", "/"))
    end
  end
  return (vim.fs.basename(file):gsub("\\", "/"))
end

local function context_block(conv)
  local snippet = conv.anchor.original_snippet
  local ft = (conv.filetype or ""):gsub("[^%w_+%-]", "")
  local longest = 2
  for run in snippet:gmatch("`+") do
    if #run > longest then
      longest = #run
    end
  end
  local fence = string.rep("`", longest + 1)
  local rel = relative_path(conv)
  local header
  if ft ~= "" and rel ~= "" then
    header = string.format("Selected code (%s) from %s:", ft, rel)
  elseif ft ~= "" then
    header = string.format("Selected code (%s):", ft)
  elseif rel ~= "" then
    header = string.format("Selected code from %s:", rel)
  else
    header = "Selected code:"
  end
  local parts = {
    header,
    fence .. ft .. "\n" .. snippet .. "\n" .. fence,
  }
  if conv.status == "stale" then
    parts[#parts + 1] = "Note: the selected code has changed in the file since this conversation began. The snippet above is the code as originally selected."
  elseif conv.status == "orphaned" then
    parts[#parts + 1] = "Note: the selected code was deleted or could not be located in the file. The snippet above is the code as originally selected."
  elseif conv.status == "archived" then
    parts[#parts + 1] = "Note: this conversation is archived. The snippet above is the code as originally selected."
  end
  return table.concat(parts, "\n\n")
end

--- Build the request payload: system prompt + selected-code context + the
--- most recent conversation messages.
---@param conv table
---@return table[]|nil messages, string|nil err
function M.build_messages(conv)
  local ctx = {
    snippet = conv.anchor.original_snippet,
    filetype = conv.filetype or "",
    file = relative_path(conv),
    status = conv.status,
    title = conv.title,
  }
  local base = config.options.system_prompt
  if base == nil then
    base = M.DEFAULT_SYSTEM_PROMPT
  elseif type(base) == "function" then
    local ok, result = pcall(base, ctx)
    if not ok then
      return nil, "system_prompt failed: " .. tostring(result)
    end
    if type(result) ~= "string" then
      return nil, "system_prompt must return a string."
    end
    base = result
  end

  local context = context_block(conv)
  local system = base ~= "" and (base .. "\n\n" .. context) or context
  local all = {
    { role = "system", content = system },
  }

  local messages = conv.messages or {}
  local max_history = config.options.max_history
  local start_index = 1
  if #messages > max_history then
    start_index = #messages - max_history + 1
    while start_index <= #messages and messages[start_index].role ~= "user" do
      start_index = start_index + 1
    end
  end
  for i = start_index, #messages do
    local message = messages[i]
    if (message.role == "user" or message.role == "assistant") and message.content ~= "" then
      all[#all + 1] = { role = message.role, content = message.content }
    end
  end
  if #all == 1 then
    return nil, "No messages to send."
  end
  return all
end

local function handle_response(id, entry, err, content)
  if pending[id] ~= entry then
    return
  end
  pending[id] = nil

  if err or type(content) ~= "string" or vim.trim(content) == "" then
    local message = err or "The model returned an empty response."
    failures[id] = { message = message, kind = "error" }
    local conv = store.load_conversation(id)
    if update_ui_for(id, conv) == false and conv ~= nil then
      notify(message, vim.log.levels.ERROR)
    end
    return
  end

  local conv = store.load_conversation(id)
  if not conv then
    return
  end
  local now = os.time()
  conv.messages[#conv.messages + 1] = {
    role = "assistant",
    content = content,
    created_at = now,
  }
  conv.updated_at = now
  failures[id] = nil
  local ok, save_err = store.save_conversation(conv)
  if not ok then
    local message = "Could not save the response: " .. tostring(save_err)
    failures[id] = { message = message, kind = "error" }
    update_ui_for(id, conv)
    return
  end
  if update_ui_for(id, conv) == false then
    notify("Answer ready — :WtfOpen to read.", vim.log.levels.INFO)
  end
end

--- Send the last (unanswered) user message of a conversation to the provider.
---@param id string
---@return boolean|nil ok, string|nil err
function M.send(id)
  if pending[id] then
    return nil, "A response is still pending. Press x in the conversation window to cancel it."
  end
  local conv = store.load_conversation(id)
  if not conv then
    return nil, "Conversation not found."
  end
  if #conv.messages == 0 or conv.messages[#conv.messages].role ~= "user" then
    return nil, "Nothing to send."
  end
  failures[id] = nil
  local messages, build_err = M.build_messages(conv)
  if not messages then
    failures[id] = { message = build_err, kind = "error" }
    update_ui_for(id, conv)
    return true
  end

  local entry = { token = {}, handle = nil }
  pending[id] = entry
  local handle, start_err = provider.chat(messages, function(err, content)
    handle_response(id, entry, err, content)
  end)
  if not handle then
    if pending[id] == entry then
      pending[id] = nil
      failures[id] = { message = start_err or "Could not start the request.", kind = "error" }
      update_ui_for(id, store.load_conversation(id))
    end
    return true
  end
  entry.handle = handle
  if pending[id] == entry then
    update_ui_for(id, conv)
  end
  return true
end

--- Create and persist a new conversation, track its anchor, and send the
--- first question asynchronously.
---@param buf integer
---@param path string
---@param selection table Result of anchor.capture()
---@param question string
---@return table|nil conv, string|nil err
function M.create(buf, path, selection, question)
  question = vim.trim(question)
  if question == "" then
    return nil, "Type a question first."
  end
  local info = store.project_for(path)
  local now = os.time()
  local filetype = vim.bo[buf].filetype or ""
  if filetype == "" then
    filetype = vim.filetype.match({ buf = buf, filename = path }) or ""
  end
  local conv = {
    version = 1,
    id = store.new_id(),
    title = truncate_title(question),
    project = info.id,
    project_root = info.root,
    file = path,
    file_id = store.file_id(path),
    filetype = filetype,
    status = "active",
    created_at = now,
    updated_at = now,
    anchor = vim.deepcopy(selection),
    messages = {
      { role = "user", content = question, created_at = now },
    },
  }
  local ok, err = store.save_conversation(conv)
  if not ok then
    return nil, "Could not save conversation: " .. tostring(err)
  end
  anchor.track(buf, conv)
  M.send(conv.id)
  return conv
end

--- Open a conversation in the floating history window (or focus it).
---@param id string
---@return table|nil conv, string|nil err
function M.open(id)
  local conv, err = store.load_conversation(id)
  if not conv then
    notify("Could not open conversation: " .. tostring(err or "not found"), vim.log.levels.ERROR)
    return nil, err
  end
  ui.open_conversation(conv, {
    pending = pending[id] ~= nil,
    failure = failures[id],
    on_submit = function(text)
      return M.followup(id, text)
    end,
    on_retry = function()
      return M.retry(id)
    end,
    on_cancel = function()
      M.cancel(id)
    end,
  })
  return conv
end

--- Ask a follow-up question in an existing conversation.
---@param id string
---@param text string
---@return boolean ok, string|nil err
function M.followup(id, text)
  text = vim.trim(text)
  if text == "" then
    return false, "Type a question first."
  end
  if pending[id] then
    return false, "A response is still pending. Press Esc, then x in the conversation window to cancel it."
  end
  local conv = store.load_conversation(id)
  if not conv then
    return false, "Conversation no longer exists."
  end
  local now = os.time()
  conv.messages[#conv.messages + 1] = {
    role = "user",
    content = text,
    created_at = now,
  }
  conv.updated_at = now
  if not conv.title or conv.title == "" then
    conv.title = truncate_title(text)
  end
  failures[id] = nil
  local ok, err = store.save_conversation(conv)
  if not ok then
    return false, "Could not save conversation: " .. tostring(err)
  end
  local sent, send_err = M.send(id)
  if not sent then
    return false, send_err
  end
  return true
end

--- Retry the last unanswered user message.
---@param id string
---@return boolean ok, string|nil err
function M.retry(id)
  if pending[id] then
    return false, "A response is still pending."
  end
  local conv = store.load_conversation(id)
  if not conv then
    return false, "Conversation not found."
  end
  if #conv.messages == 0 or conv.messages[#conv.messages].role ~= "user" then
    return false, "Nothing to retry."
  end
  failures[id] = nil
  local sent, err = M.send(id)
  if not sent then
    return false, err
  end
  return true
end

--- Cancel an in-flight request. The user's question stays in history and can
--- be retried with `r` in the conversation window.
---@param id string
---@return boolean cancelled
function M.cancel(id)
  local entry = pending[id]
  if not entry then
    return false
  end
  pending[id] = nil
  if entry.handle then
    pcall(entry.handle.cancel)
  end
  failures[id] = { message = "Request cancelled.", kind = "cancelled" }
  local conv = store.load_conversation(id)
  local shown = update_ui_for(id, conv)
  if not shown and conv then
    notify("Request cancelled.", vim.log.levels.INFO)
  end
  return true
end

--- Archive a conversation: remove its sign, preserve all history.
---@param id string
---@return boolean|nil ok, string|nil err
function M.archive(id)
  local conv, load_err = store.load_conversation(id)
  if not conv then
    return nil, load_err or "Conversation not found."
  end
  if conv.status == "archived" then
    return nil, "Conversation is already archived."
  end
  cancel_pending_silently(id)
  failures[id] = nil
  conv.status = "archived"
  conv.archived_at = os.time()
  local ok, err = store.save_conversation(conv)
  if not ok then
    return nil, "Could not archive conversation: " .. tostring(err)
  end
  anchor.forget(id)
  update_ui_for(id, conv)
  return true
end

--- Permanently delete a conversation and close its window.
---@param id string
---@return boolean|nil ok, string|nil err
function M.remove(id)
  cancel_pending_silently(id)
  failures[id] = nil
  local ok, err = store.delete_conversation(id)
  if not ok then
    return nil, "Could not delete conversation: " .. tostring(err)
  end
  anchor.forget(id)
  ui.close_conversation(id)
  return true
end

local function sort_conversations(list)
  table.sort(list, function(a, b)
    if a.updated_at == b.updated_at then
      return a.id < b.id
    end
    return a.updated_at > b.updated_at
  end)
  return list
end

--- List conversations for a file, the current project, or every project.
---@param scope "file"|"project"|"all"|nil
---@param path string|nil Current file path (may be nil for unnamed buffers)
---@return table[] conversations, string effective_scope
function M.list(scope, path)
  if scope ~= "file" and scope ~= "project" and scope ~= "all" then
    scope = "file"
  end
  if scope == "all" then
    return sort_conversations(store.list_all()), scope
  elseif scope == "project" then
    local info = store.project_for(path)
    return sort_conversations(store.list_project(info.id)), scope
  end
  if not path then
    return {}, scope
  end
  return sort_conversations(store.resolve_file(path)), scope
end

--- Cancel all active requests and forget transient state (setup/reset).
function M.reset()
  for id, entry in pairs(pending) do
    if entry.handle then
      pcall(entry.handle.cancel)
    end
    pending[id] = nil
  end
  failures = {}
end

M._state = function()
  return { pending = vim.tbl_keys(pending), failures = failures }
end

return M
