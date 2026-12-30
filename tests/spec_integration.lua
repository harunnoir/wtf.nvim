local H = require("tests.helpers")
local eq = H.eq
local api = vim.api

local wtf = require("wtf")
local ui = require("wtf.ui")
local store = require("wtf.store")
local anchor = require("wtf.anchor")
local conversation = require("wtf.conversation")

local LINES = {
  "-- header",
  "-- helper",
  "local function add(a, b)",
  "  return a + b",
  "end",
  "-- caller",
  "local result = add(1, 2)",
  "return result",
}

local function win_title(win)
  local cfg = api.nvim_win_get_config(win)
  if type(cfg.title) == "string" then
    return cfg.title
  end
  local parts = {}
  for _, chunk in ipairs(cfg.title or {}) do
    parts[#parts + 1] = chunk[1]
  end
  return table.concat(parts)
end

local function win_footer(win)
  local cfg = api.nvim_win_get_config(win)
  if type(cfg.footer) == "string" then
    return cfg.footer
  end
  local parts = {}
  for _, chunk in ipairs(cfg.footer or {}) do
    parts[#parts + 1] = chunk[1]
  end
  return table.concat(parts)
end

local function find_row(buf, needle)
  for i, line in ipairs(H.buf_lines(buf)) do
    if line:find(needle, 1, true) then
      return i
    end
  end
  return nil
end

local function ns_marks(buf, ns_name, details)
  local ns = api.nvim_create_namespace(ns_name)
  return api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = details == true })
end

--- Close the conversation window with its `q` mapping.
local function close_conversation_window()
  local view = H.current_conversation_view()
  if not view then
    H.fail("no conversation window is focused")
  end
  local id = view.id
  H.press("n", "q")
  if ui._conversation_views()[id] ~= nil then
    H.fail("conversation window did not close")
  end
end

local function new_file(lines, rel)
  rel = rel or "src/main.lua"
  local root, files = H.project({ [rel] = lines or LINES })
  local path = files[rel]
  local buf = H.open_file(path)
  return buf, path, root
end

local function body_of(req)
  return vim.json.decode(req.body)
end

-- ---------------------------------------------------------------------------
-- Plugin loading, setup, commands, keymaps
-- ---------------------------------------------------------------------------

H.test("plugin: loads commands eagerly and configures lazily", function()
  local base = H.tmpdir()
  local data = base .. "/data"
  local config_dir = base .. "/config"
  local state = base .. "/state"
  local cache = base .. "/cache"
  local home = base .. "/home"
  vim.env.XDG_DATA_HOME = data
  vim.env.XDG_CONFIG_HOME = config_dir
  vim.env.XDG_STATE_HOME = state
  vim.env.XDG_CACHE_HOME = cache
  vim.env.HOME = home
  for _, dir in ipairs({ data, config_dir, state, cache, home }) do
    vim.fn.mkdir(dir, "p")
  end

  local function run(args)
    local cmd = { "nvim", "--headless", "--clean", "--cmd", "set rtp+=" .. H.root }
    vim.list_extend(cmd, args)
    return vim.system(cmd, { text = true }):wait()
  end

  -- Plugin file defines every command without running setup().
  local probe = run({
    "-c",
    "lua io.stdout:write('CMDS ' .. vim.fn.exists(':WtfAsk') .. ' ' .. vim.fn.exists(':WtfOpen') .. ' ' .. vim.fn.exists(':WtfList') .. ' ' .. vim.fn.exists(':WtfArchive') .. ' ' .. vim.fn.exists(':WtfDelete') .. ' configured=' .. tostring(require('wtf')._is_configured()) .. '\\n')",
    "-c",
    "qa!",
  })
  eq(probe.code, 0, probe.stderr)
  H.contains(probe.stdout, "CMDS 2 2 2 2 2 configured=false")

  -- A command works without an explicit setup() and lazily creates storage.
  local lazy = run({ "-c", "WtfList", "-c", "qa!" })
  eq(lazy.code, 0, lazy.stderr)
  H.truthy(vim.uv.fs_stat(data .. "/nvim/wtf/conversations"), "default storage created lazily")

  -- Sourcing the plugin file twice is harmless.
  local twice = run({ "-c", "runtime plugin/wtf.lua", "-c", "runtime plugin/wtf.lua", "-c", "qa!" })
  eq(twice.code, 0, twice.stderr)
end)

H.test("setup: installs keymaps, respects customization, and protects user mappings", function()
  -- Defaults are installed by the test harness setup().
  local ask = vim.fn.maparg("<leader>wa", "x", false, true)
  local open = vim.fn.maparg("<leader>wo", "n", false, true)
  local list = vim.fn.maparg("<leader>wl", "n", false, true)
  eq(type(ask.callback), "function")
  eq(ask.desc, "Wtf: ask about selection")
  eq(open.desc, "Wtf: open conversation at cursor")
  eq(list.desc, "Wtf: list conversations")
  eq(vim.fn.maparg("<leader>wa", "n"), "", "ask mapping only exists in visual mode")

  -- Customization removes old Wtf mappings and honors disabled keys.
  wtf.setup(H.default_options({ keymaps = { ask = "<leader>qq", open = false, list = "<leader>ql" } }))
  eq(vim.fn.maparg("<leader>wa", "x"), "", "old Wtf mapping removed on re-setup")
  eq(vim.fn.maparg("<leader>wo", "n"), "")
  eq(type(vim.fn.maparg("<leader>qq", "x", false, true).callback), "function")
  eq(type(vim.fn.maparg("<leader>ql", "n", false, true).callback), "function")

  -- keymaps = false removes everything without touching other mappings.
  wtf.setup(H.default_options({ keymaps = false }))
  eq(vim.fn.maparg("<leader>qq", "x"), "")
  eq(vim.fn.maparg("<leader>ql", "n"), "")

  -- An existing user mapping is never overwritten.
  local user_called = 0
  vim.keymap.set("x", "<leader>wa", function()
    user_called = user_called + 1
  end, { desc = "my mapping" })
  H.clear_notices()
  wtf.setup(H.default_options())
  H.truthy(H.has_notice("already exists; skipped"), "user is told the default mapping was skipped")
  eq(vim.fn.maparg("<leader>wa", "x", false, true).desc, "my mapping")
  H.press("x", "<leader>wa")
  eq(user_called, 1, "the user's callback still runs")

  -- A mapping the user creates after setup is preserved across re-setup.
  vim.keymap.set("n", "<leader>wo", function()
    user_called = user_called + 10
  end, { desc = "my open mapping" })
  wtf.setup(H.default_options())
  eq(vim.fn.maparg("<leader>wo", "n", false, true).desc, "my open mapping")
  H.press("n", "<leader>wo")
  eq(user_called, 11)

  -- Remove the user's test mappings so later tests see Wtf's defaults.
  vim.keymap.del("x", "<leader>wa")
  vim.keymap.del("n", "<leader>wo")
end)

-- ---------------------------------------------------------------------------
-- Full ask flow
-- ---------------------------------------------------------------------------

H.test("flow: visual selection, prompt preview, async answer, follow-up, close", function()
  local buf, path = new_file()
  local source_win = api.nvim_get_current_win()

  local selection = wtf.ask({ mode = "V", pos1 = { 0, 3, 1, 0 }, pos2 = { 0, 5, 1, 0 } })
  H.truthy(selection)
  eq(selection.start_line, 3)
  eq(selection.end_line, 5)

  -- Prompt window: focused, compact, titled, with a preview of the selection.
  local pv = ui._prompt_state()
  H.truthy(pv)
  H.falsy(pv.closed)
  eq(api.nvim_get_current_win(), pv.win)
  H.contains(win_title(pv.win), "lua")
  H.contains(win_title(pv.win), "lines 3–5")
  H.contains(win_footer(pv.win), "Ctrl-S send")
  eq(vim.bo[pv.buf].filetype, "wtf-prompt")
  eq(vim.bo[pv.buf].modifiable, true)
  eq(H.buf_lines(pv.buf), { "" })
  local preview = ns_marks(pv.buf, "wtf_ui_prompt", true)
  eq(#preview, 1)
  local details = preview[1][4]
  eq(details.virt_lines_above, true)
  eq(#details.virt_lines, 3, "all three selected lines are previewed")
  H.contains(details.virt_lines[1][1][1], "local function add(a, b)")
  H.contains(details.virt_lines[3][1][1], "end")
  eq(details.virt_lines[1][1][2], "WtfPreview")

  -- Submitting an empty question is rejected without closing the prompt.
  H.press("i", "<C-s>")
  H.truthy(ui._prompt_state() == pv, "empty question keeps the prompt open")
  H.truthy(H.has_notice("Type a question first."))

  -- Type a question and send with <C-s>.
  local question = "What does this function do?"
  api.nvim_buf_set_lines(pv.buf, 0, -1, false, { question })
  H.press("i", "<C-s>")
  H.nil_value(ui._prompt_state(), "prompt closes after submitting")

  local view = H.current_conversation_view()
  H.truthy(view, "conversation window opens immediately")
  local id = view.id
  eq(api.nvim_get_current_win(), view.win)

  -- Pending state is visible at once; the user's question is already stored.
  eq(view.pending, true)
  H.contains(win_title(view.win), "main.lua")
  H.contains(win_title(view.win), "active")
  H.contains(win_footer(view.win), "x cancel")
  local pending_text = H.buf_text(view.buf)
  H.contains(pending_text, "You")
  H.contains(pending_text, question)
  H.contains(pending_text, "Wtf")
  H.contains(pending_text, "Thinking")
  local pending_conv = store.load_conversation(id)
  H.truthy(pending_conv)
  eq(#pending_conv.messages, 1)
  eq(pending_conv.messages[1].role, "user")
  eq(pending_conv.messages[1].content, question)
  eq(pending_conv.status, "active")
  eq(pending_conv.title, question)
  eq(pending_conv.anchor.start_line, 3)
  eq(pending_conv.anchor.end_line, 5)
  eq(pending_conv.anchor.original_snippet, table.concat(LINES, "\n", 3, 5))
  eq(pending_conv.anchor.fingerprint, anchor.fingerprint(pending_conv.anchor.source))
  eq(pending_conv.filetype, "lua")
  eq(pending_conv.file, store.normalize_path(path))
  eq(pending_conv.project, store.project_for(path).id)
  eq(H.sign_rows(buf), { 3 }, "active sign appears on the first selected line")

  -- Conversation buffer properties and highlight markers.
  eq(vim.bo[view.buf].filetype, "markdown")
  eq(vim.bo[view.buf].buftype, "nofile")
  eq(vim.bo[view.buf].modifiable, false)
  local conv_marks = ns_marks(view.buf, "wtf_ui_conversation", true)
  H.truthy(#conv_marks > 0)

  -- Wait for the asynchronous answer.
  local conv = H.wait_for_answer(id)
  eq(#conv.messages, 2)
  eq(conv.messages[2].role, "assistant")
  H.contains(conv.messages[2].content, "Mock explanation [msgs=2] for: " .. question)
  H.contains(conv.messages[2].content, "```lua")
  eq(conv.updated_at >= conv.created_at, true)
  local answered_text = H.buf_text(view.buf)
  H.contains(answered_text, "What does this function do?")
  H.contains(answered_text, "Mock explanation [msgs=2]")
  H.contains(answered_text, "```lua")
  H.contains(answered_text, "local x = 1")
  H.not_contains(answered_text, "Thinking")
  eq(view.pending, false)
  H.not_contains(win_footer(view.win), "x cancel")
  H.contains(win_title(view.win), "active")
  eq(H.sign_rows(buf), { 3 })

  -- The request sent the tutor prompt, the selected snippet, and the question.
  local reqs = H.requests()
  eq(#reqs, 1)
  eq(reqs[1].path, "/ok/v1/chat/completions")
  local body = body_of(reqs[1])
  eq(body.model, "mock-model")
  eq(#body.messages, 2)
  eq(body.messages[1].role, "system")
  H.contains(body.messages[1].content, "patient programming tutor")
  H.contains(body.messages[1].content, "Selected code (lua) from src/main.lua:")
  H.contains(body.messages[1].content, "local function add(a, b)")
  eq(body.messages[2].role, "user")
  eq(body.messages[2].content, question)

  -- Follow-up via the `i` keymap: opens a focused prompt, sends the history.
  H.press("n", "i")
  local fpv = ui._prompt_state()
  H.truthy(fpv, "follow-up prompt opens")
  eq(api.nvim_get_current_win(), fpv.win)
  H.contains(win_title(fpv.win), "follow-up")
  eq(#ns_marks(fpv.buf, "wtf_ui_prompt", true), 0, "follow-up prompt has no code preview")
  local followup = "Why does it return a value?"
  H.submit_prompt(followup)
  H.nil_value(ui._prompt_state())
  eq(api.nvim_get_current_win(), view.win, "focus returns to the conversation window")
  eq(view.pending, true)
  local during_text = H.buf_text(view.buf)
  H.contains(during_text, followup)
  H.contains(during_text, "Thinking")
  H.contains(during_text, "Mock explanation [msgs=2]", "previous answer stays visible")

  local conv2 = H.wait_for_answer(id)
  eq(#conv2.messages, 4)
  eq(conv2.messages[3].role, "user")
  eq(conv2.messages[3].content, followup)
  eq(conv2.messages[4].role, "assistant")
  H.contains(conv2.messages[4].content, "Mock explanation [msgs=4] for: " .. followup)
  eq(conv2.updated_at >= conv.updated_at, true)
  local final_text = H.buf_text(view.buf)
  H.contains(final_text, "Mock explanation [msgs=4]")
  H.not_contains(final_text, "Thinking")
  H.contains(final_text, "You")
  H.contains(final_text, "Wtf")

  local reqs2 = H.requests()
  eq(#reqs2, 2)
  local body2 = body_of(reqs2[2])
  eq(#body2.messages, 4)
  eq(body2.messages[1].role, "system")
  H.contains(body2.messages[1].content, "Selected code (lua) from src/main.lua:")
  eq(body2.messages[2], { role = "user", content = question })
  eq(body2.messages[3], { role = "assistant", content = conv.messages[2].content })
  eq(body2.messages[4], { role = "user", content = followup })

  -- Closing the conversation keeps the sign and returns focus to the source.
  close_conversation_window()
  eq(ui._conversation_views()[id], nil)
  eq(api.nvim_get_current_win(), source_win)
  eq(H.sign_rows(buf), { 3 })
  eq(store.load_conversation(id).status, "active")
  eq(#store.load_conversation(id).messages, 4)
end)

H.test("flow: visual-mode keymap captures the live selection and :WtfAsk accepts ranges", function()
  local buf, path = new_file()
  api.nvim_win_set_cursor(0, { 3, 0 })
  -- Simulate the user pressing V, j, then the visual ask mapping.
  api.nvim_feedkeys(api.nvim_replace_termcodes("Vj\\wa", true, false, true), "xt", false)

  local pv = ui._prompt_state()
  H.truthy(pv, "visual mapping opens the prompt")
  H.contains(win_title(pv.win), "lua")
  H.contains(win_title(pv.win), "lines 3–4")
  local details = ns_marks(pv.buf, "wtf_ui_prompt", true)[1][4]
  eq(#details.virt_lines, 2)
  H.contains(details.virt_lines[1][1][1], "local function add(a, b)")
  H.contains(details.virt_lines[2][1][1], "return a + b")

  -- Cancelling with <Esc> creates nothing.
  H.press("i", "<Esc>")
  H.nil_value(ui._prompt_state())
  eq(#store.list_file(path), 0)
  H.eq(vim.fn.mode(), "n")

  -- :WtfAsk without a range explains how to use it.
  H.clear_notices()
  vim.cmd("silent WtfAsk")
  H.nil_value(ui._prompt_state())
  H.truthy(H.has_notice("Select some code in visual mode first"))

  -- :'<,'>WtfAsk style ranges ask about the selected lines.
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("silent 2,4WtfAsk")
  pv = ui._prompt_state()
  H.truthy(pv, "range command opens the prompt")
  H.contains(win_title(pv.win), "lines 2–4")
  details = ns_marks(pv.buf, "wtf_ui_prompt", true)[1][4]
  eq(#details.virt_lines, 3)

  H.submit_prompt("Explain the range")
  local id = H.current_conversation_id()
  H.truthy(id)
  local conv = H.wait_for_answer(id)
  eq(conv.anchor.start_line, 2)
  eq(conv.anchor.end_line, 4)
  H.contains(H.buf_text(H.current_conversation_view().buf), "Mock explanation")
  close_conversation_window()
  eq(H.sign_rows(buf), { 2 })

  -- Unnamed buffers are rejected with a clear message.
  vim.cmd("enew")
  api.nvim_buf_set_lines(0, 0, -1, false, { "local x = 1" })
  H.clear_notices()
  local res = wtf.ask({ mode = "V", pos1 = { 0, 1, 1, 0 }, pos2 = { 0, 1, 1, 0 } })
  H.nil_value(res)
  H.truthy(H.has_notice("file-backed buffer"))
end)

H.test("prompt: window.preview limits preview lines and 0 disables it; :WtfList completes scopes", function()
  local buf = new_file()

  -- Three selected lines with preview = 2: one line plus a "+N more" summary.
  H.setup({ window = { preview = 2 } })
  H.truthy(wtf.ask({ mode = "V", pos1 = { 0, 3, 1, 0 }, pos2 = { 0, 5, 1, 0 } }))
  local pv = ui._prompt_state()
  local marks = ns_marks(pv.buf, "wtf_ui_prompt", true)
  eq(#marks, 1)
  local virt = marks[1][4].virt_lines
  eq(#virt, 2)
  H.contains(virt[1][1][1], "local function add(a, b)")
  H.contains(virt[2][1][1], "… 2 more lines")
  H.press("i", "<Esc>")
  H.nil_value(ui._prompt_state())

  -- preview = 0 disables the preview completely.
  H.setup({ window = { preview = 0 } })
  H.truthy(wtf.ask({ mode = "V", pos1 = { 0, 3, 1, 0 }, pos2 = { 0, 5, 1, 0 } }))
  pv = ui._prompt_state()
  eq(#ns_marks(pv.buf, "wtf_ui_prompt", true), 0)
  H.press("i", "<Esc>")
  eq(#store.list_file(store.buffer_path(buf)), 0, "cancelling creates no conversation")

  -- :WtfList argument completion.
  eq(vim.fn.getcompletion("WtfList ", "cmdline"), { "file", "project", "all" })
  eq(vim.fn.getcompletion("WtfList p", "cmdline"), { "project" })
  eq(vim.fn.getcompletion("WtfList a", "cmdline"), { "all" })
end)

-- ---------------------------------------------------------------------------
-- Retrieval, restart, picker
-- ---------------------------------------------------------------------------

H.test("open: :WtfOpen restores after restart and picks between overlapping conversations", function()
  local buf, path = new_file()
  local id1, conv1 = H.ask_and_wait(buf, 3, 5, "First question about add")
  close_conversation_window()
  eq(H.sign_rows(buf), { 3 })
  local source_win = api.nvim_get_current_win()

  -- Simulate a restart: fresh runtime state, same storage, file reopened.
  local storage = store.root()
  wtf.setup(H.default_options({ storage_dir = storage }))
  H.sign_rows(buf) -- old buffer is still loaded and tracked by setup()
  eq(H.sign_rows(buf), { 3 }, "setup re-attaches loaded buffers and restores signs")
  vim.cmd("silent! bwipeout! " .. buf)
  local reopened = H.open_file(path)
  eq(H.sign_rows(reopened), { 3 }, "BufReadPost restores the sign")
  eq(#store.load_conversation(id1).messages, 2)

  -- Cursor inside the anchor: :WtfOpen shows the original conversation.
  api.nvim_win_set_cursor(0, { 4, 0 })
  vim.cmd("silent WtfOpen")
  local view = H.current_conversation_view()
  H.truthy(view)
  eq(view.id, id1)
  local text = H.buf_text(view.buf)
  H.contains(text, "First question about add")
  H.contains(text, "Mock explanation [msgs=2]")
  H.contains(win_title(view.win), "active")
  close_conversation_window()
  eq(api.nvim_get_current_win(), source_win)

  -- Cursor outside every anchor: quiet, helpful notice.
  api.nvim_win_set_cursor(0, { 8, 0 })
  H.clear_notices()
  vim.cmd("silent WtfOpen")
  H.nil_value(H.current_conversation_view())
  H.truthy(H.has_notice("No conversation here"))
  H.truthy(H.has_notice("<leader>wa"))
  H.truthy(H.has_notice(":WtfList"))

  -- Two active conversations covering the same line: picker appears.
  local id2 = H.ask_lines(reopened, 3, 4, "Second question overlapping")
  H.wait_for_answer(id2)
  close_conversation_window()
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("silent WtfOpen")
  local picker = ui._picker_state()
  H.truthy(picker, "picker opens when several conversations cover the line")
  local picker_text = H.buf_text(picker.buf)
  H.contains(picker_text, "[active]")
  H.contains(picker_text, "First question about add")
  H.contains(picker_text, "Second question overlapping")
  -- Pick the conversation titled with the second question.
  local row = find_row(picker.buf, "Second question overlapping")
  H.truthy(row)
  api.nvim_win_set_cursor(0, { row, 0 })
  H.press("n", "<CR>")
  H.nil_value(ui._picker_state(), "picker closes after choosing")
  local chosen = H.current_conversation_view()
  H.truthy(chosen)
  eq(chosen.id, id2)
  H.contains(H.buf_text(chosen.buf), "Second question overlapping")
  close_conversation_window()

  -- Dismissing the picker with q opens nothing.
  vim.cmd("silent WtfOpen")
  H.truthy(ui._picker_state())
  H.press("n", "q")
  H.nil_value(ui._picker_state())
  H.nil_value(H.current_conversation_view(), "closing the picker does not open a conversation")
end)

H.test("flow: closing a pending window does not cancel; answer-ready notice opens later", function()
  local buf = new_file()
  local id = H.ask_lines(buf, 3, 5, "Answer after closing")
  local view = H.current_conversation_view()
  H.truthy(conversation.is_pending(id))
  close_conversation_window()
  H.truthy(conversation.is_pending(id), "closing the window leaves the request running")
  H.clear_notices()
  H.wait_for_answer(id)
  H.truthy(H.has_notice("Answer ready"))
  H.contains(H.notices_matching("Answer ready")[1].message, ":WtfOpen")
  eq(H.sign_rows(buf), { 3 })

  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("silent WtfOpen")
  local reopened = H.current_conversation_view()
  H.truthy(reopened)
  eq(reopened.id, id)
  local text = H.buf_text(reopened.buf)
  H.contains(text, "Answer after closing")
  H.contains(text, "Mock explanation [msgs=2]")
  H.truthy(view)
end)

-- ---------------------------------------------------------------------------
-- List
-- ---------------------------------------------------------------------------

H.test("list: file, project, and all scopes, toggling, opening, and empty state", function()
  local root_a, files_a = H.project({
    ["a.lua"] = LINES,
    ["b.lua"] = LINES,
    ["empty.lua"] = { "return 0" },
  })
  local root_b, files_b = H.project({ ["c.lua"] = LINES })

  local function create(path, question)
    local buf = H.open_file(path)
    local id, conv = H.ask_and_wait(buf, 3, 4, question)
    close_conversation_window()
    return id, conv
  end
  local id_a = create(files_a["a.lua"], "Conversation in file A")
  local id_b = create(files_a["b.lua"], "Conversation in file B")
  local id_c = create(files_b["c.lua"], "Conversation in project C")

  -- File scope in a.lua.
  local buf_a = H.open_file(files_a["a.lua"])
  vim.cmd("silent WtfList")
  local lv = ui._list_state()
  H.truthy(lv)
  eq(lv.scope, "file")
  eq(api.nvim_get_current_win(), lv.win)
  H.contains(win_title(lv.win), "current file")
  H.contains(win_footer(lv.win), "switch scope")
  eq(vim.bo[lv.buf].filetype, "wtf-list")
  eq(vim.bo[lv.buf].modifiable, false)
  eq(#lv.entries, 1)
  local text = H.buf_text(lv.buf)
  H.contains(text, "[active]")
  H.contains(text, "a.lua:3-4")
  H.contains(text, "Conversation in file A")
  H.truthy(#ns_marks(lv.buf, "wtf_ui_list", true) >= 3, "status/location/time highlighted")

  -- Toggle: file -> project.
  H.press("n", "a")
  lv = ui._list_state()
  eq(lv.scope, "project")
  eq(#lv.entries, 2)
  H.contains(win_title(lv.win), "project")
  local project_text = H.buf_text(lv.buf)
  H.contains(project_text, "Conversation in file A")
  H.contains(project_text, "Conversation in file B")
  H.not_contains(project_text, "Conversation in project C")

  -- Toggle: project -> all.
  H.press("n", "a")
  lv = ui._list_state()
  eq(lv.scope, "all")
  eq(#lv.entries, 3)
  local all_text = H.buf_text(lv.buf)
  H.contains(all_text, "Conversation in project C")
  H.contains(all_text, "Conversation in file A")
  H.contains(all_text, "Conversation in file B")

  -- Toggle: all -> file.
  H.press("n", "a")
  lv = ui._list_state()
  eq(lv.scope, "file")
  eq(#lv.entries, 1)

  -- Enter opens the selected conversation and closes the list.
  H.press("n", "<CR>")
  H.nil_value(ui._list_state())
  local view = H.current_conversation_view()
  H.truthy(view)
  eq(view.id, id_a)
  H.contains(H.buf_text(view.buf), "Conversation in file A")
  close_conversation_window()

  -- Empty file scope shows a helpful message, then toggles to the project.
  local empty_buf = H.open_file(files_a["empty.lua"])
  vim.cmd("silent WtfList")
  lv = ui._list_state()
  eq(lv.scope, "file")
  eq(#lv.entries, 0)
  eq(H.buf_text(lv.buf), "No conversations in this file yet.")
  H.press("n", "a")
  lv = ui._list_state()
  eq(lv.scope, "project")
  eq(#lv.entries, 2)
  H.press("n", "q")
  H.nil_value(ui._list_state())

  -- Explicit scopes through the command, from the unrelated empty file.
  vim.cmd("silent WtfList all")
  lv = ui._list_state()
  eq(lv.scope, "all")
  eq(#lv.entries, 3)
  H.press("n", "q")

  vim.cmd("silent WtfList project")
  lv = ui._list_state()
  eq(lv.scope, "project")
  eq(#lv.entries, 2)
  H.press("n", "q")

  -- Invalid scope: warning, no list window.
  H.clear_notices()
  vim.cmd("silent WtfList nonsense")
  H.nil_value(ui._list_state())
  H.truthy(H.has_notice("Unknown scope"))

  -- Open a conversation from another project through the all scope.
  vim.cmd("silent WtfList all")
  lv = ui._list_state()
  local row = find_row(lv.buf, "Conversation in project C")
  H.truthy(row)
  api.nvim_win_set_cursor(0, { row, 0 })
  H.press("n", "<CR>")
  local view_c = H.current_conversation_view()
  H.truthy(view_c)
  eq(view_c.id, id_c)
  close_conversation_window()
  eq(H.sign_rows(empty_buf), {})
  -- The source buffers for A and B still show their signs.
  eq(H.sign_rows(buf_a), { 3 })
  H.truthy(id_b)
  H.truthy(root_a)
  H.truthy(root_b)
end)

-- ---------------------------------------------------------------------------
-- Lifecycle: stale / orphaned / archived
-- ---------------------------------------------------------------------------

H.test("lifecycle: stale conversations stay readable, follow-ups work, and archive persists", function()
  local buf, path = new_file()
  local id, conv = H.ask_and_wait(buf, 3, 5, "Explain the add function")
  close_conversation_window()
  eq(H.sign_rows(buf), { 3 })

  -- Change the selected code: stale, sign removed, history kept.
  H.clear_notices()
  H.set_lines(buf, 3, 4, { "  return a - b" })
  anchor.reconcile_buffer(buf)
  eq(store.load_conversation(id).status, "stale")
  eq(H.sign_rows(buf), {})
  eq(#store.load_conversation(id).messages, 2)
  H.truthy(H.has_notice("stale"))

  -- The stale conversation is listed with its status and opens normally.
  vim.cmd("silent WtfList")
  local lv = ui._list_state()
  H.truthy(lv)
  H.contains(H.buf_text(lv.buf), "[stale]")
  H.contains(H.buf_text(lv.buf), "Explain the add function")
  H.press("n", "<CR>")
  local view = H.current_conversation_view()
  H.truthy(view)
  eq(view.id, id)
  H.contains(win_title(view.win), "stale")
  local text = H.buf_text(view.buf)
  H.contains(text, "Explain the add function")
  H.contains(text, "Mock explanation [msgs=2]")

  -- Follow-ups are allowed on stale conversations without reactivating signs.
  H.press("n", "i")
  H.submit_prompt("What changed?")
  local updated = H.wait_for_answer(id)
  eq(#updated.messages, 4)
  eq(updated.status, "stale")
  local req = H.requests()[2]
  H.contains(body_of(req).messages[1].content, "selected code has changed")
  H.contains(body_of(req).messages[1].content, "local function add(a, b)")
  H.contains(body_of(req).messages[1].content, "return a + b")
  H.contains(H.buf_text(H.current_conversation_view().buf), "Mock explanation [msgs=4]")
  anchor.reconcile_buffer(buf)
  eq(store.load_conversation(id).status, "stale")
  eq(H.sign_rows(buf), {})
  close_conversation_window()

  -- A separate active conversation can be archived from the cursor.
  local id2 = H.ask_and_wait(buf, 6, 7, "Explain the caller")
  close_conversation_window()
  eq(H.sign_rows(buf), { 6 })
  api.nvim_win_set_cursor(0, { 6, 0 })
  H.clear_notices()
  vim.cmd("silent WtfArchive")
  H.truthy(H.has_notice("Conversation archived."))
  local archived = store.load_conversation(id2)
  eq(archived.status, "archived")
  H.truthy(type(archived.archived_at) == "number")
  eq(#archived.messages, 2, "archiving keeps full history")
  eq(H.sign_rows(buf), {}, "archived conversation loses its sign")

  -- Archiving from inside the conversation window targets that conversation.
  vim.cmd("silent WtfList")
  lv = ui._list_state()
  local row = find_row(lv.buf, "Explain the caller")
  H.truthy(row)
  H.contains(H.buf_text(lv.buf), "[archived]")
  api.nvim_win_set_cursor(0, { row, 0 })
  H.press("n", "<CR>")
  view = H.current_conversation_view()
  H.truthy(view)
  eq(view.id, id2)
  H.contains(win_title(view.win), "archived")
  H.clear_notices()
  vim.cmd("silent WtfArchive")
  H.truthy(H.has_notice("Conversation is already archived."))

  -- Follow-ups on archived conversations work but never restore signs.
  H.press("n", "i")
  H.submit_prompt("One more archived question")
  local archived2 = H.wait_for_answer(id2)
  eq(#archived2.messages, 4)
  eq(archived2.status, "archived")
  H.contains(body_of(H.requests()[#H.requests()]).messages[1].content, "this conversation is archived")
  anchor.reconcile_buffer(buf)
  eq(H.sign_rows(buf), {})
  eq(store.load_conversation(id2).status, "archived")
  close_conversation_window()
  eq(H.sign_rows(buf), {})
end)

H.test("lifecycle: orphaned conversations lose signs but are kept, and recover if code returns", function()
  local buf, path = new_file()
  -- Use a selection at the very end of the file so deletion leaves no trace.
  local id = H.ask_and_wait(buf, 7, 8, "Explain the result lines")
  close_conversation_window()
  eq(H.sign_rows(buf), { 7 })

  H.clear_notices()
  H.set_lines(buf, 6, 8, {})
  anchor.reconcile_buffer(buf)
  local orphaned = store.load_conversation(id)
  eq(orphaned.status, "orphaned")
  eq(#orphaned.messages, 2, "history is preserved")
  eq(orphaned.anchor.original_snippet, "local result = add(1, 2)\nreturn result")
  eq(H.sign_rows(buf), {})
  H.truthy(H.has_notice("orphaned"))

  vim.cmd("silent WtfList")
  local lv = ui._list_state()
  H.contains(H.buf_text(lv.buf), "[orphaned]")
  H.contains(H.buf_text(lv.buf), "Explain the result lin")
  H.press("n", "<CR>")
  local view = H.current_conversation_view()
  H.truthy(view)
  eq(view.id, id)
  H.contains(win_title(view.win), "orphaned")

  -- Follow-up on an orphaned conversation gets the original snippet as context.
  H.press("n", "i")
  H.submit_prompt("Is it gone forever?")
  local updated = H.wait_for_answer(id)
  eq(#updated.messages, 4)
  eq(updated.status, "orphaned")
  local req_body = body_of(H.requests()[#H.requests()])
  H.contains(req_body.messages[1].content, "deleted or could not be located")
  H.contains(req_body.messages[1].content, "local result = add(1, 2)")
  anchor.reconcile_buffer(buf)
  eq(store.load_conversation(id).status, "orphaned")
  eq(H.sign_rows(buf), {})
  close_conversation_window()

  -- Restoring the exact code re-anchors it and brings the sign back.
  H.set_lines(buf, 6, 6, { "local result = add(1, 2)", "return result" })
  anchor.reconcile_buffer(buf)
  eq(store.load_conversation(id).status, "active")
  eq(H.sign_rows(buf), { 7 })
end)

-- ---------------------------------------------------------------------------
-- Delete
-- ---------------------------------------------------------------------------

H.test("delete: explicit confirmation, window target, cursor target, picker", function()
  local buf, path = new_file()
  local id, conv = H.ask_and_wait(buf, 3, 5, "Delete me from the window")
  local conv_file = store._conversation_path(conv.project, id)
  H.truthy(vim.uv.fs_stat(conv_file))

  -- Default confirmation hook asks vim.fn.confirm with a safe default.
  local original_confirm = vim.fn.confirm
  local captured = nil
  vim.fn.confirm = function(msg, choices, default)
    captured = { msg = msg, choices = choices, default = default }
    return 2
  end
  local ok_hook, result_no = pcall(wtf._confirm_delete, store.load_conversation(id))
  vim.fn.confirm = original_confirm
  H.truthy(ok_hook)
  eq(result_no, false, "Cancel is the default choice")
  H.contains(captured.msg, "Delete this conversation permanently?")
  H.contains(captured.msg, "Delete me from the window")
  eq(captured.choices, "&Delete\n&Cancel")
  eq(captured.default, 2)

  -- Declining the confirmation leaves everything untouched (window target).
  local asked_conv = nil
  wtf._confirm_delete = function(c)
    asked_conv = c
    return false
  end
  H.clear_notices()
  vim.cmd("silent WtfDelete")
  H.truthy(H.has_notice("Delete cancelled."))
  H.truthy(asked_conv)
  eq(asked_conv.id, id)
  H.truthy(store.load_conversation(id))
  H.truthy(vim.uv.fs_stat(conv_file))
  eq(H.sign_rows(buf), { 3 })
  H.truthy(H.current_conversation_view(), "conversation window stays open")

  -- Confirming deletes file, index entry, sign, and closes the window.
  wtf._confirm_delete = function()
    return true
  end
  H.clear_notices()
  vim.cmd("silent WtfDelete")
  H.truthy(H.has_notice("Conversation deleted."))
  H.nil_value(store.load_conversation(id))
  H.nil_value(vim.uv.fs_stat(conv_file))
  H.nil_value(store.load_index().conversations[id])
  eq(H.sign_rows(buf), {})
  H.nil_value(ui._conversation_views()[id])
  H.nil_value(H.current_conversation_view())

  -- Two overlapping conversations: picker chooses which one to delete.
  local id1 = H.ask_lines(buf, 3, 4, "Overlap one")
  H.wait_for_answer(id1)
  close_conversation_window()
  local id2 = H.ask_lines(buf, 3, 5, "Overlap two")
  H.wait_for_answer(id2)
  close_conversation_window()
  eq(H.sign_rows(buf), { 3, 3 })

  api.nvim_win_set_cursor(0, { 3, 0 })
  wtf._confirm_delete = function()
    return false
  end
  vim.cmd("silent WtfDelete")
  local picker = ui._picker_state()
  H.truthy(picker, "picker opens for overlapping active conversations")
  H.press("n", "q")
  H.nil_value(ui._picker_state())
  H.truthy(store.load_conversation(id1))
  H.truthy(store.load_conversation(id2))

  local confirmed_id = nil
  wtf._confirm_delete = function(c)
    confirmed_id = c.id
    return true
  end
  vim.cmd("silent WtfDelete")
  picker = ui._picker_state()
  H.truthy(picker)
  local row = find_row(picker.buf, "Overlap two")
  H.truthy(row)
  api.nvim_win_set_cursor(0, { row, 0 })
  H.press("n", "<CR>")
  eq(confirmed_id, id2)
  H.nil_value(store.load_conversation(id2))
  H.truthy(store.load_conversation(id1), "the other conversation is untouched")
  eq(H.sign_rows(buf), { 3 })
end)

-- ---------------------------------------------------------------------------
-- Errors, retry, cancel, pending guards
-- ---------------------------------------------------------------------------

H.test("errors: failed request shows retry UI, is not stored, and r retries", function()
  H.setup({ providers = { openai = { endpoint = H.server_url() .. "/flaky/v1" } } })
  local buf = new_file()
  local id = H.ask_lines(buf, 3, 5, "Will this fail first?")
  local view = H.current_conversation_view()
  H.truthy(view)
  local failure = H.wait_for_failure(id)
  H.eq(failure.kind, "error")
  H.contains(failure.message, "HTTP 503")
  H.contains(failure.message, "mock temporary failure")

  local text = H.buf_text(view.buf)
  H.contains(text, "Will this fail first?")
  H.contains(text, "Request failed:")
  H.contains(text, "HTTP 503")
  H.contains(text, "Press r to retry.")
  H.not_contains(text, "Thinking")
  local stored = store.load_conversation(id)
  eq(#stored.messages, 1, "failures are not persisted as assistant messages")
  eq(stored.messages[1].role, "user")
  eq(stored.status, "active")
  eq(H.sign_rows(buf), { 3 })

  -- Retry with r: second attempt succeeds and clears the failure block.
  H.press("n", "r")
  eq(H.current_conversation_view().pending, true)
  local answered = H.wait_for_answer(id)
  eq(#answered.messages, 2)
  eq(answered.messages[2].role, "assistant")
  H.contains(answered.messages[2].content, "Mock explanation [msgs=2]")
  local final_text = H.buf_text(H.current_conversation_view().buf)
  H.contains(final_text, "Mock explanation [msgs=2]")
  H.not_contains(final_text, "Press r to retry.")
  H.not_contains(final_text, "Request failed:")
  H.nil_value(conversation._state().failures[id])
  eq(#H.requests(), 2)
end)

H.test("errors: missing API key shows immediately and retry works after configuring", function()
  vim.env.OPENAI_API_KEY = nil
  H.setup({ providers = { openai = { api_key = vim.NIL } } })
  local buf = new_file()
  local id = H.ask_lines(buf, 3, 5, "No key yet?")
  local view = H.current_conversation_view()
  H.truthy(view)
  -- The failure is synchronous (no request is started).
  eq(conversation.is_pending(id), false)
  local failure = conversation._state().failures[id]
  H.truthy(failure)
  H.contains(failure.message, "OpenAI API key")
  H.contains(failure.message, "is missing")
  local text = H.buf_text(view.buf)
  H.contains(text, "Request failed:")
  H.contains(text, "Press r to retry.")
  eq(#store.load_conversation(id).messages, 1)
  eq(#H.requests(), 0)

  -- Configure a key at runtime, then retry with r.
  require("wtf.config").options.providers.openai.api_key = "sk-added-later"
  H.press("n", "r")
  local answered = H.wait_for_answer(id)
  eq(#answered.messages, 2)
  H.contains(answered.messages[2].content, "Mock explanation [msgs=2]")
  eq(H.requests()[1].headers["authorization"], "Bearer sk-added-later")
  H.not_contains(H.buf_text(view.buf), "Press r to retry.")
end)

H.test("cancel: x cancels quietly, late results are ignored, follow-up still works", function()
  H.setup({ providers = { openai = { endpoint = H.server_url() .. "/slow/v1", timeout = 20 } } })
  local buf = new_file()
  local id = H.ask_lines(buf, 3, 5, "This will be cancelled")
  local view = H.current_conversation_view()
  H.truthy(view)
  H.wait_for_request(function(req)
    return req.path == "/slow/v1/chat/completions"
  end)
  H.truthy(conversation.is_pending(id))
  H.contains(H.buf_text(view.buf), "Thinking")
  H.contains(win_footer(view.win), "x cancel")

  -- Follow-up attempts are blocked while a request is pending.
  H.press("n", "i")
  H.nil_value(ui._prompt_state())
  H.truthy(H.has_notice("still pending"))
  local dup_ok, dup_err = conversation.followup(id, "another question")
  eq(dup_ok, false)
  H.contains(dup_err, "still pending")

  -- x cancels: the question stays, no assistant message, retry hint shown.
  H.press("n", "x")
  eq(conversation.is_pending(id), false)
  local failure = conversation._state().failures[id]
  H.truthy(failure)
  eq(failure.kind, "cancelled")
  local text = H.buf_text(view.buf)
  H.contains(text, "Request cancelled.")
  H.contains(text, "Press r to retry.")
  H.not_contains(text, "Request failed:")
  H.not_contains(text, "Thinking")
  local stored = store.load_conversation(id)
  eq(#stored.messages, 1)
  eq(stored.messages[1].content, "This will be cancelled")

  -- Late curl termination must not produce an assistant message or UI change.
  vim.wait(400, function()
    return false
  end, 10)
  eq(#store.load_conversation(id).messages, 1)
  eq(conversation.is_pending(id), false)
  H.not_contains(H.buf_text(view.buf), "Mock explanation")

  -- After cancelling, a follow-up is accepted (switch to a fast endpoint).
  require("wtf.config").options.providers.openai.endpoint = H.server_url() .. "/ok/v1"
  H.clear_requests()
  H.press("n", "i")
  H.truthy(ui._prompt_state(), "follow-up prompt opens after cancel")
  H.submit_prompt("A new question after cancelling")
  local answered = H.wait_for_answer(id)
  eq(#answered.messages, 3, "cancelled question remains, new question gets its answer")
  H.contains(answered.messages[3].content, "Mock explanation [msgs=3]")
  local req_body = body_of(H.requests()[1])
  eq(#req_body.messages, 3)
  eq(req_body.messages[2].content, "This will be cancelled")
  eq(req_body.messages[3].content, "A new question after cancelling")
  H.contains(H.buf_text(view.buf), "Mock explanation [msgs=3]")
  H.not_contains(H.buf_text(view.buf), "Press r to retry.")
end)

H.test("cancel: archiving or deleting while pending cancels silently", function()
  H.setup({ providers = { openai = { endpoint = H.server_url() .. "/slow/v1", timeout = 20 } } })
  local buf = new_file()
  local function slow_requests()
    return #H.requests_where(function(req)
      return req.path == "/slow/v1/chat/completions"
    end)
  end

  -- Archive from the open conversation window while the request is pending.
  local id = H.ask_lines(buf, 3, 5, "Archive while pending")
  H.wait_until(function()
    return slow_requests() >= 1
  end, 5000, "first slow request")
  H.truthy(conversation.is_pending(id))
  H.clear_notices()
  vim.cmd("silent WtfArchive")
  eq(conversation.is_pending(id), false)
  H.nil_value(conversation._state().failures[id], "archive cancels without an error state")
  local archived = store.load_conversation(id)
  eq(archived.status, "archived")
  eq(#archived.messages, 1)
  H.falsy(H.has_notice("cancelled"))
  local view = H.current_conversation_view()
  H.truthy(view)
  -- Allow curl's termination event to arrive; nothing changes.
  vim.wait(400, function()
    return false
  end, 10)
  eq(#store.load_conversation(id).messages, 1)
  H.not_contains(H.buf_text(view.buf), "Request cancelled.")
  H.not_contains(H.buf_text(view.buf), "Mock explanation")
  H.contains(win_title(view.win), "archived")

  -- Delete from the open conversation window while the request is pending.
  close_conversation_window()
  local id2 = H.ask_lines(buf, 6, 7, "Delete while pending")
  H.wait_until(function()
    return slow_requests() >= 2
  end, 5000, "second slow request")
  H.truthy(conversation.is_pending(id2))
  local old_confirm = wtf._confirm_delete
  wtf._confirm_delete = function()
    return true
  end
  vim.cmd("silent WtfDelete")
  wtf._confirm_delete = old_confirm
  H.truthy(H.has_notice("Conversation deleted."))
  eq(conversation.is_pending(id2), false)
  H.nil_value(store.load_conversation(id2))
  H.nil_value(ui._conversation_views()[id2])
  vim.wait(400, function()
    return false
  end, 10)
  H.nil_value(store.load_conversation(id2))
  H.nil_value(conversation._state().failures[id2])
  eq(#H.requests_where(function(req)
    return req.path == "/slow/v1/chat/completions"
  end), 2, "no new request after archive or delete")
end)

-- ---------------------------------------------------------------------------
-- Editor rename
-- ---------------------------------------------------------------------------

H.test("lifecycle: in-editor rename moves conversations and keeps signs", function()
  local root, files = H.project({ ["src/old.lua"] = LINES })
  local old_path = files["src/old.lua"]
  local buf = H.open_file(old_path)
  local id = H.ask_and_wait(buf, 3, 5, "Conversation that survives rename")
  close_conversation_window()
  eq(H.sign_rows(buf), { 3 })

  local new_root = H.project()
  vim.fn.mkdir(new_root .. "/lib", "p")
  local new_path = new_root .. "/lib/new.lua"
  vim.cmd("silent file " .. vim.fn.fnameescape(new_path))

  local moved = store.load_conversation(id)
  H.truthy(moved)
  eq(moved.file, store.normalize_path(new_path))
  eq(moved.project, store.project_for(new_path).id)
  eq(H.sign_rows(buf), { 3 }, "sign still tracks the code after rename")
  H.contains(H.buf_text(buf), "local function add", "buffer content intact")

  -- Save the renamed file: identity is refreshed and the list finds it.
  vim.cmd("silent write")
  local fid = store.file_id(new_path)
  H.truthy(fid)
  eq(store.load_conversation(id).file_id, fid)

  vim.cmd("silent WtfList")
  local lv = ui._list_state()
  H.truthy(lv)
  eq(#lv.entries, 1)
  H.contains(H.buf_text(lv.buf), "lib/new.lua:3-5")
  -- Long titles are truncated to fit the list window.
  H.contains(H.buf_text(lv.buf), "Conversation that survive")
  H.press("n", "q")
  H.truthy(root)
end)
