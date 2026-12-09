# Scheduled prompts

A schedule runs a prompt on a timetable: every few hours, every weekday
morning, or once at a set time. Each run starts a new session in the project
with that prompt, as if you had opened one and typed it. Use it for work that
recurs, such as triaging overnight CI failures, checking for dependency
updates, or writing a weekly summary of merged changes.

A schedule belongs to a project, so every worktree of a repository sees the
same ones.

## Adding one

**In Pcode.app.** Open a project's `…` menu (or right-click it) in the
sidebar and choose **New Schedule…**. Fill in the prompt, how often it repeats,
and optionally a model and thinking effort, an end date, and whether each run
gets its own worktree. Schedules appear in a **Scheduled** group under the
project, showing when each runs next and how its last run went. A row's menu
has **Run Now**, **Edit**, **Pause** / **Resume**, **Open Last Run**, and **Delete**.

**By asking.** Any session can create one:

> Every weekday at 9, check whether CI on main is red and open a task for each
> failure.

The agent uses `schedule_create` and tells you the time it worked out for the
next run. The Conductor can do the same for any project.

**From a shell.**

```sh
pcode schedules add "Nightly deps" --rule "daily 02:00" -p "Check for outdated dependencies and open a PR."
pcode schedules list
pcode schedules pause 3f9c            # resume, delete, show
pcode schedules run 3f9c              # run it now and wait for the result
```

## Rules

| Rule | Runs |
| --- | --- |
| `every 30m`, `every 2h`, `every 1d` | on that interval, counted from when it was created. Five minutes is the shortest. |
| `daily 09:00` | every day at that local time |
| `weekly mon,wed,fri 09:00` | on those days; `mon-fri` and `weekdays` work too |
| `once 2026-12-07T09:00` | one time |
| `in 20m` | one time, that long from now |

Times are local and 24-hour. A schedule remembers the time zone it was created
in and follows its daylight saving changes: a daily 02:30 still runs once on
the night that hour is skipped, and once on the night it happens twice.

`--max-runs`, `--expires` (a date or a time) and pausing all stop a schedule
without deleting it.

## What a run is

A run is an ordinary session. It shows in the sidebar, keeps its transcript,
can be attached to and continued, and is unread until you look at it. By
default it gets its own [worktree](workspace.md), so runs do not disturb your
checkout or each other; `--no-worktree` runs in the project directory instead.

Nobody is watching a run, so write the prompt to stand on its own: say what to
look at, what to change, and what to do with the result (open a pull request,
file a task, or just report).

A few rules keep unattended runs in check:

- **One at a time.** If a schedule's previous run is still working when the
  next is due, that slot is skipped.
- **A time limit.** A run's turn is stopped after 60 minutes
  (`--max-minutes`, 0 for none).
- **Normal settings.** A run uses the project's usual model, tools and
  sandbox setting. `--sandbox` forces the [shell sandbox](tools.md) on for a
  schedule's runs.
- **Trusted projects only.** A project whose extensions or setup script you
  have not trusted yet is not run; the schedule shows why.
- **No schedules from schedules.** A session that a schedule started cannot
  create schedules, and neither can workers or side questions. Schedules an
  agent creates are marked with the session that made them, raise a
  notification, and are capped at ten per project.

## Sending to an existing session

A schedule can send its prompt to one existing session instead of starting a
new one each time: **Schedule a Prompt…** in a session's menu, `--session ID`,
or asking a session to "check back on this in an hour". The prompt waits until
that session is idle and then runs as its own turn; it never interrupts a turn
in progress. A stopped session is resumed first.

This suits one-off follow-ups. For anything recurring, prefer new sessions:
each run against an old session sends its whole conversation again.

## When runs happen

Pcode.app fires schedules. It checks on launch, when the Mac wakes, and at each
due time. Nothing runs while the app is closed or the Mac is asleep.

When it catches up afterwards, a schedule that missed several slots runs once,
not once per missed slot. A one-time schedule found more than six hours late is
marked missed instead of run.

Without the app, something else has to tick. `pcode schedules run-due --all`
starts whatever is due in every project and returns at once, so a cron job or a
launchd agent can call it every minute. Give that job the environment your
sessions need (provider credentials, `PATH`), since it does not get your
shell's.
