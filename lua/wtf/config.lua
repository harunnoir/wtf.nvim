--- Configuration for wtf.nvim.
local M = {}

M.defaults = {
  provider = "openai",

  -- nil means stdpath("data") .. "/wtf".
  storage_dir = nil,

  -- nil uses the built-in tutor prompt. A string replaces it. A function
  -- receives the code context and must return a string.
  system_prompt = nil,

  -- How many recent messages (user + assistant) are sent with a request.
  -- Full history is always kept on disk.
  max_history = 40,

  window = {
    width = 0.65,
    height = 0.65,
    border = "rounded",
    -- Maximum selected-code lines previewed above the question input.
    -- Set to 0 to disable the preview.
    preview = 3,
  },

  signs = {
    enabled = true,
    active = "?",
  },

  keymaps = {
    ask = "<leader>wa",
    open = "<leader>wo",
    list = "<leader>wl",
  },

  providers = {
    openai = {
      endpoint = "https://api.openai.com/v1",
      model = "gpt-4o-mini",
      -- String or function returning a string. Falls back to OPENAI_API_KEY.
      api_key = nil,
      headers = {},
      timeout = 120,
    },
    ollama = {
      endpoint = "http://localhost:11434",
      model = "llama3.2",
      timeout = 120,
    },
    copilot = {
      -- nil uses the endpoint returned by GitHub's token exchange, falling
      -- back to https://api.githubcopilot.com/chat/completions.
      endpoint = nil,
      token_endpoint = "https://api.github.com/copilot_internal/v2/token",
      model = "gpt-4o",
      -- String or function returning an existing Copilot OAuth token.
      -- Otherwise existing copilot.vim / copilot.lua credentials and the
      -- GH_COPILOT_TOKEN / GITHUB_COPILOT_TOKEN env vars are used.
      oauth_token = nil,
      timeout = 120,
    },
  },
}

M.options = vim.deepcopy(M.defaults)

local valid_providers = { openai = true, ollama = true, copilot = true }

local function fail(message)
  error("wtf.nvim: " .. message, 0)
end

local function check_url(value, name)
  if type(value) ~= "string" or not value:match("^https?://[^%s]+$") then
    fail(name .. " must be an http:// or https:// URL")
  end
end

local function check_positive(value, name)
  if type(value) ~= "number" or value <= 0 then
    fail(name .. " must be a positive number")
  end
end

local function check_timeout(value, name)
  check_positive(value, name)
  if value > 3600 then
    fail(name .. " must be at most 3600 seconds")
  end
end

local function validate(opts)
  if not valid_providers[opts.provider] then
    fail(
      string.format(
        "unknown provider %q (expected one of: openai, ollama, copilot)",
        tostring(opts.provider)
      )
    )
  end

  if opts.storage_dir ~= nil and (type(opts.storage_dir) ~= "string" or opts.storage_dir == "") then
    fail("storage_dir must be a non-empty path or nil")
  end

  local prompt = opts.system_prompt
  if prompt ~= nil and type(prompt) ~= "string" and type(prompt) ~= "function" then
    fail("system_prompt must be a string, function, or nil")
  end

  if type(opts.max_history) ~= "number" or opts.max_history < 1 or opts.max_history % 1 ~= 0 then
    fail("max_history must be a positive integer")
  end

  if type(opts.window) ~= "table" then
    fail("window must be a table")
  end
  check_positive(opts.window.width, "window.width")
  check_positive(opts.window.height, "window.height")
  if type(opts.window.preview) ~= "number" or opts.window.preview < 0 then
    fail("window.preview must be a non-negative number")
  end
  if opts.window.border ~= nil and type(opts.window.border) ~= "string" and type(opts.window.border) ~= "table" then
    fail("window.border must be a string, list, or nil")
  end

  if type(opts.signs) ~= "table" then
    fail("signs must be a table or false")
  end
  if type(opts.signs.enabled) ~= "boolean" then
    fail("signs.enabled must be a boolean")
  end
  if type(opts.signs.active) ~= "string" or opts.signs.active == "" then
    fail("signs.active must be a non-empty string")
  end
  if vim.fn.strdisplaywidth(opts.signs.active) > 2 then
    fail("signs.active must fit in two display cells")
  end

  if opts.keymaps ~= false then
    if type(opts.keymaps) ~= "table" then
      fail("keymaps must be a table or false")
    end
    for name, lhs in pairs(opts.keymaps) do
      if lhs ~= false and lhs ~= nil and (type(lhs) ~= "string" or lhs == "") then
        fail(string.format("keymaps.%s must be a non-empty string or false", name))
      end
    end
  end

  local providers = opts.providers
  if type(providers) ~= "table" then
    fail("providers must be a table")
  end
  for _, name in ipairs({ "openai", "ollama", "copilot" }) do
    if type(providers[name]) ~= "table" then
      fail("providers." .. name .. " must be a table")
    end
  end

  local openai = providers.openai
  check_url(openai.endpoint, "providers.openai.endpoint")
  if type(openai.model) ~= "string" or openai.model == "" then
    fail("providers.openai.model must be a non-empty string")
  end
  if openai.api_key ~= nil and type(openai.api_key) ~= "string" and type(openai.api_key) ~= "function" then
    fail("providers.openai.api_key must be a string, function, or nil")
  end
  if openai.headers ~= nil and type(openai.headers) ~= "table" then
    fail("providers.openai.headers must be a table")
  end
  check_timeout(openai.timeout, "providers.openai.timeout")

  local ollama = providers.ollama
  check_url(ollama.endpoint, "providers.ollama.endpoint")
  if type(ollama.model) ~= "string" or ollama.model == "" then
    fail("providers.ollama.model must be a non-empty string")
  end
  check_timeout(ollama.timeout, "providers.ollama.timeout")

  local copilot = providers.copilot
  if copilot.endpoint ~= nil then
    check_url(copilot.endpoint, "providers.copilot.endpoint")
  end
  check_url(copilot.token_endpoint, "providers.copilot.token_endpoint")
  if type(copilot.model) ~= "string" or copilot.model == "" then
    fail("providers.copilot.model must be a non-empty string")
  end
  if copilot.oauth_token ~= nil and type(copilot.oauth_token) ~= "string" and type(copilot.oauth_token) ~= "function" then
    fail("providers.copilot.oauth_token must be a string, function, or nil")
  end
  check_timeout(copilot.timeout, "providers.copilot.timeout")
end

--- Apply user configuration on top of defaults.
---@param user table|nil
---@return table
function M.setup(user)
  if user ~= nil and type(user) ~= "table" then
    fail("setup() expects a table or nil")
  end
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user or {})
  -- A boolean false replaces the default table; normalise both shortcuts.
  if merged.keymaps == false then
    merged.keymaps = {}
  elseif type(merged.keymaps) == "table" then
    merged.keymaps = vim.tbl_extend("force", { ask = false, open = false, list = false }, merged.keymaps)
  end
  if merged.signs == false then
    merged.signs = { enabled = false, active = vim.deepcopy(M.defaults.signs.active) }
  end
  validate(merged)
  M.options = merged
  return merged
end

--- Current configuration.
---@return table
function M.get()
  return M.options
end

return M
