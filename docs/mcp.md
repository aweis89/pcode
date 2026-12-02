# MCP servers

MCP is **off by default**, with no automatic discovery. Configuring a server does
not start it or add its tools to model requests. Use:

```text
/mcp list
/mcp enable fetch
/mcp disable fetch
/mcp logout my-service
```

`/mcp` also lists servers and shows the configuration path. Tab completion offers
configured servers for `enable`, active ones for `disable`, and OAuth servers for
`logout`. These are local commands and make no model request. Enable servers one
at a time, or mark the ones you always want with `"enabled": true` (see
[default-on servers](#default-on-servers)).

Enabled servers also reach `antigravity:` models through pcode's bridge, using
pcode's connections and sign-ins, so there is nothing to set up in Antigravity.

Create `~/.config/pcode/mcp.json` (or `$XDG_CONFIG_HOME/pcode/mcp.json`):

```json
{
  "mcpServers": {
    "fetch": {
      "command": "uvx",
      "args": ["mcp-server-fetch"]
    },
    "internal": {
      "url": "https://mcp.example.com/mcp",
      "headers": {
        "Authorization": "Bearer ${INTERNAL_MCP_TOKEN}"
      }
    }
  }
}
```

Replace the placeholder URL with your server's endpoint. The `fetch` example needs
`uvx` on `PATH` and downloads `mcp-server-fetch` on first use. Only configure and
enable servers you trust.

Set `PCODE_MCP_CONFIG=/absolute/path/to/mcp.json` to use a different file.
MCP files in a repository are **not** loaded. Each server under `mcpServers` uses
exactly one transport:

- **Local stdio:** `command`, optional `args` (string array), `env` (string map),
  and `cwd`. The command runs directly, not through a shell. Relative paths are
  resolved from the directory pcode was launched in, so prefer absolute paths.
- **Remote HTTP/SSE:** `url` and optional `headers` (string map); the transport is
  inferred from the URL. Add `"auth": "oauth"` for browser sign-in, plus
  `client_id` and `client_secret` when the service needs a
  [pre-registered client](#pre-registered-clients).

Either transport also accepts `"enabled": true` (on in every conversation),
`"direct": true` (see [tool search](#tool-search-direct)), and a `"description"`
(see [what the model is told](#what-the-model-is-told)).

Server names start with a letter and contain letters, digits, `_`, or `-` (up to
32 characters). Unsupported fields are rejected on enable, not ignored. String
values support `${VARIABLE}` and `${VARIABLE:-default}`, expanded only for the
server being enabled, so a missing credential for an unused server does not get
in the way. Keep secrets in the environment rather than the JSON file.

## OAuth sign-in

Remote servers can use browser-based OAuth sign-in with no separate auth tool:

```json
{
  "mcpServers": {
    "my-service": {
      "url": "https://mcp.example.com/mcp",
      "auth": "oauth"
    }
  }
}
```

Run `/mcp enable my-service`. pcode connects right away and opens your default
browser if sign-in is needed; finish it there. **No prompt or model request is
needed.** The server is enabled only once sign-in and connection succeed; failure,
Ctrl+C, or `/quit` leaves it off.

While you sign in, the input stays editable and `/mcp list` still works (it never
connects or opens a browser). Queued prompts wait for the server; if sign-in fails
or is cancelled they are cleared rather than run without its tools. Sign-in needs
a browser and a reachable local callback; there is no headless or device-code
login.

- Servers without dynamic client registration need a
  [pre-registered client](#pre-registered-clients). Scopes come from the
  server's OAuth metadata and pcode picks the local callback port; neither can
  be set in `mcp.json`.
- **Sign-ins are saved** in `~/.config/pcode/mcp-credentials.json` (owner-only),
  keyed by server URL. Each non-default [profile](#profiles) has its own file, so
  the same server can be signed in as a different account per profile. Disabling and re-enabling, `/new`, resume, and restart
  reuse them, refreshing silently; the browser opens again only when the service
  rejects the refresh or after `/mcp logout NAME`. Nothing is written to
  `mcp.json` or session files, and there is no keychain integration.
- Two pcode processes refreshing the same server at once can invalidate each
  other's sign-in if the service rotates refresh tokens; the loser is asked to
  sign in again on its next enable.
- Do not combine OAuth with an `Authorization` header; other headers are fine.
  For a static bearer token, use `headers` with an environment variable instead
  of `auth`.
- `/mcp logout NAME` deletes that server's saved sign-in and disables it. Neither
  it nor `/mcp disable` revokes access on the service's side; do that with the
  service if needed.

### Pre-registered clients

Some services, Google's Workspace MCP servers among them, do not support dynamic
client registration. Create an OAuth client with the provider and give pcode its
ID and secret, keeping the secret in the environment:

```json
{
  "mcpServers": {
    "gdrive": {
      "url": "https://drivemcp.googleapis.com/mcp/v1",
      "auth": "oauth",
      "client_id": "${GOOGLE_MCP_CLIENT_ID}",
      "client_secret": "${GOOGLE_MCP_CLIENT_SECRET}"
    }
  }
}
```

`client_id` requires `"auth": "oauth"`, and `client_secret` requires `client_id`.
Sign-in redirects to `http://127.0.0.1:PORT/callback` on a different free port
each time, so the client must accept any loopback port. For Google, create a
**Desktop app** client (Google Auth Platform > Clients), which does; a Web
application client accepts only the exact redirect URIs listed on it. Google's
[Drive MCP setup](https://developers.google.com/workspace/drive/api/guides/configure-mcp-server)
also needs the Drive API and Drive MCP API enabled on the project and the Drive
scopes added to its consent screen. Without a client ID, sign-in fails with
`Registration failed: 400`.

## Default-on servers

Set `"enabled": true` to enable a server whenever a conversation starts: at
launch, after `/new`, and on resume. `/mcp enable NAME --save` does it for you:
it enables the server now and, once that succeeds, writes `"enabled": true` into
`mcp.json`. `/mcp disable NAME --save` turns it off and removes the setting.

```json
{
  "mcpServers": {
    "my-service": {
      "url": "https://mcp.example.com/mcp",
      "auth": "oauth",
      "enabled": true
    }
  }
}
```

This works like `/mcp enable` except it **never opens a browser**. An OAuth
server uses its saved sign-in; with none, or one the service rejects, it stays
off and pcode prints `run /mcp enable NAME`. Once you have signed in that way,
later starts are silent. Queued prompts wait for default servers, Ctrl+C cancels,
and `/mcp disable NAME` still turns one off for the current conversation.
`/mcp list` marks these servers `(default on)`.

## Profiles

Server definitions in `mcp.json` are shared by every profile. Two things are
per profile:

- **Sign-ins.** Signing in to a server under your work profile doesn't touch
  the sign-in your personal profile holds for it.
- **Which servers start on.** In a non-default profile, `/mcp enable NAME --save`
  and `/mcp disable NAME --save` change that profile's choice instead of
  `mcp.json`'s `"enabled"`. Servers it hasn't chosen follow `mcp.json`.
  `/mcp list` says which servers a profile overrides.

Pcode.app's **Settings > Profiles > MCP Servers** shows the same choices per
profile. From there you can also sign in or out, add a remote server, or
remove one. A secret such as an OAuth client secret can live in the profile's
[variables](configuration.md#profile-variables-and-secrets), referred to as
`${VAR}` in `mcp.json`.

## Tool search (`direct`)

By default the model does not see every enabled server's tools up front, so a
server with fifty tools does not add fifty tool definitions to every request.

- **Anthropic, OpenAI, and Codex APIs:** pcode uses the provider's native
  deferred loading and tool search (shown as **Find tools** when run locally).
  Hidden tools sit behind a deferral flag from turn 1 and unlock in place, so
  discovering a tool never breaks the prompt cache.
- **`claude:`, `google:`, `google-cloud:`, and `antigravity:`:** these routes
  have no wire-level deferral, so pcode routes deferred servers through two
  permanent tools: **`mcp_search`** (shown as **Search MCP**) returns matching
  tool names, descriptions, and JSON input schemas in the tool result, and
  **`mcp_call`** validates arguments against that schema and calls the server.
  Because those two declarations never change, neither tool discovery nor
  `/mcp enable` / `/mcp disable` mid-session breaks the prompt cache or forces
  Antigravity to resume its session.

Set `"direct": true` to always send a server's tools up front:

```json
{
  "mcpServers": {
    "fetch": {
      "command": "uvx",
      "args": ["mcp-server-fetch"],
      "direct": true
    }
  }
}
```

That suits small servers whose one or two tools you expect every turn, since it
saves the search round-trip. The setting is per server, so direct and searched
servers can be enabled together.

If a provider rejects a request that uses native tool search, pcode says so,
sends every tool up front for the rest of the session, and retries the turn.
The tools keep working at their full prompt cost.

## What the model is told

So the model knows which servers are available to search, pcode tells it which
servers are enabled. The list is sent at the start of a conversation with
servers enabled and again whenever it changes (after `/mcp enable` or
`/mcp disable`, or when compaction drops it). Turning the last server off tells
the model none are enabled. Delegated workers and side questions (`/btw`) see
the same list.

```text
<mcp-servers>
Enabled MCP servers (replaces any earlier list):
- gdrive
- hd: Helpdesk tickets and customer history
</mcp-servers>
```

Changing this list appends a message to the end of history and does not
invalidate the prompt cache. On `claude:`, `google:`, `google-cloud:`, and
`antigravity:`, when `mcp.json` configures any non-direct server, `mcp_search`
and `mcp_call` are declared from turn 1 so enabling, searching, or disabling
servers mid-session never alters the tool list.

The name is often enough. Add a `description` when it is not:

```json
{
  "mcpServers": {
    "hd": {
      "command": "hd-mcp",
      "description": "Helpdesk tickets and customer history"
    }
  }
}
```

Keep it to a short phrase. It is read when the server is enabled, so after
editing it, disable and enable the server again.

## Activation and token usage

- `/mcp enable NAME` makes a server's tools available in the **current
  conversation**. Switching models keeps the selection, and enabling twice does
  nothing.
- You can enable or disable while the model is working. The running turn picks
  up the change at its next model request, the way a steering message does.
  Messages you send after `/mcp enable` wait until it finishes, so "use the new
  server" reaches the model together with that server's tools.
- `/mcp enable-all` enables every configured server that is not already on, one
  at a time, opening a browser for any OAuth sign-in. A server that fails stays
  off and the rest still enable.
- OAuth servers connect during `/mcp enable` to sign in and warm their cached
  tool list; other servers connect lazily only when their tool list needs to be
  fetched or a tool is called. A server that accepts the connection without
  credentials and only rejects tool calls enables silently, and its first
  authentication error appears mid-turn.
- Tool catalogs are cached per profile under
  `~/.local/state/pcode/mcp-catalog/` (owner-only, with no credentials stored),
  so enabled servers do not start or handshake on turns that never use them.
  Once a server connects during a turn, that connection is reused for the rest
  of the turn and closed when it ends, even on failure or cancellation. Local
  server processes do not keep running between turns.
- A server that fails to connect costs only its own tools. The turn goes ahead,
  pcode prints a warning naming it (details go to the session's `errors.log`),
  and the model is told it failed to connect this turn. It stays enabled and is
  retried next turn; `/mcp disable NAME` stops that.
- A local server's stderr goes to `~/.local/state/pcode/mcp/NAME.log` (under
  `$XDG_STATE_HOME` if set), not the terminal. When a `uvx` or `npx` server fails to start, look there first: a
  failed package download shows up in it. If a proxy blocks the package index,
  `"args": ["--offline", ...]` makes `uvx` run the copy it already cached.
- `/mcp disable NAME` removes its tools from later requests (including the rest
  of a running turn) and clears its cached tool catalog. To reload a server
  after changing its configuration, environment, or tool list, disable and
  enable it again.
- `/new`, resumed conversations, and restarts start with **all servers off**
  except those marked `"enabled": true`. Which servers are on is saved only when
  you add `--save` to `/mcp enable` or `/mcp disable`.
- Off servers add nothing to requests. Enabled servers cost context for their
  results, and for their tool definitions once they are direct or found by search.
  Disabling does not remove earlier results from history.
- Enabling a server lets the agent use its tools with that server's permissions,
  including write actions. There is no per-call approval or sandbox. The server's
  own instructions are not added to the prompt.
