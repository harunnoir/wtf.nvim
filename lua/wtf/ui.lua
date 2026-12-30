--- Native floating-window UI: question prompt, conversation history,
--- picker, and conversation list.
local M = {}

local api = vim.api
local config = require("wtf.config")

local ns_conv = api.nvim_create_namespace("wtf_ui_conversation")
local ns_list = api.nvim_create_namespace("wtf_ui_list")
local ns_prompt = api.nvim_create_namespace("wtf_ui_prompt")
local ns_picker = api.nvim_create_namespace("wtf_ui_picker")

local prompt_view = nil
local conv_views = {} -- [conversation id]
local list_view = nil
local picker_view = nil

local WINHIGHLIGHT = "Normal:WtfNormal,FloatBorder:WtfBorder,FloatTitle:WtfTitle,FloatFooter:WtfFooter"

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "Wtf" })
end

M.notify = notify

local function define_highlights()
  local function hl(name, spec)
    spec.default = true
    api.nvim_set_hl(0, name, spec)
  end
  hl("WtfNormal", { link = "NormalFloat" })
  hl("WtfBorder", { link = "FloatBorder" })
  hl("WtfTitle", { link = "FloatTitle" })
  hl("WtfFooter", { link = "FloatFooter" })
  hl("WtfSign", { link = "Comment" })
  hl("WtfRoleUser", { link = "Title" })
  hl("WtfRoleAssistant", { link = "Function" })
  hl("WtfMeta", { link = "Comment" })
  hl("WtfPending", { link = "Comment" })
  hl("WtfError", { link = "ErrorMsg" })
  hl("WtfPreview", { link = "Comment" })
  hl("WtfSource", { link = "Comment" })
  hl("WtfStatusActive", { link = "DiagnosticInfo" })
  hl("WtfStatusStale", { link = "DiagnosticWarn" })
  hl("WtfStatusArchived", { link = "Comment" })
  hl("WtfStatusOrphaned", { link = "Comment" })
  hl("WtfCursorLine", { link = "CursorLine" })
end

local function truncate_display(text, max_width)
  text = tostring(text or ""):gsub("\r", ""):gsub("\t", "  ")
  max_width = math.max(1, math.floor(max_width))
  if vim.fn.strdisplaywidth(text) <= max_width then
    return text
  end
  if max_width == 1 then
    return "…"
  end
  local out = {}
  local used = 0
  for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
    local w = vim.fn.strdisplaywidth(ch)
    if used + w > max_width - 1 then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out) .. "…"
end

local function resolve_dimension(value, total, margin)
  local n
  if value > 0 and value < 1 then
    n = math.floor(total * value)
  else
    n = math.floor(value)
  end
  local max_n = math.max(1, total - margin)
  return math.max(1, math.min(n, max_n))
end

local function base_geometry()
  local cols, lines = vim.o.columns, vim.o.lines
  local w = resolve_dimension(config.options.window.width, cols, 4)
  local h = resolve_dimension(config.options.window.height, lines, 4)
  w = math.max(w, math.min(40, cols - 4))
  h = math.max(h, math.min(6, lines - 4))
  w = math.max(1, math.min(w, cols - 4))
  h = math.max(1, math.min(h, lines - 4))
  local row = math.max(0, math.floor((lines - h - 2) / 2))
  local col = math.max(0, math.floor((cols - w - 2) / 2))
  return {
    relative = "editor",
    width = w,
    height = h,
    row = row,
    col = col,
    style = "minimal",
    border = config.options.window.border,
  }
end

local function set_win_opts(win, opts)
  local function set(name, value)
    pcall(api.nvim_set_option_value, name, value, { win = win })
  end
  set("wrap", opts.wrap ~= false)
  set("linebreak", true)
  set("number", false)
  set("relativenumber", false)
  set("signcolumn", "no")
  set("foldcolumn", "0")
  set("spell", false)
  set("list", false)
  set("cursorline", opts.cursorline == true)
  set("conceallevel", 0)
  set("concealcursor", "")
  set("winhighlight", opts.winhighlight or WINHIGHLIGHT)
  if opts.winfixbuf ~= nil then
    set("winfixbuf", opts.winfixbuf)
  end
end

local function make_scratch_buf(filetype, modifiable)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modeline = false
  vim.bo[buf].modifiable = modifiable ~= false
  if filetype then
    pcall(function()
      vim.bo[buf].filetype = filetype
    end)
  end
  return buf
end

local function close_win_buf(win, buf)
  if win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_win_close, win, true)
  end
  if buf and api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

-- ---------------------------------------------------------------------------
-- Prompt
-- ---------------------------------------------------------------------------

local function close_prompt_view(pv, restore_focus)
  if not pv or pv.closed then
    return
  end
  pv.closed = true
  if prompt_view == pv then
    prompt_view = nil
  end
  close_win_buf(pv.win, pv.buf)
  if restore_focus ~= false and api.nvim_win_is_valid(pv.origin) and api.nvim_get_current_win() ~= pv.origin then
    pcall(api.nvim_set_current_win, pv.origin)
  end
end

--- Close the active question prompt, if any.
function M.cancel_prompt()
  local pv = prompt_view
  if pv then
    close_prompt_view(pv, true)
    if pv.on_cancel then
      pcall(pv.on_cancel)
    end
  end
end

--- Open a compact multiline question prompt.
---@param opts table { title, preview, on_submit, after_submit, on_cancel, parent, footer, height }
---@return table prompt handle
function M.prompt(opts)
  opts = opts or {}
  if prompt_view then
    M.cancel_prompt()
  end
  local origin = api.nvim_get_current_win()
  local geo = base_geometry()
  local width = geo.width

  local preview_lines = {}
  local preview_limit = math.floor(config.options.window.preview or 0)
  if preview_limit > 0 and type(opts.preview) == "table" and #opts.preview > 0 then
    local source = opts.preview
    if #source > preview_limit then
      local shown = math.max(0, preview_limit - 1)
      for i = 1, shown do
        preview_lines[#preview_lines + 1] = "  " .. truncate_display(source[i], width - 4)
      end
      local remaining = #source - shown
      preview_lines[#preview_lines + 1] = string.format("  … %d more line%s", remaining, remaining == 1 and "" or "s")
    else
      for i = 1, #source do
        preview_lines[#preview_lines + 1] = "  " .. truncate_display(source[i], width - 4)
      end
    end
  end

  local cols, lines = vim.o.columns, vim.o.lines
  local height
  if opts.height then
    height = math.max(3, math.floor(opts.height))
  else
    height = math.max(4, #preview_lines + 2)
  end
  height = math.max(1, math.min(height, lines - 4))

  local cfg = {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height - 2) / 2)),
    col = geo.col,
    style = "minimal",
    border = config.options.window.border,
    title = opts.title or " Wtf · question ",
    title_pos = "center",
    footer = opts.footer or " Ctrl-S send · Esc cancel ",
    footer_pos = "right",
  }

  local buf = make_scratch_buf("wtf-prompt", true)
  api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  local win = api.nvim_open_win(buf, true, cfg)
  set_win_opts(win, { wrap = true })

  if #preview_lines > 0 then
    local virt = {}
    for _, line in ipairs(preview_lines) do
      virt[#virt + 1] = { { line, "WtfPreview" } }
    end
    pcall(api.nvim_buf_set_extmark, buf, ns_prompt, 0, 0, {
      virt_lines = virt,
      virt_lines_above = true,
    })
  end

  local pv = {
    win = win,
    buf = buf,
    origin = origin,
    parent = opts.parent,
    on_submit = opts.on_submit,
    after_submit = opts.after_submit,
    on_cancel = opts.on_cancel,
    submitted = false,
  }
  prompt_view = pv

  local function submit()
    if pv.closed or pv.submitting then
      return
    end
    local text = vim.trim(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if text == "" then
      notify("Type a question first.", vim.log.levels.WARN)
      return
    end
    pv.submitting = true
    local ok_call, accepted, err = pcall(pv.on_submit, text)
    pv.submitting = false
    if not ok_call then
      notify("Could not submit the question: " .. tostring(accepted), vim.log.levels.ERROR)
      return
    end
    if accepted then
      local after = pv.after_submit
      close_prompt_view(pv, true)
      if after then
        pcall(after)
      end
    elseif err then
      notify(err, vim.log.levels.WARN)
    end
  end

  local function cancel()
    if pv.closed then
      return
    end
    close_prompt_view(pv, true)
    if pv.on_cancel then
      pcall(pv.on_cancel)
    end
  end

  vim.keymap.set("i", "<C-s>", submit, { buffer = buf, nowait = true, silent = true, desc = "Wtf: send question" })
  vim.keymap.set("i", "<Esc>", cancel, { buffer = buf, nowait = true, silent = true, desc = "Wtf: cancel question" })
  vim.keymap.set("i", "<C-c>", cancel, { buffer = buf, nowait = true, silent = true, desc = "Wtf: cancel question" })
  vim.keymap.set("n", "<CR>", submit, { buffer = buf, nowait = true, silent = true, desc = "Wtf: send question" })
  vim.keymap.set("n", "<C-s>", submit, { buffer = buf, nowait = true, silent = true, desc = "Wtf: send question" })
  vim.keymap.set("n", "q", cancel, { buffer = buf, nowait = true, silent = true, desc = "Wtf: cancel question" })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, nowait = true, silent = true, desc = "Wtf: cancel question" })

  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    once = true,
    callback = function()
      submit()
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if prompt_view == pv and not pv.closed then
        pv.closed = true
        prompt_view = nil
      end
    end,
  })

  api.nvim_win_set_cursor(win, { 1, 0 })
  vim.cmd("startinsert")
  return pv
end

-- ---------------------------------------------------------------------------
-- Conversation window
-- ---------------------------------------------------------------------------

local function format_clock(ts)
  if type(ts) ~= "number" or ts <= 0 then
    return nil
  end
  return os.date("%H:%M", ts)
end

local function render_conversation(view, scroll_bottom)
  local buf = view.buf
  if not api.nvim_buf_is_valid(buf) or not api.nvim_win_is_valid(view.win) then
    return
  end
  local lines = {}
  local marks = {}

  local function add_role(role, ts)
    local row = #lines
    if role == "user" then
      lines[#lines + 1] = "You"
      marks[#marks + 1] = { row = row, hl = "WtfRoleUser", meta = format_clock(ts) }
    else
      lines[#lines + 1] = "Wtf"
      marks[#marks + 1] = { row = row, hl = "WtfRoleAssistant", meta = format_clock(ts) }
    end
    lines[#lines + 1] = ""
  end

  local function add_content(content, hl)
    local normalized = tostring(content or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    local content_lines = vim.split(normalized, "\n", { plain = true })
    if #content_lines == 0 then
      content_lines = { "" }
    end
    for _, line in ipairs(content_lines) do
      local row = #lines
      lines[#lines + 1] = line
      if hl then
        marks[#marks + 1] = { row = row, hl = hl }
      end
    end
  end

  for _, message in ipairs(view.conv.messages or {}) do
    add_role(message.role, message.created_at)
    add_content(message.content)
    lines[#lines + 1] = ""
  end

  if view.pending then
    add_role("assistant", nil)
    marks[#marks + 1] = { row = #lines, hl = "WtfPending" }
    lines[#lines + 1] = "Thinking…"
    lines[#lines + 1] = ""
  elseif view.failure then
    add_role("assistant", nil)
    local is_notice = view.failure.kind == "cancelled"
    local message = tostring(view.failure.message or "Unknown error")
    if not is_notice then
      message = "Request failed: " .. message
    end
    add_content(message, is_notice and "WtfMeta" or "WtfError")
    marks[#marks + 1] = { row = #lines, hl = "WtfMeta" }
    lines[#lines + 1] = "Press r to retry."
    lines[#lines + 1] = ""
  end

  while #lines > 1 and lines[#lines] == "" do
    table.remove(lines)
  end
  if #lines == 0 then
    lines = { "" }
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns_conv, 0, -1)

  for _, mark in ipairs(marks) do
    local row = mark.row
    if row >= 0 and row < #lines then
      local line = lines[row + 1] or ""
      if mark.meta then
        pcall(api.nvim_buf_set_extmark, buf, ns_conv, row, #line, {
          virt_text = { { "  · " .. mark.meta, "WtfMeta" } },
          virt_text_pos = "eol",
          priority = 210,
        })
      end
      if mark.hl then
        pcall(api.nvim_buf_set_extmark, buf, ns_conv, row, 0, {
          end_row = row + 1,
          end_col = 0,
          hl_group = mark.hl,
          hl_eol = false,
          priority = 200,
        })
      end
    end
  end

  local title = string.format(
    " Wtf · %s · %s ",
    vim.fs.basename(view.conv.file or "conversation"),
    view.conv.status
  )
  local footer = view.pending and " x cancel · q close " or " Enter ask · q close "
  local cfg = vim.deepcopy(view.cfg)
  cfg.title = title
  cfg.title_pos = "center"
  cfg.footer = footer
  cfg.footer_pos = "right"
  pcall(api.nvim_win_set_config, view.win, cfg)

  if scroll_bottom and api.nvim_win_is_valid(view.win) then
    pcall(api.nvim_win_set_cursor, view.win, { #lines, 0 })
    pcall(api.nvim_win_call, view.win, function()
      vim.cmd("normal! zb")
    end)
  end
end

local function close_conversation_view(view)
  if not view or view.closed then
    return
  end
  view.closed = true
  if conv_views[view.id] == view then
    conv_views[view.id] = nil
  end
  if prompt_view and prompt_view.parent == view.win then
    close_prompt_view(prompt_view, false)
  end
  close_win_buf(view.win, view.buf)
end

local function ask_followup(view)
  if not api.nvim_win_is_valid(view.win) then
    return
  end
  if view.pending then
    notify("A response is still pending. Press x to cancel it.", vim.log.levels.INFO)
    return
  end
  M.prompt({
    title = " Wtf · follow-up ",
    parent = view.win,
    footer = " Ctrl-S send · Esc cancel ",
    height = 5,
    on_submit = function(text)
      return view.handlers.on_submit(text)
    end,
    after_submit = function()
      if api.nvim_win_is_valid(view.win) then
        api.nvim_set_current_win(view.win)
      end
    end,
  })
end

--- Open (or focus) the history window for a conversation.
---@param conv table
---@param opts table { pending, failure, on_submit, on_retry, on_cancel }
function M.open_conversation(conv, opts)
  local existing = conv_views[conv.id]
  if existing and not existing.closed and api.nvim_win_is_valid(existing.win) then
    existing.conv = conv
    existing.pending = opts.pending == true
    existing.failure = opts.failure
    existing.handlers = opts
    render_conversation(existing, true)
    api.nvim_set_current_win(existing.win)
    return existing
  end

  local cfg = base_geometry()
  local buf = make_scratch_buf("markdown", false)
  local win = api.nvim_open_win(buf, true, cfg)
  set_win_opts(win, { wrap = true })
  pcall(vim.treesitter.start, buf, "markdown")

  local view = {
    id = conv.id,
    win = win,
    buf = buf,
    cfg = cfg,
    conv = conv,
    pending = opts.pending == true,
    failure = opts.failure,
    handlers = opts,
    closed = false,
  }
  conv_views[conv.id] = view

  local function on_enter()
    ask_followup(view)
  end
  local function on_cancel()
    if view.pending then
      view.handlers.on_cancel()
    else
      notify("No request is running.", vim.log.levels.INFO)
    end
  end
  local function on_retry()
    if view.failure then
      view.handlers.on_retry()
    else
      notify("Nothing to retry.", vim.log.levels.INFO)
    end
  end
  local function on_close()
    close_conversation_view(view)
  end

  vim.keymap.set({ "n" }, "<CR>", on_enter, { buffer = buf, nowait = true, silent = true, desc = "Wtf: ask follow-up" })
  vim.keymap.set({ "n" }, "i", on_enter, { buffer = buf, nowait = true, silent = true, desc = "Wtf: ask follow-up" })
  vim.keymap.set({ "n" }, "a", on_enter, { buffer = buf, nowait = true, silent = true, desc = "Wtf: ask follow-up" })
  vim.keymap.set({ "n" }, "q", on_close, { buffer = buf, nowait = true, silent = true, desc = "Wtf: close conversation" })
  vim.keymap.set({ "n" }, "<Esc>", on_close, { buffer = buf, nowait = true, silent = true, desc = "Wtf: close conversation" })
  vim.keymap.set({ "n" }, "x", on_cancel, { buffer = buf, nowait = true, silent = true, desc = "Wtf: cancel request" })
  vim.keymap.set({ "n" }, "r", on_retry, { buffer = buf, nowait = true, silent = true, desc = "Wtf: retry request" })

  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if conv_views[view.id] == view then
        view.closed = true
        conv_views[view.id] = nil
        if prompt_view and prompt_view.parent == win then
          close_prompt_view(prompt_view, false)
        end
      end
    end,
  })

  render_conversation(view, true)
  return view
end

--- Update an open conversation window after messages/state changed.
---@return boolean whether the conversation window is open
function M.update_conversation(conv, opts)
  local view = conv_views[conv.id]
  if not view or view.closed or not api.nvim_win_is_valid(view.win) then
    conv_views[conv.id] = nil
    return false
  end
  view.conv = conv
  view.pending = opts.pending == true
  view.failure = opts.failure
  render_conversation(view, true)
  return true
end

--- Close the conversation window for an id, if open.
---@param id string
function M.close_conversation(id)
  local view = conv_views[id]
  if view then
    close_conversation_view(view)
  end
end

--- Return the conversation view a buffer belongs to, if any.
---@param buf integer
---@return table|nil
function M.conversation_for_buffer(buf)
  for _, view in pairs(conv_views) do
    if view.buf == buf and not view.closed then
      return view
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- List / picker
-- ---------------------------------------------------------------------------

local SCOPE_LABEL = {
  file = "current file",
  project = "project",
  all = "all projects",
}

local function format_relative_time(ts)
  if type(ts) ~= "number" or ts <= 0 then
    return ""
  end
  local diff = os.time() - ts
  if diff < 60 then
    return "just now"
  elseif diff < 3600 then
    return math.floor(diff / 60) .. "m ago"
  elseif diff < 86400 then
    return math.floor(diff / 3600) .. "h ago"
  elseif diff < 7 * 86400 then
    return math.floor(diff / 86400) .. "d ago"
  end
  return os.date("%Y-%m-%d", ts)
end

local function conversation_location(conv, compact)
  local file = conv.file or ""
  local rel = vim.fs.basename(file)
  if not compact and conv.project_root and conv.project_root ~= "" then
    local prefix = conv.project_root == "/" and "/" or (conv.project_root .. "/")
    if file:sub(1, #prefix) == prefix then
      rel = file:sub(#prefix + 1)
    end
  end
  rel = rel:gsub("\\", "/")
  local range
  if conv.anchor.start_line == conv.anchor.end_line then
    range = tostring(conv.anchor.start_line)
  else
    range = conv.anchor.start_line .. "-" .. conv.anchor.end_line
  end
  return rel .. ":" .. range
end

local function status_hl(status)
  if status == "active" then
    return "WtfStatusActive"
  elseif status == "stale" then
    return "WtfStatusStale"
  elseif status == "archived" then
    return "WtfStatusArchived"
  end
  return "WtfStatusOrphaned"
end

local function close_list_view()
  local lv = list_view
  if not lv or lv.closed then
    return
  end
  lv.closed = true
  list_view = nil
  close_win_buf(lv.win, lv.buf)
end

local function render_list(lv)
  local buf = lv.buf
  local width = lv.cfg.width
  local lines = {}
  local marks = {}
  if #lv.entries == 0 then
    lines[1] = lv.empty_message or "No conversations yet."
    marks[#marks + 1] = { row = 0, start_col = 0, end_col = #lines[1], hl = "WtfMeta" }
  else
    for i, conv in ipairs(lv.entries) do
      local row = i - 1
      local status_text = "[" .. conv.status .. "]"
      local loc_text = truncate_display(conversation_location(conv, false), math.max(12, math.floor(width * 0.4)))
      local time_text = format_relative_time(conv.updated_at)
      local fixed = status_text .. "  " .. loc_text .. "  "
      local suffix = "  " .. time_text
      local avail = width - vim.fn.strdisplaywidth(fixed) - vim.fn.strdisplaywidth(suffix) - 1
      if avail < 8 then
        loc_text = truncate_display(loc_text, 12)
        fixed = status_text .. "  " .. loc_text .. "  "
        avail = math.max(4, width - vim.fn.strdisplaywidth(fixed) - vim.fn.strdisplaywidth(suffix) - 1)
      end
      local title_text = truncate_display(conv.title or "Untitled conversation", avail)
      local line = fixed .. title_text
      line = line .. suffix
      lines[#lines + 1] = line
      local status_start = 0
      local loc_start = #status_text + 2
      local loc_end = loc_start + #loc_text
      local time_start = #line - #time_text
      marks[#marks + 1] = { row = row, start_col = status_start, end_col = #status_text, hl = status_hl(conv.status) }
      marks[#marks + 1] = { row = row, start_col = loc_start, end_col = loc_end, hl = "WtfSource" }
      if #time_text > 0 then
        marks[#marks + 1] = { row = row, start_col = time_start, end_col = #line, hl = "WtfMeta" }
      end
    end
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns_list, 0, -1)
  for _, mark in ipairs(marks) do
    pcall(api.nvim_buf_set_extmark, buf, ns_list, mark.row, mark.start_col, {
      end_col = mark.end_col,
      hl_group = mark.hl,
      priority = 200,
    })
  end
  if api.nvim_win_is_valid(lv.win) then
    api.nvim_win_set_cursor(lv.win, { 1, 0 })
  end
end

--- Open the conversation list window.
---@param view table { scope, entries, current_path, on_choose, on_toggle, empty_message }
function M.show_list(view)
  close_list_view()
  local geo = base_geometry()
  local cols, lines_total = vim.o.columns, vim.o.lines
  local width = math.max(geo.width, math.min(64, cols - 4))
  width = math.min(width, cols - 4)
  local h = math.max(6, math.min(#view.entries + 2, geo.height))
  h = math.min(h, lines_total - 4)
  local cfg = {
    relative = "editor",
    width = width,
    height = h,
    row = math.max(0, math.floor((lines_total - h - 2) / 2)),
    col = math.max(0, math.floor((cols - width - 2) / 2)),
    style = "minimal",
    border = config.options.window.border,
    title = " Wtf · conversations · " .. (SCOPE_LABEL[view.scope] or view.scope) .. " ",
    title_pos = "center",
    footer = " a switch scope · Enter open · q close ",
    footer_pos = "right",
  }
  local buf = make_scratch_buf("wtf-list", false)
  local win = api.nvim_open_win(buf, true, cfg)
  set_win_opts(win, {
    wrap = false,
    cursorline = true,
    winhighlight = WINHIGHLIGHT .. ",CursorLine:WtfCursorLine",
  })

  local lv = {
    win = win,
    buf = buf,
    cfg = cfg,
    scope = view.scope,
    entries = view.entries,
    current_path = view.current_path,
    empty_message = view.empty_message,
    on_choose = view.on_choose,
    on_toggle = view.on_toggle,
    closed = false,
  }
  list_view = lv
  render_list(lv)

  vim.keymap.set("n", "<CR>", function()
    if not api.nvim_win_is_valid(win) then
      return
    end
    local row = api.nvim_win_get_cursor(win)[1]
    local entry = lv.entries[row]
    if not entry then
      return
    end
    local choose = lv.on_choose
    close_list_view()
    if choose then
      choose(entry)
    end
  end, { buffer = buf, nowait = true, silent = true, desc = "Wtf: open conversation" })

  vim.keymap.set("n", "a", function()
    if lv.on_toggle then
      pcall(lv.on_toggle)
    end
  end, { buffer = buf, nowait = true, silent = true, desc = "Wtf: switch list scope" })

  vim.keymap.set("n", "q", close_list_view, { buffer = buf, nowait = true, silent = true, desc = "Wtf: close list" })
  vim.keymap.set("n", "<Esc>", close_list_view, { buffer = buf, nowait = true, silent = true, desc = "Wtf: close list" })

  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if list_view == lv and not lv.closed then
        lv.closed = true
        list_view = nil
      end
    end,
  })
  return lv
end

--- Close the conversation list window.
function M.close_list()
  close_list_view()
end

local function close_picker_view()
  local pv = picker_view
  if not pv or pv.closed then
    return
  end
  pv.closed = true
  picker_view = nil
  close_win_buf(pv.win, pv.buf)
end

--- Show a small selection window for choosing between conversations.
---@param title string
---@param convs table[]
---@param on_choose fun(conv: table)
function M.select(title, convs, on_choose)
  close_picker_view()
  local geo = base_geometry()
  local cols, lines_total = vim.o.columns, vim.o.lines
  local width = math.max(geo.width, math.min(64, cols - 4))
  width = math.min(width, cols - 4)
  local h = math.max(2, math.min(#convs + 1, geo.height, lines_total - 4))
  local cfg = {
    relative = "editor",
    width = width,
    height = h,
    row = math.max(0, math.floor((lines_total - h - 2) / 2)),
    col = math.max(0, math.floor((cols - width - 2) / 2)),
    style = "minimal",
    border = config.options.window.border,
    title = title or " Wtf · select conversation ",
    title_pos = "center",
    footer = " Enter open · q close ",
    footer_pos = "right",
  }
  local buf = make_scratch_buf("wtf-picker", false)
  local lines = {}
  local marks = {}
  for i, conv in ipairs(convs) do
    local status_text = "[" .. conv.status .. "]"
    local loc = truncate_display(conversation_location(conv, true), 30)
    local head = status_text .. "  " .. loc .. "  "
    local title_text = truncate_display(conv.title or "Untitled conversation", math.max(8, width - vim.fn.strdisplaywidth(head) - 1))
    lines[i] = head .. title_text
    marks[#marks + 1] = { row = i - 1, start_col = 0, end_col = #status_text, hl = status_hl(conv.status) }
    marks[#marks + 1] = { row = i - 1, start_col = #status_text + 2, end_col = #status_text + 2 + #loc, hl = "WtfSource" }
  end
  local win = api.nvim_open_win(buf, true, cfg)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  set_win_opts(win, {
    wrap = false,
    cursorline = true,
    winhighlight = WINHIGHLIGHT .. ",CursorLine:WtfCursorLine",
  })
  for _, mark in ipairs(marks) do
    pcall(api.nvim_buf_set_extmark, buf, ns_picker, mark.row, mark.start_col, {
      end_col = mark.end_col,
      hl_group = mark.hl,
      priority = 200,
    })
  end
  api.nvim_win_set_cursor(win, { 1, 0 })

  local pv = { win = win, buf = buf, convs = convs, closed = false }
  picker_view = pv

  vim.keymap.set("n", "<CR>", function()
    if not api.nvim_win_is_valid(win) then
      return
    end
    local row = api.nvim_win_get_cursor(win)[1]
    local conv = convs[row]
    if not conv then
      return
    end
    close_picker_view()
    if on_choose then
      on_choose(conv)
    end
  end, { buffer = buf, nowait = true, silent = true, desc = "Wtf: open conversation" })
  vim.keymap.set("n", "q", close_picker_view, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", close_picker_view, { buffer = buf, nowait = true, silent = true })

  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if picker_view == pv and not pv.closed then
        pv.closed = true
        picker_view = nil
      end
    end,
  })
  return pv
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

--- Define default highlight groups and install colorscheme handling.
function M.setup()
  M.close_all()
  define_highlights()
  local group = api.nvim_create_augroup("WtfUI", { clear = true })
  api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      define_highlights()
    end,
  })
end

--- Close every Wtf floating window without cancelling requests.
function M.close_all()
  if prompt_view then
    close_prompt_view(prompt_view, false)
  end
  for _, view in pairs(vim.deepcopy(conv_views)) do
    close_conversation_view(view)
  end
  close_list_view()
  close_picker_view()
  prompt_view = nil
  conv_views = {}
  list_view = nil
  picker_view = nil
end

-- Exposed for tests/diagnostics.
M._prompt_state = function()
  return prompt_view
end
M._conversation_views = function()
  return conv_views
end
M._list_state = function()
  return list_view
end
M._picker_state = function()
  return picker_view
end
M._truncate = truncate_display

return M
