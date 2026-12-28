"""Lightweight entry point: silence terminal echo before importing the frontend."""

import signal
import sys
from contextlib import ExitStack

_startup: ExitStack | None = None
# SIGUSR2 (dev/app-restart.md) arrived before the editor could act on it.
app_restart_signalled = False


def remember_app_restart(signum=None, frame=None) -> None:
    """SIGUSR2 outside the editor: noted for `PreviewApp.run_async`, never the default death."""
    global app_restart_signalled
    app_restart_signalled = True


def restore_stdin() -> None:
    """Hand terminal settings back before the editor or a launch question takes over."""
    if _startup is not None:
        _startup.close()


def ask(prompt: str) -> str:
    restore_stdin()
    return input(prompt)


def _quiet_stdin(stack: ExitStack) -> None:
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        return
    try:
        import termios
    except ImportError:
        return
    try:
        fd = sys.stdin.fileno()
        original = termios.tcgetattr(fd)
        quiet = termios.tcgetattr(fd)
        # The kernel queues typeahead; no reader thread or input flushing is
        # needed. Canonical mode goes too: canonical without echo is how
        # terminals such as Ghostty recognize a password prompt. Signals stay.
        quiet[3] &= ~(termios.ECHO | termios.ECHONL | termios.ICANON)
        quiet[6][termios.VMIN] = 1
        quiet[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, quiet)
    except OSError, ValueError, termios.error:
        return

    def restore():
        try:
            termios.tcsetattr(fd, termios.TCSANOW, original)
        except OSError, termios.error:
            pass

    stack.callback(restore)


def main() -> None:
    global _startup
    from pcode.completion import COMPLETE_COMMAND

    if sys.argv[1:2] == [COMPLETE_COMMAND]:
        # Shell completion calls back on every Tab: skip the frontend import.
        from pcode.completion import print_candidates

        sys.exit(print_candidates(sys.argv[2:]))
    if sys.argv[1:2] == ["--usage-json"]:
        # Native titlebar usage refresh: skip the frontend import.
        from pcode.usage import print_usage_json

        sys.exit(print_usage_json(sys.argv[2:]))
    if sys.argv[1:2] == ["--profile-auth"]:
        # Native Settings profile auth status/login/logout: skip the frontend import.
        from pcode.profiles import run_profile_auth_cli

        sys.exit(run_profile_auth_cli(sys.argv[2:]))
    if sys.argv[1:2] == ["--session-work"]:
        from pcode.review import main as session_work

        sys.exit(session_work(sys.argv[2:]))
    if sys.argv[1:2] == ["--pr-history"]:
        # Local session receipts only, launched outside any project environment.
        from pcode.pr_history import main as pr_history

        sys.exit(pr_history(sys.argv[2:]))
    if sys.argv[1:2] == ["--pr-history-status"]:
        from pcode.review_github import history_status

        sys.exit(history_status(sys.argv[2:]))
    if sys.argv[1:2] == ["--session-pr-status"]:
        from pcode.review_github import session_pr_status

        sys.exit(session_pr_status(sys.argv[2:]))
    if sys.argv[1:2] == ["--branch-pr"]:
        from pcode.review_github import branch_status

        sys.exit(branch_status(sys.argv[2:]))
    if sys.argv[1:2] == ["--commit-ci"]:
        from pcode.commit_ci import commit_status

        sys.exit(commit_status(sys.argv[2:]))
    if sys.argv[1:2] == ["--project-init"]:
        from pcode.project_create import main as project_init

        sys.exit(project_init(sys.argv[2:]))
    if sys.argv[1:2] == ["--branch-update"]:
        from pcode.branch_update import main as branch_update

        sys.exit(branch_update(sys.argv[2:]))
    if sys.argv[1:2] == ["--board-completion"]:
        from pcode.board_completion import main as board_completion

        sys.exit(board_completion(sys.argv[2:]))
    if sys.argv[1:2] == ["--history-search-serve"]:
        # Pcode.app's sidebar session search: skip the frontend import.
        from pcode.history_serve import serve

        sys.exit(serve())
    if sys.argv[1:2] == ["app-ui"]:
        # A script or another agent looking at Pcode.app: no frontend needed.
        from pcode.app_ui import main as app_ui

        sys.exit(app_ui(sys.argv[2:]))
    if sys.argv[1:2] == ["browser-check"]:
        from pcode.browser_check import main as browser_check

        sys.exit(browser_check(sys.argv[2:]))
    if sys.argv[1:2] == ["open-url"]:
        # Terminals opened by an older Pcode.app still have its `open` shim on their PATH.
        # This status has it hand the link to macOS.
        sys.exit(2)
    if sys.argv[1:2] == ["work"]:
        from pcode.work import main as work_main

        sys.exit(work_main(sys.argv[2:]))
    if sys.argv[1:2] == ["import"]:
        # Sessions from other coding tools; Pcode.app runs this too.
        from pcode.outside.cli import main as import_main

        sys.exit(import_main(sys.argv[2:]))
    if sys.argv[1:2] == ["env"]:
        # Remote environments: configure, manage, attach (`pcode.envs`).
        from pcode.envs.cli import main as env_main

        sys.exit(env_main(sys.argv[2:]))
    if sys.argv[1:2] == ["mobile"]:
        # The iPhone app's connection to this machine's sessions.
        from pcode.mobile import main as mobile_main

        sys.exit(mobile_main(sys.argv[2:]))
    if sys.argv[1:2] == ["env-agent"]:
        # What pcode runs inside an environment: the host bridge and helpers.
        from pcode.envs.agent import main as env_agent

        sys.exit(env_agent(sys.argv[2:]))
    if sys.argv[1:2] == ["task"]:
        # Local task store CLI: fast short-lived command, no frontend needed.
        from pcode.tasks import main as task_main

        sys.exit(task_main(sys.argv[2:]))
    if sys.argv[1:2] == ["memory"]:
        # Memory shared by sessions: the store's CLI, which Pcode.app also runs.
        from pcode.memory import main as memory_main

        sys.exit(memory_main(sys.argv[2:]))
    if sys.argv[1:2] in (["schedules"], ["schedule"]):
        # Scheduled prompts: the store's CLI, and what a ticker runs.
        from pcode.schedules import main as schedules_main

        sys.exit(schedules_main(sys.argv[2:]))
    # First, before the slow imports: the default action would kill the process.
    signal.signal(signal.SIGUSR2, remember_app_restart)
    from pcode.proctitle import rename

    rename()
    with ExitStack() as stack:
        _startup = stack
        _quiet_stdin(stack)
        try:
            from pcode.app import main as run

            run()
        finally:
            _startup = None


if __name__ == "__main__":
    from pcode.cli import main

    main()
