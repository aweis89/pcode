"""Write roots for the file tools and an OS sandbox around the model's shell.

Always loaded as a bundled extension; per-session enforcement is controlled by
`sandbox.is_enabled()` (toggled live with `/sandbox on|off`, `--sandbox` /
`--no-sandbox`, or the composer toolbar pill). The policy lives in
`pcode.sandbox`: writes only under the repository, temp, cache and package
dirs, and paths you grant; reads anywhere except credential files.
`/allow-writes PATH` grants a directory or file for this session,
`/allow-writes --project PATH` persistently for this project,
`/allow-writes --global PATH` for every session (all saved in `sandbox.json`
beside preferences.json), and `/allow-writes` alone shows the policy.
"""

import asyncio
import os
import signal
from pathlib import Path

from pydantic_ai import ModelRetry, RunContext

from pcode import direnv_env, sandbox
from pcode.jobs import COMMAND_SANDBOX

# `save_file` and `upload_file` are the browser's: one writes what a page
# serves, the other hands local files to a page.
WRITE_TOOLS = sandbox.WRITE_TOOLS
READ_TOOLS = sandbox.READ_TOOLS
MAX_UNSANDBOXED_OUTPUT = 32_000

INSTRUCTIONS = (
    "File writes and shell commands run under a write policy: the workspace's "
    "repository, temp, cache and package directories, and paths the user "
    "granted are writable; pcode's config, `.pcode/` and `.git/hooks/` are not; credential "
    "files are unreadable. A refused write fails with a message or "
    "'Operation not permitted'. Do not work around it; ask the user to run "
    "`/allow-writes [--project|--global] PATH` when a task needs another location, "
    "or call `run_unsandboxed` with a brief reason when a command genuinely cannot "
    "run inside the OS sandbox (for example Docker, codesigning, or Keychain access)."
)

READ_ONLY_INSTRUCTIONS = (
    "The user is comparing models: other sessions are answering the same prompt, and you "
    "can't see their answers unless the user sends them. This session is read-only. Read, "
    "search and run commands freely, but the project can't be changed (only temp and cache "
    "directories are writable), and tools that act outside this session, such as MCP servers, "
    "are refused. When asked for a change, describe it or show the code instead."
)


def setup(pcode) -> None:
    workspace = Path(pcode.workspace)
    base = sandbox.base_roots(workspace)

    def policy() -> sandbox.Policy:
        """Rebuilt per call, so edits to sandbox.json and new grants apply at once."""
        config = sandbox.load_config()
        grants = [*sandbox.project_grants(workspace, config=config), *sandbox.SESSION_GRANTS]
        return sandbox.Policy.build(base, config=config, grants=grants)

    def enforced(load):
        # A broken config blocks the call rather than dropping the policy.
        try:
            return load()
        except ValueError as error:
            raise ModelRetry(
                f"The sandbox policy is invalid ({error}); ask the user to fix it."
            ) from error

    @pcode.hooks.on.before_tool_execute
    async def guard_files(ctx, *, call, tool_def, args):
        if not sandbox.is_enabled():
            return args
        name = tool_def.name
        if refusal := sandbox.read_only_refusal(name):
            raise ModelRetry(refusal)
        if name not in WRITE_TOOLS and name not in READ_TOOLS:
            return args
        paths = args.get("paths")
        raws = [str(p) for p in paths] if isinstance(paths, list) else [args.get("path") or "."]
        current = enforced(policy)
        for raw in raws:
            check(name, str(raw), current)
        return args

    def check(name: str, raw: str, current: sandbox.Policy) -> None:
        target = sandbox.tool_target(raw, workspace)
        if name in WRITE_TOOLS and not current.can_write(target):
            if sandbox.READ_ONLY:
                raise ModelRetry(sandbox.READ_ONLY_REASON)
            pcode.ui.notify(f"Blocked write to {target}", "warning")
            if current.guards(target):
                reason = f"{raw} is in a protected location."
            else:
                reason = f"{raw} is outside the writable paths. {current.explain()}"
            raise ModelRetry(
                f"{reason} If this write is intended, ask the user to run `/allow-writes <path>`."
            )
        if not current.can_read(target):
            pcode.ui.notify(f"Blocked read of {target}", "warning")
            raise ModelRetry(f"{raw} holds credentials and is not readable.")

    @pcode.hooks.on.tool_execute
    async def sandbox_shell(ctx, *, call, tool_def, args, handler):
        if tool_def.name != "shell" or not sandbox.is_enabled():
            return await handler(args)
        config = enforced(sandbox.load_config)
        if not sandbox.shell_sandboxed(config):
            return await handler(args)
        if sandbox.backend() is None:
            raise ModelRetry(
                "Shell commands are disabled: no OS sandbox is available "
                "(sandbox-exec on macOS, bwrap on Linux). Tell the user."
            )
        current = enforced(policy)
        token = COMMAND_SANDBOX.set(lambda directory: sandbox.command_prefix(current, directory))
        asking = direnv_env.CONFIRM.set(pcode.ui.confirm)
        try:
            return await handler(args)
        finally:
            direnv_env.CONFIRM.reset(asking)
            COMMAND_SANDBOX.reset(token)

    def allow_writes(argument: str) -> None:
        text = argument.strip()
        if text and sandbox.READ_ONLY:
            raise ValueError(sandbox.READ_ONLY_REASON)
        scope = "session"
        if text == "--global" or text.startswith("--global "):
            scope = "global"
            text = text.removeprefix("--global").strip()
        elif text == "--project" or text.startswith("--project "):
            scope = "project"
            text = text.removeprefix("--project").strip()
        if text.startswith("--"):
            raise ValueError("Usage: /allow-writes [--project | --global] PATH")
        if not text:
            if scope != "session":
                raise ValueError("Usage: /allow-writes [--project | --global] PATH")
            pcode.ui.notify(_summary(policy()))
            return
        # The rest is one path, spaces included.
        path = sandbox.real(text, workspace)
        if not path.exists():
            raise ValueError(f"{path} does not exist.")
        if scope == "global":
            sandbox.add_global_grant(path)
            where = "every session"
        elif scope == "project":
            sandbox.add_project_grant(workspace, path)
            where = "this project"
        else:
            if path not in sandbox.SESSION_GRANTS:
                sandbox.SESSION_GRANTS.append(path)
            where = "this session"
        pcode.ui.notify(f"Writable for {where}: {path}")

    confirm_lock = asyncio.Lock()

    def _kill_process_group(process: asyncio.subprocess.Process) -> None:
        if process.returncode is not None:
            return
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError:
            process.kill()

    async def _read_capped(stream: asyncio.StreamReader, limit: int) -> tuple[bytes, bool]:
        chunks: list[bytes] = []
        total = 0
        truncated = False
        while True:
            chunk = await stream.read(4096)
            if not chunk:
                break
            if total < limit:
                take = min(len(chunk), limit - total)
                chunks.append(chunk[:take])
                total += take
                if take < len(chunk):
                    truncated = True
            else:
                truncated = True
        return b"".join(chunks), truncated

    async def run_unsandboxed(
        ctx: RunContext,
        command: str,
        reason: str,
        cwd: str | None = None,
        timeout: int = 120,
    ) -> str:
        """Ask the user for one-time permission to run a shell command outside the sandbox.

        Use only when a command genuinely cannot run inside the OS sandbox (for
        example Docker, codesigning, Homebrew, or Keychain access). For ordinary
        filesystem writes outside the repo, ask the user to run `/allow-writes`.
        """
        if sandbox.is_locked():
            raise ModelRetry("Unsandboxed commands are disabled in remote sessions.")
        if getattr(getattr(ctx, "agent", None), "name", None) == "worker":
            raise ModelRetry(
                "Sub-agents cannot request unsandboxed commands; ask the parent agent."
            )
        if not sandbox.is_enabled():
            return "Sandbox is off for this session; run this command with the regular shell tool."
        directory = sandbox.real(cwd, workspace) if cwd else workspace
        if not directory.is_dir():
            raise ModelRetry(f"Working directory does not exist: {directory}")
        async with confirm_lock:
            approved = await pcode.ui.confirm(
                title="Run command outside sandbox?",
                message=reason,
                code=command,
                detail=f"Directory: {directory}",
                allow_label="Run once",
                deny_label="Deny",
            )
        if not approved:
            raise ModelRetry(
                "The user declined running this command outside the sandbox. "
                "Stay within the sandbox or ask the user to run it manually with `!command`."
            )
        pcode.ui.notify(f"Running outside sandbox: {command}", "info")
        from pcode.profile_secrets import command_env, withheld_names

        env, note = await direnv_env.command_env(
            directory, command_env(), root=workspace, confirm=pcode.ui.confirm
        )
        # Again: an `.envrc` may have set what these commands must not see.
        env = command_env(env, extra_denied=withheld_names(env))
        process = await asyncio.create_subprocess_shell(
            command,
            cwd=str(directory),
            # What the shell tool's commands see: no LLM keys or hidden profile secrets.
            env=env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )
        capped = max(1, min(int(timeout), 600))
        try:
            assert process.stdout is not None
            raw, truncated = await asyncio.wait_for(
                _read_capped(process.stdout, MAX_UNSANDBOXED_OUTPUT),
                timeout=capped,
            )
            await asyncio.wait_for(process.wait(), timeout=5)
        except TimeoutError:
            _kill_process_group(process)
            await process.wait()
            return f"Command timed out after {capped}s."
        except BaseException:
            _kill_process_group(process)
            await process.wait()
            raise
        output = raw.decode("utf-8", errors="replace")
        if truncated:
            output += "\n… (output truncated)"
        code = process.returncode
        return f"Exit code: {code}\n{output}" if output else f"Exit code: {code}"

    def _summary(current: sandbox.Policy) -> str:
        shell = sandbox.backend() or "unavailable, shell disabled"
        if not sandbox.shell_sandboxed(sandbox.load_config()):
            shell = "off (sandbox.json)"
        state = "on" if sandbox.is_enabled() else "off"
        if sandbox.is_locked():
            state = "on (locked by remote profile)"
        elif sandbox.READ_ONLY:
            state = "read-only (comparing models)"
        lines = [
            f"Sandbox: {state} (default: {'on' if sandbox.default_enabled() else 'off'})",
            "Writable:",
            *(f"  {root}" for root in current.write),
            "Read-only inside those: "
            + ", ".join([*map(str, current.protected), ".pcode/", ".git/hooks/"]),
            "Unreadable:",
            *(f"  {pattern}" for pattern in current.deny_read),
            f"Shell sandbox: {shell}",
            f"Config: {sandbox.config_path()}",
        ]
        return "\n".join(lines)

    if sandbox.READ_ONLY:
        pcode.instructions(READ_ONLY_INSTRUCTIONS)
    elif sandbox.is_enabled():
        pcode.instructions(INSTRUCTIONS)
    if not pcode.is_worker and not sandbox.is_locked():
        pcode.tool(run_unsandboxed)
    pcode.register_command(
        "/allow-writes",
        "Allow writes to a path: this session, --project for this repo, or --global for all",
        allow_writes,
        arguments=("--project", "--global"),
        argument_descriptions={
            "--project": "Save persistently for this repository",
            "--global": "Save persistently for every session",
        },
        free_arguments=True,
        complete_paths=True,
    )
