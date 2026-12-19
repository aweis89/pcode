# Scheduled prompts

Any pcode session can schedule its own follow-up in plain English ("check back
on this CI run in an hour") or create recurring unattended runs ("every weekday
at 9, check whether CI on main is red and file a task for each failure").
Schedules belong to a project, so every worktree of a repository shares the
same ones.

## Adding a schedule

**By asking any session (or Conductor):**

> Check back on this CI run in an hour and fix anything that failed.

> Every weekday at 9, check whether CI on main is red and open a task for each
> failure.

The agent calls `schedule_create` and reports when the next run is set for.

**In Pcode.app:** choose **New Schedule…** from a project's `…` menu (or
**Schedule a Prompt…** on a specific session) to set the prompt, cadence,
optional model/effort, and worktree isolation. Schedules appear under the
project's **Scheduled** group with controls to run now, pause, edit, or inspect
the last run.

**From a shell:**

```sh
pcode schedules add "Nightly deps" --rule "daily 02:00" -p "Check for outdated dependencies and open a PR."
pcode schedules list
pcode schedules pause 3f9c            # resume, delete, show
pcode schedules run 3f9c              # run it now and wait for the result
```

## Rules

| Rule | Runs |
| --- | --- |
| `every 30m`, `every 2h`, `every 1d` | on that interval from creation (minimum 5 minutes) |
| `daily 09:00` | every day at that local time |
| `weekly mon,wed,fri 09:00` | on those days (`mon-fri` and `weekdays` also work) |
| `once 2027-01-15T09:00` | once at that local time |
| `in 20m` | once, that long from now |

Times are 24-hour local time in the timezone where the schedule was created,
adjusting automatically for daylight saving time. `--max-runs`, `--expires`,
and pausing all stop a schedule without deleting it.

## Follow-ups in an existing session

When you ask a session to "check back on this in an hour" (or use `--session ID`
/ **Schedule a Prompt…** on a session), the scheduled prompt targets that same
session instead of creating a new one. It waits until the session is idle so it
never interrupts active work, and resumes a stopped session first.

Reserve existing-session targeting for one-off follow-ups; recurring schedules
should start fresh sessions so they don't keep re-sending a growing transcript.

For a [tracked work item](work-types.md#wait-for-a-check-without-polling), ask for `work_wait` instead. Its timer runs once and can fire early on `pcode work signal EVENT`. Replace it on the item or delete it to cancel. The usual edit, pause and run-now controls don't apply to work check-ins.

## What an unattended run is

Each recurring run starts an ordinary session: it appears in the sidebar, keeps
its transcript, stays unread until you inspect it, and can be continued like
any other session. By default it gets its own [worktree](workspace.md) so it
cannot disturb your checkout (`--no-worktree` runs in the project directory).

Write unattended prompts to stand on their own: say what to inspect, what to
change, and where to put the output (open a PR, file a task, or report back).

Guardrails on unattended runs:

- If a schedule's previous run is still working when the next slot arrives,
  that slot is skipped (one active run at a time).
- Each turn stops after 60 minutes by default (`--max-minutes`, `0` for none).
- Runs inherit the project's model, tools, and sandbox settings (`--sandbox`
  forces the [shell sandbox](tools.md#write-policy-and-shell-sandbox-opt-in)
  on).
- Projects whose extensions or setup script have not been trusted yet are
  skipped until you trust them.
- Scheduled runs, workers, and side threads cannot create new schedules.
  Agent-created schedules record which session created them, send a
  notification, and are capped at ten per project.

## When runs happen

Pcode.app fires schedules on launch, on Mac wake, and at each due time (nothing
runs while the app is closed or the Mac is asleep). When catching up after
sleep, a schedule that missed multiple slots runs once rather than bursting,
and a one-time schedule more than six hours late is marked missed.

Without Pcode.app running, invoke `pcode schedules run-due --all` every minute
from cron or launchd. Pass the environment your sessions need (provider
credentials and `PATH`), since cron does not inherit your interactive shell.
