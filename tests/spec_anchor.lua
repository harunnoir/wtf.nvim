local H = require("tests.helpers")
local eq = H.eq
local api = vim.api

local store = require("wtf.store")
local anchor = require("wtf.anchor")
local conversation = require("wtf.conversation")

local DEFAULT_LINES = {
  "-- header",
  "-- helper",
  "local function add(a, b)",
  "  return a + b",
  "end",
  "-- caller",
  "local result = add(1, 2)",
  "return result",
}

local function new_case(lines, start_line, end_line, opts)
  lines = lines or DEFAULT_LINES
  local root, files = H.project({ ["code.lua"] = lines })
  local path = files["code.lua"]
  local buf = H.open_file(path)
  local conv = H.track_selection(buf, path, start_line or 3, end_line or 5, opts)
  return conv, buf, path, root
end

-- ---------------------------------------------------------------------------
-- Normalization and fingerprinting
-- ---------------------------------------------------------------------------

H.test("anchor: normalize_lines tolerates reindent and trailing whitespace only", function()
  local base = anchor.normalize_lines({ "if x then", "  y()", "end" })
  eq(base, "if x then\n  y()\nend")
  eq(anchor.normalize_lines({ "  if x then", "    y()", "  end" }), base, "common indent removed")
  eq(anchor.normalize_lines({ "\tif x then", "\t  y()", "\tend" }), base, "tab indentation removed")
  eq(anchor.normalize_lines({ "if x then   ", "  y()\t", "end " }), base, "trailing whitespace removed")
  eq(
    anchor.normalize_lines({ "", "  if x then", "    y()", "  ", "  end", "" }),
    "\nif x then\n  y()\n\nend\n",
    "blank lines do not participate in the common indent"
  )
  H.neq(anchor.normalize_lines({ "if x then", "  z()", "end" }), base, "content changes matter")
  H.neq(anchor.normalize_lines({ "if x then", "  y()" }), base, "line count changes matter")

  local fp = anchor.fingerprint("if x then\n  y()\nend")
  H.match(fp, "^%x+$")
  eq(#fp, 64, "sha256 hex digest")
  eq(fp, anchor.fingerprint("  if x then  \n    y()\n  end"), "fingerprint ignores reindent/trailing space")
  eq(fp, vim.fn.sha256(base))
  H.neq(fp, anchor.fingerprint("if x then\n  y()\nend -- changed"))
  H.neq(fp, anchor.fingerprint("if x then\n  y()\nend\n"), "extra line changes fingerprint")
end)

-- ---------------------------------------------------------------------------
-- Selection capture
-- ---------------------------------------------------------------------------

H.test("anchor: capture charwise, linewise and blockwise selections", function()
  local buf = api.nvim_create_buf(true, false)
  api.nvim_set_current_buf(buf)
  local lines = { "local a = 1", "print(a)", "return a", "x", "y" }
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  -- Charwise, spanning two lines: "a = 1" through "print".
  local sel = anchor.capture(buf, "v", { 0, 1, 7, 0 }, { 0, 2, 5, 0 })
  H.truthy(sel)
  eq(sel.original_snippet, "a = 1\nprint")
  eq(sel.source, "local a = 1\nprint(a)")
  eq(sel.start_line, 1)
  eq(sel.end_line, 2)
  eq(sel.selection, "char")
  eq(sel.context.before, {})
  eq(sel.context.after, { "return a", "x", "y" }, "context is limited to three following lines")
  eq(sel.fingerprint, anchor.fingerprint(sel.source))

  -- Linewise, middle of the buffer: context on both sides.
  api.nvim_buf_set_lines(buf, 0, -1, false, {
    "l1",
    "l2",
    "l3",
    "l4",
    "l5",
    "l6",
    "l7",
    "l8",
    "l9",
  })
  local line_sel = anchor.capture(buf, "V", { 0, 4, 1, 0 }, { 0, 5, 1, 0 })
  H.truthy(line_sel)
  eq(line_sel.original_snippet, "l4\nl5")
  eq(line_sel.source, "l4\nl5")
  eq(line_sel.selection, "line")
  eq(line_sel.start_line, 4)
  eq(line_sel.end_line, 5)
  eq(line_sel.context.before, { "l1", "l2", "l3" })
  eq(line_sel.context.after, { "l6", "l7", "l8" })

  -- Reversed visual positions still normalize start <= end.
  local reversed = anchor.capture(buf, "V", { 0, 5, 1, 0 }, { 0, 4, 1, 0 })
  eq(reversed.original_snippet, "l4\nl5")
  eq(reversed.start_line, 4)
  eq(reversed.end_line, 5)

  -- Blockwise across two rows.
  api.nvim_buf_set_lines(buf, 0, -1, false, { "aa bb cc", "dd ee ff", "gg hh ii" })
  local block = anchor.capture(buf, "\22", { 0, 1, 4, 0 }, { 0, 2, 8, 0 })
  H.truthy(block)
  eq(block.selection, "block")
  eq(block.original_snippet, "bb cc\nee ff")
  eq(block.source, "aa bb cc\ndd ee ff", "anchor covers whole lines even for block selections")
  eq(block.start_line, 1)
  eq(block.end_line, 2)

  -- Empty and whitespace-only selections are rejected.
  local ws = anchor.capture(buf, "V", { 0, 3, 1, 0 }, { 0, 3, 1, 0 })
  H.truthy(ws)
  api.nvim_buf_set_lines(buf, 0, -1, false, { "   ", "\t", "code" })
  local none, err = anchor.capture(buf, "V", { 0, 1, 1, 0 }, { 0, 2, 1, 0 })
  H.nil_value(none)
  eq(err, "Nothing selected.")
  local no_pos, pos_err = anchor.capture(buf, "v", nil, nil)
  H.nil_value(no_pos)
  eq(pos_err, "No visual selection.")
  local bad_buf, buf_err = anchor.capture(99999, "v", { 0, 1, 1, 0 }, { 0, 1, 1, 0 })
  H.nil_value(bad_buf)
  eq(buf_err, "Buffer is not available.")
end)

-- ---------------------------------------------------------------------------
-- Matching
-- ---------------------------------------------------------------------------

H.test("anchor: find_anchor is conservative and context-aware", function()
  local function make(source, before, after, fingerprint)
    return {
      source = source,
      original_snippet = source,
      fingerprint = fingerprint or anchor.fingerprint(source),
      context = { before = before or {}, after = after or {} },
      start_line = 1,
      end_line = 1,
      selection = "line",
    }
  end

  local lines = { "-- top", "-- top2", "local x = 1", "print(x)", "-- bottom" }
  local a = make("local x = 1\nprint(x)", { "-- top2" }, { "-- bottom" })
  local match, reason = anchor.find_anchor(lines, a)
  H.truthy(match)
  eq(reason, "unique")
  eq(match.start_row, 2)
  eq(match.end_row_excl, 4)

  -- Reindented copy matches.
  local indented = { "  if x then", "    y()", "  end" }
  local re = make("if x then\n  y()\nend")
  local rm = anchor.find_anchor(indented, re)
  H.truthy(rm)
  eq(rm.start_row, 0)
  eq(rm.end_row_excl, 3)

  -- Not found / too short / tampered fingerprint.
  local nf, nf_reason = anchor.find_anchor({ "something else" }, make("local x = 1"))
  H.nil_value(nf)
  eq(nf_reason, "not_found")
  local short, short_reason = anchor.find_anchor({ "local x = 1" }, make("local x = 1\nprint(x)"))
  H.nil_value(short)
  eq(short_reason, "not_found")
  local tampered, tampered_reason = anchor.find_anchor(lines, make("local x = 1\nprint(x)", nil, nil, "deadbeef"))
  H.nil_value(tampered)
  eq(tampered_reason, "not_found")

  -- Duplicate with no distinguishing context is ambiguous.
  local dups = { "dup()", "other", "dup()" }
  local amb, amb_reason = anchor.find_anchor(dups, make("dup()"))
  H.nil_value(amb)
  eq(amb_reason, "ambiguous")

  -- Duplicate where context clearly identifies one candidate.
  local contextual = {
    "-- unrelated",
    "dup()",
    "-- unrelated after",
    "-- alpha",
    "dup()",
    "-- omega",
  }
  local cm = anchor.find_anchor(contextual, make("dup()", { "-- alpha" }, { "-- omega" }))
  H.truthy(cm)
  eq(cm.start_row, 4)
  eq(cm.end_row_excl, 5)

  -- Tied context scores are ambiguous even when both score above zero.
  local tied = { "-- a", "dup()", "x", "-- a", "dup()", "y" }
  local tm, tm_reason = anchor.find_anchor(tied, make("dup()", { "-- a" }, { "-- z" }))
  H.nil_value(tm)
  eq(tm_reason, "ambiguous")

  -- Context comparison trims whitespace around lines.
  local spaced = { "  -- alpha  ", "dup()", "\t-- omega" }
  local sm = anchor.find_anchor(spaced, make("dup()", { "-- alpha" }, { "-- omega" }))
  H.truthy(sm)
  eq(sm.start_row, 1)
end)

-- ---------------------------------------------------------------------------
-- Runtime anchoring
-- ---------------------------------------------------------------------------

H.test("anchor runtime: insertions above shift anchor, signs, and persist", function()
  local conv, buf = new_case()
  local id = conv.id
  eq(H.sign_rows(buf), { 3 })
  local sign_details = H.sign_marks(buf)[1][4]
  eq(vim.trim(sign_details.sign_text), "?")

  H.set_lines(buf, 0, 0, { "-- new 1", "-- new 2" })
  H.reconcile(buf)

  local stored = store.load_conversation(id)
  eq(stored.status, "active")
  eq(stored.anchor.start_line, 5)
  eq(stored.anchor.end_line, 7)
  eq(#stored.messages, 2, "anchor updates never overwrite conversation messages")
  eq(stored.anchor.source, table.concat(DEFAULT_LINES, "\n", 3, 5))
  eq(H.sign_rows(buf), { 5 })

  local state = anchor.debug_state(buf)
  H.truthy(state.active[id], "still tracked live")
  local entry = state.active[id]
  local spos = api.nvim_buf_get_extmark_by_id(buf, anchor._ns_anchor, entry.start_id, {})
  local epos = api.nvim_buf_get_extmark_by_id(buf, anchor._ns_anchor, entry.end_id, {})
  eq(spos[1], 4)
  eq(epos[1], 7)

  -- Edits after the anchor and below it leave it untouched.
  H.set_lines(buf, 9, 10, { "return 999", "-- appended" })
  H.reconcile(buf)
  eq(store.load_conversation(id).status, "active")
  eq(store.load_conversation(id).anchor.start_line, 5)
  eq(H.sign_rows(buf), { 5 })

  -- Insert above and append below in sequence.
  H.set_lines(buf, 0, 0, { "-- top" })
  H.reconcile(buf)
  H.set_lines(buf, -1, -1, { "-- bottom" })
  H.reconcile(buf)
  eq(store.load_conversation(id).anchor.start_line, 6)
  eq(store.load_conversation(id).anchor.end_line, 8)
  eq(H.sign_rows(buf), { 6 })
end)

H.test("anchor runtime: editing inside marks stale and loses sign, restoring recovers", function()
  local conv, buf = new_case()
  local id = conv.id
  H.clear_notices()

  H.set_lines(buf, 3, 4, { "  return a - b" })
  H.reconcile(buf)

  local stored = store.load_conversation(id)
  eq(stored.status, "stale")
  eq(stored.anchor.start_line, 3, "stored anchor keeps the last known location")
  eq(#stored.messages, 2)
  eq(H.sign_rows(buf), {})
  local state = anchor.debug_state(buf)
  eq(state.active, {})
  eq(state.dormant[id], "stale")
  H.truthy(H.has_notice("stale"), "user is told the conversation became stale")

  -- Further edits elsewhere do not revive or re-mark it.
  H.set_lines(buf, 0, 0, { "-- extra" })
  H.reconcile(buf)
  eq(store.load_conversation(id).status, "stale")
  eq(H.sign_rows(buf), {})

  -- Putting the exact original code back re-anchors it (unique match).
  -- The inserted "-- extra" line above shifted it down by one.
  H.set_lines(buf, 4, 5, { "  return a + b" })
  H.reconcile(buf)
  stored = store.load_conversation(id)
  eq(stored.status, "active")
  eq(stored.anchor.start_line, 4)
  eq(stored.anchor.end_line, 6)
  eq(H.sign_rows(buf), { 4 })
  eq(#stored.messages, 2)
end)

H.test("anchor runtime: replacing or deleting the selection classifies correctly", function()
  -- Wholesale replacement in place is stale.
  local conv, buf = new_case()
  H.set_lines(buf, 2, 5, {
    "local function sub(a, b)",
    "  return a - b",
    "end",
  })
  H.reconcile(buf)
  eq(store.load_conversation(conv.id).status, "stale")
  eq(H.sign_rows(buf), {})

  -- Deleting the whole selection is orphaned, and history survives.
  local conv2, buf2 = new_case()
  H.clear_notices()
  H.set_lines(buf2, 2, 5, {})
  H.reconcile(buf2)
  local stored = store.load_conversation(conv2.id)
  eq(stored.status, "orphaned")
  eq(stored.anchor.source, table.concat(DEFAULT_LINES, "\n", 3, 5))
  eq(#stored.messages, 2)
  eq(H.sign_rows(buf2), {})
  H.truthy(H.has_notice("orphaned"))

  -- Re-inserting the code later restores the anchor.
  H.set_lines(buf2, 2, 2, {
    "local function add(a, b)",
    "  return a + b",
    "end",
  })
  H.reconcile(buf2)
  stored = store.load_conversation(conv2.id)
  eq(stored.status, "active")
  eq(stored.anchor.start_line, 3)
  eq(stored.anchor.end_line, 5)
  eq(H.sign_rows(buf2), { 3 })

  -- Deleting only part of the selection is stale, not orphaned.
  local conv3, buf3 = new_case()
  H.set_lines(buf3, 4, 5, {})
  H.reconcile(buf3)
  eq(store.load_conversation(conv3.id).status, "stale")
  eq(H.sign_rows(buf3), {})
end)

H.test("anchor runtime: moved code re-attaches only when context is unambiguous", function()
  -- Simple cut and paste to a unique new location.
  local conv, buf = new_case()
  H.clear_notices()
  H.set_lines(buf, 2, 5, {})
  H.set_lines(buf, 5, 5, {
    "local function add(a, b)",
    "  return a + b",
    "end",
  })
  H.reconcile(buf)
  local stored = store.load_conversation(conv.id)
  eq(stored.status, "active")
  eq(stored.anchor.start_line, 6)
  eq(stored.anchor.end_line, 8)
  eq(H.sign_rows(buf), { 6 })

  -- A duplicate with a distinct context selects the context-matching copy.
  local base = { "-- alpha", "dup()", "-- omega", "-- other", "local z = 1" }
  local conv2, buf2 = new_case(base, 2, 2)
  H.set_lines(buf2, 0, -1, {
    "-- unrelated",
    "dup()",
    "-- unrelated too",
    "-- alpha",
    "dup()",
    "-- omega",
    "local z = 1",
  })
  H.reconcile(buf2)
  stored = store.load_conversation(conv2.id)
  eq(stored.status, "active", "context-confident match re-attaches")
  eq(stored.anchor.start_line, 5)
  eq(stored.anchor.end_line, 5)
  eq(H.sign_rows(buf2), { 5 })

  -- Two equally plausible copies: never guess.
  local conv3, buf3 = new_case(base, 2, 2)
  H.set_lines(buf3, 0, -1, {
    "-- alpha",
    "dup()",
    "-- omega",
    "-- alpha",
    "dup()",
    "-- omega",
    "local z = 1",
  })
  H.reconcile(buf3)
  local state = anchor.debug_state(buf3)
  eq(state.active[conv3.id], nil, "ambiguous match must not become active")
  H.neq(store.load_conversation(conv3.id).status, "active")
  eq(H.sign_rows(buf3), {})
  H.eq(state.dormant[conv3.id] ~= nil, true)
end)

H.test("anchor runtime: reindenting the selected code keeps it active", function()
  local conv, buf = new_case()
  local id = conv.id
  H.set_lines(buf, 2, 5, {
    "  local function add(a, b)",
    "    return a + b",
    "  end",
  })
  H.reconcile(buf)
  local stored = store.load_conversation(id)
  eq(stored.status, "active")
  eq(stored.anchor.start_line, 3)
  eq(stored.anchor.end_line, 5)
  eq(H.sign_rows(buf), { 3 })
  H.truthy(anchor.debug_state(buf).active[id])
end)

H.test("anchor runtime: overlapping conversations are independent and archive removes only one", function()
  local root, files = H.project({ ["code.lua"] = DEFAULT_LINES })
  local path = files["code.lua"]
  local buf = H.open_file(path)
  local c1 = H.track_selection(buf, path, 3, 5, { question = "First question", answer = "First answer" })
  local c2 = H.track_selection(buf, path, 4, 5, { question = "Second question", answer = "Second answer" })
  eq(H.sign_rows(buf), { 3, 4 })

  H.set_lines(buf, 0, 0, { "-- top" })
  H.reconcile(buf)
  eq(H.sign_rows(buf), { 4, 5 })
  eq(store.load_conversation(c1.id).anchor.start_line, 4)
  eq(store.load_conversation(c1.id).anchor.end_line, 6)
  eq(store.load_conversation(c2.id).anchor.start_line, 5)
  eq(store.load_conversation(c2.id).anchor.end_line, 6)

  -- Edit a line covered only by c1 (line 4 after the insertion).
  H.set_lines(buf, 3, 4, { "local function plus(a, b)" })
  H.reconcile(buf)
  eq(store.load_conversation(c1.id).status, "stale")
  eq(store.load_conversation(c2.id).status, "active")
  eq(H.sign_rows(buf), { 5 })

  -- Archive c2: sign gone, history kept, archived status persisted.
  H.truthy(conversation.archive(c2.id))
  eq(store.load_conversation(c2.id).status, "archived")
  H.truthy(type(store.load_conversation(c2.id).archived_at) == "number")
  eq(#store.load_conversation(c2.id).messages, 2)
  eq(H.sign_rows(buf), {})
  eq(anchor.debug_state(buf).active, {})

  -- Reconciling after archiving must not revive either conversation.
  H.set_lines(buf, 3, 4, { "local function add(a, b)" })
  H.reconcile(buf)
  eq(store.load_conversation(c2.id).status, "archived")
  eq(store.load_conversation(c1.id).status, "active", "restoring c1's code revives only c1")
  eq(H.sign_rows(buf), { 4 })
  H.truthy(root)
end)

H.test("anchor runtime: sign text is configurable and signs can be disabled", function()
  H.setup({ signs = { active = "!" } })
  local conv, buf = new_case()
  eq(H.sign_rows(buf), { 3 })
  eq(vim.trim(H.sign_marks(buf)[1][4].sign_text), "!")

  H.setup({ signs = false })
  local conv2, buf2 = new_case()
  eq(H.sign_rows(buf2), {})
  local state = anchor.debug_state(buf2)
  H.truthy(state.active[conv2.id], "tracking still works without signs")
  eq(state.active[conv2.id].sign_id, nil)
  eq(store.load_conversation(conv2.id).status, "active")
  H.truthy(conv)
end)

H.test("anchor: reopening a file restores anchors, stale and orphaned states, and signs", function()
  local lines = {
    "-- header",
    "-- helper",
    "targetA1",
    "targetA2",
    "-- middle",
    "-- tail",
    "targetB1",
    "targetB2",
  }
  local root, files = H.project({ ["restore.lua"] = lines })
  local path = files["restore.lua"]
  local buf = H.open_file(path)
  local a = H.track_selection(buf, path, 3, 4)
  local b = H.track_selection(buf, path, 7, 8)
  local c = H.track_selection(buf, path, 6, 6)
  eq(H.sign_rows(buf), { 3, 6, 7 })

  -- Simulate quitting: forget runtime state and wipe the buffer.
  anchor.detach_buffer(buf)
  vim.cmd("silent! bwipeout! " .. buf)

  -- Meanwhile the file changes on disk: two lines added at the top, A intact
  -- (shifted), C's line changed, B's lines removed from the end.
  H.open_file(path, {
    "-- inserted top",
    "-- header",
    "-- helper",
    "targetA1",
    "targetA2",
    "-- middle",
    "-- changed tail",
  })

  local sa = store.load_conversation(a.id)
  eq(sa.status, "active")
  eq(sa.anchor.start_line, 4)
  eq(sa.anchor.end_line, 5)
  eq(store.load_conversation(c.id).status, "stale")
  eq(store.load_conversation(b.id).status, "orphaned")
  local new_buf = api.nvim_get_current_buf()
  eq(H.sign_rows(new_buf), { 4 }, "only the active conversation gets a sign after restore")

  -- Restart again with fresh runtime and the same storage; same result.
  local storage = store.root()
  H.setup({ storage_dir = storage })
  vim.cmd("silent! bwipeout! " .. new_buf)
  H.open_file(path)
  eq(H.sign_rows(api.nvim_get_current_buf()), { 4 })
  eq(store.load_conversation(a.id).status, "active")
  eq(#store.load_conversation(b.id).messages, 2)
  H.truthy(root)
end)
