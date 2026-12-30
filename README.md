# Wtf.nvim

Ask “wtf is this code doing?” without leaving Neovim — and keep the answer attached to the code.

Wtf.nvim is a small, dependency-light Neovim plugin for asking an AI tutor educational
questions about a visual selection. The conversation is stored as plain JSON, anchored to
the selected code (not just its line numbers), restored when you reopen the file, and kept
readable and searchable even after the code changes or disappears.

It does not edit your files, run tools, or act as an agent. It just explains code and
remembers what you asked.

## Features

- **Ask from a visual selection** with `<leader>wa` or `:WtfAsk`. A compact floating prompt
  previews the selected lines; `Ctrl-S` sends the question asynchronously.
- **Follow-up questions** in a floating Markdown conversation window. Answers with fenced
  code stay in the window; failures and cancellations can be retried with `r`.
- **Anchored to code, not line numbers.** Each conversation stores the selected snippet,
  a normalized fingerprint, up to three lines of surrounding context, and file identity
  (device/inode when available). When the buffer changes, anchors are re-matched
  conservatively. Ambiguous matches are never guessed.
- **Honest lifecycle states:** `active`, `stale`, `archived`, `orphaned`.
  - Only `active` conversations show a sign (`?` by default) on their first line.
  - `stale` (the selected code changed) and `orphaned` (the code was deleted or could not
    be found) lose their sign but keep all history and remain openable/follow-up-able.
  - If the exact code reappears unambiguously, a `stale`/`orphaned` conversation becomes
    `active` again.
  - `archived` conversations are hidden from signs for good and remain readable with full
    history.
- **Safe retrieval:** `:WtfOpen` at the cursor opens the conversation covering that line
  (or a picker if several overlap). `:WtfList` browses `file` → `project` → `all`.
- **Survives restarts and renames:** conversations live under
  `stdpath("data")/wtf/` as inspectable JSON. In-editor renames (`:file`) migrate
  conversations automatically; external renames are detected by file identity.
- **Pluggable providers:** OpenAI and OpenAI-compatible endpoints, Ollama, and GitHub
  Copilot using an existing login. Requests run through `curl` asynchronously, are
  cancellable, and never store credentials in conversation files.
- **Native Neovim UI:** floating windows with extmark highlights and virtual lines; no
  heavy UI framework. Requires Neovim 0.10+.

## Requirements

- Neovim 0.10 or newer (developed and tested against Neovim 0.13).
- `curl` available in `PATH` for provider requests.
- A provider: an OpenAI API key (or compatible endpoint), a running Ollama instance, or an
  existing GitHub Copilot login (see [Providers](#providers)).
- Python 3 is needed **only** to run the test suite (a local mock HTTP server).

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  dir = "~/dev/nvim/wtf.nvim", -- or your plugin manager's path/URL
  opts = {
    provider = "openai",
    providers = {
      openai = { model = "gpt-4o-mini" }, -- reads OPENAI_API_KEY from the environment
    },
  },
  keys = {
    { "<leader>wa", mode = "x", desc = "Wtf: ask about selection" },
    { "<leader>wo", desc = "Wtf: open conversation at cursor" },
    { "<leader>wl", desc = "Wtf: list conversations" },
  },
  cmd = { "WtfAsk", "WtfOpen", "WtfList", "WtfArchive", "WtfDelete" },
}
```

With Neovim's built-in packages:

```sh
git clone <repo> ~/.local/share/nvim/site/pack/plugins/start/wtf.nvim
```

Then in `init.lua`:

```lua
require("wtf").setup({
  provider = "openai",
})
```

`plugin/wtf.lua` defines the commands eagerly, so they work even if `setup()` has not run;
in that case defaults are applied lazily on first use. Calling `setup()` is strongly
recommended so keymaps and provider settings are installed.

## Quick start

1. Select some code in visual mode (`v`, `V`, or blockwise `<C-v>`).
2. Press `<leader>wa` (or run `:'<,'>WtfAsk`).
3. Type a question in the floating prompt, e.g. “Why does this loop terminate?”
4. Press `Ctrl-S` (or `:w` / `Enter` in normal mode) to send.
5. Read the answer, press `i`, `a`, or `Enter` to ask a follow-up, `q` to close.
6. Come back later: put the cursor on the code and run `:WtfOpen`, or browse with
   `:WtfList`.

The answer keeps arriving if you close the window; when it is ready you get a quiet
“Answer ready — :WtfOpen to read.” notification.

## Commands

| Command | Description |
| --- | --- |
| `:WtfAsk` | Ask about the current visual selection. Without a selection it explains how to select code. Also accepts a range: `:'<,'>WtfAsk` or `:2,4WtfAsk` asks about those lines. |
| `:WtfOpen` | Open the active conversation anchored at the cursor. If several cover the line, a picker is shown. |
| `:WtfList [scope]` | Open the conversation list. `scope` is `file` (default), `project`, or `all`; inside the window `a` cycles scopes. Tab-completion is provided for scopes. |
| `:WtfArchive` | Archive the conversation in the focused conversation window, or the active conversation at the cursor. History is kept, the sign is removed, pending requests are cancelled silently. If several overlap at the cursor, a picker is shown. |
| `:WtfDelete` | Permanently delete the conversation (window target or cursor target, picker on overlap) after an explicit confirmation that defaults to Cancel. |

## Keymaps

Defaults (installed by `setup()`):

| Key | Mode | Action |
| --- | --- | --- |
| `<leader>wa` | Visual (`x`) | Ask about the selection |
| `<leader>wo` | Normal | Open the conversation at the cursor |
| `<leader>wl` | Normal | List conversations |

Customisation:

```lua
require("wtf").setup({
  keymaps = {
    ask = "<leader>qq", -- change one key; the others keep their defaults
    open = false,       -- disable one mapping
    -- list = "<leader>ql"
  },
})
-- or disable all Wtf keymaps:
-- require("wtf").setup({ keymaps = false })
```

Existing mappings are never overwritten. If `<leader>wa` (or another configured key) is
already mapped, Wtf skips it and notifies you once. Re-running `setup()` removes only
mappings that Wtf itself installed and that you have not since replaced.

### Window keys

**Question prompt** (also used for follow-ups):

| Mode | Key | Action |
| --- | --- | --- |
| Insert | `<C-s>` | Send the question |
| Insert | `<Esc>`, `<C-c>` | Cancel and close |
| Normal | `<CR>`, `<C-s>`, `:w` | Send the question |
| Normal | `q`, `<Esc>` | Cancel and close |

Empty or whitespace-only questions are rejected with a notice.

**Conversation window** (read-only Markdown scratch buffer):

| Key | Action |
| --- | --- |
| `<CR>`, `i`, `a` | Ask a follow-up (opens the prompt; blocked with a notice while a request is pending) |
| `q`, `<Esc>` | Close the window (does not cancel an in-flight request) |
| `x` | Cancel the in-flight request; the question stays and `r` can retry |
| `r` | Retry the last unanswered question after an error or cancellation |

User and assistant turns are labelled `You` and `Wtf` with timestamps; fenced Markdown code
blocks are shown verbatim. While waiting, a `Thinking…` block is shown. Errors show
`Request failed: …` and `Press r to retry.`

**Conversation list:**

| Key | Action |
| --- | --- |
| `<CR>` | Open the selected conversation |
| `a` | Switch scope: file → project → all → file |
| `q`, `<Esc>` | Close the list |

Each row shows `[status]`, relative location `file:start-end`, title, and a relative
timestamp. Long titles are truncated to fit.

**Picker** (several conversations at the cursor):

| Key | Action |
| --- | --- |
| `<CR>` | Open (or archive/delete) the selected conversation |
| `q`, `<Esc>` | Dismiss without doing anything |

## Providers

Requests are sent asynchronously with `vim.system()` running `curl -q --config -`. The
request body, headers, URL, and any token are passed via curl's stdin configuration, never
through process arguments (`ps` output). Responses are non-streaming JSON. API keys and
tokens are never written to conversation files or the index.

### OpenAI (default) and OpenAI-compatible endpoints

```lua
require("wtf").setup({
  provider = "openai",
  providers = {
    openai = {
      endpoint = "https://api.openai.com/v1", -- or any compatible /v1 base URL
      model = "gpt-4o-mini",
      -- api_key = "sk-...", or a function returning the key.
      -- When nil, OPENAI_API_KEY is read from the environment.
      headers = {}, -- extra headers, e.g. { ["X-Custom"] = "value" }
      timeout = 120, -- seconds
    },
  },
})
```

The endpoint may be a base URL (Wtf appends `/chat/completions`) or the full
`.../chat/completions` URL. Responses must use the OpenAI chat-completions shape
(`choices[1].message.content`, string or list of text parts). `Content-Type` and
`Authorization` headers cannot be overridden via `headers`.

### Ollama

```lua
require("wtf").setup({
  provider = "ollama",
  providers = {
    ollama = {
      endpoint = "http://localhost:11434", -- /api/chat is appended
      model = "llama3.2",
      timeout = 120,
    },
  },
})
```

Ollama needs no API key. The endpoint may also be the full `/api/chat` URL.

### GitHub Copilot (existing login)

```lua
require("wtf").setup({
  provider = "copilot",
  providers = {
    copilot = {
      model = "gpt-4o", -- "auto" sends no model field
      -- endpoint = nil, -- nil uses the API endpoint returned by token exchange
      -- oauth_token = nil, -- string/function, or use existing credentials
    },
  },
})
```

Wtf uses an existing GitHub Copilot login to exchange the OAuth token for a short-lived
Copilot session token, then calls the chat-completions endpoint with a standard request.
In order, credentials are resolved from:

1. `providers.copilot.oauth_token` (string or function).
2. Environment variables `GH_COPILOT_TOKEN`, then `GITHUB_COPILOT_TOKEN`.
3. `GITHUB_TOKEN` when `CODESPACES` is set.
4. Existing credential files named `apps.json` or `hosts.json` containing a `github.com`
   entry with `oauth_token`, searched under `$XDG_CONFIG_HOME/github-copilot`,
   `~/.config/github-copilot`, `%LOCALAPPDATA%/github-copilot`, and
   `stdpath("data")/github-copilot`.

> **Copilot caveat:** the Copilot token exchange and chat endpoint are undocumented
> internal interfaces, not a public stable API. This adapter was verified against a local
> mock server that emulates those endpoints, **not** against a live GitHub Copilot account
> in this repository's test suite. GitHub may change the protocol, headers, or models at
> any time; if Copilot breaks, prefer the OpenAI-compatible or Ollama providers.

### Request lifecycle and errors

- Requests are asynchronous; Neovim stays responsive.
- `x` in the conversation window cancels the request; late results are ignored.
- Timeouts produce “Request timed out after Ns.”
- HTTP errors include the status and any provider error message (e.g. `HTTP 401` with the
  API’s message). A missing key fails immediately without starting a request.
- Failed requests are not saved as assistant messages. The user’s question stays, and `r`
  retries it after the problem is fixed (for example, after setting an API key).
- Only the most recent `max_history` messages are sent with each request (trimmed to start
  on a user turn); the full history always remains on disk.
- Assistant replies are instructed to be educational and to avoid rewriting the selected
  code unless explicitly asked.

## Configuration

```lua
require("wtf").setup({
  provider = "openai",          -- "openai" | "ollama" | "copilot"

  storage_dir = nil,            -- nil -> stdpath("data") .. "/wtf"

  system_prompt = nil,          -- nil uses the built-in tutor prompt; or a string,
                                -- or function(ctx) -> string

  max_history = 40,             -- recent messages sent per request (history on disk is complete)

  window = {
    width = 0.65,               -- fraction of columns, or an absolute number
    height = 0.65,              -- fraction of lines, or an absolute number
    border = "rounded",         -- any nvim_open_win border value
    preview = 3,                -- max selected-code lines previewed in the prompt; 0 disables
  },

  signs = {
    enabled = true,             -- false also accepted as `signs = false`
    active = "?",               -- up to two display cells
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
      api_key = nil,            -- string or function; nil reads OPENAI_API_KEY
      headers = {},
      timeout = 120,
    },
    ollama = {
      endpoint = "http://localhost:11434",
      model = "llama3.2",
      timeout = 120,
    },
    copilot = {
      endpoint = nil,           -- nil uses the endpoint from token exchange
      token_endpoint = "https://api.github.com/copilot_internal/v2/token",
      model = "gpt-4o",         -- "auto" omits the model field
      oauth_token = nil,        -- string or function; nil uses existing login/env
      timeout = 120,
    },
  },
})
```

Options are deep-merged with defaults, so partial tables (e.g. `providers = { openai = {
model = "..." } }`) keep every unspecified default. Invalid values raise a descriptive
error from `setup()`. Calling `setup()` again closes Wtf windows, cancels in-flight
requests, reapplies configuration from defaults plus the new options, and rebuilds anchor
tracking from storage.

### Customising the tutor prompt

`system_prompt` may be a string that replaces the built-in tutor instructions, or a
function receiving a context table and returning a string:

```lua
require("wtf").setup({
  system_prompt = function(ctx)
    -- ctx = { snippet, filetype, file, status, title }
    return "You are a terse Rust tutor. Explain in at most five sentences."
  end,
})
```

The selected-code block (with `Note:` lines for `stale`, `orphaned`, or `archived`
conversations) is appended to the system prompt automatically on every request, so the
model always knows which code the conversation is about even after it changes or is
deleted. Errors raised by the function are reported in the conversation window and can be
retried.

## How anchoring works

Line numbers alone are fragile, so Wtf combines several independent signals:

1. **Captured selection.** When you ask, Wtf records the selected text
   (`original_snippet` for characterwise selections), the full lines spanned (`source`),
   the 1-based `start_line`/`end_line`, whether the selection was `line`, `char`, or
   `block`, and up to three buffer lines of context before and after the selection.
2. **Normalized fingerprint.** Trailing whitespace per line is stripped and common leading
   indentation removed before hashing with SHA-256. Pure reindentation or trailing-space
   edits therefore still match; any real content or line-count change does not.
3. **Live extmarks.** While the buffer is open, anchor boundary extmarks (with
   `right_gravity` choices that let them collapse on deletion) track the code through
   edits. After each change, Wtf checks the tracked range and re-matches if necessary.
4. **Conservative matching.** If the extmarks no longer cover the exact normalized source,
   the whole buffer is searched:
   - one exact normalized match wins;
   - several matches are resolved only if exactly one has a strictly higher surrounding
     context score (trimmed before/after lines);
   - ties are ambiguous and never re-attached automatically.
5. **File identity.** The conversation stores the project root and ID, the normalized file
   path, and `dev:ino` file identity when the file exists. Saving refreshes the identity;
   resolve detects external renames by inode when the old path is gone and the same file
   now lives at the new path.

### Lifecycle states

| Status | Meaning | Sign | History & follow-ups | Can become active again? |
| --- | --- | --- | --- | --- |
| `active` | Anchor currently matches code in the file (or file unopened since creation). | Yes, start line | Yes | — |
| `stale` | The tracked selection’s content changed, or reload/reopen cannot match it while the original line range still holds code. | No | Yes | Yes, if the original code is restored and matches unambiguously |
| `orphaned` | The selected code was deleted, the file was deleted/missing, or it cannot be found and its old lines are gone. | No | Yes | Yes, if the code reappears and matches unambiguously |
| `archived` | Explicitly archived with `:WtfArchive`. | No, permanently | Yes (stays archived) | No |

Details:

- **Editing the selected lines** marks the conversation `stale`; deleting them marks it
  `orphaned`. The runtime records each edit’s shape so it can tell a collapsed mark caused
  by deletion from an in-place replacement.
- **Last known location** in `anchor.start_line`/`end_line` is updated whenever a match is
  found. When no match is found, the stored snippet, fingerprint, and context stay
  untouched, so restoring the exact code later re-attaches it.
- **Closing and reopening a buffer** reruns restoration from the file on disk, so external
  edits are picked up. `:checktime` / `FileChangedShellPost` reloads tracked buffers.
- **In-editor rename (`:file new`)**: conversations for the old path are moved to the new
  path and project (and project ID recalculated if the root changed); live extmarks and
  signs stay in place. Renaming outside Neovim is handled on next open/resolve via file
  identity.
- **Deleting a file outside Neovim** marks its non-archived conversations `orphaned` when a
  loaded buffer disappears or notices the file is gone.
- **Archive and delete** cancel any pending request silently. Archive keeps the full
  history and conversation file; delete removes the conversation file, index entry, signs,
  and closes the conversation window after confirmation.
- **Initial restore** of a conversation whose code is not found inspects its stored line
  range: if that range still contains non-blank text it becomes `stale`, otherwise
  `orphaned` (preserving an existing `stale`/`orphaned` status).

## Storage

Default root: `stdpath("data") .. "/wtf"` (for example `~/.local/share/nvim/wtf` on Linux).
Override with `storage_dir`.

```
<root>/
  index.json                              # rebuildable lookup cache
  conversations/
    <project-id>/                         # p_<first 16 hex chars of sha256(project root)>
      <conversation-id>.json              # c_<timestamp>_<12 hex chars>.json
```

- **Conversation files are the source of truth.** Each file stores the conversation id,
  title, project id/root, normalized file path, file identity, filetype, status,
  timestamps, anchor (snippet, source, fingerprint, selection kind, context), and messages
  (`role`, `content`, `created_at`). Credentials are never included.
- **Atomic writes.** Files are written to a temporary file in the same directory, flushed
  with `fsync`, then renamed over the destination. Conversation files are created with
  `0600` permissions.
- **Project identity.** The project root is the nearest ancestor containing `.git`, `.hg`,
  or `.svn`; otherwise the current working directory if the file lives inside it;
  otherwise the file’s directory. The project ID hashes the normalized real path, so two
  projects with the same folder name never collide.
- **Index tolerance.** `index.json` is a cache mapping conversation IDs to project/file/
  status/updated time. If it is missing, malformed, or points at stale locations, Wtf
  rebuilds or falls back to scanning conversation files. No conversation is lost because
  of a damaged index.
- **Malformed conversation files** (bad JSON, invalid schema, invalid IDs) are skipped and
  reported once as a warning; other conversations still load. IDs are validated so they
  cannot escape the storage directory.
- **Inspectable by design.** You can read, copy, back up, or version-control the JSON
  yourself. Conversation files can be deleted manually while Neovim is closed; the index
  will repair itself.

## Troubleshooting

- **“curl is required for AI requests but was not found in PATH.”** Install curl or fix
  `PATH` for the environment Neovim was started from.
- **“OpenAI API key (set OPENAI_API_KEY or providers.openai.api_key) is missing.”** Export
  `OPENAI_API_KEY` before starting Neovim, or set `providers.openai.api_key` (string or
  function). After fixing it, press `r` in the conversation window to retry.
- **“Could not connect to the provider.”** Check the endpoint URL and that Ollama or your
  local server is running.
- **“Request timed out after Ns.”** Raise `providers.<name>.timeout`, or cancel and retry.
- **“No GitHub Copilot login found.”** Sign in with your Copilot plugin first, or set
  `GH_COPILOT_TOKEN` / `GITHUB_COPILOT_TOKEN` / `providers.copilot.oauth_token`. See the
  Copilot caveat above.
- **A sign disappeared after editing.** That is intentional: changed code marks the
  conversation `stale`, deleted code marks it `orphaned`. Open it with `:WtfList`; restore
  the original code and it becomes `active` again.
- **Keymap did not appear.** Another mapping already used that key; Wtf skips it and
  notifies you, or you disabled it via `keymaps = { ask = false }`. Check `:map <leader>wa`.
- **`WtfOpen` says “No conversation here.”** The cursor is not inside an active anchor.
  Use `:WtfList` or `:WtfList all` to reach stale, orphaned, archived, or other-file
  conversations.

## Development and tests

The test suite is self-contained and uses local mock providers — no API keys or network
access are needed.

```sh
make test                      # run all tests headlessly (44 tests)
make test FILTER="lifecycle"   # run tests whose name contains the filter
```

Equivalent direct invocation:

```sh
nvim --headless --clean -u NONE -l tests/run.lua [name-filter]
```

Requirements for tests: `nvim` 0.10+, `python3` (standard library only), and `curl`.

Layout:

- `tests/run.lua` — headless runner.
- `tests/helpers.lua` — assertions, captured notifications, temp projects/buffers,
  mock-server lifecycle, UI helpers.
- `tests/mock_server.py` — threaded HTTP mock supporting OpenAI-compatible success/error/
  empty/garbage/slow/flaky scenarios plus Copilot token exchange and chat endpoints; logs
  every request as JSONL for assertions.
- `tests/spec_config_store.lua` (7 tests) — configuration merge/validation, store
  identity, atomic writes, index/corruption tolerance, rename/migration helpers.
- `tests/spec_anchor.lua` (11 tests) — capture, normalization, conservative matching,
  runtime tracking, stale/orphan/recovery, signs, renames.
- `tests/spec_provider.lua` (10 tests) — curl config security, OpenAI/Ollama/Copilot
  request shapes, history limits, error extraction, cancellation, credential resolution.
- `tests/spec_integration.lua` (16 tests) — plugin lazy loading in a subprocess, keymap
  customisation/conflict protection, full ask/follow-up flow, visual keymap and ranges,
  preview limits, `:WtfOpen`/picker across restarts, answer-ready notices, list scopes,
  stale/archive/orphan lifecycles, deletion confirmation, retry/cancel, archive/delete
  while pending, rename persistence.

There is no git repository requirement and no build step.

## Design notes and limitations

- **Non-streaming.** Answers appear when the provider finishes. Cancellation terminates
  curl and ignores any late output.
- **No source modification, tools, or agents.** Wtf only reads the selection and writes
  conversation JSON under its storage directory.
- **Neovim does not call home.** Aside from the configured provider endpoint (and the
  Copilot token endpoint when using Copilot), nothing is contacted.
- **Markdown is shown as text.** The conversation window is a `markdown` scratch buffer
  with role/error/pending highlights; fenced code blocks are visible and can be highlighted
  by your Markdown syntax/treesitter setup, but no custom renderer or inline images are
  used.
- **Anchors are deliberately conservative.** If code is duplicated and context cannot
  distinguish the copies, Wtf refuses to guess; the conversation becomes/stays `stale` or
  `orphaned` until the ambiguity is resolved.
- **Copilot support is best-effort** over undocumented GitHub endpoints and has only been
  verified against mocks in this repository.
- **Tested on Linux** with Neovim 0.13. Other platforms are expected to work where Neovim,
  `curl`, and standard filesystem APIs are available, but are not covered by CI here.

## License

MIT — see [LICENSE](LICENSE).
