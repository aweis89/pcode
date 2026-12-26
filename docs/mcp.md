# MCP servers

MCP servers are **off by default**, with no automatic discovery. Configuring a server does not start it or add its tools until enabled:

```text
/mcp list
/mcp enable fetch            # enable for this conversation (--save for default-on)
/mcp enable-all              # enable every configured server
/mcp disable fetch           # disable (--save to clear default-on)
/mcp logout my-service       # remove saved OAuth sign-in and disable
```

Enabled servers also reach `antigravity:` models through pcode's bridge using pcode's own connections and sign-ins.

Create `~/.config/pcode/mcp.json` (or `$XDG_CONFIG_HOME/pcode/mcp.json`; override with `PCODE_MCP_CONFIG`). Repository-local MCP files are never loaded.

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

Each server uses one transport:

- **Local stdio:** `command`, optional `args`, `env`, `cwd`, and `"sandbox": true` (confines stdio servers under the OS sandbox). Runs directly without a shell; prefer absolute paths.
- **Remote HTTP/SSE:** `url`, optional `headers`, and optional `"auth": "oauth"` (plus `client_id` / `client_secret` for [pre-registered clients](#pre-registered-clients)).

Optional fields for either transport: `"enabled": true` ([default-on](#default-on-servers)), `"approve": true` ([ask before each call](#approving-each-call)), `"direct": true` ([tool search](#tool-search-direct)), and `"description"` ([what the model is told](#what-the-model-is-told)).

Server names must start with a letter and use `[A-Za-z0-9_-]` (up to 32 chars). String values expand `${VAR}` and `${VAR:-default}` only when that server is enabled, keeping secrets out of `mcp.json`. Only configure and enable servers you trust: enabled servers execute with their own permissions, and with no per-call approval unless you [ask for it](#approving-each-call).

## Keys from 1Password

Point `env` or `headers` at a [1Password secret reference](https://www.1password.dev/cli/secret-reference-syntax/) and the key never needs a copy in a file or an environment variable:

```json
{
  "mcpServers": {
    "context7": {
      "url": "https://mcp.context7.com/mcp",
      "headers": { "CONTEXT7_API_KEY": "op://Agents/context7/credential" }
    },
    "internal": {
      "url": "https://mcp.example.com/mcp",
      "headers": { "Authorization": "Bearer {{ op://Agents/internal/token }}" }
    }
  }
}
```

Use the reference as the whole value, or inside `{{ }}` as part of a longer one. This needs the [1Password CLI](https://www.1password.dev/cli/get-started/) (`op`), signed in.

pcode reads the value when the server first connects, so 1Password may ask you to unlock it then, and waits up to a minute. It keeps the value in memory while the server is enabled and reads it again after a failed connection. After changing a key, run `/mcp disable NAME` and `/mcp enable NAME` to use the new one right away. References don't work in other fields, such as `client_secret`.

## OAuth sign-in

Add `"auth": "oauth"` for browser-based OAuth with no separate auth tool:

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

`/mcp enable my-service` opens your browser if sign-in is needed (no model request required; needs a local loopback callback). Queued prompts wait for sign-in and clear if it is cancelled.

- Tokens are saved owner-only in `~/.config/pcode/mcp-credentials.json` (per [profile](#profiles) for non-default profiles), keyed by server URL, and refresh silently across sessions.
- If a saved sign-in expires or is revoked mid-conversation, only calls to that server fail; the turn and other servers carry on. pcode warns you once, and `/mcp enable NAME` (or **Sign In** in Pcode.app) signs in again.
- Do not combine `"auth": "oauth"` with an `Authorization` header (use `headers` alone for static bearer tokens).
- `/mcp logout NAME` deletes pcode's stored token and disables the server (revoke access on the service itself if needed).

### Pre-registered clients

Services without dynamic client registration (such as Google Workspace MCP servers) need a pre-registered client ID and secret kept in environment or profile variables:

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

Sign-in redirects to `http://127.0.0.1:PORT/callback` on a random free port, so the client must allow any loopback port (for Google, create a **Desktop app** client and follow the [Drive MCP setup](https://developers.google.com/workspace/drive/api/guides/configure-mcp-server)). Missing a required `client_id` fails with `Registration failed: 400`.

### Figma

For `https://mcp.figma.com/mcp` with `"auth": "oauth"`, Figma requires [remote client approval](https://www.figma.com/mcp-catalog/). An HTTP 403 during client registration happens before browser sign-in. Ask your Figma account team about registering Pcode for remote MCP access. Logging out or retrying browser sign-in won't grant client approval.

If you have access to the [Figma desktop MCP server](https://developers.figma.com/docs/figma-mcp-server/local-server-installation/), enable it in the desktop app and add a separate entry under `mcpServers` on the same machine, without `auth`:

```json
{
  "figma-desktop": { "url": "http://127.0.0.1:3845/mcp" }
}
```

Run `/mcp enable figma-desktop` while the app is running.

## Approving each call

Set `"approve": true` on a server to have pcode ask before it runs any of that server's tools. The prompt shows the server, the tool and its arguments. Only **Accept** runs the call; if you decline, dismiss the prompt or don't answer within two minutes, the agent is told that it was not made.

```json
{
  "mcpServers": {
    "mail": { "url": "https://mcp.example.com/mcp", "auth": "oauth", "approve": true }
  }
}
```

- Tools that the server marks as read-only run without asking. That is the server's own claim, so this protects you from an agent's mistakes, not from a server you don't trust.
- Calls from sub-agents and side questions ask too. Where nobody can answer, such as `pcode --print`, the calls are not made.
- Run `/mcp disable NAME` and `/mcp enable NAME` after changing the setting.

## Confirming a tool request

When an MCP server requests confirmation during a tool call, the terminal or Pcode.app shows the configured server name and its message. Check both before choosing **Accept**. **Decline** explicitly refuses the request; **Cancel** or dismissing the prompt cancels it. Each answer applies only to that request, even for a signed-in or default-on server.

Pcode supports empty confirmation forms and a single boolean field (Accept sends `true`, as shown in the prompt). It won't fill in other forms, open elicitation URLs, or approve a request without an interactive client. The message comes from the server, not from Pcode.

A chat reply doesn't answer the prompt. Only **Decline** sends a refusal. Unsupported requests, a lost client connection, and prompts left unanswered for two minutes cancel instead. A server may describe all of these as a decline. When the tool result includes `pcode_confirmation`, check it for Pcode's local outcome before interpreting the server's message. If the action's status is uncertain, verify it separately rather than repeating the call.

## Default-on servers

Set `"enabled": true` (or run `/mcp enable NAME --save`) to enable a server automatically at launch, after `/new`, and on resume. `/mcp disable NAME --save` clears it.

Default-on startup **never opens a browser**: OAuth servers reuse saved sign-ins silently, or stay off and print `run /mcp enable NAME` if sign-in is missing or expired.

## Profiles

Server definitions in `mcp.json` are shared across profiles, while two things are stored per profile:

- **OAuth sign-ins:** work and personal profiles can sign into the same server as different accounts.
- **Default-on overrides:** in non-default profiles, `/mcp enable|disable NAME --save` saves per-profile overrides rather than editing `mcp.json` (unoverridden servers inherit `mcp.json`).

Manage per-profile servers, sign-ins, and `${VAR}` secrets in Pcode.app under **Settings > Profiles > MCP Servers** and [Profile variables and secrets](configuration.md#profile-variables-and-secrets).

## Tool search (`direct`)

By default, MCP tools load lazily so large servers don't bloat every prompt:

- **Anthropic, OpenAI, and Codex APIs:** use native deferred loading and tool search (`Find tools`), unlocking tools in place without breaking the prompt cache.
- **`claude:`, `google:`, `google-cloud:`, and `antigravity:`:** route deferred servers through two permanent tools (`mcp_search` and `mcp_call`) declared from turn 1 whenever any non-direct server is configured. Because those two declarations never change, searching, enabling, or disabling MCP servers mid-session preserves the prompt cache (and avoids restarting Antigravity sessions).

Add `"direct": true` to a small server whose tools you expect on every turn to skip the search round-trip. If a provider rejects native tool search, pcode falls back to sending tools directly and retries the turn.

## What the model is told

pcode appends a compact `<mcp-servers>` list (server names and optional short `"description"` strings) when servers are enabled, changed mid-session, or after compaction, keeping earlier prompt history intact for caching. Delegated workers and `/btw` side threads see the same list.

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

## Activation and lifecycle

- `/mcp enable` and `/mcp disable` work mid-turn and take effect on the next model request; queued messages wait for an enable to finish. Switching models preserves enabled servers.
- Non-OAuth servers connect lazily on first catalog fetch or tool call; tool catalogs are cached per profile so unused servers aren't started. Once open, a connection is shared by the whole conversation: local stdio processes run until the server is disabled or the conversation ends, and an HTTP connection unused for five minutes is dropped and reopened by the next call. If a connection drops during a tool call, pcode does not repeat the call, since it may already have taken effect; the model is told to check first.
- If a server fails to connect, the turn continues without its tools and logs details to `errors.log` (local stdio stderr goes to `~/.local/state/pcode/mcp/NAME.log`; for `uvx` behind a proxy, pass `"--offline"` in `args`).
- Disable and re-enable a server to reload config, env, or refreshed tool definitions.
