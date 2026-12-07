# Session startup and memory: the forking spare and idle budgets

Status: done (2026-12-06). The spare host is a fork server (phase 1), and idle
`claude` processes are capped across the machine, with a shorter hibernation
default (phase 4). A separate backend process that the app would call over a
socket (`spawn` and `run` requests) and a direnv cache were planned and then
dropped: phase 1 already took most of the startup cost, and what was left
didn't justify the extra machinery or the risk of serving stale credentials.
The numbers below were measured on one machine that was also running an Xcode
build, so treat them as rough.

## Goal

Pcode.app should start and wake sessions without the user noticing, and many
open sessions should cost much less memory than they used to.

## What it cost before

| What | Cost |
| --- | --- |
| `pcode --version` (start Python, import `pcode.app`) | ~310 ms |
| `direnv exec . true` | ~300 ms |
| `--spawn-only` with a spare waiting, until the socket accepts | ~320 ms, all of it the CLI process |
| `--spawn-only` with no spare, until the socket accepts | ~570 ms warm disk, ~1 s cold |
| Host imports alone (`pydantic_ai`, `pcode.agent`, claude SDK) | 1.2 to 1.7 s |

A real working day, eight sessions open:

| Processes | Count | Memory (physical footprint) |
| --- | --- | --- |
| Python session hosts | 8 | 1.83 GB, 228 MB each |
| Bundled `claude` CLI children | 14 | 2.2 GB, 157 MB each |
| Pcode.app | 1 | 198 MB |

There was one spare, so reopening the app with N sessions or waking several
hibernated panes paid the full import for all but one. And each host capped
only its own idle `claude` processes, so nothing capped the total.

## Startup: the spare forks

`spare_host.serve` is a fork server on the spare's existing socket, lock, key
and claim protocol, so `spawn_host` and the app didn't change. A forked child
answers each claim and becomes the host in a session of its own, while the
spare keeps waiting. The spare reaps each host as it exits (SIGCHLD wakes its
`select` through a wakeup pipe) and sends the exit status on the claim's
connection, which the claimer keeps open, so `AdoptedProcess.returncode` is
real. If the spare exits first, the claimer falls back to kqueue `NOTE_EXIT`
and the status is unknown (`status_known` is False). Every spawn is warm,
terminals included.

| | Normal start | Forked |
| --- | --- | --- |
| `spawn_host` until a client is attached and the host has booted | 630 to 1000 ms (2.3 s once) | 85 to 125 ms (220 ms once) |
| Eight hosts started at once, until the last is attached | 1760 ms | 260 ms |
| Memory once booted, idle | 98 to 115 MB | 87 to 98 MB |
| Memory after two turns and an MCP server | 155 to 223 MB | 156 to 213 MB |

Checked the same in both modes, with the reply verified: a plain turn and a
shell-command turn on `claude:`, `openai-codex:`, `google:` and `antigravity:`;
a worker delegation on `claude:`; `/mcp enable` of a stdio server on every
model. `anthropic:` and `google-cloud:` haven't been checked (no credentials
when the spike ran). Run `dev/fork_spike.py` against one before trusting it
there.

### Why fork doesn't save memory

A forked child that only sleeps owns 8 MB, but one that has booted a host owns
about as much as a normally started host. Using an object writes to its
reference count, and running a function writes to its bytecode caches, so the
pages shared with the parent get copied as soon as the code on them runs.

### What keeps fork safe on macOS

macOS only promises that a forked child may call `exec`. In practice the child
is fine as long as the parent had one thread and never touched a system
framework, and the spare has to keep it that way:

- It never runs an event loop, starts a thread, or creates a network client.
  With more than one thread after its imports, it serves one claim without
  forking, as before.
- It never calls into CoreFoundation or Security. `pcode.appearance` and
  `pcode.proctitle` do, through `ctypes`, so they stay out of it. Having
  `_scproxy` and `_ctypes` loaded but unused turned out to be harmless.
- It imports only the default provider's SDK. An SDK that starts a thread on
  import (gRPC is the likely one) stays off the prewarm list.

## Why not one process for every session

That's the only way to share the imported code: about 100 MB a session, so
roughly 0.7 GB across eight live sessions. Against it:

- Process-wide state is everywhere: `os.environ`, the working directory,
  `set_project_root`, `apply_profile_env`, sandbox and remote-profile switches,
  plus provider SDKs that read credentials from the environment.
- Profiles give projects different accounts, and a trusted repository's
  launch-time code runs inside the host, so work and personal credentials
  would share an address space.
- One event loop and one GIL: one slow synchronous call would freeze every
  session's streaming, and a crash or `/restart` would take all of them down.

Idle sessions held more than that 0.7 GB anyway, which is what the next section
goes after.

## Memory

- **Idle `claude` processes have a machine-wide cap.** `claude_idle_total`
  (default 3) applies on top of each session's `claude_idle_processes`.
  `claude_sdk/idle_ledger.py` keeps one file per finished idle process under
  `<host dir>/claude-idle/`, with the file's mtime as the time it went idle.
  A pool marks its processes when it releases them and on each expiry check
  (at least once a minute), and stops any of its own that aren't among the
  newest N on the machine. Pools only stop their own processes, so the ledger
  needs no lock or daemon. A race can leave it over budget, but only until the
  next check. Entries from hosts that have exited are removed when the ledger
  is read. Parked processes (still waiting on tool results) aren't counted.
- **Idle `agy acp` processes expire.** Measured 2026-12-06: 148 to 163 MB
  physical footprint each (RSS ~240 MB), idle after one or two turns, about
  the same as a `claude` child. Each conversation's process had no expiry
  (only side sessions did, after 120 s), so `antigravity_idle_minutes`
  (default 10) now stops it after that long with no turn and nothing from
  `agy`, or within a minute under memory pressure. It's kept while `agy` has
  a tool call in progress, within 30 minutes of a native `invoke_subagent`
  launch, or while a bridged call or post-turn wake is pending. The next turn
  resumes through `session/resume`, or replays if the ledger says the session
  moved on.
- **Idle panes hibernate after 5 minutes** (`PCodeHibernateMinutes`, which was
  10), which frees the host and its children. Waking one forks from the spare.

## Related

- `src/pcode/spare_host.py`: the fork server.
- `src/pcode/claude_sdk/session_pool.py` and `idle_ledger.py`: the idle caps.
- `dev/fork_spike.py`: runs real turns in hosts forked from the real spare and
  in normally started ones. Rerun it for any provider not yet checked.
- `dev/startup_bench.py`: times the older terminal-pane path.
