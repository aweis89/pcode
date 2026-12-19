# Extending pcode

The fastest way to extend pcode is to ask it. pcode reads the same
[extension guide](https://github.com/aweis89/pcode/blob/master/src/pcode/extension_guide.md)
documented for humans, so prompts like "add a `/standup` command that lists
yesterday's commits" or "block any shell command that force-pushes to main"
produce a working extension file and tell you to run `/reload`.

If you only need to teach the agent what to deliver, when to check back and when to ask you, write a [work type](../work-types.md) in Markdown instead. No extension code is needed.

## Extensions: one Python file

An extension is a single Python file exporting `setup(pcode)`. Put personal
extensions in `~/.config/pcode/extensions/` or commit shared ones in a repo's
`.pcode/extensions/`. Running `/reload` applies changes live without restarting
or dropping your conversation, and a broken extension reports its error while
the session keeps running.

Because extensions sit directly on [Pydantic AI](https://ai.pydantic.dev/),
one file can register:

- Custom tools wrapping internal APIs, ticket trackers, or deploy scripts.
- Tool guardrails that inspect calls before execution, rewrite arguments, or
  reject a call with a `ModelRetry` message the model reads and adapts to.
- Slash commands and standing session instructions.
- Custom sub-agents with their own tools and instructions, which the main agent
  can delegate to just like the built-in worker.

A complete guardrail and slash command example:

```python
"""Refuse to edit secret files and offer a /secrets command to list them."""

from fnmatch import fnmatch

from pydantic_ai import ModelRetry

PROTECTED = (".env", ".env.*", "*.pem", "*.tfvars")
EDIT_TOOLS = {"write_file", "edit_file"}


def setup(pcode):
    def protected(path: str) -> bool:
        name = path.rsplit("/", 1)[-1]
        return any(fnmatch(name, pattern) for pattern in PROTECTED)

    @pcode.hooks.on.before_tool_execute
    async def guard(ctx, *, call, tool_def, args):
        if tool_def.name in EDIT_TOOLS and protected(str(args.get("path", ""))):
            pcode.ui.notify(f"Refused to edit {args['path']}", "warning")
            raise ModelRetry(f"{args['path']} holds secrets; ask the user to edit it.")
        return args

    pcode.instructions("Never write to .env, key, or tfvars files; ask the user instead.")

    pcode.register_command(
        "/secrets",
        "Show which file patterns are write-protected",
        lambda _: pcode.ui.notify("Protected: " + ", ".join(PROTECTED)),
    )
```

### Overriding bundled extensions

Many built-in pcode features are bundled extensions (`conductor`, `manager`,
`reflect`, `plan_mode`, `tasks`, `notify`, `web_research`, `browser`,
`schedules`, and `session_history` are enabled by default; `workflows` and
`ponytail` are opt-in via `/extensions on NAME`; `sandbox` stays loaded and is
toggled with `/sandbox on|off` rather than `/extensions off`). Run
`/extensions` to see every loaded extension and what it contributes, or
`/extensions off NAME` to disable one.

Dropping a file with the same name in `~/.config/pcode/extensions/` or
`.pcode/extensions/` replaces the bundled extension completely, letting you
customize built-in behavior without forking pcode.

Extensions run in-process with your permissions, so a repository's
`.pcode/extensions/` only loads after you trust that repository (see
[trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code)).

## Instructions, skills, and `/reflect`

When you want reusable prompts or repo conventions rather than Python code:

- Put repo instructions in `AGENTS.md` / `CLAUDE.md` (with untracked
  `AGENTS.local.md` for personal notes); see
  [repository instructions](../workspace.md#repository-instructions-agentsmd-claudemd).
- Package reusable workflows as `SKILL.md` files under `.agents/skills/NAME/`
  or `~/.agents/skills/NAME/` to expose them as `/skill:NAME`; see
  [skills as slash commands](../workspace.md#skills-as-slash-commands).
- Run [`/reflect`](../workspace.md#learning-from-a-session-reflect) after a
  session turns up a recurring trap or workflow fix so pcode proposes targeted
  updates to your `AGENTS.md` or skills.

## Settings and keybindings

Themes, syntax styles, vi mode, custom keybindings (`/bind`, see
[keybindings](../keybindings.md)), send mode, and scrollback options live in
`pcode config set` globally or a committed `.pcode/preferences.json` per repo.
See [configuration](../configuration.md).
