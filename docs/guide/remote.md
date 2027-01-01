# Remote environments

Run a session on another machine and drive it from this terminal. The agent,
its shell commands and its files live there, so a long task keeps going after
you close the laptop, and heavy builds use that machine's cores, not yours.

```bash
pcode env add dev gce                # a Compute Engine VM, in gcloud's project
pcode env create dev                 # make it (once)
pcode env attach dev "fix the flaky test in tests/test_api.py"
```

`attach` starts the machine if it is stopped, installs the same pcode you are
running, sends your checkout (uncommitted and untracked files included) and
the login your model needs, starts a session there, and opens it here. It
looks and behaves like a local session: `/tree`, `/diffs`, `/tools` and the
jobs browser all work.

Close the terminal and the session keeps running. Come back to it with the
command pcode prints when you leave:

```bash
pcode env attach dev -c 20261219-1a2b3c4d
```

If the connection drops, because the laptop slept or changed networks, the
session carries on there and the terminal reconnects by itself. What you send
in the meantime waits and goes out once it is back. If the machine has stopped
instead, pcode says so and prints the command that starts it again.

## Kinds of environment

| Kind | What it is | pcode manages |
| --- | --- | --- |
| `ssh` | A Linux machine you can already `ssh` to | Nothing: it only runs commands there |
| `gce` | A Compute Engine VM | Creating, starting, stopping when idle, snapshots, deleting |
| `local` | A directory on this machine, used as the remote home | Nothing; for trying things out |

`pcode env kinds` lists every kind with its settings and defaults. Packages can
add more kinds (see [Adding a kind](#adding-a-kind)).

### An ssh machine

```bash
pcode env add box ssh host=me@build-box
pcode env add box ssh host=build-box port=2222 identity_file=~/.ssh/work
```

`host` can be a `Host` alias from `~/.ssh/config`. Every command shares one
multiplexed connection, so after the first, commands are quick.

### A Compute Engine VM

You need the [gcloud CLI](https://cloud.google.com/sdk/docs/install), logged in
(`gcloud auth login`), and a project with billing. If your Google plan comes
with Google Cloud credits, they pay for the VM.

```bash
pcode env add dev gce                                  # gcloud's default project
pcode env add big gce project=my-proj zone=europe-west4-b machine_type=c3-standard-8 spot=true
pcode env create dev
```

If gcloud's active account isn't the one that should pay (a work account, say),
make a [named configuration](https://cloud.google.com/sdk/docs/configurations)
for the right one and give it to the environment. Every gcloud call pcode makes
for it then uses that account and project:

```bash
gcloud config configurations create personal --no-activate
gcloud config set account me@gmail.com --configuration=personal
gcloud config set project my-proj --configuration=personal
pcode env add dev gce configuration=personal
```

What you get:

- **No public IP and no open port.** pcode connects through an
  [Identity-Aware Proxy](https://cloud.google.com/iap/docs/using-tcp-forwarding)
  tunnel. `create` adds a firewall rule that admits only IAP's range to port
  22, and Cloud NAT so the VM can still reach package registries and model
  APIs. Set `iap=false` for a VM with a public IP instead.
- **It stops itself when idle.** After `idle_stop_minutes` (30 by default) with
  no session working, waiting on you or attached, and nobody logged in, the
  VM powers off. A stopped VM costs only its disk, and `attach` starts it
  again.
- **Spot VMs, optionally.** `spot=true` costs much less. Google can reclaim
  the VM at any time; it is stopped, not deleted, and the next `attach` starts
  it. Resume an interrupted session with `pcode env attach dev -c SESSION`;
  it continues from its journal like any resumed session.
- **Snapshots.** `pcode env snapshot dev before-upgrade` saves the disk.
  `pcode env add dev2 gce source_snapshot=pcode-dev-before-upgrade` makes a
  new VM from it.

`pcode env stop dev` stops it now, and `pcode env destroy dev --yes` deletes it
and its disk.

## Models and logins

Any model works in any environment. pcode sends only the login the session's
model needs, plus any you list in the environment's `auth` setting:

```bash
pcode env set dev auth=openai,anthropic
```

| Provider | What is sent |
| --- | --- |
| API-key providers (`anthropic`, `openai`, `google`, `openrouter`, ...) | Their environment variables |
| `openai-codex` (ChatGPT login) | Nothing: log in there once with `pcode env login dev openai-codex` |
| `google-cloud` | Your Application Default Credentials |
| `claude`, `antigravity` | Nothing: log in there once with `pcode env login dev claude` |

`pcode env login` runs the provider's own login in the environment and prints
a URL to open here; for Claude, paste the code it gives you back into the terminal. For ChatGPT, it signs in with this machine's browser and sends
that new session to the environment over its own connection. Nothing of it stays here,
and this machine's own login isn't copied. Only do this for a machine you alone control.

Logins in the environment are readable only by your user there, but commands
the model runs there can read them, as they can on your machine.

## Your code

`attach` and `pcode env push dev` bring the environment's checkout up to
yours. A push never throws away work done there: it refuses while that
checkout has uncommitted edits, or commits yours does not contain.

Bring branches made there back with:

```bash
pcode env pull dev           # fetches them as pcode-env/dev/<branch>
git merge pcode-env/dev/main
```

The environment's checkout has your `origin` remote and git identity. Pushing
from there needs credentials there (for example `ssh_options=ForwardAgent=yes`
on an `ssh` or `gce` environment).

## Other commands

```bash
pcode env list               # every environment and whether it is running
pcode env show dev           # its settings
pcode env hosts dev          # sessions running there
pcode env attach dev --host 1a2b3c4d   # attach to one of them
pcode env ssh dev            # a shell there
pcode env ssh dev df -h      # or one command
```

## Limits

- `/attach` lists this machine's sessions, not the environment's. Use
  `pcode env attach` to move between those.
- `/restart` and `/fork` are not available in an environment's session.
- The environment needs Linux with `git`, `curl` and `tar`. `gce` VMs get them
  at boot.
- pcode installs itself there from its own source checkout. When you run a
  released pcode, install it there yourself and set
  `pcode_command=/path/to/pcode`.

## Adding a kind

A kind is a class that says how to run a command on its machine and how to
manage the machine's lifecycle. pcode handles the rest: installing itself,
sending code and logins, starting sessions and attaching. A package declares
one with an entry point:

```toml
[project.entry-points."pcode.env_providers"]
fly = "pcode_fly:FlyProvider"
```

See `EnvironmentProvider` in
[`pcode/envs/base.py`](https://github.com/aweis89/pcode/blob/master/src/pcode/envs/base.py)
for what to implement, and the `ssh` and `gce` kinds next to it as examples.
