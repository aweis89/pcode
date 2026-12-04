# Global backend plan: one warm pcode process behind Pcode.app

Status: phases 0 and 1 done (2026-12-02): the spare host is now a fork server.
Phases 2 to 5 are not started. The spike's results are below; the answer was
go, for startup.
It also showed that fork does not save memory, so the memory part of the goal
rests on hibernation and the `claude` budget. The numbers were measured on one
machine that was also running an Xcode build, so treat them as rough.

## Goal

Pcode.app should start and wake sessions without the user noticing, and many
open sessions should cost much less memory than they do now. Today every
session is its own Python process that imports everything for itself, and the
app reaches it by running a throwaway `pcode` command each time.

## What happens today

Opening a session pane (`PCodeComposerSession.spawn`):

```
app -> /bin/sh -> [direnv exec <dir>] pcode --host --spawn-only     (pcode.app_spawn)
          resolve the session, check project trust, claim a task
          -> spawn_host: claim the spare host, or start python -P -m pcode.host
          <- one JSON line: {id, socket, log, pid}
app -> hosts/<id>.sock: full client (composer) + transcript observer
```

Every other thing the app asks pcode is also a fresh process, most through a
login shell: `pcode config`, `--usage-json`, `--profile-auth status`,
`--delete-session`.

Measured:

| What | Cost |
| --- | --- |
| `pcode --version` (start Python, import `pcode.app`) | ~310 ms |
| `direnv exec . true` | ~300 ms |
| `--spawn-only` with a spare waiting, until the socket accepts | ~320 ms, all of it the CLI process |
| `--spawn-only` with no spare, until the socket accepts | ~570 ms warm disk, ~1 s cold |
| Host imports alone (`pydantic_ai`, `pcode.agent`, claude SDK) | 1.2 to 1.7 s |
| A fresh host on the offline `test` model | ~147 MB |
| An idle spare | ~122 MB |

A real working day, eight sessions open:

| Processes | Count | Memory (physical footprint) |
| --- | --- | --- |
| Python session hosts | 8 | 1.83 GB, 228 MB each |
| Bundled `claude` CLI children | 14 | 2.2 GB, 157 MB each |
| Pcode.app | 1 | 198 MB |

What that says:

- The spare host already makes one new session fast. There is only one, so
  reopening the app with N sessions, `/restart all`, and waking a hibernated
  pane right after another all pay the full import again.
- Even with a spare, a new session pays ~320 ms for a CLI process whose only
  job is to pass a request along, plus direnv.
- About 125 MB of each host is the same imported code as every other host.
- The `claude` CLI children cost more than the hosts. Each host limits its own
  (`claude_idle_processes`, one idle for ten minutes), and nothing limits the
  total.

## Design

One long-lived process per install and launch context, `pcode.backend`, which
the app starts at launch and keeps a connection to. It is a fork server: it
imports what a host needs once, then forks a child for each request. It
replaces the spare host rather than joining it.

```
Pcode.app --- backend/<key>.sock --- pcode.backend    single-threaded, imports done, no credentials
                                         | fork (~2 ms)
                 +-----------------------+----------------------+
                 |                       |                      |
            session host            session host           one-shot command
            hosts/<id>.sock         hosts/<id>.sock         (config, usage, ...)
```

Sessions stay one process each. The per-session socket, its protocol,
`hosts/<id>.json`, `/attach` from a terminal, jobs and `/restart` do not
change. "Single global backend" here means one warm parent and one control
socket, not one process running every session; the next section says why.

### Requests

One JSON line each way to begin with, as the host and spare protocols do.

- `spawn`: what `--spawn-only` takes (arguments, environment, directory, host
  id). The forked child takes on the environment and process state as
  `spare_host._become_host` does today, runs what `app_spawn.spawn_for_app`
  runs, and answers on the same connection with the same JSON: `{id, socket,
  ...}`, `{trust: ...}` or `{error: ...}`. Then it carries on as the host
  itself instead of starting one. The trust question and its answer use that
  one connection, so the app no longer runs pcode twice for an untrusted
  repository.
- `run`: a pcode command line. The child's stdout and stderr are the
  connection, and its exit status is the last line. This covers every one-shot
  call the app makes without designing an RPC for each.
- `status`: the backend's code fingerprint and pid, for the app to decide
  whether to replace it.

All the code that changes process-wide state (`set_project_root`,
`apply_profile_env`, `os.chdir`, sandbox and remote-profile switches) keeps
running in a fresh child, exactly as it does in the CLI process and the host
today. Nothing has to be made safe to run twice in one process. That is the
main reason this shape is cheap to build.

### Lifetime

- The app starts it once the login-shell environment is known, with that
  environment scrubbed down to `spare_host.KEPT_ENV`. It holds no credentials;
  each request brings its own environment.
- Keyed like the spare (interpreter, pcode source, app bundle or SSH), with the
  same lock, so macOS keeps attributing permission prompts to the app that
  started it.
- It checks the spare's fingerprint (pcode source and installed packages). Once
  stale it refuses requests and exits; running sessions are separate processes
  and are not touched.
- Any failure falls back to today's path. The app keeps `runSpawn` and
  `runPcode` as the fallback, and `spawn_host` keeps its cold start.

### Why fork, and what can go wrong

Fork is for startup. A fork takes about 2 ms, against 1.2 to 1.7 s of imports,
and one warm parent serves any number of sessions where a spare serves one.

It is not for memory. A forked child that only sleeps owns 8 MB, but one that
has booted a host owns about as much as a host started the normal way (see the
spike results). Using an object writes its reference count, and running a
function writes its bytecode caches, so the pages shared with the parent are
copied as soon as the code on them runs. The parent costs about what today's
spare does (~125 MB), so this is no worse than now, and no better.

macOS only promises that a forked child may call `exec`. In practice a child is
fine when the parent had one thread and never used a system framework, and
that is the rule the backend has to keep:

- It never runs an event loop, starts a thread, or makes a network client.
  After its imports it checks that it has one thread, Python and native, and
  refuses to fork otherwise.
- It never calls into CoreFoundation or Security. `pcode.appearance` and
  `pcode.proctitle` do, through `ctypes`, and must stay out of it. Having
  `_scproxy` and `_ctypes` loaded but unused turned out to be harmless.
- It imports only the default provider's SDK, as the spare does. An SDK that
  starts a thread on import (gRPC is the likely one) stays out of the prewarm
  list.

If a provider is later found to misbehave in a forked child, the backend can
hand that session to a pre-started `exec`ed spare instead.

### Spike results (2026-12-02)

The spike ran a prototype fork server that spoke the spare's claim protocol on
the spare's socket, so `spawn_host` used it with no change. Phase 1 turned the
spare itself into that server, and `dev/fork_spike.py` now drives the real one;
rerunning it there gave the same results. Each scenario
ran against a host started the normal way and a forked one: real config and
credentials, a throwaway host directory and workspace, unsaved sessions.

| | Normal start | Forked |
| --- | --- | --- |
| `spawn_host` to a client attached and the host booted | 630 to 1000 ms (2.3 s once) | 85 to 125 ms (220 ms once) |
| Eight hosts started at once, until the last is attached | 1760 ms | 260 ms |
| Memory once booted, idle | 98 to 115 MB | 87 to 98 MB |
| Memory after two turns and an MCP server | 155 to 223 MB | 156 to 213 MB |

What worked the same in both, with the reply checked:

- A plain turn and a turn that runs a shell command, on `claude:` (the SDK and
  its bundled CLI), `openai-codex:`, `google:` and `antigravity:` models.
- A turn that delegates to a worker sub-agent (`claude:`).
- `/mcp enable` of a stdio server, on every model.
- The server after its imports: one Python thread, one native thread.

Not covered:

- `anthropic:` (no API key in the environment the spike ran in) and
  `google-cloud:` (its login had expired). Both failed the same way in both
  modes, before or at authentication, so neither says anything about fork.
- The MCP check is that enabling the server succeeded. No turn called one of
  its tools.
- Pcode.app attaching to a forked host. The socket and protocol are the same,
  so this is expected to work, but it was driven from Python (`pcode.gateway`).
- Hours-long sessions, `/restart`, and permission prompts from a forked host.
- The `PCodeStartupTrace` milestones were left for phase 2, which is where the
  Swift side changes.

## Why not one process for every session

It is the only way to share the imported code: about 100 MB a session, so
roughly 0.7 GB across eight live sessions. Fork shares none of it in practice.

Against it:

- Process-wide state is everywhere. 64 modules read `os.environ`, 29 places
  read the working directory, and a host calls `os.chdir`, `set_project_root`,
  `apply_profile_env`, `sandbox.set_session_enabled` and
  `remote_profile.activate` for its one session. All of it would need to become
  per-session, including inside libraries pcode does not own (provider SDKs
  read credentials from the environment).
- Profiles give projects different accounts, and a trusted repository's
  launch-time code runs inside the host. In one process, work and personal
  credentials would share an address space with every project's extensions.
- One event loop and one GIL (Python 3.15 here runs with the GIL on). A slow
  synchronous call in one session, the kind `stall_log` exists to catch, would
  freeze every session's streaming.
- A crash, an out-of-memory kill or `/restart` to pick up new code would take
  every session with it.

That 0.7 GB is less than what idle sessions hold today: a host and its
`claude` children are 400 MB or more per session, and hibernating frees all of
it. So the memory goal is pursued the two ways below instead.

## Memory

- **Idle sessions should cost nothing.** The app already hibernates a pane
  hidden for ten minutes (`hibernateIdlePanes`) and restores lazily. Waking
  one is a cold start today unless the spare happens to be free. From a fork
  it is about 0.1 s to a booted host (measured on new sessions; replaying a
  long history comes on top), so the default can drop to a couple of minutes.
- **A total budget for idle `claude` processes.** This is the largest number
  in the table and the fork server does nothing for it. Hosts would ask a small
  shared ledger (a lock file and a directory of entries under the host
  directory is enough; no daemon needed) before keeping an idle process, and
  the oldest across all sessions goes first.

## What to expect

| | Today | After |
| --- | --- | --- |
| New session until attached, spare waiting | ~320 ms CLI + ~0.1 s + direnv | ~0.1 s + direnv |
| New session until attached, spare gone | ~320 ms CLI + 0.6 to 1 s + direnv | ~0.1 s + direnv |
| Reopen the app with eight sessions | ~1.8 s plus eight CLI runs | ~0.3 s |
| `pcode config` and friends from the app | 300 ms and a login shell | a few ms plus the work (not measured) |
| Memory of a live host | ~230 MB | the same |
| Memory of an idle session | the same, for ten minutes | none, after a couple of minutes |

direnv becomes the largest fixed cost. The child can run `direnv export json`
itself in phase 2. Caching it per directory comes last, and carefully: the key
has to cover every file direnv watched (`DIRENV_WATCHES`), since a stale
environment here means the wrong account's credentials.

## Phases

Each one merges on its own and leaves the app working.

0. **Spike (done).** Go, for startup. No provider needed the `exec` fallback.
   Before phase 1 ships, run the two providers the spike could not
   (`anthropic:`, `google-cloud:`) through `dev/fork_spike.py`.
1. **The spare forks (done).** Rather than a new process, `spare_host.serve`
   became the fork server: same socket, lock, key and claim protocol, so
   `spawn_host` and the app are unchanged. Each claim is answered by a forked
   child, which becomes the host in a session of its own; the spare keeps
   waiting. The spare reaps each host as it exits (SIGCHLD wakes its `select`
   through a wakeup pipe) and sends the exit status on the claim's connection,
   which the claimer keeps open, so `AdoptedProcess.returncode` is real. If
   the spare has gone first, the claimer falls back to kqueue `NOTE_EXIT` and
   the status is unknown (`status_known` is False). With more than one thread after its imports, the spare
   serves one claim without forking, as before. Every spawn is warm, for
   terminals too. `anthropic:` and `google-cloud:` are still unverified
   (`dev/fork_spike.py`).
2. **The app calls `spawn` directly.** `PCodeComposerSession.runSpawn` tries
   the socket first. Trust is asked over the same connection.
3. **`run` for one-shot commands.** `PCodeNativeCommands.runPcode`, the usage
   store, profile status, session delete.
4. **Memory.** The idle `claude` budget; a shorter hibernation default once
   wake time is measured.
5. **direnv cache**, if the trace still shows it mattering.

## Open questions

- Does the app start the backend, or does a LaunchAgent? The app is simpler and
  keeps permission prompts attributed to it. A LaunchAgent would survive app
  restarts, which matters less once starting it is cheap.
- Should the transcript for a hibernated session come straight from the
  journal, so a woken pane paints before its host is up? Only worth doing if
  the spike shows boot plus history is still visible.
- Linux has none of the fork restrictions. Nothing here is macOS-only, but only
  macOS has been measured.

## Related

- `src/pcode/spare_host.py`: the handoff this generalises.
- `src/pcode/app_spawn.py`: what a `spawn` request runs.
- [native-app-plan.md](native-app-plan.md): how the app came to talk to hosts.
- `dev/fork_spike.py`: runs real turns in hosts forked from the real spare,
  against normally started ones. Rerun it for a provider not yet checked.
- `dev/startup_bench.py`: times the older terminal-pane path.
