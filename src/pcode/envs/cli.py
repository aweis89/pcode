"""`pcode env`: configure remote environments, manage their machines, and attach to them.

pcode env kinds                          what can be configured, and each kind's settings
pcode env add NAME KIND [KEY=VALUE...]   configure an environment
pcode env set NAME KEY=VALUE...          change settings
pcode env list | show NAME | remove NAME
pcode env create|start|stop|status NAME  the machine's lifecycle (as the kind allows)
pcode env destroy NAME --yes             delete the machine (and its disk)
pcode env snapshot NAME [LABEL]          save its disk
pcode env attach NAME [PROMPT]           start a session there and open it here
pcode env push|pull NAME                 send this checkout there / fetch its branches back
pcode env login NAME PROVIDER            log a model provider's CLI in there
pcode env hosts NAME                     list the session hosts running there
pcode env ssh NAME [COMMAND...]          a shell (or a command) there
"""

from __future__ import annotations

import argparse
import asyncio
import subprocess
import sys
from functools import partial
from pathlib import Path

from pcode.envs import registry
from pcode.envs.base import EnvError, EnvironmentProvider, EnvRefused, EnvStatus


def _settings(cls: type[EnvironmentProvider], pairs: list[str]) -> dict:
    config = {}
    for pair in pairs:
        key, sep, value = pair.partition("=")
        if not sep:
            raise EnvError(f"Settings are KEY=VALUE, not {pair!r}.")
        config[key.strip()] = registry.parse_setting(cls, key.strip(), value)
    return config


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pcode env",
        description="Run sessions in remote environments.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("\n\n", 1)[1],
    )
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("kinds", help="List the kinds of environment and their settings")
    add = commands.add_parser("add", help="Configure an environment")
    add.add_argument("name")
    add.add_argument("kind")
    add.add_argument("settings", nargs="*", metavar="KEY=VALUE")
    change = commands.add_parser("set", help="Change an environment's settings")
    change.add_argument("name")
    change.add_argument("settings", nargs="+", metavar="KEY=VALUE")
    listing = commands.add_parser("list", help="List environments and their state")
    listing.add_argument("--no-status", action="store_true", help="Do not ask each machine")
    for name, text in (
        ("show", "Show an environment's settings"),
        ("remove", "Forget an environment (its machine is left alone)"),
        ("create", "Create the machine"),
        ("start", "Start the machine"),
        ("stop", "Stop the machine (its disk is kept)"),
        ("status", "Say whether the machine is running"),
        ("hosts", "List the session hosts running there"),
    ):
        commands.add_parser(name, help=text).add_argument("name")
    destroy = commands.add_parser("destroy", help="Delete the machine and its disk")
    destroy.add_argument("name")
    destroy.add_argument("--yes", action="store_true", help="Really delete it")
    snapshot = commands.add_parser("snapshot", help="Save the machine's disk")
    snapshot.add_argument("name")
    snapshot.add_argument("label", nargs="?", default="")
    push = commands.add_parser("push", help="Send this checkout to the environment")
    push.add_argument("name")
    push.add_argument("--force", action="store_true", help="Overwrite work done there")
    pull = commands.add_parser("pull", help="Fetch branches made there as pcode-env/NAME/*")
    pull.add_argument("name")
    login = commands.add_parser("login", help="Log a model provider in there")
    login.add_argument("name")
    login.add_argument("provider", help="claude, openai-codex, or antigravity")
    shell = commands.add_parser("ssh", help="Open a shell there, or run a command")
    shell.add_argument("name")
    shell.add_argument("remote_command", nargs=argparse.REMAINDER)
    attach = commands.add_parser("attach", help="Start (or resume) a session there and open it")
    attach.add_argument("name")
    attach.add_argument("prompt", nargs="?", help="First prompt")
    attach.add_argument("-m", "--model", help="Model (default: your saved default)")
    attach.add_argument("-c", "--continue", dest="resume", metavar="SESSION", help="Resume it")
    attach.add_argument("--host", help="Attach to this running host id instead")
    attach.add_argument("--no-push", action="store_true", help="Use the checkout already there")
    attach.add_argument("--force", action="store_true", help="Push over work done there")
    worktree = attach.add_mutually_exclusive_group()
    worktree.add_argument("--worktree", action="store_true", default=None)
    worktree.add_argument("--no-worktree", dest="worktree", action="store_false")
    return parser


def main(argv: list[str]) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.command == "attach":
            return attach(args)
        if args.command in ("ssh", "login"):
            return interactive(args)
        return asyncio.run(run(args))
    except EnvError as error:
        print(f"pcode env: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


async def run(args: argparse.Namespace) -> int:
    command = args.command
    if command == "kinds":
        for kind, target in sorted(registry.kinds().items()):
            cls = registry.provider_class(kind)
            print(f"{kind}: {cls.description}  ({target})")
            for setting in registry.all_settings(cls):
                default = "" if setting.default in (None, [], "") else f" [{setting.default}]"
                need = " (required)" if setting.required else ""
                print(f"    {setting.name}{need}{default}: {setting.help}")
        return 0
    if command == "add":
        cls = registry.provider_class(args.kind)
        config = await cls.complete_config(_settings(cls, args.settings))
        env = registry.add(args.name, args.kind, config)
        print(f"Added {env.kind} environment {env.name}.")
        for line in env.describe():
            print(f"  {line}")
        if env.capabilities.provision and await env.status() == EnvStatus.MISSING:
            print(f"Create the machine with `pcode env create {env.name}`.")
        return 0
    if command == "list":
        return await list_envs(args.no_status)
    env = registry.load(args.name)
    try:
        return await _on(env, args)
    finally:
        if command != "remove":
            registry.save(env)


async def _on(env: EnvironmentProvider, args: argparse.Namespace) -> int:
    from pcode.envs import bootstrap

    command = args.command
    if command == "set":
        env.config.update(_settings(type(env), args.settings))
        registry.save(env, config=True)
        print(f"Updated {env.name}.")
    elif command == "show":
        print(f"{env.name} ({env.kind})")
        for line in env.describe():
            print(f"  {line}")
    elif command == "remove":
        registry.remove(env.name)
        print(
            f"Forgot {env.name}."
            + (" Its machine is still there." if env.capabilities.provision else "")
        )
    elif command == "status":
        print(await env.status())
    elif command == "create":
        print(f"Creating {env.name}…")
        await env.create()
        print(f"Created. `pcode env attach {env.name}` starts a session there.")
    elif command == "start":
        await env.ensure_running()
        print(f"{env.name} is running.")
    elif command == "stop":
        await env.stop()
        print(f"Stopped {env.name}.")
    elif command == "destroy":
        if not args.yes:
            raise EnvError(f"This deletes {env.name}'s machine and disk; add --yes to confirm.")
        await env.destroy()
        print(f"Deleted {env.name}'s machine.")
    elif command == "snapshot":
        print(f"Saved snapshot {await env.snapshot(args.label)}.")
    elif command == "hosts":
        await env.ensure_running()
        pcode = await bootstrap.ensure_pcode(env)
        result = await env.run([*pcode, "--hosts"])
        print(result.stdout.decode(errors="replace").rstrip() or "No session hosts running.")
    elif command == "push":
        await env.ensure_running()
        remote = await bootstrap.push_workspace(env, Path.cwd(), force=args.force)
        print(f"Pushed to {remote} in {env.name}.")
    elif command == "pull":
        await env.ensure_running()
        refs = await bootstrap.pull_workspace(env, Path.cwd())
        if refs:
            print("Fetched: " + ", ".join(refs))
        else:
            print("Nothing new there.")
    return 0


async def list_envs(no_status: bool) -> int:
    names = registry.names()
    if not names:
        print("No environments yet. `pcode env kinds` lists what you can add.")
        return 0
    envs = [registry.load(name) for name in names]

    async def status(env: EnvironmentProvider) -> str:
        if no_status:
            return ""
        try:
            return str(await asyncio.wait_for(env.status(), 30))
        except (EnvError, TimeoutError) as error:
            return f"unknown ({error or 'timed out'})"

    states = await asyncio.gather(*(status(env) for env in envs))
    width = max(len(name) for name in names)
    for env, state in zip(envs, states, strict=True):
        print(f"{env.name:<{width}}  {env.kind:<6}  {state}")
    return 0


def interactive(args: argparse.Namespace) -> int:
    """`ssh` and `login`: a terminal session in the environment, on this terminal."""
    from pcode.envs import bootstrap

    env = registry.load(args.name)
    if args.command == "login" and args.provider == "openai-codex":
        return asyncio.run(login_chatgpt(env))

    async def prepare() -> list[str]:
        await env.ensure_running()
        return await bootstrap.ensure_pcode(env) if args.command == "login" else []

    pcode = asyncio.run(prepare())
    registry.save(env)
    if args.command == "login":
        argv = [*pcode, "env-agent", "login", args.provider]
        tty = True
    elif args.remote_command:
        # As ssh does: the words make one line for a shell there, so pipes and `;` work.
        argv, tty = ["sh", "-c", " ".join(args.remote_command)], sys.stdin.isatty()
    else:
        argv, tty = ["sh", "-c", 'exec "${SHELL:-sh}" -l'], True
    return subprocess.run(env.command(argv, tty=tty)).returncode


async def login_chatgpt(env) -> int:
    """Sign in with this machine's browser, then hand that session to the environment.

    The sign-in ends at a `127.0.0.1` callback, which a browser here can't reach there.
    """
    from pcode.auth import LoginError
    from pcode.codex_login import discard_transfer, login_for_transfer, transfer_payload
    from pcode.envs import bootstrap

    await env.ensure_running()
    pcode = await bootstrap.ensure_pcode(env, progress=_note)
    registry.save(env)
    print(f"Sign in with ChatGPT here for {env.name}. If no browser opens, visit:", flush=True)
    try:
        login = await login_for_transfer(notify=lambda line: print(line, flush=True))
    except LoginError as error:
        raise EnvError(str(error)) from None
    try:
        received = await env.run(
            [*pcode, "env-agent", "receive-chatgpt-login"], input=transfer_payload(login)
        )
    except BaseException:
        # It reached nobody, so end it rather than leave it signed in.
        if not await discard_transfer(login):
            _note("Could not end the unused session. Disconnect Pcode in ChatGPT Settings.")
        raise
    print(f"Signed in with ChatGPT in {env.name}.")
    if note := received.stdout.decode(errors="replace").strip():
        print(note)
    return 0


def attach(args: argparse.Namespace) -> int:
    """Start or resume a session in the environment, then run this terminal on it."""
    from pcode.app import PreviewApp
    from pcode.envs import auth, bootstrap
    from pcode.preferences import SETTINGS, default_startup_model, load_preferences
    from pcode.project_trust import is_trusted
    from pcode.remote import HostError, HostLaunch, SessionUnreachable

    env = registry.load(args.name)
    prefs = load_preferences()
    # Auto weighs this machine's logins, so the environment gets the saved model itself.
    model = args.model or (
        None if args.resume else default_startup_model({**prefs, "auto_model": "off"})
    )
    workspace = Path.cwd()

    async def prepare():
        print(f"Connecting to {env.name}…", file=sys.stderr)
        await env.ensure_running()
        pcode = await bootstrap.ensure_pcode(env, progress=_note)
        if args.host:
            return pcode, bootstrap.RemoteHost(args.host, args.host, "", 0, True), "."
        local = await bootstrap.repository(workspace)
        remote = bootstrap.remote_workspace(local)
        if not args.resume and not args.no_push:
            remote = await bootstrap.push_workspace(env, local, force=args.force, progress=_note)
        bundle = auth.collect(auth.wanted(model, env.setting("auth")))
        for note in bundle.notes:
            _note(note.replace("ENV", env.name))
        await bootstrap.push_auth(env, pcode, bundle)
        host = await bootstrap.spawn_host(
            env,
            pcode,
            remote,
            model=model,
            resume=args.resume,
            trust=is_trusted(local),
            worktree=args.worktree,
        )
        await bootstrap.start_idle_watch(env, pcode, progress=_note)
        return pcode, host, remote

    try:
        pcode, host, remote = asyncio.run(prepare())
    finally:
        registry.save(env)

    def launch_for(host):
        async def opener():
            reader, writer, _ = await bootstrap.open_channel(env, pcode, host.socket)
            return reader, writer

        def come_back(session: str) -> str:
            # Before its first prompt there is no session to name, only its host.
            which = f"-c {session}" if session else f"--host {host.id}"
            return f"pcode env attach {env.name} {which}"

        return HostLaunch(
            host.id,
            opener=opener,
            where=f"in {env.name}",
            reopen=partial(reopen, host),
            come_back=come_back,
        )

    async def reopen(host, session: str):
        """Reach the session again after the link dropped (the laptop slept, say).

        A stopped machine stays stopped: nobody may be here to want it running.
        """
        try:
            status = await env.status()
            if status in (EnvStatus.MISSING, EnvStatus.STOPPED, EnvStatus.STOPPING):
                raise SessionUnreachable(f"{env.name} is {status.value}.")
            await env.run(["true"], timeout=60)
            # Its host, or a new one: an idle host stops once no terminal is attached.
            found = await bootstrap.reopen_host(env, pcode, host, remote, session)
        except EnvRefused as error:
            raise SessionUnreachable(str(error)) from error
        except EnvError as error:  # The link, most likely: worth another try.
            raise HostError(str(error)) from error
        return launch_for(found)

    launch = launch_for(host)
    app = PreviewApp(
        theme=prefs.get("theme", SETTINGS["theme"].default),
        model=model,
        workspace=workspace,
        resume=bool(args.resume) or host.existing,
        initial_prompt=args.prompt,
        host=launch,
    )
    try:
        app.run()
    finally:
        if app.hosted:
            app.runtime.close()
    _note(f"Bring its branches here with: pcode env pull {env.name}")
    return 0


def _note(text: str) -> None:
    print(text, file=sys.stderr)
