# Scheduled prompts: design notes

User docs: `docs/schedules.md`. Code: `src/pcode/schedules.py` (store, rules,
CLI), `src/pcode/schedule_runner.py` (one run), `src/pcode/extensions/schedules.py`
(agent tools), `app/macos/PCode/PCodeSchedule*.swift` (sidebar, sheet, ticker).

## Shape

```
Pcode.app sheet / agent tools / `pcode schedules ...`
                  |  every write goes through Python
  $XDG_STATE_HOME/pcode/schedules/<project-key>/<id>.md
                  |                         ^ Swift reads these for the sidebar
  pcode schedules run-due                   short-lived, idempotent
      ^ run by Pcode.app on launch, on wake, and at the next due time
                  |
  one detached follower per due schedule (`pcode schedules run ID --due`)
                  |
  a new host in the project, or a prompt to an existing session
```

## Decisions and why

- **Modelled on board tasks.** Same directory keying (`tasks.project_key`), same
  flat frontmatter plus Markdown body, so the app draws the sidebar with no
  pcode process running. Fixtures in `tests/data/schedule_cases.json` are read
  by both test suites.
- **Only Python writes or computes times.** Tasks have no logic, so both sides
  write them. A schedule has a rule grammar and time arithmetic; the app calls
  the CLI to change one and never works out a next run.
- **A small rule vocabulary, not cron.** every / daily / weekly / once is what a
  form can offer and a model gets right. Cron can be another rule kind later.
- **The app ticks.** Nothing in pcode is always running: hosts idle out, panes
  hibernate, the backend fork server is not a daemon. The app is where
  schedules are made and seen, and it already starts sessions with the
  project's direnv environment. The cost is no runs while it is closed.
  `run-due` is a plain CLI, so a launchd agent can be added without redesign;
  it would need the project environment solved (launchd gives a bare one).
- **Wall-clock UTC, compared per tick.** Host idle tracking uses
  `time.monotonic()`, which stops during macOS sleep; a countdown would drift.
- **Record before dispatch.** `begin()` moves `next_run` on and the file is
  saved before the host starts, so a crash loses a run and never repeats one.
  At-most-once is the right failure for an agent with a shell.
- **One catch-up run.** `next_run()` for `every` stays on the grid of the
  previous due time, so a weekend asleep yields one run and no drift.
- **The follower holds the claim for the whole run.** That one mechanism gives
  overlap skipping (the next tick's follower cannot claim), the wall-clock
  limit, and the final status. A follower that dies leaves `running` with no
  live claim; the next `run-due` marks it failed.
- **Send without attaching.** `gateway.send` attaches as a client, and a turn
  that ends with a client attached is marked seen. The follower uses
  `send_nowait` and polls the host's registry entry, so the run stays unread
  for the app.
- **Existing sessions: wait for idle, then queue.** `send_to_host`'s steering
  mode joins a turn in flight; a scheduled prompt must not.
- **Unattended runs.** Normal project settings plus the time limit; sandbox is
  per schedule. Untrusted launch-time code blocks the run. The stricter
  `RemoteProfile` (env allowlist, request budgets) was considered and left for
  a per-schedule option if it is wanted.
- **Persistence as an injection risk.** A session that read something hostile
  could leave a recurring job behind. Hence: no schedule tools in workers,
  asides, remote-profile hosts, or hosts a schedule started
  (`PCODE_SCHEDULED_RUN`); `created_by` on the file; a notification on creation;
  a cap of ten enabled agent-created schedules per project.

## Traps

- The offline `test` model calls every tool it is given, including
  `start_session`, so a smoke run with `--model test` spawns a second host on
  the default model. Test runs with the scripted host in
  `tests/test_schedules.py` instead.
- `ZoneInfo` with `fold=0` is what makes DST safe: a nonexistent local time
  maps to just after the gap, an ambiguous one to its first occurrence.

## Not done

- A launchd or systemd ticker for runs with the app closed.
- Cron rules; a run-history view; per-schedule spend from the usage ledger.
