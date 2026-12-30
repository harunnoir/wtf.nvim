--- Minimal asynchronous provider transport for OpenAI-compatible APIs,
--- Ollama, and GitHub Copilot (using an existing Copilot login).
local M = {}

local uv = vim.uv or vim.loop
local config = require("wtf.config")

local STATUS_MARKER = "__WTF_STATUS__"
local noop_handle = { cancel = function() end }

local copilot_cache = {
  token = nil,
  expires_at = 0,
  endpoint = nil,
}
local copilot_exchange = nil

local function curl_quote(value)
  value = tostring(value)
  value = value:gsub("\\", "\\\\")
  value = value:gsub('"', '\\"')
  value = value:gsub("\r", "\\r")
  value = value:gsub("\n", "\\n")
  return '"' .. value .. '"'
end

local function map_to_headers(map)
  local names = vim.tbl_keys(map or {})
  table.sort(names)
  local headers = {}
  for _, name in ipairs(names) do
    headers[#headers + 1] = { name, tostring(map[name]) }
  end
  return headers
end

local function build_curl_config(spec)
  local timeout = spec.timeout or 120
  local lines = {
    "silent",
    "show-error",
    "max-time = " .. tostring(timeout),
    "connect-timeout = " .. tostring(math.min(10, timeout)),
    "url = " .. curl_quote(spec.url),
    'write-out = "' .. STATUS_MARKER .. '%{http_code}"',
  }
  for _, header in ipairs(spec.headers or {}) do
    lines[#lines + 1] = "header = " .. curl_quote(header[1] .. ": " .. tostring(header[2]))
  end
  if spec.body then
    lines[#lines + 1] = "data-binary = " .. curl_quote(spec.body)
  end
  return table.concat(lines, "\n") .. "\n"
end

local function friendly_curl_error(out, timeout)
  local code = out.code or -1
  local stderr = (out.stderr or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if code == 28 then
    return string.format("Request timed out after %ss.", tostring(timeout))
  elseif code == 6 then
    return "Could not resolve the provider host. Check the endpoint and network connection."
  elseif code == 7 then
    return "Could not connect to the provider. Is the endpoint reachable?"
  elseif code == 35 or code == 60 then
    return "TLS/certificate error while contacting the provider."
  elseif stderr ~= "" then
    stderr = stderr:gsub("^curl: ", "")
    return "Request failed: " .. stderr
  end
  return string.format("Request failed (curl exit code %s).", tostring(code))
end

--- Run curl asynchronously. Secrets and bodies are passed through curl's
--- stdin config, never through process arguments.
local function run_curl(spec, callback)
  if vim.fn.executable("curl") ~= 1 then
    vim.schedule(function()
      callback("curl is required for AI requests but was not found in PATH.")
    end)
    return noop_handle
  end

  local state = { done = false, cancelled = false, proc = nil }
  -- vim.system's on_exit runs in a fast event context; hop onto the main loop
  -- so callbacks can safely use editor APIs and storage.
  local function dispatch(err, body, status)
    vim.schedule(function()
      if state.cancelled then
        return
      end
      callback(err, body, status)
    end)
  end
  local ok, proc = pcall(vim.system, { "curl", "-q", "--config", "-" }, {
    stdin = build_curl_config(spec),
    text = true,
  }, function(out)
    if state.done then
      return
    end
    state.done = true
    if state.cancelled then
      return
    end
    if out.code ~= 0 then
      dispatch(friendly_curl_error(out, spec.timeout or 120), nil, nil)
      return
    end
    local stdout = out.stdout or ""
    local marker_start, _, digits = stdout:find(STATUS_MARKER .. "(%d%d%d)$")
    if not marker_start then
      dispatch("Invalid HTTP response from provider.", nil, nil)
      return
    end
    local body = stdout:sub(1, marker_start - 1)
    dispatch(nil, body, tonumber(digits))
  end)
  if not ok or not proc then
    vim.schedule(function()
      if not state.cancelled then
        callback("Could not start curl: " .. tostring(proc), nil, nil)
      end
    end)
    return noop_handle
  end
  state.proc = proc
  return {
    cancel = function()
      if state.cancelled then
        return
      end
      state.cancelled = true
      if not state.done and state.proc then
        pcall(state.proc.kill, state.proc, "sigterm")
      end
    end,
  }
end

local function clean_error_text(text)
  if type(text) ~= "string" then
    return nil
  end
  text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #text > 320 then
    text = text:sub(1, 319) .. "…"
  end
  if text == "" then
    return nil
  end
  return text
end

local function error_from_decoded(data)
  if type(data) ~= "table" then
    return nil
  end
  if type(data.error) == "table" then
    return clean_error_text(data.error.message or data.error.detail or data.error.code)
  elseif type(data.error) == "string" then
    return clean_error_text(data.error)
  elseif type(data.message) == "string" then
    return clean_error_text(data.message)
  elseif type(data.detail) == "string" then
    return clean_error_text(data.detail)
  end
  return nil
end

local function extract_error(body, label)
  if type(body) ~= "string" or body == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, body)
  if ok then
    local message = error_from_decoded(decoded)
    if message then
      return message
    end
  elseif #body < 500 and not body:match("[<>]") then
    local text = clean_error_text(body)
    if text then
      return text
    end
  end
  return nil
end

local function request_json(spec, label, callback)
  spec.timeout = spec.timeout
  return run_curl(spec, function(err, body, status)
    if err then
      callback(err, nil, nil)
      return
    end
    if not status or status < 200 or status >= 300 then
      local detail = extract_error(body, label)
      local message = string.format("%s API error (HTTP %s)", label, tostring(status or "?"))
      if detail then
        message = message .. ": " .. detail
      else
        message = message .. "."
      end
      callback(message, nil, status)
      return
    end
    local ok, data = pcall(vim.json.decode, body or "")
    if not ok or type(data) ~= "table" then
      callback("Invalid JSON response from " .. label .. ".", nil, status)
      return
    end
    callback(nil, data, status)
  end)
end

local function finish_content(content, callback)
  if type(content) ~= "string" then
    callback("The provider returned no message content.", nil)
    return
  end
  if vim.trim(content) == "" then
    callback("The model returned an empty response.", nil)
    return
  end
  callback(nil, content)
end

local function extract_openai_content(data)
  local choices = data and data.choices
  if type(choices) ~= "table" or type(choices[1]) ~= "table" then
    return nil
  end
  local message = choices[1].message
  if type(message) ~= "table" then
    return nil
  end
  local content = message.content
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    local parts = {}
    for _, part in ipairs(content) do
      if type(part) == "string" then
        parts[#parts + 1] = part
      elseif type(part) == "table" and type(part.text) == "string" then
        parts[#parts + 1] = part.text
      end
    end
    return table.concat(parts, "\n")
  end
  return nil
end

local function trim_url(url)
  return (url:gsub("/+$", ""))
end

local function openai_url(endpoint)
  local base = trim_url(endpoint)
  if base:match("/chat/completions$") then
    return base
  end
  return base .. "/chat/completions"
end

local function ollama_url(endpoint)
  local base = trim_url(endpoint)
  if base:match("/api/chat$") then
    return base
  end
  return base .. "/api/chat"
end

local function resolve_secret(value, env_name, label)
  local secret = value
  if type(secret) == "function" then
    local ok, result = pcall(secret)
    if not ok then
      return nil, "Could not resolve " .. label .. ": " .. tostring(result)
    end
    secret = result
  end
  if secret == nil and env_name then
    secret = vim.env[env_name]
  end
  if type(secret) ~= "string" or secret == "" then
    return nil, label .. " is missing."
  end
  return secret
end

local function openai_chat(messages, callback)
  local cfg = config.options.providers.openai
  local api_key, key_err = resolve_secret(
    cfg.api_key,
    "OPENAI_API_KEY",
    "OpenAI API key (set OPENAI_API_KEY or providers.openai.api_key)"
  )
  if not api_key then
    return nil, key_err
  end
  local headers = {
    ["Content-Type"] = "application/json",
    ["Authorization"] = "Bearer " .. api_key,
  }
  for name, value in pairs(cfg.headers or {}) do
    if type(name) == "string" and type(value) == "string" and name ~= "Content-Type" and name ~= "Authorization" then
      headers[name] = value
    end
  end
  local body = vim.json.encode({
    model = cfg.model,
    messages = messages,
    stream = false,
  })
  return request_json({
    url = openai_url(cfg.endpoint),
    headers = map_to_headers(headers),
    body = body,
    timeout = cfg.timeout,
  }, "OpenAI", function(err, data)
    if err then
      callback(err, nil)
      return
    end
    finish_content(extract_openai_content(data), callback)
  end)
end

local function ollama_chat(messages, callback)
  local cfg = config.options.providers.ollama
  local body = vim.json.encode({
    model = cfg.model,
    messages = messages,
    stream = false,
  })
  return request_json({
    url = ollama_url(cfg.endpoint),
    headers = { { "Content-Type", "application/json" } },
    body = body,
    timeout = cfg.timeout,
  }, "Ollama", function(err, data)
    if err then
      callback(err, nil)
      return
    end
    local content = data.message and data.message.content
    finish_content(content, callback)
  end)
end

local function read_file(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil
  end
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return data
end

local function token_from_credential_file(path)
  local data = read_file(path)
  if type(data) ~= "string" or data == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, data)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  local keys = {}
  for key, value in pairs(decoded) do
    if type(key) == "string" and type(value) == "table" then
      if key == "github.com" or key:match("^github%.com:") then
        local token = value.oauth_token
        if type(token) == "string" and token ~= "" then
          keys[#keys + 1] = key
        end
      end
    end
  end
  table.sort(keys)
  if #keys > 0 then
    return decoded[keys[1]].oauth_token
  end
  return nil
end

local function copilot_config_dirs()
  local dirs = {}
  local seen = {}
  local function add(dir)
    if type(dir) ~= "string" or dir == "" then
      return
    end
    local normalized = vim.fs.normalize(dir)
    if not seen[normalized] then
      seen[normalized] = true
      dirs[#dirs + 1] = normalized
    end
  end
  if vim.env.XDG_CONFIG_HOME and vim.env.XDG_CONFIG_HOME ~= "" then
    add(vim.fs.joinpath(vim.env.XDG_CONFIG_HOME, "github-copilot"))
  end
  add(vim.fs.joinpath(vim.fn.expand("~/.config"), "github-copilot"))
  if vim.env.LOCALAPPDATA and vim.env.LOCALAPPDATA ~= "" then
    add(vim.fs.joinpath(vim.env.LOCALAPPDATA, "github-copilot"))
  end
  -- Some older copilot.lua installs kept credentials under stdpath("data").
  add(vim.fs.joinpath(vim.fn.stdpath("data"), "github-copilot"))
  return dirs
end

local function read_existing_copilot_oauth()
  local names = { "apps.json", "hosts.json" }
  for _, dir in ipairs(copilot_config_dirs()) do
    for _, name in ipairs(names) do
      local token = token_from_credential_file(vim.fs.joinpath(dir, name))
      if token then
        return token
      end
    end
  end
  return nil
end

local function resolve_copilot_oauth(cfg)
  if cfg.oauth_token ~= nil then
    local token, err = resolve_secret(cfg.oauth_token, nil, "providers.copilot.oauth_token")
    if not token then
      return nil, err
    end
    return token
  end

  for _, env_name in ipairs({ "GH_COPILOT_TOKEN", "GITHUB_COPILOT_TOKEN" }) do
    local token = vim.env[env_name]
    if type(token) == "string" and token ~= "" then
      return token
    end
  end
  if vim.env.CODESPACES and vim.env.CODESPACES ~= "" then
    local token = vim.env.GITHUB_TOKEN
    if type(token) == "string" and token ~= "" then
      return token
    end
  end

  local token = read_existing_copilot_oauth()
  if token then
    return token
  end
  return nil,
    "No GitHub Copilot login found. Sign in with :Copilot auth (copilot.lua) or :Copilot setup (copilot.vim), or set GH_COPILOT_TOKEN / providers.copilot.oauth_token."
end

local function exchange_copilot_token(cfg, callback)
  local now = os.time()
  if copilot_cache.token and copilot_cache.expires_at - 60 > now then
    callback(nil, copilot_cache)
    return
  end
  if copilot_exchange then
    copilot_exchange.waiters[#copilot_exchange.waiters + 1] = callback
    return
  end
  local oauth, oauth_err = resolve_copilot_oauth(cfg)
  if not oauth then
    callback(oauth_err)
    return
  end
  local exchange = { waiters = { callback } }
  copilot_exchange = exchange
  request_json({
    url = cfg.token_endpoint,
    headers = {
      { "Accept", "application/json" },
      { "Authorization", "Bearer " .. oauth },
      { "User-Agent", "Wtf.nvim" },
    },
    timeout = math.min(cfg.timeout, 30),
  }, "Copilot token endpoint", function(err, data)
    copilot_exchange = nil
    local waiters = exchange.waiters
    if err then
      if err:match("HTTP 40[13]") then
        err = err .. " Copilot login may have expired; sign in again."
      end
      for _, waiter in ipairs(waiters) do
        waiter(err)
      end
      return
    end
    local token = data.token
    if type(token) ~= "string" or token == "" then
      for _, waiter in ipairs(waiters) do
        waiter("Copilot token endpoint returned no session token.")
      end
      return
    end
    local expires_at = tonumber(data.expires_at) or (os.time() + 25 * 60)
    if expires_at > 1e12 then
      expires_at = math.floor(expires_at / 1000)
    end
    local endpoint = "https://api.githubcopilot.com"
    if type(data.endpoints) == "table" and type(data.endpoints.api) == "string" and data.endpoints.api ~= "" then
      endpoint = data.endpoints.api
    end
    copilot_cache.token = token
    copilot_cache.expires_at = expires_at
    copilot_cache.endpoint = trim_url(endpoint)
    for _, waiter in ipairs(waiters) do
      waiter(nil, copilot_cache)
    end
  end)
end

local function copilot_chat(messages, callback)
  local cfg = config.options.providers.copilot
  local state = { cancelled = false, request = nil }

  local function finish(err, content)
    if state.cancelled then
      return
    end
    if err then
      callback(err, nil)
    else
      finish_content(content, callback)
    end
  end

  local handle = {
    cancel = function()
      if state.cancelled then
        return
      end
      state.cancelled = true
      if state.request then
        state.request.cancel()
      end
    end,
  }

  exchange_copilot_token(cfg, function(err, session)
    if state.cancelled then
      return
    end
    if err then
      vim.schedule(function()
        finish(err)
      end)
      return
    end
    local url
    if cfg.endpoint then
      url = openai_url(cfg.endpoint)
    else
      url = trim_url(session.endpoint or "https://api.githubcopilot.com") .. "/chat/completions"
    end
    local version = vim.version()
    local headers = {
      { "Authorization", "Bearer " .. session.token },
      { "Content-Type", "application/json" },
      { "Copilot-Integration-Id", "vscode-chat" },
      { "Editor-Version", string.format("Neovim/%d.%d.%d", version.major, version.minor, version.patch) },
    }
    local params = {
      messages = messages,
      stream = false,
    }
    if cfg.model ~= "auto" then
      params.model = cfg.model
    end
    state.request = request_json({
      url = url,
      headers = headers,
      body = vim.json.encode(params),
      timeout = cfg.timeout,
    }, "Copilot", function(req_err, data, status)
      if state.cancelled then
        return
      end
      if req_err then
        if status == 401 then
          copilot_cache.token = nil
          copilot_cache.expires_at = 0
        end
        finish(req_err)
        return
      end
      finish(nil, extract_openai_content(data))
    end)
  end)

  return handle
end

--- Send chat messages asynchronously.
---
--- @param messages { role: string, content: string }[]
--- @param callback fun(err: string|nil, content: string|nil)
--- @return { cancel: fun() }|nil handle, string|nil immediate_error
function M.chat(messages, callback)
  if type(messages) ~= "table" or #messages == 0 then
    return nil, "No messages to send."
  end
  for _, message in ipairs(messages) do
    if type(message) ~= "table" or type(message.role) ~= "string" or type(message.content) ~= "string" then
      return nil, "Invalid message format."
    end
  end
  local provider = config.options.provider
  if provider == "openai" then
    return openai_chat(messages, callback)
  elseif provider == "ollama" then
    return ollama_chat(messages, callback)
  elseif provider == "copilot" then
    return copilot_chat(messages, callback)
  end
  return nil, "Unknown provider: " .. tostring(provider)
end

-- Exposed for unit tests.
M._build_curl_config = build_curl_config
M._extract_openai_content = extract_openai_content
M._extract_error = extract_error
M._token_from_credential_file = token_from_credential_file
M._resolve_copilot_oauth = resolve_copilot_oauth
M._reset_copilot_cache = function()
  copilot_cache.token = nil
  copilot_cache.expires_at = 0
  copilot_cache.endpoint = nil
  copilot_exchange = nil
end

return M
