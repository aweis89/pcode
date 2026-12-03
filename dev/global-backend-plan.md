# Global backend plan: one warm pcode process behind Pcode.app

Status: proposed design (2026-12-02). Nothing here is built. The numbers were
measured once, on one machine that was also running an Xcode build, so treat
them as rough. Phase 0 is a spike that can still change the plan; do not start
phase 1 before it.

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

Measured with a parent holding the host's imports and `gc.freeze()` called:

| Forked child | Fork | Memory it owns |
| --- | --- | --- |
| Idle | 2 ms | 8 MB |
| After one agent turn on the `test` model | 2 ms | 71 MB |
| After touching every module-level object and a full GC | 2 ms | 73 MB (111 MB without `gc.freeze()`) |

So a session that works ends up owning about 75 MB of the 125 MB it would have
imported, because CPython writes reference counts into shared pages. Fork
saves roughly a third of a live host, not most of it.

macOS only promises that a forked child may call `exec`. In practice a child is
fine when the parent had one thread and never initialised a system framework,
and that is the rule the backend has to keep:

- It never runs an event loop, starts a thread, or makes a network client.
  After its imports it checks `threading.active_count() == 1` and refuses to
  fork otherwise.
- It never loads CoreFoundation or Security. `pcode.appearance` and
  `pcode.proctitle` use `ctypes` on system libraries and must stay out of it.
- It imports only the default provider's SDK, as the spare does. An SDK that
  starts a thread on import (gRPC is the likely one) stays out of the prewarm
  list.

If the spike finds a provider that misbehaves in a forked child, the backend
can hand that session to a pre-started `exec`ed spare instead. That keeps the
startup win and gives up the shared memory, for that provider only.

## Why not one process for every session

It would save the most memory: the whole ~125 MB baseline per session instead
of ~50 MB, so about 1 GB across eight sessions against about 0.4 GB.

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

The memory this leaves on the table is better won the other two ways below.

## Memory beyond sharing

- **Idle sessions should cost nothing.** The app already hibernates a pane
  hidden for ten minutes (`hibernateIdlePanes`) and restores lazily. Waking
  one is a cold start today unless the spare happens to be free. With a 2 ms
  fork, waking is the session's own boot (under 0.1 s by `spare_host`'s notes,
  to be confirmed in the spike), so the default can drop to a couple of
  minutes.
- **A total budget for idle `claude` processes.** This is the largest number
  in the table and the fork server does nothing for it. Hosts would ask a small
  shared ledger (a lock file and a directory of entries under the host
  directory is enough; no daemon needed) before keeping an idle process, and
  the oldest across all sessions goes first.

## What to expect

| | Today | After |
| --- | --- | --- |
| New session, spare waiting | ~320 ms + direnv | ~2 ms + direnv |
| New session, spare gone | 0.6 to 1.7 s + direnv | ~2 ms + direnv |
| Reopen the app with N sessions | one warm, N-1 cold | all warm |
| `pcode config` and friends from the app | 300 ms and a login shell | a few ms plus the work |
| Eight live hosts | ~1.8 GB | ~1.4 GB, less with shorter hibernation |

direnv becomes the largest fixed cost. The child can run `direnv export json`
itself in phase 2. Caching it per directory comes last, and carefully: the key
has to cover every file direnv watched (`DIRENV_WATCHES`), since a stale
environment here means the wrong account's credentials.

## Phases

Each one merges on its own and leaves the app working.

0. **Spike.** Turn `spare_host.serve` into a loop that forks. In forked
   children on macOS, run a real turn per provider (claude SDK, Anthropic API
   and OAuth, OpenAI, Google), an MCP server, a shell job and a sub-agent.
   Measure what a child owns after a long real session, and time host boot from
   fork to `attach` answered. Add those milestones to `PCodeStartupTrace`.
   Decide go or no-go, and which providers need the `exec` fallback.
1. **Backend replaces the spare.** `spawn_host` asks the backend instead of
   `spare_host.claim`. No Swift change. Every spawn is warm, for terminals too.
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
- `dev/startup_bench.py`: times the older terminal-pane path; phase 0 should
  teach it the `--spawn-only` and backend paths.
