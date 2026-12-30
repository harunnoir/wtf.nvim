local H = require("tests.helpers")
local eq = H.eq

local provider = require("wtf.provider")

local MESSAGES = {
  { role = "system", content = "You are a tutor." },
  { role = "user", content = "What does this do?" },
}

--- Run provider.chat and wait for its callback.
---@return string|nil content, string|nil err, table|nil handle
local function chat(messages, timeout)
  local state = { done = false }
  local handle, immediate = provider.chat(messages, function(err, content)
    state.done = true
    state.err = err
    state.content = content
  end)
  if not handle then
    return nil, immediate, nil
  end
  H.wait_until(function()
    return state.done
  end, timeout or 5000, "provider callback")
  return state.content, state.err, handle
end

local function setup_openai(overrides)
  -- vim.NIL values are kept as sentinels and unset by H.setup's merge.
  local openai = vim.tbl_deep_extend("force", {
    endpoint = H.server_url() .. "/ok/v1",
    api_key = "sk-test-secret",
    model = "mock-model",
    timeout = 10,
  }, overrides or {})
  H.setup({ provider = "openai", providers = { openai = openai } })
end

local function setup_ollama(overrides)
  local ollama = H.merge({
    endpoint = H.server_url() .. "/ollama-ok",
    model = "llama-test",
    timeout = 10,
  }, overrides)
  H.setup({ provider = "ollama", providers = { ollama = ollama } })
end

local function setup_copilot(overrides)
  local copilot = vim.tbl_deep_extend("force", {
    token_endpoint = H.server_url() .. "/token",
    oauth_token = "oauth-mock-token",
    model = "gpt-4o",
    timeout = 10,
  }, overrides or {})
  H.setup({ provider = "copilot", providers = { copilot = copilot } })
  provider._reset_copilot_cache()
end

-- ---------------------------------------------------------------------------
-- Transport
-- ---------------------------------------------------------------------------

H.test("provider: curl config quoting and timeout settings", function()
  local cfg = provider._build_curl_config({
    url = "http://127.0.0.1:9/v1",
    headers = {
      { "Authorization", 'Bearer "secret"\nX-Bad: injected' },
      { "Content-Type", "application/json" },
    },
    body = '{"q":"a\\nb"}',
    timeout = 12,
  })
  H.contains(cfg, "silent\nshow-error\nmax-time = 12\nconnect-timeout = 10\n")
  H.contains(cfg, 'url = "http://127.0.0.1:9/v1"')
  H.contains(cfg, 'write-out = "__WTF_STATUS__%{http_code}"')
  H.contains(cfg, 'header = "Authorization: Bearer \\"secret\\"\\nX-Bad: injected"')
  H.contains(cfg, 'header = "Content-Type: application/json"')
  H.contains(cfg, 'data-binary = "{\\"q\\":\\"a\\\\nb\\"}"')
  eq(select(2, cfg:gsub("\n", "\n")), 9, "header newlines are escaped, not injected as config lines")

  local no_body = provider._build_curl_config({ url = "http://x/", timeout = 30 })
  H.not_contains(no_body, "data-binary")
  H.contains(no_body, "connect-timeout = 10")
  local tiny = provider._build_curl_config({ url = "http://x/", timeout = 3 })
  H.contains(tiny, "connect-timeout = 3", "connect timeout never exceeds the request timeout")
end)

-- ---------------------------------------------------------------------------
-- OpenAI-compatible
-- ---------------------------------------------------------------------------

H.test("provider: OpenAI request shape, headers, and success response", function()
  setup_openai({ headers = { ["X-Extra"] = "yes", ["Content-Type"] = "ignored/type" } })
  local messages = {
    { role = "system", content = "sys" },
    { role = "user", content = 'hello\n"world" \\ backslash' },
  }
  local content, err, handle = chat(messages)
  H.truthy(handle)
  H.nil_value(err)
  H.contains(content, "Mock explanation [msgs=2] for: hello")

  local reqs = H.requests()
  eq(#reqs, 1)
  local req = reqs[1]
  eq(req.method, "POST")
  eq(req.path, "/ok/v1/chat/completions")
  eq(req.headers["authorization"], "Bearer sk-test-secret")
  eq(req.headers["content-type"], "application/json", "custom headers cannot replace Content-Type")
  eq(req.headers["x-extra"], "yes")
  local body = vim.json.decode(req.body)
  eq(body.model, "mock-model")
  eq(body.stream, false)
  eq(body.messages, messages, "quotes, newlines and backslashes survive the curl config roundtrip")

  -- Endpoint may already include the full path, and trailing slashes are fine.
  setup_openai({ endpoint = H.server_url() .. "/ok/v1/chat/completions" })
  H.clear_requests()
  local content2, err2 = chat(MESSAGES)
  H.nil_value(err2)
  H.truthy(content2)
  eq(H.requests()[1].path, "/ok/v1/chat/completions", "path is not doubled")

  setup_openai({ endpoint = H.server_url() .. "/ok/v1/" })
  H.clear_requests()
  H.truthy(chat(MESSAGES))
  eq(H.requests()[1].path, "/ok/v1/chat/completions")
end)

H.test("provider: OpenAI key resolution (config, function, environment, missing)", function()
  vim.env.OPENAI_API_KEY = nil
  setup_openai({ api_key = vim.NIL })
  local content, err, handle = chat(MESSAGES)
  H.nil_value(handle, "missing key fails before starting a request")
  H.nil_value(content)
  H.contains(err, "is missing")
  H.contains(err, "OPENAI_API_KEY")
  eq(#H.requests(), 0)

  vim.env.OPENAI_API_KEY = "env-key-123"
  H.clear_requests()
  local c2, e2 = chat(MESSAGES)
  H.nil_value(e2)
  H.truthy(c2)
  eq(H.requests()[1].headers["authorization"], "Bearer env-key-123")

  setup_openai({ api_key = function() return "fn-key-456" end })
  H.clear_requests()
  H.truthy(chat(MESSAGES))
  eq(H.requests()[1].headers["authorization"], "Bearer fn-key-456", "config key function wins over env")

  setup_openai({ api_key = function() error("vault locked") end })
  local c3, e3, h3 = chat(MESSAGES)
  H.nil_value(h3)
  H.nil_value(c3)
  H.contains(e3, "Could not resolve OpenAI API key")
  H.contains(e3, "vault locked")
end)

-- ---------------------------------------------------------------------------
-- Ollama
-- ---------------------------------------------------------------------------

H.test("provider: Ollama native chat API", function()
  setup_ollama()
  local messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "hello ollama" },
  }
  local content, err, handle = chat(messages)
  H.truthy(handle)
  H.nil_value(err)
  H.contains(content, "Ollama mock answer to: hello ollama")
  local reqs = H.requests()
  eq(#reqs, 1)
  eq(reqs[1].path, "/ollama-ok/api/chat")
  H.nil_value(reqs[1].headers["authorization"], "Ollama does not receive an API key")
  local body = vim.json.decode(reqs[1].body)
  eq(body.model, "llama-test")
  eq(body.stream, false)
  eq(body.messages, messages)

  -- Trailing slash and pre-composed URL.
  setup_ollama({ endpoint = H.server_url() .. "/ollama-ok/" })
  H.clear_requests()
  H.truthy(chat(messages))
  eq(H.requests()[1].path, "/ollama-ok/api/chat")
  setup_ollama({ endpoint = H.server_url() .. "/ollama-ok/api/chat" })
  H.clear_requests()
  H.truthy(chat(messages))
  eq(H.requests()[1].path, "/ollama-ok/api/chat")
end)

-- ---------------------------------------------------------------------------
-- Copilot
-- ---------------------------------------------------------------------------

H.test("provider: Copilot token exchange, headers, caching, and auto model", function()
  setup_copilot()
  local messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "explain copilot" },
  }
  local content, err, handle = chat(messages)
  H.truthy(handle)
  H.nil_value(err)
  H.contains(content, "Copilot mock answer")
  H.contains(content, "return 42")

  local reqs = H.requests()
  eq(#reqs, 2, "one token exchange followed by one chat request")
  local token_req, chat_req = reqs[1], reqs[2]
  eq(token_req.path, "/token")
  eq(token_req.headers["authorization"], "Bearer oauth-mock-token")
  eq(token_req.headers["accept"], "application/json")
  eq(token_req.headers["user-agent"], "Wtf.nvim")
  eq(chat_req.path, "/copilot-api/chat/completions")
  eq(chat_req.headers["authorization"], "Bearer mock-session-token")
  eq(chat_req.headers["copilot-integration-id"], "vscode-chat")
  H.match(chat_req.headers["editor-version"], "^Neovim/%d+%.%d+%.%d+$")
  eq(chat_req.headers["content-type"], "application/json")
  local body = vim.json.decode(chat_req.body)
  eq(body.model, "gpt-4o")
  eq(body.stream, false)
  eq(body.messages, messages)

  -- Session token is cached across requests.
  H.clear_requests()
  H.truthy(chat(messages))
  local second = H.requests()
  eq(#second, 1, "no second token exchange while the session token is valid")
  eq(second[1].path, "/copilot-api/chat/completions")

  -- "auto" omits the model field.
  setup_copilot({ model = "auto" })
  H.clear_requests()
  H.truthy(chat(messages))
  local auto_reqs = H.requests()
  eq(#auto_reqs, 2)
  local auto_body = vim.json.decode(auto_reqs[2].body)
  H.nil_value(auto_body.model, "auto model must omit model in the payload")
  H.truthy(auto_body.messages)

  -- Explicit endpoint overrides the endpoint returned by token exchange.
  setup_copilot({ endpoint = H.server_url() .. "/copilot-override" })
  H.clear_requests()
  H.truthy(chat(messages))
  local override_reqs = H.requests()
  eq(#override_reqs, 2)
  eq(override_reqs[2].path, "/copilot-override/chat/completions")
end)

H.test("provider: Copilot credentials from login files and environment", function()
  local tmp = H.tmpdir()
  local apps = tmp .. "/apps.json"
  local hosts = tmp .. "/hosts.json"
  H.write_file(apps, { vim.json.encode({ ["github.com"] = { oauth_token = "apps-file-token" } }) })
  H.write_file(hosts, { vim.json.encode({ ["github.com:Iv1.abc"] = { oauth_token = "hosts-file-token" } }) })
  eq(provider._token_from_credential_file(apps), "apps-file-token")
  eq(provider._token_from_credential_file(hosts), "hosts-file-token")
  H.nil_value(provider._token_from_credential_file(tmp .. "/missing.json"))
  H.write_file(tmp .. "/broken.json", { "{not json" })
  H.nil_value(provider._token_from_credential_file(tmp .. "/broken.json"))
  H.write_file(tmp .. "/unrelated.json", { vim.json.encode({ ["gitlab.com"] = { oauth_token = "nope" } }) })
  H.nil_value(provider._token_from_credential_file(tmp .. "/unrelated.json"))

  -- Isolate credential discovery from the real machine.
  local base = H.tmpdir()
  local old_stdpath = vim.fn.stdpath
  vim.env.HOME = base .. "/home"
  vim.env.XDG_CONFIG_HOME = base .. "/xdg"
  vim.env.LOCALAPPDATA = base .. "/localappdata"
  vim.env.GH_COPILOT_TOKEN = nil
  vim.env.GITHUB_COPILOT_TOKEN = nil
  vim.env.GITHUB_TOKEN = nil
  vim.env.CODESPACES = nil
  vim.fn.stdpath = function(what)
    return base .. "/stdpath-" .. what
  end
  local cfg = { oauth_token = nil }

  local function resolve()
    return provider._resolve_copilot_oauth(cfg)
  end

  -- Nothing configured: clear, actionable error.
  local token, err = resolve()
  H.nil_value(token)
  H.contains(err, "No GitHub Copilot login found")

  -- XDG github-copilot/apps.json
  H.write_file(base .. "/xdg/github-copilot/apps.json", H.read_file(apps))
  eq(resolve(), "apps-file-token")
  os.remove(base .. "/xdg/github-copilot/apps.json")

  -- ~/.config/github-copilot/hosts.json
  H.write_file(base .. "/home/.config/github-copilot/hosts.json", H.read_file(hosts))
  eq(resolve(), "hosts-file-token")
  os.remove(base .. "/home/.config/github-copilot/hosts.json")

  -- LOCALAPPDATA github-copilot/apps.json
  H.write_file(base .. "/localappdata/github-copilot/apps.json", H.read_file(apps))
  eq(resolve(), "apps-file-token")
  os.remove(base .. "/localappdata/github-copilot/apps.json")

  -- stdpath("data")/github-copilot/hosts.json (legacy copilot.lua location)
  H.write_file(base .. "/stdpath-data/github-copilot/hosts.json", H.read_file(hosts))
  eq(resolve(), "hosts-file-token")

  -- Environment variables take precedence over files.
  vim.env.GITHUB_COPILOT_TOKEN = "env-github-token"
  eq(resolve(), "env-github-token")
  vim.env.GH_COPILOT_TOKEN = "env-gh-token"
  eq(resolve(), "env-gh-token", "GH_COPILOT_TOKEN has the highest env priority")

  -- Codespaces fallback uses GITHUB_TOKEN only inside Codespaces.
  vim.env.GH_COPILOT_TOKEN = nil
  vim.env.GITHUB_COPILOT_TOKEN = nil
  vim.env.GITHUB_TOKEN = "codespace-token"
  vim.env.CODESPACES = "true"
  eq(resolve(), "codespace-token")
  vim.env.CODESPACES = nil
  eq(resolve(), "hosts-file-token", "GITHUB_TOKEN alone is not treated as a Copilot login")

  -- Explicit config value wins over everything.
  local explicit = provider._resolve_copilot_oauth({ oauth_token = "explicit-token" })
  eq(explicit, "explicit-token")
  local from_fn = provider._resolve_copilot_oauth({ oauth_token = function() return "function-token" end })
  eq(from_fn, "function-token")

  vim.fn.stdpath = old_stdpath
end)

H.test("provider: Copilot login errors and token endpoint failures", function()
  local base = H.tmpdir()
  local old_stdpath = vim.fn.stdpath
  vim.env.HOME = base .. "/home"
  vim.env.XDG_CONFIG_HOME = base .. "/xdg"
  vim.env.LOCALAPPDATA = base .. "/localappdata"
  vim.env.GH_COPILOT_TOKEN = nil
  vim.env.GITHUB_COPILOT_TOKEN = nil
  vim.env.GITHUB_TOKEN = nil
  vim.env.CODESPACES = nil
  vim.fn.stdpath = function(what)
    return base .. "/stdpath-" .. what
  end

  setup_copilot({ oauth_token = vim.NIL })
  local content, err, handle = chat(MESSAGES)
  H.truthy(handle, "copilot chat reports errors asynchronously")
  H.nil_value(content)
  H.contains(err, "No GitHub Copilot login found")
  eq(#H.requests(), 0)

  -- Rejected OAuth token gets an actionable hint.
  setup_copilot({ token_endpoint = H.server_url() .. "/err401/token" })
  local c2, e2 = chat(MESSAGES)
  H.nil_value(c2)
  H.contains(e2, "Copilot token endpoint API error (HTTP 401)")
  H.contains(e2, "expired")

  vim.fn.stdpath = old_stdpath
end)

-- ---------------------------------------------------------------------------
-- Errors, timeouts, cancellation
-- ---------------------------------------------------------------------------

H.test("provider: HTTP errors, invalid JSON, empty responses, and content extraction", function()
  setup_openai({ endpoint = H.server_url() .. "/err500/v1" })
  local c1, e1, h1 = chat(MESSAGES)
  H.truthy(h1)
  H.nil_value(c1)
  H.contains(e1, "OpenAI API error (HTTP 500)")
  H.contains(e1, "mock upstream exploded")

  setup_openai({ endpoint = H.server_url() .. "/err401/v1" })
  local c2, e2 = chat(MESSAGES)
  H.nil_value(c2)
  H.contains(e2, "OpenAI API error (HTTP 401)")
  H.contains(e2, "mock invalid credentials")

  setup_openai({ endpoint = H.server_url() .. "/garbage/v1" })
  local c3, e3 = chat(MESSAGES)
  H.nil_value(c3)
  eq(e3, "Invalid JSON response from OpenAI.")

  setup_openai({ endpoint = H.server_url() .. "/empty/v1" })
  local c4, e4 = chat(MESSAGES)
  H.nil_value(c4)
  eq(e4, "The model returned an empty response.")

  setup_ollama({ endpoint = H.server_url() .. "/err500" })
  local c5, e5 = chat(MESSAGES)
  H.nil_value(c5)
  H.contains(e5, "Ollama API error (HTTP 500)")
  H.contains(e5, "mock upstream exploded")

  -- Content extraction helpers.
  eq(provider._extract_openai_content({}), nil)
  eq(provider._extract_openai_content({ choices = {} }), nil)
  eq(provider._extract_openai_content({ choices = { { message = { content = "plain" } } } }), "plain")
  eq(
    provider._extract_openai_content({
      choices = { { message = { content = { { type = "text", text = "a" }, "b", { text = "c" } } } } },
    }),
    "a\nb\nc"
  )
  eq(provider._extract_openai_content({ choices = { { message = { content = 42 } } } }), nil)
  eq(provider._extract_error('{"error":{"message":"bad key"}}', "OpenAI"), "bad key")
  eq(provider._extract_error('{"error":"flat error"}', "OpenAI"), "flat error")
  eq(provider._extract_error("plain failure text", "OpenAI"), "plain failure text")
  eq(provider._extract_error("<html>oops</html>", "OpenAI"), nil)
  eq(provider._extract_error("", "OpenAI"), nil)
end)

H.test("provider: timeouts and cancellation suppress late callbacks", function()
  -- Timeout via curl max-time.
  setup_openai({ endpoint = H.server_url() .. "/slow/v1", timeout = 0.5 })
  local c1, e1, h1 = chat(MESSAGES, 4000)
  H.truthy(h1)
  H.nil_value(c1)
  H.contains(e1, "timed out after 0.5s")

  -- Cancellation while the chat request is in flight.
  setup_openai({ endpoint = H.server_url() .. "/slow/v1", timeout = 20 })
  H.clear_requests()
  local state = { called = false }
  local handle = provider.chat(MESSAGES, function(err, content)
    state.called = true
    state.err = err
    state.content = content
  end)
  H.truthy(handle)
  H.wait_for_request(function(req)
    return req.path == "/slow/v1/chat/completions"
  end)
  handle.cancel()
  vim.wait(400, function()
    return state.called
  end, 10)
  H.falsy(state.called, "callback must not fire after cancel")

  -- Cancellation during a Copilot chat after the token exchange completed.
  setup_copilot({ endpoint = H.server_url() .. "/slow", timeout = 20 })
  H.clear_requests()
  local cstate = { called = false }
  local chandle = provider.chat(MESSAGES, function(err, content)
    cstate.called = true
    cstate.err = err
    cstate.content = content
  end)
  H.truthy(chandle)
  H.wait_for_request(function(req)
    return req.path == "/slow/chat/completions"
  end)
  chandle.cancel()
  vim.wait(400, function()
    return cstate.called
  end, 10)
  H.falsy(cstate.called, "Copilot callback must not fire after cancel")
end)

H.test("provider: connection failures produce useful messages", function()
  setup_openai({ endpoint = "http://127.0.0.1:1/v1", timeout = 5 })
  local content, err, handle = chat(MESSAGES, 6000)
  H.truthy(handle)
  H.nil_value(content)
  H.contains(err, "Could not connect to the provider")
end)
