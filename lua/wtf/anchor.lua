--- Code anchors: selection capture, fingerprints, extmark tracking, matching,
--- sign-column indicators, and buffer lifecycle.
local M = {}

local api = vim.api
local uv = vim.uv or vim.loop
local config = require("wtf.config")
local store = require("wtf.store")

local ns_anchor = api.nvim_create_namespace("wtf_anchors")
local ns_sign = api.nvim_create_namespace("wtf_signs")

local CONTEXT_LINES = 3

--- @type table<integer, table>
local buffers = {}

local function notify(message)
  vim.notify(message, vim.log.levels.INFO, { title = "Wtf" })
end

local function warn(message)
  vim.notify(message, vim.log.levels.WARN, { title = "Wtf" })
end

local function sha256(text)
  return vim.fn.sha256(text)
end

local function split_lines(source)
  return vim.split(source, "\n", { plain = true })
end

--- Normalize a list of source lines for fingerprinting:
--- strip trailing whitespace and remove the common leading indentation.
--- This tolerates reindentation and trailing-space changes, but not changes
--- to the actual content or number of lines.
---@param lines string[]
---@return string
function M.normalize_lines(lines)
  local out = {}
  local prefix = nil
  for i, line in ipairs(lines) do
    local s = line:gsub("%s+$", "")
    out[i] = s
    if s ~= "" then
      local ws = s:match("^[ \t]*") or ""
      if prefix == nil then
        prefix = ws
      else
        local n = math.min(#prefix, #ws)
        local k = 0
        while k < n and prefix:byte(k + 1) == ws:byte(k + 1) do
          k = k + 1
        end
        prefix = prefix:sub(1, k)
      end
    end
  end
  local plen = prefix and #prefix or 0
  if plen > 0 then
    for i, s in ipairs(out) do
      if s ~= "" then
        out[i] = s:sub(plen + 1)
      end
    end
  end
  return table.concat(out, "\n")
end

---@param source string
---@return string
function M.fingerprint(source)
  return sha256(M.normalize_lines(split_lines(source)))
end

local function normalize_mode(mode)
  if mode == "V" or mode == "v" or mode == "\22" then
    return mode
  end
  if mode == "block" or mode == "b" then
    return "\22"
  end
  if mode == "line" then
    return "V"
  end
  return "v"
end

--- Capture the current visual selection (or the marks of the last one).
---@param buf integer
---@param mode string "v" | "V" | "\22"
---@param pos1 integer[] Visual start position from getpos("v") or getpos("'<")
---@param pos2 integer[] Visual end position from getpos(".") or getpos("'>")
---@return table|nil, string|nil
function M.capture(buf, mode, pos1, pos2)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return nil, "Buffer is not available."
  end
  if type(pos1) ~= "table" or type(pos2) ~= "table" then
    return nil, "No visual selection."
  end
  local vmode = normalize_mode(mode)
  local ok, region = pcall(vim.fn.getregion, pos1, pos2, { type = vmode })
  if not ok or type(region) ~= "table" then
    return nil, "Could not read the visual selection."
  end
  local snippet = table.concat(region, "\n")
  if snippet:match("^%s*$") then
    return nil, "Nothing selected."
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local start_row = math.min(pos1[2], pos2[2]) - 1
  local end_row = math.max(pos1[2], pos2[2]) - 1
  start_row = math.max(0, math.min(start_row, #lines - 1))
  end_row = math.max(start_row, math.min(end_row, #lines - 1))
  local anchor_lines = api.nvim_buf_get_lines(buf, start_row, end_row + 1, false)
  local source = table.concat(anchor_lines, "\n")

  local before = {}
  for i = math.max(1, start_row - CONTEXT_LINES + 1), start_row do
    if lines[i] ~= nil then
      before[#before + 1] = lines[i]
    end
  end
  local after = {}
  for i = end_row + 2, math.min(#lines, end_row + 1 + CONTEXT_LINES) do
    after[#after + 1] = lines[i]
  end

  local selection = "char"
  if vmode == "V" then
    selection = "line"
  elseif vmode == "\22" then
    selection = "block"
  end

  return {
    start_line = start_row + 1,
    end_line = end_row + 1,
    original_snippet = snippet,
    source = source,
    fingerprint = sha256(M.normalize_lines(anchor_lines)),
    selection = selection,
    context = { before = before, after = after },
  }
end

local function slice_window(lines, start_row, end_row_excl)
  local slice = {}
  for i = start_row + 1, end_row_excl do
    slice[#slice + 1] = lines[i]
  end
  return slice
end

local function context_score(lines, start_row, n, context)
  local score = 0
  local before = context and context.before or {}
  for k = 1, #before do
    local stored = before[#before - k + 1]
    local idx = start_row - k + 1
    if idx >= 1 and lines[idx] ~= nil and vim.trim(lines[idx]) == vim.trim(stored) then
      score = score + 1
    end
  end
  local after = context and context.after or {}
  for k = 1, #after do
    local stored = after[k]
    local idx = start_row + n + k
    if lines[idx] ~= nil and vim.trim(lines[idx]) == vim.trim(stored) then
      score = score + 1
    end
  end
  return score
end

--- Locate an anchor's source in a list of buffer lines.
---
--- Strict policy:
---   * one exact normalized match wins;
---   * with multiple matches, a candidate wins only when its surrounding
---     context score is strictly higher than every other candidate's;
---   * ties are ambiguous and never guessed.
---@param lines string[]
---@param anchor table
---@return {start_row: integer, end_row_excl: integer}|nil, string reason
function M.find_anchor(lines, anchor)
  if type(anchor) ~= "table" or type(anchor.source) ~= "string" then
    return nil, "invalid_anchor"
  end
  local target = split_lines(anchor.source)
  local n = #target
  if n == 0 or #lines < n then
    return nil, "not_found"
  end
  local target_norm = M.normalize_lines(target)
  local expected_fp = anchor.fingerprint or sha256(target_norm)

  -- Quick pre-filter on the first non-blank normalized line.
  local probe_index = nil
  local probe_text = nil
  for i, line in ipairs(target) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      probe_index = i
      probe_text = trimmed
      break
    end
  end

  local candidates = {}
  local last_start = #lines - n
  for start_row = 0, last_start do
    local possible = true
    if probe_index then
      local candidate_line = lines[start_row + probe_index]
      if not candidate_line or vim.trim(candidate_line) ~= probe_text then
        possible = false
      end
    end
    if possible then
      local candidate_norm = M.normalize_lines(slice_window(lines, start_row, start_row + n))
      if candidate_norm == target_norm and sha256(candidate_norm) == expected_fp then
        candidates[#candidates + 1] = start_row
      end
    end
  end

  if #candidates == 0 then
    return nil, "not_found"
  end
  if #candidates == 1 then
    return { start_row = candidates[1], end_row_excl = candidates[1] + n }, "unique"
  end

  local best_score = -1
  local best_row = nil
  local tie = false
  for _, start_row in ipairs(candidates) do
    local score = context_score(lines, start_row, n, anchor.context)
    if score > best_score then
      best_score = score
      best_row = start_row
      tie = false
    elseif score == best_score then
      tie = true
    end
  end
  if not tie and best_score > 0 and best_row then
    return { start_row = best_row, end_row_excl = best_row + n }, "context"
  end
  return nil, "ambiguous"
end

-- ---------------------------------------------------------------------------
-- Runtime buffer tracking
-- ---------------------------------------------------------------------------

local function get_lines(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function get_mark(buf, ns, id)
  if not id then
    return nil
  end
  local ok, pos = pcall(api.nvim_buf_get_extmark_by_id, buf, ns, id, {})
  if not ok or not pos or #pos == 0 then
    return nil
  end
  return pos
end

local function del_mark(buf, ns, id)
  if id and api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_del_extmark, buf, ns, id)
  end
end

local function delete_entry_marks(buf, entry)
  del_mark(buf, ns_anchor, entry.start_id)
  del_mark(buf, ns_anchor, entry.end_id)
  del_mark(buf, ns_sign, entry.sign_id)
  entry.start_id = nil
  entry.end_id = nil
  entry.sign_id = nil
end

local function set_sign(buf, entry, start_row)
  del_mark(buf, ns_sign, entry.sign_id)
  entry.sign_id = nil
  local signs = config.options.signs
  if not signs.enabled then
    return
  end
  local ok, id = pcall(api.nvim_buf_set_extmark, buf, ns_sign, start_row, 0, {
    sign_text = signs.active,
    sign_hl_group = "WtfSign",
    priority = 4096,
    right_gravity = true,
  })
  if ok then
    entry.sign_id = id
  end
end

local function create_entry_marks(buf, entry, start_row, end_row_excl)
  delete_entry_marks(buf, entry)
  local line_count = api.nvim_buf_line_count(buf)
  start_row = math.max(0, math.min(start_row, line_count - 1))
  end_row_excl = math.max(start_row + 1, math.min(end_row_excl, line_count))
  local ok1, start_id = pcall(api.nvim_buf_set_extmark, buf, ns_anchor, start_row, 0, {
    right_gravity = true,
  })
  local ok2, end_id = pcall(api.nvim_buf_set_extmark, buf, ns_anchor, end_row_excl, 0, {
    right_gravity = false,
  })
  if ok1 then
    entry.start_id = start_id
  end
  if ok2 then
    entry.end_id = end_id
  end
  set_sign(buf, entry, start_row)
end

local function record_from_conv(conv)
  return {
    id = conv.id,
    anchor = vim.deepcopy(conv.anchor),
    status = conv.status,
  }
end

--- Update a fresh copy of the conversation in storage. Never write a cached
--- copy: messages may have been appended while this anchor was tracked.
local function update_stored(id, mutate)
  local conv = store.load_conversation(id)
  if not conv then
    return nil
  end
  local changed = mutate(conv)
  if changed then
    local ok, err = store.save_conversation(conv)
    if not ok then
      warn("Could not save conversation: " .. tostring(err))
    end
  end
  return conv
end

local function attach_active(rt, id, rec, start_row, end_row_excl)
  rt.dormant[id] = nil
  rec.status = "active"
  local entry = rt.active[id] or {}
  rt.active[id] = entry
  create_entry_marks(rt.buf, entry, start_row, end_row_excl)
  rec.anchor.start_line = start_row + 1
  rec.anchor.end_line = end_row_excl
  return entry
end

local function deactivate_live(rt, id, new_status)
  local buf = rt.buf
  local rec = rt.records[id]
  local entry = rt.active[id]
  if entry then
    delete_entry_marks(buf, entry)
  end
  rt.active[id] = nil
  if not rec then
    return
  end
  local conv = update_stored(id, function(c)
    if c.status == "archived" or c.status == new_status then
      return false
    end
    c.status = new_status
    return true
  end)
  if not conv then
    rt.dormant[id] = nil
    rt.records[id] = nil
    return
  end
  if conv.status == "archived" then
    rt.dormant[id] = nil
    rt.records[id] = nil
    return
  end
  rec.status = new_status
  rt.dormant[id] = rec
  if new_status == "stale" then
    notify("Selected code changed; conversation marked stale.")
  elseif new_status == "orphaned" then
    notify("Selected code was removed; conversation marked orphaned.")
  end
end

local function classify_initial_missing(conv, lines)
  if conv.status == "stale" or conv.status == "orphaned" then
    return conv.status
  end
  local l1, l2 = conv.anchor.start_line, conv.anchor.end_line
  if l1 >= 1 and l2 <= #lines and l1 <= l2 then
    for i = l1, l2 do
      if lines[i] and lines[i]:match("%S") then
        return "stale"
      end
    end
  end
  return "orphaned"
end

local function restore_conversation(rt, conv, lines, file_id)
  local id = conv.id
  if conv.status == "archived" then
    return
  end
  local rec = record_from_conv(conv)
  rt.records[id] = rec
  local match = M.find_anchor(lines, conv.anchor)
  if match then
    local new_start = match.start_row + 1
    local new_end = match.end_row_excl
    local new_status = "active"
    local changed = conv.status ~= new_status
      or conv.anchor.start_line ~= new_start
      or conv.anchor.end_line ~= new_end
      or (file_id ~= nil and conv.file_id ~= file_id)
    if changed then
      conv.status = new_status
      conv.anchor.start_line = new_start
      conv.anchor.end_line = new_end
      if file_id then
        conv.file_id = file_id
      end
      store.save_conversation(conv)
    end
    attach_active(rt, id, rec, match.start_row, match.end_row_excl)
  else
    local new_status = classify_initial_missing(conv, lines)
    if conv.status ~= new_status then
      conv.status = new_status
      store.save_conversation(conv)
    end
    rec.status = new_status
    rt.dormant[id] = rec
  end
end

local restore_into

local function ensure_runtime(buf)
  if buffers[buf] then
    return buffers[buf]
  end
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return nil
  end
  local path = store.buffer_path(buf)
  if not path then
    return nil
  end
  local rt = {
    buf = buf,
    path = path,
    active = {},
    dormant = {},
    records = {},
    scheduled = false,
    reconciling = false,
    reloading = false,
    changes = {},
  }
  buffers[buf] = rt
  local attached = api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, _, firstline, lastline, new_lastline)
      local current = buffers[b]
      if current then
        -- Remember the shape of recent edits so a collapsed anchor can be
        -- classified as a deletion (orphaned) or a replacement (stale).
        current.changes[#current.changes + 1] = {
          firstline = firstline,
          lastline = lastline,
          new_lastline = new_lastline,
        }
        if #current.changes > 64 then
          table.remove(current.changes, 1)
        end
      end
      M.schedule_reconcile(b)
    end,
    on_reload = function(_, b)
      M.schedule_reload(b)
    end,
    on_detach = function(_, b)
      M._on_detach(b)
    end,
  })
  if not attached then
    buffers[buf] = nil
    return nil
  end
  return rt
end

--- Attach to a buffer and restore its conversations from storage.
---@param buf integer
function M.attach_buffer(buf)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  if buffers[buf] then
    return
  end
  local rt = ensure_runtime(buf)
  if not rt then
    return
  end
  restore_into(rt)
end

restore_into = function(rt)
  local buf = rt.buf
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, ns_anchor, 0, -1)
  api.nvim_buf_clear_namespace(buf, ns_sign, 0, -1)
  rt.active = {}
  rt.dormant = {}
  rt.records = {}
  rt.changes = {}

  local lines = get_lines(buf)
  local fid = store.file_id(rt.path)
  local ok, convs = pcall(store.resolve_file, rt.path)
  if not ok then
    warn("Could not load conversations: " .. tostring(convs))
    return
  end
  for _, conv in ipairs(convs) do
    restore_conversation(rt, conv, lines, fid)
  end
end

--- Ensure a buffer is attached, loading its conversations if needed.
---@param buf integer
---@return table|nil
function M.ensure_attached(buf)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  if buffers[buf] then
    return buffers[buf]
  end
  M.attach_buffer(buf)
  return buffers[buf]
end

function M.schedule_reconcile(buf)
  local rt = buffers[buf]
  if not rt or rt.scheduled then
    return
  end
  rt.scheduled = true
  vim.schedule(function()
    local current = buffers[buf]
    if not current then
      return
    end
    current.scheduled = false
    M.reconcile_buffer(buf)
  end)
end

function M.schedule_reload(buf)
  local rt = buffers[buf]
  if not rt or rt.reloading then
    return
  end
  rt.reloading = true
  vim.schedule(function()
    local current = buffers[buf]
    if not current then
      return
    end
    current.reloading = false
    if api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) then
      restore_into(current)
    end
  end)
end

--- Reconcile all tracked anchors for a buffer against its current text.
---@param buf integer
function M.reconcile_buffer(buf)
  local rt = buffers[buf]
  if not rt or rt.reconciling then
    return
  end
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return
  end
  rt.reconciling = true
  local ok, err = pcall(function()
    local lines = get_lines(buf)
    local line_count = #lines
    local changes = rt.changes
    rt.changes = {}

    local active_ids = vim.tbl_keys(rt.active)
    table.sort(active_ids)
    for _, id in ipairs(active_ids) do
      local rec = rt.records[id]
      local entry = rt.active[id]
      if rec and entry and rt.active[id] == entry then
        local spos = get_mark(buf, ns_anchor, entry.start_id)
        local epos = get_mark(buf, ns_anchor, entry.end_id)
        local valid_tracked = false
        local start_row, end_row_excl
        if spos and epos then
          start_row, end_row_excl = spos[1], epos[1]
          if start_row >= 0 and end_row_excl > start_row and end_row_excl <= line_count then
            local slice = slice_window(lines, start_row, end_row_excl)
            if M.normalize_lines(slice) == M.normalize_lines(split_lines(rec.anchor.source)) then
              valid_tracked = true
            end
          end
        end

        if valid_tracked then
          local new_start = start_row + 1
          local new_end = end_row_excl
          if rec.anchor.start_line ~= new_start or rec.anchor.end_line ~= new_end then
            rec.anchor.start_line = new_start
            rec.anchor.end_line = new_end
            local fresh = update_stored(id, function(c)
              if c.status == "archived" then
                return false
              end
              local changed = c.anchor.start_line ~= new_start or c.anchor.end_line ~= new_end or c.status ~= "active"
              c.anchor.start_line = new_start
              c.anchor.end_line = new_end
              c.status = "active"
              return changed
            end)
            if not fresh or fresh.status == "archived" then
              delete_entry_marks(buf, entry)
              rt.active[id] = nil
              rt.records[id] = nil
              rt.dormant[id] = nil
              goto continue_active
            end
          end
          set_sign(buf, entry, start_row)
        else
          local match = M.find_anchor(lines, rec.anchor)
          if match then
            local fresh = update_stored(id, function(c)
              if c.status == "archived" then
                return false
              end
              local changed = c.anchor.start_line ~= match.start_row + 1
                or c.anchor.end_line ~= match.end_row_excl
                or c.status ~= "active"
              c.anchor.start_line = match.start_row + 1
              c.anchor.end_line = match.end_row_excl
              c.status = "active"
              return changed
            end)
            if not fresh or fresh.status == "archived" then
              delete_entry_marks(buf, entry)
              rt.active[id] = nil
              rt.records[id] = nil
              rt.dormant[id] = nil
            else
              rec.status = "active"
              attach_active(rt, id, rec, match.start_row, match.end_row_excl)
            end
          else
            local new_status
            if not spos or not epos then
              new_status = "orphaned"
            elseif end_row_excl < start_row or (spos[1] == epos[1] and (spos[2] or 0) > (epos[2] or 0)) then
              -- Replacement edits can invert the two boundary marks.
              new_status = "stale"
            elseif end_row_excl == start_row or start_row >= line_count then
              -- Both boundary marks collapsed: either the selection was
              -- deleted (orphaned) or overwritten in place (stale).
              local overlapped, replaced = false, false
              local old_start = rec.anchor.start_line - 1
              local old_end = rec.anchor.end_line
              for _, change in ipairs(changes) do
                if change.lastline > change.firstline
                  and change.firstline < old_end
                  and change.lastline > old_start
                then
                  overlapped = true
                  if change.new_lastline > change.firstline then
                    replaced = true
                  end
                end
              end
              if replaced then
                new_status = "stale"
              elseif overlapped then
                new_status = "orphaned"
              else
                new_status = "orphaned"
              end
            else
              new_status = "stale"
            end
            deactivate_live(rt, id, new_status)
          end
        end
      end
      ::continue_active::
    end

    local dormant_ids = vim.tbl_keys(rt.dormant)
    table.sort(dormant_ids)
    for _, id in ipairs(dormant_ids) do
      local rec = rt.dormant[id]
      if rec and not rt.active[id] then
        local match = M.find_anchor(lines, rec.anchor)
        if match then
          local fresh = update_stored(id, function(c)
            if c.status == "archived" then
              return false
            end
            local changed = c.anchor.start_line ~= match.start_row + 1
              or c.anchor.end_line ~= match.end_row_excl
              or c.status ~= "active"
            c.anchor.start_line = match.start_row + 1
            c.anchor.end_line = match.end_row_excl
            c.status = "active"
            return changed
          end)
          if fresh and fresh.status ~= "archived" then
            attach_active(rt, id, rec, match.start_row, match.end_row_excl)
          else
            rt.dormant[id] = nil
            rt.records[id] = nil
          end
        end
      end
    end
  end)
  rt.reconciling = false
  if not ok then
    warn("Anchor update failed: " .. tostring(err))
  end
end

--- Start tracking a conversation that has just been created.
---@param buf integer
---@param conv table
function M.track(buf, conv)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  local rt = M.ensure_attached(buf)
  if not rt then
    return false
  end
  rt.records[conv.id] = record_from_conv(conv)
  local start_row = math.max(0, conv.anchor.start_line - 1)
  local end_row_excl = math.max(start_row + 1, conv.anchor.end_line)
  attach_active(rt, conv.id, rt.records[conv.id], start_row, end_row_excl)
  return true
end

--- Stop tracking a conversation in every buffer (archive/delete).
---@param id string
function M.forget(id)
  for _, rt in pairs(buffers) do
    local entry = rt.active[id]
    if entry then
      delete_entry_marks(rt.buf, entry)
      rt.active[id] = nil
    end
    rt.dormant[id] = nil
    rt.records[id] = nil
  end
end

--- Active conversations whose anchor contains a 1-based line.
---@param buf integer
---@param line integer
---@return table[]
function M.active_at(buf, line)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  local rt = M.ensure_attached(buf)
  if not rt then
    return {}
  end
  local result = {}
  for id, _ in pairs(rt.active) do
    local rec = rt.records[id]
    if rec and line >= rec.anchor.start_line and line <= rec.anchor.end_line then
      local conv = store.load_conversation(id)
      if conv and conv.status == "active" then
        -- Use the freshly loaded record so archive/delete is always respected.
        if line >= conv.anchor.start_line and line <= conv.anchor.end_line then
          result[#result + 1] = conv
        end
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

--- Return active/dormant runtime counts for a buffer (diagnostics/tests).
---@param buf integer
---@return table
function M.debug_state(buf)
  local rt = buffers[buf]
  if not rt then
    return { attached = false, active = {}, dormant = {}, records = {} }
  end
  local active = {}
  for id, entry in pairs(rt.active) do
    active[id] = {
      start_id = entry.start_id,
      end_id = entry.end_id,
      sign_id = entry.sign_id,
      anchor = rt.records[id] and vim.deepcopy(rt.records[id].anchor) or nil,
    }
  end
  local dormant = {}
  for id, rec in pairs(rt.dormant) do
    dormant[id] = rec.status
  end
  return {
    attached = true,
    path = rt.path,
    active = active,
    dormant = dormant,
  }
end

local function on_buf_file_post(buf)
  local new_path = store.buffer_path(buf)
  local rt = buffers[buf]
  if not rt then
    if new_path then
      M.attach_buffer(buf)
    end
    return
  end
  if not new_path then
    M.detach_buffer(buf)
    return
  end
  local old_path = rt.path
  if old_path == new_path then
    return
  end
  rt.path = new_path
  local ok, err = pcall(store.move_file, old_path, new_path)
  if not ok then
    warn("Could not update conversations after rename: " .. tostring(err))
  end
end

local function on_buf_write_post(buf)
  local path = store.buffer_path(buf)
  if path then
    pcall(store.update_file_identity, path)
  end
end

local function on_buffer_gone(buf)
  local rt = buffers[buf]
  if not rt then
    return
  end
  if rt.path and uv.fs_stat(rt.path) == nil then
    pcall(store.mark_missing_file, rt.path)
  end
  M.detach_buffer(buf)
end

local function on_file_changed_shell(buf)
  local rt = buffers[buf]
  if not rt then
    M.attach_buffer(buf)
    return
  end
  if rt.path and uv.fs_stat(rt.path) == nil then
    pcall(store.mark_missing_file, rt.path)
  end
  M.schedule_reload(buf)
end

--- Detach runtime tracking from a buffer without touching stored data.
---@param buf integer
function M.detach_buffer(buf)
  local rt = buffers[buf]
  if not rt then
    return
  end
  if api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_clear_namespace, buf, ns_anchor, 0, -1)
    pcall(api.nvim_buf_clear_namespace, buf, ns_sign, 0, -1)
  end
  buffers[buf] = nil
end

function M._on_detach(buf)
  buffers[buf] = nil
end

--- Recreate sign marks for all active conversations in a buffer.
---@param buf integer
function M.refresh_signs(buf)
  local rt = buffers[buf]
  if not rt then
    return
  end
  for id, entry in pairs(rt.active) do
    local rec = rt.records[id]
    if rec then
      set_sign(buf, entry, math.max(0, rec.anchor.start_line - 1))
    end
  end
end

--- Register lifecycle autocmds and reset runtime state. Called from setup().
function M.setup()
  buffers = {}
  local group = api.nvim_create_augroup("WtfAnchors", { clear = true })
  api.nvim_create_autocmd("BufReadPost", {
    group = group,
    callback = function(args)
      M.attach_buffer(args.buf)
    end,
  })
  api.nvim_create_autocmd("BufFilePost", {
    group = group,
    callback = function(args)
      on_buf_file_post(args.buf)
    end,
  })
  api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args)
      on_buf_write_post(args.buf)
    end,
  })
  api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = group,
    callback = function(args)
      on_buffer_gone(args.buf)
    end,
  })
  api.nvim_create_autocmd("FileChangedShellPost", {
    group = group,
    callback = function(args)
      on_file_changed_shell(args.buf)
    end,
  })
end

M._ns_anchor = ns_anchor
M._ns_sign = ns_sign

return M
