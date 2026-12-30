--- Headless test runner for wtf.nvim.
--- Usage (from the repository root):
---   nvim --headless --clean -u NONE -l tests/run.lua [name filter]
local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

vim.cmd("filetype plugin indent on")
vim.o.hidden = true
vim.o.swapfile = false
vim.o.more = false

local H = require("tests.helpers")

local spec_files = {
  "tests.spec_config_store",
  "tests.spec_anchor",
  "tests.spec_provider",
  "tests.spec_integration",
}

for _, name in ipairs(spec_files) do
  local ok, err = pcall(require, name)
  if not ok then
    io.stderr:write("Failed to load " .. name .. ":\n" .. tostring(err) .. "\n")
    vim.cmd("cquit 1")
    os.exit(1)
  end
end

local filter = _G.arg and _G.arg[1] or nil

local passed, failed = 0, 0
local failures = {}
local started = vim.uv.hrtime()

for _, case in ipairs(H.tests) do
  if not filter or case.name:find(filter, 1, true) then
    local before_ok, before_err = pcall(H.before_each)
    if not before_ok then
      failed = failed + 1
      failures[#failures + 1] = { name = case.name, err = "before_each failed: " .. tostring(before_err) }
      io.write("E")
    else
      local ok, err = xpcall(case.fn, debug.traceback)
      local after_ok, after_err = pcall(H.after_each)
      if ok and not after_ok then
        ok = false
        err = "after_each failed: " .. tostring(after_err)
      end
      if ok then
        passed = passed + 1
        io.write(".")
      else
        failed = failed + 1
        failures[#failures + 1] = { name = case.name, err = tostring(err) }
        io.write("F")
      end
    end
    io.flush()
  end
end

io.write("\n\n")
for _, failure in ipairs(failures) do
  io.write("FAIL: " .. failure.name .. "\n" .. failure.err .. "\n\n")
end

local elapsed = (vim.uv.hrtime() - started) / 1e9
io.write(string.format("%d passed, %d failed (%.2fs)\n", passed, failed, elapsed))
io.flush()

if failed > 0 then
  vim.cmd("cquit 1")
  os.exit(1)
end
os.exit(0)
