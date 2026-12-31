# Working in a repository

## Repository instructions (`AGENTS.md` / `CLAUDE.md`)

The main agent and workers always load the workspace's `CLAUDE.md` and `AGENTS.md`, plus optional personal overrides (`CLAUDE.local.md` / `AGENTS.local.md`, kept out of Git via `.gitignore` or `.git/info/exclude`). Two settings control ancestor and subdirectory discovery (restart to apply):

```sh
pcode config set repo_context_walk_up off       # Only workspace-local files
pcode config set repo_context_walk_up on        # Inherit ancestors too (default)
pcode config set repo_context_nested pointer    # Notify agent of nested files
pcode config set repo_context_nested contents   # Inject nested file contents
pcode config set repo_context_nested off        # Disable nested discovery (default)
```

- **Parent layering (`repo_context_walk_up`):** walks broadest-first from your home directory (or filesystem root outside home) down to the workspace without stopping at `.git`, loading `CLAUDE.md`, `AGENTS.md`, then `.local.md` overrides in each directory. Because it crosses `.git`, you can layer personal and org-wide conventions cleanly:

  ```text
  ~/AGENTS.md                  # global preferences across every repo
  ~/work/AGENTS.md             # org conventions, service map, shared state
  ~/work/api/AGENTS.md         # repo instructions (committed)
  ~/work/api/AGENTS.local.md   # personal overrides (untracked)
  ```

  In a linked worktree nested under the main checkout, the branch's `AGENTS.md` and `CLAUDE.md` replace their same-named main checkout copies, even when the contents differ. Main-only files and `.local.md` overrides still load. `/status` lists loaded files.
- **Untrusted folders:** until you run `/trust yes`, the folder's own instruction files are only pointed out to the agent, and files in directories between it and your home directory are background information, not rules. Files directly in your home directory, such as `~/AGENTS.md`, are your own, so parent layering loads them as instructions whether or not the folder is trusted. A symlink there that leads out of your home directory's top level, such as into a dotfiles repo, is skipped, so use a real file.
- **Subdirectories (`repo_context_nested`):** after the agent reads, lists, or greps inside a subdirectory, `pointer` notes any instruction file there and `contents` injects its text (surfaced once per directory per turn).

The agent is also given a paths-only list of `.claude`, `.agents`, `.codex`, and `.grok` asset files in the workspace (nothing is read and no hooks run).

## Ponytail (opt-in)

`/extensions on ponytail` adds the [ponytail](https://github.com/DietrichGebert/ponytail) minimal-diff discipline ruleset to the main session's instructions (sub-agents do not inherit it). Use `/ponytail lite|full|ultra|off|status` to dial intensity (`full` is the default); the setting persists in `~/.config/ponytail/config.json` (overridable via `PONYTAIL_DEFAULT_MODE`) and applies on reload.

## Memory shared between sessions (`/memory`)

An agent that loses twenty minutes to a misleading error message knows better next time, but the next session doesn't. Memory passes the lesson on: agents save short notes about traps they hit, and later sessions start with the ones that apply to them. They get the full text while it fits in about 1,000 tokens; past that, the newest stay whole and the rest are listed by title, for the agent to look up when it needs one.

Use [`AGENTS.md`](#repository-instructions-agentsmd-claudemd) for rules you want followed. Memory is what agents noticed, so sessions treat it as background that may be wrong.

| Where it applies | Who sees it |
| --- | --- |
| **Project** | Every session in the repository, in any worktree |
| **Global** | Every session on this computer |

Nothing an agent saves is used until you approve it, unless you change **When agents save** (below). A request never holds up the agent, which files it and carries on. In Pcode.app a **Memory** button appears in the title bar while something is waiting, and lights up when the session on screen is the one asking. In the terminal the request is printed with the command that approves it. Subagents, scheduled runs and folders you haven't trusted can only request, whatever the setting.

```text
/memory                 # what applies here, and what is waiting
/memory approve ID      # or decline ID
/memory undo ID         # take back the last change to an entry, a deletion included
/memory delete ID
/memory add TEXT        # save a project note yourself
```

In the app, **Settings > Memory** (or **Show Memory** in the ⌘K palette) lists everything on this Mac, to search, edit or delete, with **Undo** for the last change. If you use several profiles, each group says which ones read it. **Open Session** goes back to the conversation that saved an entry.

Not sure a memory is right, or worth keeping? **Ask About This**, on a request or a saved entry, opens a [side thread](side-questions.md) on the session that filed it, with the memory quoted above the input. That agent was there, so it can say what happened, and your question stays out of the main conversation. If the session is gone, a new one opens in the memory's project with the same quote. Requests keep waiting in the title bar, ready to approve or decline once you have the answer. When several requests pile up, **Review with Agent** asks [Conductor](app/conductor.md) to check them against saved lessons, source sessions, and the repository, decline clearly stale or duplicate ones, and summarize the rest for you to confirm.

Outside a session, `pcode memory` takes the same commands; it refuses them in a shell command an agent runs, so an agent can't approve its own request that way.

Each [profile](app/settings.md#profiles-isolated-logins-secrets-and-mcp-per-folder) has two settings under **Settings > Memory**:

- **Global memory** is shared by all profiles unless you give one its own. That profile then neither sees nor adds to the shared one, which suits work you keep separate, such as a client's.
- **When agents save** is *Always ask* by default. *Ask before global ones* saves project notes right away, with an undo, and *Save without asking* does that for global ones too.

Entries are plain Markdown files under `~/.local/state/pcode/memory/`, never inside your repository. Notes that look like credentials or like instructions aimed at a model are refused, and left out if they turn up in the folder another way. The check is pattern matching, and an agent with an unrestricted shell could still write these files itself, so glance at what gets saved. Earlier versions stay in `.history` for undo, so to erase something completely, delete it there too. To turn memory off, run `/extensions off memory`.

## Learning from a session (`/reflect`)

When a session hits friction before succeeding, `/reflect` mines what happened and proposes exact diffs to your instructions, skills, or extensions so future sessions avoid the same mistake:

```text
/reflect
/reflect the tmux test that kept timing out
/reflect --project            # search across this repo's saved sessions & worktrees
/reflect --all the tmux tests # search across every project on this machine
```

- Looks for failed-then-fixed patterns and repeated mistakes, proposing the cheapest concrete change (or deleting a false/stale rule). Nothing changes until you approve, and "nothing worth changing" is a valid outcome.
- `--project` and `--all` use [session recall](sessions.md#recalling-earlier-sessions) to weigh recurring failures and verify whether past lessons actually stuck. With `--all`, user-scope edits require evidence across multiple projects and never leak project-specific paths or quotes.
- Prefers a focused skill or hook over bloating always-on instructions, respects generated files (like chezmoi sources), and routes by scope:

| Scope | Instructions | Skills | Extensions |
| --- | --- | --- | --- |
| User | `~/CLAUDE.md` / `~/AGENTS.md` | Outside-workspace `skill_dirs` (default `~/.agents/skills`) | `~/.config/pcode/extensions/` |
| Project | Workspace `CLAUDE.md` / `AGENTS.md` | `.agents/skills` (or active `.claude`/`.codex`/`.grok` dir) | `.pcode/extensions/` |

- Records every proposal (including declined ones) in `~/.local/state/pcode/reflect/lessons.md` so later reflections don't repeat rejected ideas and escalate lessons that didn't stick.

## Reusable work types

Put a `WORK.md` in `.agents/work-types/<slug>/` to describe an outcome, when to ask for input and what to deliver. Run `/work` to see what this checkout provides. See [Work Types](work-types.md) for examples, personal defaults and how overrides work across worktrees.

## Skills as slash commands

Every `SKILL.md` under the workspace's `.claude`, `.agents`, `.codex`, and `.grok` directories, as well as under `skill_dirs` (default `~/.agents/skills:.agents/skills`), becomes a slash command named after its directory:

```text
/skill:cache-report check the last session
```

Running it sends the model that `SKILL.md` along with your trailing text and the skill's folder, so it can open any other files the skill mentions. The transcript keeps the command as you typed it, followed by a **Skill** row you can expand to read what was sent. Nothing in a skill is loaded until you invoke it, keeping prompt overhead tiny.

```sh
pcode config set skill_dirs '~/.agents/skills:/opt/team/skills'  # ':'-separated; workspace wins on name collisions
pcode config set skill_commands prefix|bare|both|off             # '/skill:NAME' (default), '/NAME', both, or off
```

pcode comes with one skill, `/skill:design-system`. It reads your project's real styling and writes a short `DESIGN.md` with its colors, type, spacing and components. After that, mockups you ask for use those instead of a generic look, without the agent reading your components again each time. A skill of your own with the same name replaces it.

Built-in commands take precedence over bare skill names. Restart after adding skills or changing settings; `/status` lists registered skills.

### MCP servers a skill needs

A skill can declare required [MCP servers](mcp.md) in its frontmatter `metadata` (ignored by other clients):

```yaml
---
name: triage-incident
description: Triage an open incident from PagerDuty and Sentry.
metadata:
  pcode-mcp-servers: pagerduty, sentry
---
```

Invoking `/skill:triage-incident` automatically enables each listed server from `mcp.json` (opening OAuth sign-in if needed) before sending the skill's prompt. Servers cannot change mid-turn, so running the skill while a turn is active prints the `/mcp enable` commands instead. This runs only via the slash command, not when the model reads `SKILL.md` on its own.

## One git worktree per session

Running multiple sessions in one checkout causes collisions. Give each session its own `.worktrees/pcode-*` git worktree so file tools, the shell, instructions, and saved state all stay isolated:

```sh
pcode --worktree                      # .worktrees/pcode-<session-id-prefix>
pcode --worktree fix-thing            # .worktrees/pcode-fix-thing
pcode config project set worktree on  # default for this repo (.pcode/preferences.json)
pcode config set worktree on          # default for every git repo
pcode --no-worktree                   # stay in current checkout this once
```

`.worktrees/` is added to `.git/info/exclude` (never touching `.gitignore`). New worktrees branch from the main checkout's current branch as its remote has it now: pcode fetches that one branch first, so a session never starts from last week's code because nobody pulled. The main checkout itself isn't touched. If the branch has commits you haven't pushed, the worktree starts from your local copy instead, and offline it starts from what was fetched last. Launching inside an existing worktree, outside git, or with `--continue` does not create another worktree.

**Setup hooks:** after checkout, pcode runs optional setup scripts inside the new worktree with `PCODE_MAIN`, `PCODE_WORKTREE`, and `PCODE_BRANCH` set (a non-zero exit aborts launch and cleans up):

| Script | Runs |
| --- | --- |
| `~/.config/pcode/worktree-setup` | Always (for shared tasks like `direnv allow` or copying `.envrc`) |
| `<repo>/.pcode/worktree-setup` | Only in [trusted repositories](configuration.md#trusting-a-repositorys-own-code) |

**Commands inside a session:**

- `/worktree` shows branch status and unmerged commits.
- `/worktree merge` merges the main branch into the worktree (so conflicts resolve there, never in mainline) and fast-forwards main. Works mid-turn on committed work; refuses uncommitted changes.
- `/worktree resolve` asks the model to resolve merge conflicts, run tests, and commit the merge.
- `/worktree finish` merges, removes the worktree and branch, and exits.
- `/worktree remove` deletes a clean, merged worktree directory (keeping its branch).
- `/worktree list` lists all worktrees (including isolated worker tasks).
- `/worktree clean` removes every other clean, fully merged, unlocked worktree and its branch. Work counts as merged once it is in the main branch locally or on its remote as last fetched, squash merges included (their branches are kept).

Workers still share the session's worktree unless `worker_isolation` is also `on`; see [Worker worktrees](tools.md#worker-worktrees).

**Cleanup on exit** (applies to `pcode-` worktrees; never pushes, and skipped if another [copied session](sessions.md#continuing-a-session-that-is-open-elsewhere) is still using the same worktree):

| State on exit | What happens |
| --- | --- |
| Untouched (clean, nothing unmerged) | Removed with its branch automatically (sessions with turns repoint to main checkout for `pcode -c`) |
| Committed but unmerged | Follows `worktree_exit`: `ask` (default), `merge` (silent), or `keep`. Conflicts always keep the worktree and print the resume command |
| Uncommitted changes | Always kept with the resume command; pcode never auto-commits |

In Pcode.app, sleeping panes remove untouched worktrees and recreate them fresh from main when woken; worktrees with changes are always preserved.

If a session's worktree disappears some other way (an `rm -rf`, or a `git worktree remove` in another terminal), Pcode recreates it at the same path and carries on, even in the middle of a turn. If only the folder was deleted, its commits come back, and so do files you had staged with `git add`. If git has forgotten the worktree too, it comes back on the session's own branch when that still exists. Other uncommitted files can't be recovered or accounted for, so the model is told to check for them whenever some may be missing, and you see a short "Worktree recreated" note. You get a warning only when something needs you, such as a commit that isn't on the branch, files moved aside, or a setup that failed.
