local H = require("tests.helpers")
local eq = H.eq

local config = require("wtf.config")
local store = require("wtf.store")
local anchor = require("wtf.anchor")

local function make_conv(path, overrides)
  overrides = overrides or {}
  local info = store.project_for(path)
  local now = overrides.updated_at or os.time()
  local source = overrides.source or "local a = 1\nreturn a"
  local conv = {
    version = 1,
    id = overrides.id or store.new_id(),
    title = overrides.title or "Explain this",
    project = info.id,
    project_root = info.root,
    file = store.normalize_path(path),
    file_id = store.file_id(path),
    filetype = "lua",
    status = overrides.status or "active",
    created_at = now,
    updated_at = now,
    archived_at = overrides.status == "archived" and now or nil,
    anchor = {
      start_line = 1,
      end_line = 2,
      original_snippet = source,
      source = source,
      fingerprint = anchor.fingerprint(source),
      selection = "line",
      context = { before = {}, after = {} },
    },
    messages = {
      { role = "user", content = "Explain this", created_at = now },
      { role = "assistant", content = "Okay.", created_at = now },
    },
  }
  if overrides.messages then
    conv.messages = overrides.messages
  end
  return conv
end

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------

H.test("config: defaults, deep merge, and normalization", function()
  local defaults = config.setup({})
  eq(defaults.provider, "openai")
  eq(defaults.providers.openai.model, "gpt-4o-mini")
  eq(defaults.providers.openai.endpoint, "https://api.openai.com/v1")
  eq(defaults.providers.ollama.endpoint, "http://localhost:11434")
  eq(defaults.providers.copilot.token_endpoint, "https://api.github.com/copilot_internal/v2/token")
  eq(defaults.keymaps.ask, "<leader>wa")
  eq(defaults.max_history, 40)
  eq(defaults.signs.enabled, true)

  local merged = config.setup({
    providers = { openai = { model = "custom-model" } },
    window = { width = 0.5 },
  })
  eq(merged.providers.openai.model, "custom-model")
  eq(merged.providers.openai.endpoint, "https://api.openai.com/v1", "deep merge keeps sibling defaults")
  eq(merged.providers.openai.timeout, 120)
  eq(merged.window.width, 0.5)
  eq(merged.window.height, 0.65)

  local km = config.setup({ keymaps = { ask = "<leader>qq" } })
  eq(km.keymaps.ask, "<leader>qq")
  eq(km.keymaps.open, "<leader>wo", "unspecified keymaps keep their defaults")
  eq(km.keymaps.list, "<leader>wl")
  local partial = config.setup({ keymaps = { open = false, list = false } })
  eq(partial.keymaps.ask, "<leader>wa")
  H.falsy(partial.keymaps.open, "individual keymaps can be disabled")
  H.falsy(partial.keymaps.list)

  eq(config.setup({ keymaps = false }).keymaps, {})
  eq(config.setup({ signs = false }).signs.enabled, false)
  eq(config.setup({ signs = { active = "!" } }).signs.active, "!")
  eq(config.setup({ signs = { active = "!" } }).signs.enabled, true)

  H.error_matches(function()
    config.setup({ provider = "nope" })
  end, "unknown provider")
  H.error_matches(function()
    config.setup({ max_history = 0 })
  end, "max_history")
  H.error_matches(function()
    config.setup({ providers = { openai = { endpoint = "ftp://x" } } })
  end, "providers.openai.endpoint")
  H.error_matches(function()
    config.setup({ signs = { active = "abc" } })
  end, "two display cells")
  H.error_matches(function()
    config.setup({ keymaps = { ask = "" } })
  end, "keymaps.ask")
  H.error_matches(function()
    config.setup({ system_prompt = 42 })
  end, "system_prompt")
  H.error_matches(function()
    config.setup("nope")
  end, "setup%(%) expects a table")
  H.error_matches(function()
    config.setup({ providers = { ollama = false } })
  end, "providers%.ollama must be a table")
  H.error_matches(function()
    config.setup({ window = { preview = -1 } })
  end, "window%.preview")
end)

-- ---------------------------------------------------------------------------
-- Store
-- ---------------------------------------------------------------------------

H.test("store: project identity is stable and collision-resistant", function()
  local root_a, files_a = H.project({ ["src/main.lua"] = { "return 1" } })
  local root_b = H.project({ ["src/main.lua"] = { "return 1" } })
  local info_a = store.project_for(files_a["src/main.lua"])
  local info_nested = store.project_for(root_a .. "/src")
  local info_b = store.project_for(root_b .. "/src/main.lua")

  eq(info_a.root, root_a)
  eq(info_a.id, info_nested.id, "nested paths resolve to the same project")
  H.match(info_a.id, "^p_%x+$")
  eq(#info_a.id, 2 + 16)
  H.neq(info_a.id, info_b.id, "different roots must produce different project ids")
  eq(info_a.name, vim.fs.basename(root_a))

  -- A directory without VCS markers falls back to its own directory.
  local plain = H.tmpdir()
  H.write_file(plain .. "/file.lua", { "return 0" })
  local info_plain = store.project_for(plain .. "/file.lua")
  eq(info_plain.root, plain)

  H.nil_value(store.normalize_path(nil))
  H.nil_value(store.normalize_path(""))
  eq(store.buffer_path(0), nil, "unnamed scratch buffer has no path")
end)

H.test("store: atomic save/load roundtrip keeps secrets out of conversation files", function()
  config.options.providers.openai.api_key = "sk-very-secret-xyz"
  local root, files = H.project({ ["a.lua"] = { "local a = 1", "return a" } })
  local conv = make_conv(files["a.lua"])
  local ok, err = store.save_conversation(conv)
  H.truthy(ok, err)

  local path = store.root() .. "/conversations/" .. conv.project .. "/" .. conv.id .. ".json"
  H.truthy(vim.uv.fs_stat(path), "conversation file exists at documented location")
  eq(conv._path, path)
  local stat = vim.uv.fs_stat(path)
  eq(stat.mode % 512, 384, "conversation files are written with 0600 permissions")

  local raw = table.concat(H.read_file(path), "\n")
  local decoded = vim.json.decode(raw)
  H.nil_value(decoded._path, "internal fields are not persisted")
  eq(decoded.id, conv.id)
  eq(decoded.messages, conv.messages)
  H.not_contains(raw, "sk-very-secret-xyz")
  H.not_contains(raw, "api_key")
  H.not_contains(raw, "Authorization")

  local loaded = store.load_conversation(conv.id)
  H.truthy(loaded)
  eq(loaded.id, conv.id)
  eq(loaded.file, store.normalize_path(files["a.lua"]))
  eq(loaded.project, store.project_for(files["a.lua"]).id)
  eq(loaded.messages, conv.messages)
  eq(loaded.anchor, conv.anchor)
  eq(loaded.title, "Explain this")
  eq(loaded.status, "active")

  -- Overwriting is atomic and leaves no temp files behind.
  loaded.messages[#loaded.messages + 1] = { role = "user", content = "Follow up", created_at = os.time() }
  H.truthy(store.save_conversation(loaded))
  local pdir = store.root() .. "/conversations/" .. loaded.project
  for _, name in ipairs(vim.fn.readdir(pdir)) do
    H.falsy(name:find("%.tmp%."), "temp file left behind: " .. name)
  end
  eq(#store.load_conversation(conv.id).messages, 3)

  -- Unwritable destinations report an error instead of throwing.
  local bad_ok, bad_err = store.write_atomic("/dev/null/nope/file.json", "{}")
  H.nil_value(bad_ok)
  H.truthy(bad_err)
  H.truthy(root)
end)

H.test("store: index rebuild, corruption tolerance, and invalid files", function()
  local root, files = H.project({ ["a.lua"] = { "a" }, ["sub/b.lua"] = { "b" } })
  local c1 = make_conv(files["a.lua"], { title = "First" })
  local c2 = make_conv(files["sub/b.lua"], { title = "Second" })
  H.truthy(store.save_conversation(c1))
  H.truthy(store.save_conversation(c2))
  eq(c1.project, c2.project)
  H.truthy(vim.uv.fs_stat(store.root() .. "/index.json"))

  -- Missing index is rebuilt from conversation files.
  os.remove(store.root() .. "/index.json")
  local index = store.load_index()
  H.truthy(index.conversations[c1.id])
  H.truthy(index.conversations[c2.id])
  H.truthy(index.projects[c1.project])
  eq(index.projects[c1.project].root, root)

  -- Malformed index is rebuilt, never fatal.
  H.write_file(store.root() .. "/index.json", { "{ this is not json" })
  index = store.load_index()
  H.truthy(index.conversations[c1.id])
  H.truthy(index.conversations[c2.id])

  -- Malformed and schema-invalid conversation files are skipped quietly.
  local pdir = store.root() .. "/conversations/" .. c1.project
  H.write_file(pdir .. "/bad_json.json", { "{" })
  H.write_file(pdir .. "/bad_schema.json", { vim.json.encode({ id = "c_1", file = "/tmp/x" }) })
  H.write_file(pdir .. "/not_a_conversation.txt", { "hello" })
  H.clear_notices()
  local listed = store.list_project(c1.project)
  eq(#listed, 2)
  H.truthy(H.has_notice("skipped unreadable conversation file"), "warns once about skipped files")

  -- Even with a corrupt index, a known id still loads from disk.
  H.write_file(store.root() .. "/index.json", { "garbage" })
  local loaded, err = store.load_conversation(c1.id)
  H.truthy(loaded, tostring(err))
  eq(loaded.title, "First")

  -- A stale index entry pointing at a missing file falls back to scanning.
  local idx = store.load_index()
  idx.conversations[c1.id].project = "p_0000000000000000"
  H.write_file(store.root() .. "/index.json", { vim.json.encode(idx) })
  local scanned = store.load_conversation(c1.id)
  H.truthy(scanned)
  eq(scanned.project, c1.project)

  -- Invalid ids are rejected and cannot escape the storage directory.
  local bad, bad_err = store.load_conversation("../evil")
  H.nil_value(bad)
  H.match(tostring(bad_err), "invalid conversation id")
  local saved, save_err = store.save_conversation({ id = "../evil", file = "/tmp/x", status = "active" })
  H.nil_value(saved)
  H.match(tostring(save_err), "invalid")
  local deleted, del_err = store.delete_conversation("../../etc/passwd")
  H.nil_value(deleted)
  H.match(tostring(del_err), "invalid conversation id")
end)

H.test("store: listing scopes and deletion clean up files and index", function()
  local root_a, files_a = H.project({ ["a.lua"] = { "a" }, ["b.lua"] = { "b" } })
  local root_b, files_b = H.project({ ["c.lua"] = { "c" } })
  local now = os.time()
  local c1 = make_conv(files_a["a.lua"], { updated_at = now - 30, title = "Oldest" })
  local c2 = make_conv(files_a["a.lua"], { updated_at = now - 10, title = "Newer" })
  local c3 = make_conv(files_a["b.lua"], { updated_at = now - 20, title = "Other file" })
  local c4 = make_conv(files_b["c.lua"], { updated_at = now, title = "Other project" })
  for _, c in ipairs({ c1, c2, c3, c4 }) do
    H.truthy(store.save_conversation(c))
  end

  local file_list = store.list_file(files_a["a.lua"])
  eq(#file_list, 2)
  eq(file_list[1].id, c2.id, "newest first")
  eq(file_list[2].id, c1.id)

  eq(#store.list_project(c1.project), 3)
  eq(#store.list_all(), 4)
  eq(#store.resolve_file(files_a["a.lua"]), 2)

  H.truthy(store.delete_conversation(c2.id))
  H.nil_value(store.load_conversation(c2.id))
  H.nil_value(store.load_index().conversations[c2.id])
  eq(#store.list_file(files_a["a.lua"]), 1)

  H.truthy(store.delete_conversation(c1.id))
  -- Deleting c3 removes the last conversation of project A, including its folder.
  H.truthy(store.delete_conversation(c3))
  H.nil_value(vim.uv.fs_stat(store.root() .. "/conversations/" .. c1.project))
  H.nil_value(store.load_index().projects[c1.project])
  eq(#store.list_all(), 1)
  eq(store.list_all()[1].id, c4.id)

  -- Deleting an unknown but well-formed id is a harmless no-op.
  H.truthy(store.delete_conversation("c_20000101000000_abcdef012345"))
  H.truthy(root_a)
  H.truthy(root_b)
end)

H.test("store: in-editor rename and external inode migration", function()
  -- 1. In-editor rename (:file / :saveas path) via store.move_file.
  local root, files = H.project({ ["old.lua"] = { "local x = 1" } })
  local old_path = files["old.lua"]
  local new_root = H.project()
  local new_path = new_root .. "/src/new.lua"
  local conv = make_conv(old_path, { title = "Rename me" })
  H.truthy(store.save_conversation(conv))
  local moved, move_err = store.move_file(old_path, new_path)
  H.truthy(moved == 1, tostring(move_err))
  local after_move = store.load_conversation(conv.id)
  H.truthy(after_move)
  eq(after_move.file, store.normalize_path(new_path))
  eq(after_move.project, store.project_for(new_path).id)
  H.nil_value(vim.uv.fs_stat(store.root() .. "/conversations/" .. conv.project .. "/" .. conv.id .. ".json"))

  -- 2. External rename of the whole project directory, detected by inode.
  local old_proj, old_files = H.project({ ["src/app.lua"] = { "return 42" } })
  local c2 = make_conv(old_files["src/app.lua"], { title = "External rename" })
  H.truthy(store.save_conversation(c2))
  local old_fid = store.file_id(old_files["src/app.lua"])
  eq(c2.file_id, old_fid)

  local parent = H.tmpdir()
  local new_proj = parent .. "/renamed-project"
  H.truthy(os.rename(old_proj, new_proj) == true or vim.uv.fs_rename(old_proj, new_proj))
  local new_file = new_proj .. "/src/app.lua"
  eq(store.file_id(new_file), old_fid, "rename keeps inode identity")
  local resolved = store.resolve_file(new_file)
  eq(#resolved, 1)
  eq(resolved[1].id, c2.id)
  eq(resolved[1].file, store.normalize_path(new_file))
  eq(resolved[1].project, store.project_for(new_file).id)
  eq(resolved[1].file_id, old_fid)
  H.nil_value(vim.uv.fs_stat(store.root() .. "/conversations/" .. c2.project))
  eq(store.load_conversation(c2.id).file, store.normalize_path(new_file))

  -- 3. A different file that replaces the old path is not confused with it.
  local r3, f3 = H.project({ ["orig.lua"] = { "orig" } })
  local c3 = make_conv(f3["orig.lua"])
  H.truthy(store.save_conversation(c3))
  local replaced = r3 .. "/replaced.lua"
  H.write_file(replaced, { "different inode" })
  local new_fid = store.file_id(replaced)
  H.neq(new_fid, store.file_id(f3["orig.lua"]))
  -- Old path still exists here, so inode migration must not trigger.
  eq(#store.resolve_file(replaced), 0)
  eq(store.load_conversation(c3.id).file, store.normalize_path(f3["orig.lua"]))
end)

H.test("store: missing files, identity refresh, and id generation", function()
  local root, files = H.project({ ["gone.lua"] = { "x" }, ["rewrite.lua"] = { "y" } })
  local gone = files["gone.lua"]
  local active = make_conv(gone, { title = "active", updated_at = 10 })
  local stale = make_conv(gone, { title = "stale", status = "stale", updated_at = 11 })
  local archived = make_conv(gone, { title = "archived", status = "archived", updated_at = 12 })
  for _, c in ipairs({ active, stale, archived }) do
    H.truthy(store.save_conversation(c))
  end
  os.remove(gone)
  local changed = store.mark_missing_file(gone)
  eq(#changed, 2)
  eq(store.load_conversation(active.id).status, "orphaned")
  eq(store.load_conversation(stale.id).status, "orphaned")
  eq(store.load_conversation(archived.id).status, "archived", "archived stays archived")

  -- update_file_identity refreshes file_id after replacement.
  local rewrite = files["rewrite.lua"]
  local c = make_conv(rewrite)
  H.truthy(store.save_conversation(c))
  local before_fid = c.file_id
  local tmp_new = rewrite .. ".new"
  H.write_file(tmp_new, { "new content" })
  H.truthy(vim.uv.fs_rename(tmp_new, rewrite))
  local after_fid = store.file_id(rewrite)
  H.neq(before_fid, after_fid)
  eq(store.update_file_identity(rewrite), 1)
  eq(store.load_conversation(c.id).file_id, after_fid)
  eq(store.update_file_identity(rewrite), 0, "second update is a no-op")

  local seen = {}
  for _ = 1, 200 do
    local id = store.new_id()
    H.match(id, "^c_%d+_[0-9a-f]+$")
    H.falsy(seen[id], "duplicate conversation id " .. id)
    seen[id] = true
  end
  H.truthy(root)
end)
