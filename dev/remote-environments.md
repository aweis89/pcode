# Remote environments: design

Status: implemented (2026-12-19): `ssh`, `gce` and `local` kinds, the
host-file mirror, `pcode env`. User docs: [docs/guide/remote.md](../docs/guide/remote.md).
Related, still proposed: [portable-sessions-plan.md](portable-sessions-plan.md)
(containers and moving a live session between machines).

## Layers

```
pcode env attach (envs/cli.py)
  └─ bootstrap (envs/bootstrap.py)      provider-agnostic: install pcode, push code,
       │                                push logins, spawn host, open channel
       ├─ EnvironmentProvider (base.py) lifecycle + command(argv) -> local argv
       │     ssh.py ─ gce.py (ssh + gcloud lifecycle + IAP ProxyCommand)
       │     local.py (HOME-swapped directory; tests the whole path)
       ├─ auth.py                       per model provider: env vars, files, or "log in there"
       └─ agent.py (runs in the env)    bridge, install-auth, spawn, idle-watch
HostLaunch(opener=...) -> RemoteController.attach_stream(mirror=MirrorSink)
host_mirror.py                          host pushes journal + job state deltas
```

## Decisions and why

- **One transport method.** A provider implements `command(argv, tty)`, the
  local argv that runs `argv` there with stdio connected. Running a command,
  long-lived pipes, file transfer (tar/git bundle over stdin) and the host
  channel are all built on it. Docker, kubectl exec and other clouds fit the
  same shape, so each new kind is one small class.
- **A configured environment is the provider instance.** There is no separate
  handle object. `config` holds what the user set and `state` what the
  provider learned (instance id, ssh user); both live in `envs.json`.
- **ssh commands never start the shared connection** (`ControlMaster=no`).
  `connect` starts it with `-f -N` and no pipes attached: a master started by
  a command keeps that command's stderr pipe (and gcloud's ProxyCommand) open
  for `ControlPersist`, so the caller would hang. Asking whether it is up
  (`-O check`) must not pass `ControlMaster=yes` either: ssh then ignores `-O`
  and logs in, which looks like success.
- **A dropped channel is not a stopped host.** A host says `host_closed` before
  it goes; a channel that ends without it is a lost link, and
  `SessionConnection._reconnect` reaches the session again through
  `HostLaunch.reopen` (state `RECONNECTING`), holding what is typed. The host
  may have stopped meanwhile (an idle one does with no terminal attached), so
  `reopen` goes by session id, which finds the host or starts one. It never
  starts a stopped machine: nobody may be there to want it running.
- **The install uses Python 3.14,** not the checkout's `.python-version`: a bare
  VM has no compiler, and not every dependency has a wheel for a newer one.
- **The channel is a stdio bridge, not a forwarded socket.** `pcode env-agent
  bridge SOCKET` joins stdin/stdout to the host's Unix socket. It works over
  any transport that pipes bytes, needs no local socket files, and nothing
  listens on a network port.
- **The mirror is pushed, not pulled.** The terminal handles notifications in
  order on the loop that also reads replies, so it cannot request journal
  bytes while handling a view call (that deadlocks). The host sends `mirror`
  deltas before each view call that reads files (`mirror_first`) and ahead of
  the attach reply (as many as it takes, up to `MAX_DELTAS`), and one on a 1 s
  timer for job logs, skipped while the link is congested. Each delta is at
  most `DELTA_BUDGET` bytes, far below the line limit. The terminal applies
  `mirror` as it arrives, never held until `start`. Job files are keyed by
  job id (an adopted job's directory is in another process's home, maybe with
  a clashing name); `JobsView(mirrored=True)` reads `home/<id>`. A copy that
  cannot be written is cleared and the terminal sends `mirror_reset`. Local hosts skip
  the mirror (`PCODE_HOST_MIRROR=1` forces it, which is how the host tests
  cover it).
- **pcode installs itself from its checkout,** keyed by a digest of the
  source files and extras, with `uv sync --frozen` and
  `SETUPTOOLS_SCM_PRETEND_VERSION_FOR_PCODE` (no `.git` there). The protocol
  always matches, and `uv.lock` pins dependencies (never bare `uv tool install`).
  It is built in place because a virtualenv cannot be moved; `.installed`
  marks a finished build.
- **GCE without a public IP** needs Cloud NAT for egress (apt, uv, model
  APIs). The IAP tunnel is ssh's `ProxyCommand`, not `gcloud compute ssh` per
  command, so commands share one ControlMaster connection instead of paying
  gcloud's startup each time. `gcloud compute ssh` runs once (`_prime`) to
  publish the key (OS Login or metadata), record the host key under
  `compute.<id>`, and learn the login user.
- **Idle stop runs on the VM** (`env-agent idle-watch`), because the laptop may
  be closed. Idle means no host starting, working, waiting on its user,
  attached or held, no `who` logins, no sshd session processes of the user
  (any push, install or command, and the shared connection for up to its
  `ControlPersist`), and no live job supervisor in any registry. One watcher
  per machine, by `flock` (pidfiles lie after a reboot). Powering off needs
  passwordless sudo; `attach` warns when it is missing. Powering off from the guest makes GCE stop the VM (TERMINATED);
  only kinds with `Capabilities.idle_stop` start the watcher.
- **Pushes never lose remote work.** A push refuses when the remote checkout
  has uncommitted tracked edits, other than the overlay the last push left
  (its diff hash is kept in `.git/pcode-env-pushed`), when HEAD or the
  target branch holds commits local HEAD lacks, or when an untracked file it
  would write exists there with content other than both the local file and
  what the last push wrote (`.git/pcode-env-untracked`). There is no `git clean`:
  untracked files there, including session worktrees, are never deleted.
- **Logins belong to model providers, not environments.** CLI-login providers
  whose state is in the macOS keychain (`claude`, `antigravity`) are logged in
  there with their official login (`pcode env login`), as
  portable-sessions-plan.md recommends. The Codex login file is copied, with
  the refresh-token caveat documented.

## Known gaps

First run against a real GCE VM on 2027-01-01 (Debian 12, IAP tunnel); the
`ssh` kind has the same transport but hasn't been tried on a machine of its own.

- `/restart` and `/fork` are refused in a remote-attached terminal, and
  `/attach` lists local hosts. `HostLaunch.reopen` could show a successor after
  `/restart`.
- Each pcode source gets its own install (about 30 s on an 8-core VM) and old
  ones are never removed. They share files with uv's cache, so one more
  takes some 40 to 90 MB.
- One environment per terminal; the footer's host list is local.
- No resource limits or sandbox profile is applied to the remote host beyond
  what the user's preferences there say.
- `git checkout -f` on push still overwrites an untracked file there whose
  path becomes tracked in the pushed HEAD.
- The spare host (`PCODE_SPARE_HOST`) starts in the environment too. It makes
  the next spawn faster at the cost of one idle process for up to 12 hours.
  It does not count as busy for the idle stop.
