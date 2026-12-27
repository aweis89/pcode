# Sharing secrets with the agent

Let the agent use a password, token or API key without showing it to the model. You type the value into a masked prompt, and the agent gets only its name.

## Why not paste it in chat?

A key pasted into a message is sent to the model provider, stays in the conversation for every later request, and is saved in the session's transcript on your disk. A key in a `.env` file has the same problem as soon as the agent reads the file.

A shared secret goes from the prompt to the command or request that needs it. The model writes `$STRIPE_KEY`, and sees `[secret:STRIPE_KEY]` if the value is printed.

## When to use what

| You want to | Use |
| --- | --- |
| Call an HTTP API with a key | `/secret NAME HOST`: the safest choice, because no command ever holds the value |
| Run a script, CLI or test that reads a key | `/secret NAME`: only commands that ask for the secret by name get it |
| Give every command a setting that isn't sensitive, such as `AWS_PROFILE` | [`/env set NAME --shell`](../configuration.md#profile-variables-and-secrets) |
| Give pcode a provider key or an MCP server's `${VAR}` | [`/env set NAME`](../configuration.md#profile-variables-and-secrets): commands can't see it |

**Share the narrowest key that does the job.** A test-mode, read-only or short-lived key limits the damage if something goes wrong. Avoid sharing production admin credentials, even with these protections.

## Share one

Usually you do nothing: when a task needs a key, the agent asks and the prompt opens. It shows the name, the agent's reason, and what the secret can be used for. Check those before you answer. You can also start it yourself:

```text
/secret STRIPE_KEY                   For commands the agent runs
/secret STRIPE_KEY api.stripe.com    Only for HTTP requests to that host
/secret                              List shared names and what they may be used for
/secret forget STRIPE_KEY            Stop sharing it
```

In Pcode.app, use the prompt's **Paste** button for a value with several lines, such as a private key. Values must be 8 to 8,192 characters, because shorter ones can't be hidden reliably.

Using a secret for something new, such as another host, asks you first.

## Keys already in your environment

Your shell profile or a project's `.envrc` may export keys such as `GH_TOKEN`. Commands the agent runs inherit them, so `gh` and `git push` work without setup. pcode hides their values like shared ones: if a command prints its whole environment, the agent sees `GH_TOKEN=[secret:GH_TOKEN]`.

pcode picks these out by name (`…_TOKEN`, `…_PASSWORD`, `…_API_KEY`) and by what the value looks like. It leaves paths, numbers, short lowercase words (`DB_PASSWORD=postgres`) and values under 8 characters alone, since hiding those would garble ordinary output. Correct a wrong guess by name:

```sh
pcode config set mask_env DB_PASSWORD,LEGACY_LOGIN   # Always secret
pcode config set unmask_env SORT_KEY                 # Never secret
```

To keep these keys from commands altogether, run `pcode config set inherited_secrets withhold`. The agent is told the names and gets a value only in a command that asks for it. The trade-off is that a tool which needs a key fails, or uses another saved login, until the agent asks. Your own `!command` runs still get everything.

Changes apply to new sessions.

## What is protected

- **The model doesn't see it.** pcode replaces the value, and common encodings of it such as base64, in tool results, errors, live output and what it sends to the model.
- **Other commands don't get it.** A command has the value only when it names the secret.
- **Host-limited secrets stay with their hosts.** pcode makes the request itself, over HTTPS (or to localhost), and doesn't follow redirects.
- **It isn't kept.** The value lives in memory until the session's pcode process ends. Tick **Save to this profile** to keep it in a file only your user can read, unencrypted. The next session that needs it still asks, and you pick the saved value.

## What isn't

This guards against accidental exposure. It isn't a barrier against a command that sets out to leak the value.

- **A command you share a secret with can do anything with it:** write it to a file, transform it so pcode doesn't recognise it, or send it somewhere. Limit the secret to hosts when you can.
- **Only values pcode knows are hidden:** the ones you shared and the ones in its environment. It doesn't know about other keys in your files, so the agent can still read those.
- **A value that was changed isn't recognised,** such as one printed backwards, cut short or compressed.
- **Command logs on your disk** hold the raw output while a command runs, and are cleaned when it finishes. If a command that wasn't given the secret prints it, as `cat .env` might, the value stays in that log.
- **`antigravity:` and `grok:` models** can use shared secrets, but pcode can't clean what their own terminal and file tools print. Keep the value out of files they might read.

If a key does leak, revoke it with the service that issued it. `/secret forget` only stops pcode from handing it out.
