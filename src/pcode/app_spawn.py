"""`pcode --host --spawn-only`: start a session host for Pcode.app, and say where it is.

Pcode.app's native composer talks to the session host over its socket, so a
pane has no terminal to run `pcode --host` on. The app runs this instead, from
the same login-shell environment a pane's terminal would get, so the host
inherits it (direnv credentials, `PATH`). It prints one JSON line on stdout and
exits; the host keeps running in its own session:

    {"id": ..., "socket": ..., "log": ..., "pid": ..., "existing": false}

`existing` is true when `-c SESSION` named a session a host already holds:
then nothing is spawned and the app attaches to that host.

Project trust is asked by the app, not here, since nobody reads this process's
stdin. With `--spawn-only` (or `=ask`) a repository whose launch-time code is
not yet trusted gets `{"trust": {"key": ..., "code": [...]}}` back and nothing
is started; the app asks, then runs again with `=trust` (record trust, then
spawn) or `=skip` (spawn with that code skipped for this launch).

Failures print `{"error": message}` and exit 1.
"""

import argparse
import json
import sys
from pathlib import Path

SPAWN_MODES = ("ask", "trust", "skip")


def _emit(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload) + "\n")
    sys.stdout.flush()


def spawn_only(args: argparse.Namespace) -> int:
    """Run `--spawn-only` for parsed `args`; returns the exit status."""
    try:
        _emit(spawn_for_app(args))
    except (LookupError, OSError, ValueError) as error:
        from pcode.error_report import error_message

        _emit({"error": error_message(error)})
        return 1
    return 0


def spawn_for_app(args: argparse.Namespace) -> dict:
    """Spawn (or find) the host for the pane `args` describe, as `_run_hosted` would."""
    from pcode import worktree
    from pcode.app import _resumed_workspace, _running_host
    from pcode.host_protocol import socket_path
    from pcode.preferences import load_preferences, rejected_project_keys, set_project_root
    from pcode.profiles import apply_profile_env
    from pcode.project_trust import is_trusted, project_code, prompt_trust, trust, trust_key
    from pcode.remote import app_host_id, spawn_host
    from pcode.sessions import SessionError, read_info, resolve_session
    from pcode.tasks import TaskStore

    mode = args.spawn_only or "ask"
    conductor = bool(getattr(args, "conductor", False))
    desired_profile_id = ""
    if conductor:
        from pcode.conductor_tools import conductor_state_dir
        from pcode.profiles import DEFAULT_PROFILE_ID

        chosen_profile = (load_preferences().get("conductor_profile") or "").strip()
        resolved_profile = apply_profile_env(profile_id=chosen_profile or DEFAULT_PROFILE_ID)
        desired_profile_id = getattr(getattr(resolved_profile, "profile", None), "id", "") or (
            chosen_profile or DEFAULT_PROFILE_ID
        )
        workspace = (args.workspace or conductor_state_dir(desired_profile_id)).resolve()
        workspace.mkdir(mode=0o700, parents=True, exist_ok=True)
    else:
        workspace = (args.workspace or Path.cwd()).resolve()
    resume, saved_model = None, None
    if getattr(args, "task", None) and (args.resume or args.fork):
        raise ValueError("--task cannot be combined with --continue or --fork.")
    if args.resume:
        if not args.fork:
            running = _running_host(
                args.resume, args.session_dir, workspace, include_conductor=conductor
            )
            if running is not None:
                if conductor:
                    same_workspace = False
                    try:
                        same_workspace = Path(running.workspace).resolve() == workspace
                    except OSError:
                        same_workspace = False
                    if not running.conductor or not same_workspace:
                        # Never touch or attach to a non-Conductor host or another profile's host.
                        running = None
                    elif (
                        desired_profile_id
                        and (running.profile_id or "").upper() != desired_profile_id.upper()
                    ):
                        import asyncio

                        from pcode.remote import HostError, stop_entry
                        from pcode.rpc import RemoteError

                        try:
                            asyncio.run(stop_entry(running, keep_worktree=True))
                        except HostError, RemoteError, OSError:
                            pass
                        running = None
                if running is not None:
                    return {
                        "id": running.id,
                        "socket": str(socket_path(running.id)),
                        "log": running.log or "",
                        "pid": running.pid,
                        "existing": True,
                    }
        try:
            path = resolve_session(args.resume, args.session_dir, workspace)
        except SessionError:
            if not conductor:
                raise
            # A deleted Conductor session should start fresh rather than wedging the overlay.
            path = None
        if path is not None:
            info = read_info(path)
            if conductor and Path(info.workspace).resolve() != workspace:
                # Never resume a Conductor session belonging to another profile.
                path = None
            else:
                workspace = _resumed_workspace(info, args.workspace).resolve()
                resume, saved_model = path.name, info.model
    if not workspace.is_dir():
        raise SessionError(f"Workspace {workspace} is not an existing directory.")
    if not conductor:
        set_project_root(workspace)
        apply_profile_env(workspace)
        if rejected := rejected_project_keys():
            print(
                f"pcode: ignoring user-only settings in .pcode/preferences.json: "
                f"{', '.join(rejected)} (set them with `pcode config set`)",
                file=sys.stderr,
            )
        code = project_code(workspace)
        if code and not is_trusted(workspace):
            if mode == "ask":
                return {"trust": {"key": str(trust_key(workspace)), "code": [str(p) for p in code]}}
            if mode == "trust":
                trust(workspace)
            else:
                prompt_trust(workspace, ask=None)  # Notes on stderr that the code is skipped.
    claimed_task = None
    task_store = None
    worktree_arg = None if conductor else args.worktree
    if not conductor and getattr(args, "task", None):
        task_store = TaskStore(workspace)
        claimed_task = task_store.claim(args.task)
        if not args.model and claimed_task.model:
            args.model = claimed_task.model
        if worktree_arg is None and not args.no_worktree and worktree.main_checkout(workspace):
            worktree_arg = True
    from pcode.preferences import default_startup_model

    prefs = load_preferences()
    if conductor:
        model = saved_model or args.model or prefs.get("conductor_model") or prefs.get("model")
    else:
        model = saved_model or args.model or default_startup_model(prefs)
    try:
        spawn_kwargs = {
            "identity": app_host_id(),
            "model": model,
            "workspace": workspace,
            "resume": resume,
            "session_dir": args.session_dir,
            "no_save": args.no_save,
            "worktree": worktree_arg,
            "no_worktree": True if conductor else args.no_worktree,
            # Conductor has file and shell tools too, so it follows the same
            # sandbox default as any session.
            "sandbox": True if args.sandbox else (False if args.no_sandbox else None),
            "fork": args.fork,
            "fork_turn": args.fork_turn,
            "fork_keep_turn": getattr(args, "fork_keep_turn", False),
            "conductor": conductor,
        }
        if claimed_task is not None:
            spawn_kwargs["task_id"] = claimed_task.id
        identity, process, log = spawn_host(**spawn_kwargs)
    except BaseException:
        if task_store is not None and claimed_task is not None:
            task_store.release_claim(claimed_task.id)
        raise
    if task_store is not None and claimed_task is not None:
        task_store.update_claim(claimed_task.id, owner_pid=process.pid, host_id=identity)
    return {
        "id": identity,
        "socket": str(socket_path(identity)),
        "log": str(log),
        "pid": process.pid,
        "existing": False,
    }
