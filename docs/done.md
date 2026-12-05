# Defining done

When a turn changes something, the agent ends it with a short verdict:
**done**, **blocked** (it needs you), **waiting** (on CI, a deploy or a
reviewer) or **stuck**, plus a one-line reason. You can tell where each
session stands without reading its summary. On the Pcode.app task board, the
verdict decides the card's column and appears on the card.

"Done" means whatever you define it to mean. Write the definition once per
repository, and back it with checks that pcode runs itself, so a card in
Done was verified rather than just claimed.

## A definition

Put the definition in `.pcode/done.md` in the repository (commit it to share it),
or in `~/.config/pcode/done.md` as your default for every repository:

```markdown
PR merged and deployed to staging.

checks:
- clean-tree
- pr-merged {pr}
- deployed staging {commit}
```

The prose is what the agent aims for. Each line under `checks:` names a check,
followed by its arguments.

## Checks

A check is any executable. pcode looks for it by name in `.pcode/checks/`,
then in `~/.config/pcode/checks/`, and then among the built-ins:

| Built-in | Passes when |
|---|---|
| `clean-tree` | `git status` shows nothing to commit |
| `pushed` | HEAD is on its upstream branch |
| `merged BRANCH` | HEAD is merged into `origin/BRANCH` (or `BRANCH` with no remote) |

When the agent reports done, pcode runs every check:

- **Exit 0** passes.
- **Exit 75** is pending: CI is still running, a deploy is rolling out. The
  verdict becomes **waiting**, and pcode re-runs the checks every minute
  without the model, for up to six hours or until the session closes. When
  they pass, the verdict flips to done.
- **Any other exit** fails. The output goes back to the agent, which keeps
  working. If its third report in a turn still fails, the verdict is
  **stuck**.

The first line a check prints becomes the reason you see.

### Facts: arguments from the agent

A `{name}` placeholder is filled from the *facts* the agent reports with its
verdict, such as the PR it opened or the commit it deployed. A definition
that needs `{pr}` therefore also tells the agent what to report, and a done
verdict without that fact is refused. Facts are passed as separate arguments,
never through a shell.

Checks also get `PCODE_SESSION_ID`, `PCODE_WORKSPACE`, `PCODE_BRANCH` and
`PCODE_HEAD` from pcode itself. Prefer those when a check can work something
out without a fact, and tie each fact back to the session. That way the agent
can't pass in a PR that was merged long ago:

```sh
#!/bin/sh
# .pcode/checks/pr-merged PR
json=$(gh pr view "$1" --json state,headRefName) || exit 1
[ "$(echo "$json" | jq -r .headRefName)" = "$PCODE_BRANCH" ] ||
  { echo "PR $1 is not from this session's branch"; exit 1; }
case "$(echo "$json" | jq -r .state)" in
  MERGED) echo "PR $1 merged" ;;
  OPEN)   echo "PR $1 open, waiting on review"; exit 75 ;;
  *)      echo "PR $1 closed without merging"; exit 1 ;;
esac
```

Checks run with pcode's environment. If a tool such as `gh` gets its token
from direnv, call it as `direnv exec . gh ...` inside the check.

Checks in a repository's `.pcode/checks/` run code someone else wrote, so
they need the same [trust](configuration.md#trusting-a-repositorys-own-code)
as `.pcode/extensions`. In an untrusted repository, only your own checks and
the built-ins run.

## Changing it for one session: `/done`

- `/done` shows the definition in effect and the last verdict.
- `/done + deployed to staging` adds to the default for this session.
- `/done = PR opened, do not merge` replaces it.
- `/done reset` goes back to the default.
- `/done checks` lists the checks available here.
- `/done track` puts this session on the board as a task now; `/done untrack`
  removes a card pcode filed for it and stops filing new ones.

Separate several parts with `;`. A part whose first word names a check is
a check; anything else is prose. For example,
`/done = PR opened; clean-tree`. The agent is told about the change with
your next message. A board task's `done_when:` field works the same way for
that task's session.

## When the agent is asked

Verdicts are only asked for where something reads them: when a definition is
in effect (a `done.md` or `/done`), or when the session works a board task.
Elsewhere the agent doesn't spend a step on them. When they apply, the agent
reports at the end of any turn that changes something, and skips it for
questions and discussion.

A turn counts as changing something when it edits files, runs `git commit`,
`git push`, `git merge`, `gh pr create` or `gh pr merge`, or runs a shell
command or worker whose call changed `git status` or HEAD. pcode compares the
checkout around each such call, so another session writing to the same
checkout between calls doesn't make a read-only turn count. A worker started
in the background, whose edits land after its call returns, isn't seen.

If such a turn tries to end without a verdict, pcode sends the agent back
once to file one. That reminder isn't sent if the turn has already used its
retry, so it never costs you the turn. The next change after a verdict clears
it and reopens a card that the verdict had moved to Done.

## Unfinished work becomes a task

A session you started without a card still lands on the board when its work
isn't done. Where a definition of done is in effect, a turn that changed
something and ends **blocked**, **stuck** or **waiting**, never reports a
verdict (**unreported**), or breaks off (**failed**, **interrupted**) gets a
task bound to the session, titled after it, with the reason as its body. A
done verdict or a chat turn files nothing. A broken-off turn is filed after
half a minute, so a retry or a resend that picks the turn back up isn't
mistaken for a failure.

Each session gets at most one such task: later turns update it, a done
verdict closes it, and more unfinished work reopens it. These cards carry an
**auto** chip. `/done untrack` removes one and keeps the session off the
board until `/done track`.

## On the task board

The **Unfinished** column, between Running and Inbox, holds every task whose
session's last working turn ended without a done, whether you started it from
a card or pcode filed it. It doubles as the "not done" list. Each card shows
why (**Blocked**, **Stuck**, **Failed**, **Interrupted**, **Unreported**) and
the verdict's one line; Blocked shows what the agent needs from you and counts
toward "needs you". **Pending** cards are still being re-checked, so they sit
at the bottom; one whose session is closed is marked **stale**, since nothing
re-checks it until you open the session again.

From there a card moves on its own: resuming the session puts it in Running, a
done verdict in Done (with a seal when checks verified it; with no checks the
agent's claim is enough). Moving it to Backlog unbinds it from the session,
and the session files no new card for it. Archiving the session archives its
tasks too, and restoring the session brings them back.

Inbox is for sessions to read and those waiting on your input; a session
waiting on you shows there even with an unfinished verdict. The verdict is
also kept in the session's `done.json`.
