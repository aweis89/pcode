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

Suppose a turn edited files or ran `git commit`, `git push`, `git merge`,
`gh pr create` or `gh pr merge`, but tries to end without a verdict. pcode
sends the agent back once to file one. That reminder isn't sent if the turn
has already used its retry, so it never costs you the turn. Changes made only
through delegated workers, or by commands such as `git rebase`, don't
trigger the reminder. The next change after a verdict clears it and reopens
a card that the verdict had moved to Done.

## On the task board

For a session started from a card, the verdict appears on the card:

- **done**: the card moves to Done. A seal marks it as verified by checks.
  With no checks defined, the agent's own claim is enough.
- **blocked**: Inbox, showing what the agent needs from you.
- **stuck**: Inbox, with the reason.
- **waiting**: Inbox as **Pending**, at the bottom, until the re-check
  settles it.

A session that is waiting on your input or whose turn failed still shows that
first. The verdict is also kept in the session's `done.json`.
