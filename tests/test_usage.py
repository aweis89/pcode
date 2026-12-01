import json
import stat
import subprocess
from datetime import UTC, datetime
from io import StringIO
from pathlib import Path
from types import SimpleNamespace

import httpx2
import pytest
from pydantic_ai.providers.openai_codex import OpenAICodexCredentials
from rich.console import Console

from pcode import usage

NOW = 1_000_000.0

CLI_REPORT = (
    "You are currently using your subscription to power your Claude Code usage\n\n"
    "Current session: 6% used · resets Oct 16 at 10:30pm (America/Los_Angeles)\n"
    "Current week (all models): 9% used · resets Oct 19 at 6pm (America/Los_Angeles)\n\n"
    "What's contributing to your limits usage?\n"
    "Last 24h · 765 requests · 36 sessions\n"
)


def fake_cli(monkeypatch, stdout="", returncode=0, error=None, stderr=""):
    """Stand in for `claude -p /usage`; records the command and environment."""
    calls = []

    def run(args, **kwargs):
        calls.append((args, kwargs))
        if error is not None:
            raise error
        return SimpleNamespace(stdout=stdout, stderr=stderr, returncode=returncode)

    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "/bin/claude")
    monkeypatch.setattr(usage.subprocess, "run", run)
    return calls


def cli_json(result, is_error=False):
    return json.dumps({"type": "result", "is_error": is_error, "num_turns": 0, "result": result})


def test_claude_usage_asks_the_cli_with_a_scrubbed_environment(monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "synthetic-key")
    calls = fake_cli(monkeypatch, cli_json(CLI_REPORT))
    assert usage.claude_usage() == [
        "You are currently using your subscription to power your Claude Code usage",
        "Current session: 6% used · resets Oct 16 at 10:30pm (America/Los_Angeles)",
        "Current week (all models): 9% used · resets Oct 19 at 6pm (America/Los_Angeles)",
    ]
    ((args, kwargs),) = calls
    assert args[:3] == ["/bin/claude", "-p", "/usage"]
    assert "--no-session-persistence" in args
    # No user or project hooks run, and the CLI never waits on input.
    assert args[-2:] == ["--setting-sources", ""]
    assert kwargs["stdin"] is subprocess.DEVNULL
    # An API key must not answer for the subscription.
    assert kwargs["env"]["ANTHROPIC_API_KEY"] == ""


def test_claude_usage_without_a_subscription_login(monkeypatch):
    fake_cli(monkeypatch, cli_json("Total cost:            $0.0000\nUsage: 0 input, 0 output"))
    assert usage.claude_usage() == ["No Claude subscription login; run /login claude."]


@pytest.mark.parametrize(
    ("kwargs", "message"),
    [
        ({"stdout": "not json", "returncode": 1}, "failed \\(exit 1\\)\\.$"),
        ({"returncode": 2, "stderr": "boom\nmore"}, "failed \\(exit 2\\): boom\\.$"),
        ({"stdout": cli_json("Not logged in\nmore", is_error=True)}, "^Not logged in$"),
        ({"error": subprocess.TimeoutExpired("claude", 30)}, "did not answer"),
        ({"error": FileNotFoundError()}, "Could not run Claude Code"),
    ],
)
def test_claude_usage_errors(monkeypatch, kwargs, message):
    fake_cli(monkeypatch, **kwargs)
    with pytest.raises(usage.UsageUnavailable, match=message):
        usage.claude_usage()


def test_claude_usage_needs_the_claude_extra(monkeypatch):
    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: False)
    with pytest.raises(usage.UsageUnavailable, match="claude` extra"):
        usage.claude_usage()


CODEX_BODY = {
    "plan_type": "plus",
    "rate_limit": {
        "primary_window": {
            "used_percent": 12,
            "limit_window_seconds": 18000,
            "reset_at": NOW + 5400,
        },
        "secondary_window": {
            "used_percent": 40,
            "limit_window_seconds": 604800,
            "reset_at": NOW + 2 * 86400 + 3 * 3600,
        },
    },
    "additional_rate_limits": [
        {
            "limit_name": "Spark",
            "rate_limit": {"primary_window": {"used_percent": 3, "limit_window_seconds": 86400}},
        },
    ],
    "credits": {"has_credits": True, "unlimited": False, "balance": "42"},
    "spend_control": {
        "reached": False,
        "individual_limit": {"used": "10.00", "limit": "50.00", "used_percent": 20},
    },
}


def test_codex_lines():
    assert usage.codex_lines(CODEX_BODY, now=NOW) == [
        "Plan: plus",
        "Session (5h): 12% used, resets in 1h 30m",
        "Weekly: 40% used, resets in 2d 3h",
        "Spark 1d window: 3% used",
        "Credits: 42",
        "Spend: 10.00 of 50.00 (20%)",
    ]


class Store:
    async def load(self):
        return OpenAICodexCredentials(access_token="a", refresh_token="r", account_id="acct")

    async def save(self, credentials):
        raise AssertionError("no refresh expected")


def fake_codex(monkeypatch, handler, proxy=""):
    seen = {}

    # A subclass, since the provider type-checks the client it is given.
    class Client(httpx2.AsyncClient):
        def __init__(self, **kwargs):
            seen.update(kwargs)
            super().__init__(transport=httpx2.MockTransport(handler), timeout=kwargs["timeout"])

    monkeypatch.setattr(usage.httpx2, "AsyncClient", Client)
    monkeypatch.setattr("pcode.codex_login.credential_source", lambda: Store())
    monkeypatch.setenv("PCODE_LLM_PROXY", proxy)
    return seen


def test_codex_usage_uses_the_provider_auth_and_proxy(monkeypatch):
    requests = []

    def handler(request):
        requests.append(request)
        return httpx2.Response(200, json={"plan_type": "pro"})

    seen = fake_codex(monkeypatch, handler, proxy="http://proxy.test:8888")
    assert usage.codex_usage() == ["Plan: pro"]
    assert requests[0].headers["Authorization"] == "Bearer a"
    assert requests[0].headers["chatgpt-account-id"] == "acct"
    assert seen["proxy"] == "http://proxy.test:8888"
    assert seen["trust_env"] is False


def test_codex_usage_explains_a_bot_wall(monkeypatch):
    fake_codex(monkeypatch, lambda request: httpx2.Response(403, html="<html>"))
    with pytest.raises(usage.UsageUnavailable, match="set PCODE_LLM_PROXY"):
        usage.codex_usage()


def test_codex_usage_explains_an_unreachable_proxy(monkeypatch):
    def handler(request):
        raise httpx2.ConnectTimeout("timed out")

    fake_codex(monkeypatch, handler, proxy="http://proxy.test:8888")
    with pytest.raises(usage.UsageUnavailable, match="through PCODE_LLM_PROXY"):
        usage.codex_usage()


def _script(path: Path, body: str) -> str:
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return str(path)


ANTIGRAVITY_BODY = {
    "status": "SUCCESS",
    "response": "fallback text",
    "command": {
        "name": "usage",
        "data": {
            "groups": [
                {
                    "name": "Gemini Models",
                    "buckets": [
                        {
                            "id": "gemini-weekly",
                            "name": "Weekly Limit Remaining",
                            "window": "weekly",
                            "remaining_fraction": 0.94,
                            "reset_time": datetime.fromtimestamp(
                                NOW + 6 * 86400 + 20 * 3600, UTC
                            ).isoformat(),
                        },
                        {
                            "id": "gemini-5h",
                            "name": "Five Hour Limit Remaining",
                            "window": "5h",
                            "remaining_fraction": 0.80,
                            "reset_time": datetime.fromtimestamp(NOW + 2 * 3600, UTC).isoformat(),
                        },
                    ],
                },
                {
                    "name": "Claude and GPT models",
                    "buckets": [
                        {
                            "id": "3p-5h",
                            "name": "Five Hour Limit Remaining",
                            "window": "5h",
                            "remaining_fraction": 0.86,
                            "reset_time": datetime.fromtimestamp(
                                NOW + 2 * 3600 + 40 * 60, UTC
                            ).isoformat(),
                        },
                    ],
                },
            ]
        },
    },
}


def test_antigravity_lines():
    assert usage.antigravity_lines(ANTIGRAVITY_BODY, now=NOW) == [
        "Gemini Models (Weekly): 6% used, resets in 6d 20h",
        "Gemini Models (5h): 20% used, resets in 2h",
        "Claude and GPT models (5h): 14% used, resets in 2h 40m",
    ]
    # Z-suffixed ISO timestamps and malformed bucket fields are handled cleanly.
    z_reset = datetime.fromtimestamp(NOW + 3600, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    assert usage.antigravity_lines(
        {
            "command": {
                "data": {
                    "groups": [
                        {
                            "name": "Weird",
                            "buckets": [
                                {
                                    "window": {"not": "hashable"},
                                    "name": "Custom",
                                    "remaining_fraction": float("nan"),
                                    "reset_time": z_reset,
                                }
                            ],
                        }
                    ]
                }
            }
        },
        now=NOW,
    ) == ["Weird (Custom): unknown, resets in 1h"]
    assert usage.antigravity_lines({"response": "Line one\n\n  Line two  \n"}) == [
        "Line one",
        "Line two",
    ]
    assert usage.antigravity_lines({}) == ["No limits reported for this login."]


def test_antigravity_usage_runs_agy_with_scrubbed_env(monkeypatch, tmp_path):
    monkeypatch.setenv("GEMINI_API_KEY", "synthetic-key")
    monkeypatch.setenv("GOOGLE_CLOUD_PROJECT", "synthetic-project")
    payload = tmp_path / "payload.json"
    payload.write_text(json.dumps(ANTIGRAVITY_BODY))
    agy = _script(
        tmp_path / "agy",
        'echo "[$GEMINI_API_KEY][$GOOGLE_CLOUD_PROJECT]|$*" > "$(dirname "$0")/call"\n'
        f'cat "{payload}"\n',
    )
    monkeypatch.setattr(usage.shutil, "which", lambda _: agy)

    lines = usage.antigravity_usage()
    assert lines[0].startswith("Gemini Models (Weekly): 6% used")
    assert lines[1].startswith("Gemini Models (5h): 20% used")
    assert (tmp_path / "call").read_text().strip() == "[][]|-p /usage --output-format json"


def test_antigravity_usage_bails_early_when_logged_out(monkeypatch, tmp_path):
    # Simulates `agy -p /usage` printing an auth prompt across separate chunks on
    # stderr and waiting 60s.
    agy = _script(
        tmp_path / "agy",
        'printf "Authenti" >&2\n'
        "sleep 0.05\n"
        'printf "cation required. Please visit the URL to log in:\\n" >&2\n'
        "exec sleep 30\n",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda _: agy)
    monkeypatch.setattr(usage, "ANTIGRAVITY_USAGE_TIMEOUT", 10)

    with pytest.raises(
        usage.UsageUnavailable, match="No Antigravity login; run /login antigravity"
    ):
        usage.antigravity_usage()


def test_antigravity_usage_errors(monkeypatch, tmp_path):
    monkeypatch.setattr(usage.shutil, "which", lambda _: None)
    with pytest.raises(usage.UsageUnavailable, match="was not found"):
        usage.antigravity_usage()

    bad_exit = _script(tmp_path / "agy-fail", 'echo "boom" >&2\nexit 2\n')
    monkeypatch.setattr(usage.shutil, "which", lambda _: bad_exit)
    with pytest.raises(usage.UsageUnavailable, match="failed \\(exit 2\\): boom"):
        usage.antigravity_usage()

    bad_status = _script(tmp_path / "agy-status", 'echo \'{"status":"ERROR"}\'\n')
    monkeypatch.setattr(usage.shutil, "which", lambda _: bad_status)
    with pytest.raises(usage.UsageUnavailable, match="failed \\(ERROR\\)"):
        usage.antigravity_usage()

    slow = _script(tmp_path / "agy-slow", "exec sleep 30\n")
    monkeypatch.setattr(usage.shutil, "which", lambda _: slow)
    monkeypatch.setattr(usage, "ANTIGRAVITY_USAGE_TIMEOUT", 0.2)
    with pytest.raises(usage.UsageUnavailable, match="did not answer in time"):
        usage.antigravity_usage()


def test_report_keeps_going_when_one_provider_fails(monkeypatch):
    def broken():
        raise usage.UsageUnavailable("No Claude Code login.")

    monkeypatch.setattr(usage, "claude_usage", broken)
    monkeypatch.setattr(usage, "codex_usage", lambda: ["Plan: plus"])
    monkeypatch.setattr(usage, "antigravity_usage", lambda: ["Gemini Models (5h): 10% used"])
    assert usage.usage_report() == [
        "Claude Code",
        "  No Claude Code login.",
        "Codex",
        "  Plan: plus",
        "Antigravity",
        "  Gemini Models (5h): 10% used",
    ]


def test_report_for_single_provider_does_not_query_others(monkeypatch):
    called = []

    def claude():
        called.append("claude")
        return ["Plan: max"]

    def codex():
        called.append("codex")
        return ["Plan: plus"]

    def agy():
        called.append("antigravity")
        return ["Gemini Models (5h): 10% used"]

    monkeypatch.setattr(usage, "claude_usage", claude)
    monkeypatch.setattr(usage, "codex_usage", codex)
    monkeypatch.setattr(usage, "antigravity_usage", agy)

    assert usage.usage_report("antigravity") == [
        "Antigravity",
        "  Gemini Models (5h): 10% used",
    ]
    assert called == ["antigravity"]
    with pytest.raises(ValueError, match="Unknown usage provider"):
        usage.usage_report("bogus")


def test_usage_command_defaults_to_current_provider_and_accepts_arguments(monkeypatch):
    from pcode.app import PreviewApp

    seen = []

    def fake_report(provider=None):
        seen.append(provider)
        return [f"Report:{provider or 'all'}"]

    monkeypatch.setattr(usage, "usage_report", fake_report)

    for model, command, expected in (
        ("antigravity:gemini-4-neon", "/usage", "antigravity"),
        ("claude:claude-sonnet-5", "/usage", "claude"),
        ("openai-codex:gpt-5", "/usage", "openai-codex"),
        ("anthropic:claude-sonnet-5", "/usage", None),
        ("antigravity:gemini-4-neon", "/usage all", None),
        ("antigravity:gemini-4-neon", "/usage claude", "claude"),
    ):
        buffer = StringIO()
        runtime = SimpleNamespace(agent=SimpleNamespace(model=None), history=[])
        app = PreviewApp(model=model, runtime=runtime, console=Console(file=buffer))
        app.handle(command)
        assert f"Report:{expected or 'all'}" in buffer.getvalue()

    assert seen == ["antigravity", "claude", "openai-codex", None, None, "claude"]

    buffer = StringIO()
    runtime = SimpleNamespace(agent=SimpleNamespace(model=None), history=[])
    app = PreviewApp(
        model="antigravity:gemini-4-neon", runtime=runtime, console=Console(file=buffer)
    )
    app.handle("/usage bogus")
    assert "Usage: /usage [claude|openai-codex|antigravity|all]" in buffer.getvalue()


def test_duration():
    assert [usage.duration(s) for s in (5, 90 * 60, 3 * 3600, 86400, 90000)] == [
        "1m",
        "1h 30m",
        "3h",
        "1d",
        "1d 1h",
    ]


def test_usage_summaries():
    # Anchor Claude parsing to Oct 16, 2026 8:00pm America/Los_Angeles (PDT, UTC-7).
    claude_now = datetime(2026, 10, 17, 3, 0, tzinfo=UTC).timestamp()
    assert usage.claude_summary(CLI_REPORT, now=claude_now) == {
        "provider": "claude",
        "windows": [
            {
                "key": "5h",
                "label": "5h",
                "used_percent": 6,
                "reset_at": datetime(2026, 10, 17, 5, 30, tzinfo=UTC).timestamp(),
            },
            {
                "key": "weekly",
                "label": "wk",
                "used_percent": 9,
                "reset_at": datetime(2026, 10, 20, 1, 0, tzinfo=UTC).timestamp(),
            },
        ],
    }
    assert usage.claude_summary("Total cost: $0.00") == {
        "provider": "claude",
        "windows": [],
    }
    assert usage.codex_summary(CODEX_BODY) == {
        "provider": "openai-codex",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 12, "reset_at": NOW + 5400},
            {
                "key": "weekly",
                "label": "wk",
                "used_percent": 40,
                "reset_at": NOW + 2 * 86400 + 3 * 3600,
            },
        ],
    }
    assert usage.antigravity_summary(ANTIGRAVITY_BODY) == {
        "provider": "antigravity",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 20, "reset_at": NOW + 2 * 3600},
            {
                "key": "weekly",
                "label": "wk",
                "used_percent": 6,
                "reset_at": NOW + 6 * 86400 + 20 * 3600,
            },
        ],
        "groups": [
            {
                "name": "Gemini Models",
                "windows": [
                    {"key": "5h", "label": "5h", "used_percent": 20, "reset_at": NOW + 2 * 3600},
                    {
                        "key": "weekly",
                        "label": "wk",
                        "used_percent": 6,
                        "reset_at": NOW + 6 * 86400 + 20 * 3600,
                    },
                ],
            },
            {
                "name": "Claude and GPT models",
                "windows": [
                    {
                        "key": "5h",
                        "label": "5h",
                        "used_percent": 14,
                        "reset_at": NOW + 2 * 3600 + 40 * 60,
                    },
                ],
            },
        ],
    }


def test_parse_claude_reset_variants():
    # Dec -> Jan year rollover.
    dec_now = datetime(2026, 12, 29, 12, 0, tzinfo=UTC).timestamp()
    assert (
        usage._parse_claude_reset("Current week: 20% used · resets Jan 3 at 6pm (UTC)", now=dec_now)
        == datetime(2027, 1, 3, 18, 0, tzinfo=UTC).timestamp()
    )
    # 12am (midnight) and 12pm (noon) edge cases.
    assert (
        usage._parse_claude_reset(
            "Current week: 20% used · resets Dec 30 at 12am (UTC)", now=dec_now
        )
        == datetime(2026, 12, 30, 0, 0, tzinfo=UTC).timestamp()
    )
    assert (
        usage._parse_claude_reset(
            "Current week: 20% used · resets Dec 30 at 12pm (UTC)", now=dec_now
        )
        == datetime(2026, 12, 30, 12, 0, tzinfo=UTC).timestamp()
    )
    # Time-only today vs tomorrow rollover.
    assert (
        usage._parse_claude_reset("Current session: 5% used · resets 3:30pm (UTC)", now=dec_now)
        == datetime(2026, 12, 29, 15, 30, tzinfo=UTC).timestamp()
    )
    assert (
        usage._parse_claude_reset("Current session: 5% used · resets 11am (UTC)", now=dec_now)
        == datetime(2026, 12, 30, 11, 0, tzinfo=UTC).timestamp()
    )
    # Relative duration fallback.
    assert (
        usage._parse_claude_reset("Current week: 5% used · resets in 2d 3h", now=dec_now)
        == dec_now + 2 * 86400 + 3 * 3600
    )
    # Stale dates in either direction (Dec->Oct or Jan->Dec) are omitted rather than wrapped ~11mo.
    assert (
        usage._parse_claude_reset("Current week: 5% used · resets Oct 19 at 6pm (UTC)", now=dec_now)
        is None
    )
    jan_now = datetime(2026, 1, 5, 12, 0, tzinfo=UTC).timestamp()
    assert (
        usage._parse_claude_reset("Current week: 5% used · resets Dec 28 at 6pm (UTC)", now=jan_now)
        is None
    )
    # Unknown explicit timezone returns None rather than silently assuming local time.
    assert (
        usage._parse_claude_reset("Current week: 5% used · resets Jan 6 at 6pm (PST)", now=jan_now)
        is None
    )
    # DST fall-back (2026-11-01 in America/Los_Angeles): picks the future fold=1 pass.
    # 01:30 PST (fold=1) is 09:30 UTC; 01:45 PST (fold=1) is 09:45 UTC (15m later).
    dst_fold1_now = datetime(2026, 11, 1, 9, 30, tzinfo=UTC).timestamp()
    assert (
        usage._parse_claude_reset(
            "Current session: 5% used · resets Nov 1 at 1:45am (America/Los_Angeles)",
            now=dst_fold1_now,
        )
        == datetime(2026, 11, 1, 9, 45, tzinfo=UTC).timestamp()
    )
    # 01:30 PDT (fold=0) is 08:30 UTC; 01:15 PST (fold=1) is 09:15 UTC (45m later, same day).
    dst_fold0_now = datetime(2026, 11, 1, 8, 30, tzinfo=UTC).timestamp()
    assert (
        usage._parse_claude_reset(
            "Current session: 5% used · resets 1:15am (America/Los_Angeles)",
            now=dst_fold0_now,
        )
        == datetime(2026, 11, 1, 9, 15, tzinfo=UTC).timestamp()
    )
    # Invalid reset_at / reset_time values are omitted cleanly.
    assert usage.codex_summary(
        {
            "rate_limit": {
                "primary_window": {"used_percent": 10, "reset_at": True},
                "secondary_window": {"used_percent": 20, "reset_at": float("inf")},
            }
        }
    ) == {
        "provider": "openai-codex",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 10},
            {"key": "weekly", "label": "wk", "used_percent": 20},
        ],
    }
    assert usage.antigravity_summary(
        {
            "command": {
                "data": {
                    "groups": [
                        {
                            "name": "Gemini",
                            "buckets": [
                                {
                                    "window": "weekly",
                                    "remaining_fraction": 0.9,
                                    "reset_time": "not-a-timestamp",
                                }
                            ],
                        }
                    ]
                }
            }
        }
    )["windows"] == [{"key": "weekly", "label": "wk", "used_percent": 10}]


def test_print_usage_json(monkeypatch, capsys):
    monkeypatch.setattr(
        usage,
        "claude_usage_summary",
        lambda: {
            "provider": "claude",
            "windows": [{"key": "5h", "label": "5h", "used_percent": 11}],
        },
    )
    assert usage.print_usage_json(["claude"]) == 0
    assert json.loads(capsys.readouterr().out) == {
        "provider": "claude",
        "windows": [{"key": "5h", "label": "5h", "used_percent": 11}],
    }
    assert usage.print_usage_json(["unknown"]) == 2
    assert "Usage: pcode --usage-json" in capsys.readouterr().err
    assert usage.print_usage_json([]) == 2
    assert "Usage: pcode --usage-json" in capsys.readouterr().err
    assert usage.print_usage_json(["claude", "extra"]) == 2
    assert "Usage: pcode --usage-json" in capsys.readouterr().err

    # Edge cases: non-finite / bool limit_window_seconds and missing windows.
    assert usage.codex_summary(
        {
            "rate_limit": {
                "primary_window": {"used_percent": 15.6, "limit_window_seconds": True},
                "secondary_window": {"used_percent": 120, "limit_window_seconds": float("inf")},
            }
        }
    ) == {
        "provider": "openai-codex",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 16},
            {"key": "weekly", "label": "wk", "used_percent": 100},
        ],
    }

    def broken():
        raise usage.UsageUnavailable("not logged in")

    monkeypatch.setattr(usage, "codex_usage_summary", broken)
    assert usage.print_usage_json(["openai-codex"]) == 1
    assert "not logged in" in capsys.readouterr().err


def test_usage_summaries_include_email_when_available():
    assert usage.claude_summary(CLI_REPORT, email="  dev@example.com  ")["email"] == (
        "dev@example.com"
    )
    for invalid in ("not-an-email", "@", "@example.com", "user@", "a@b@c", "a b@example.com"):
        assert "email" not in usage.claude_summary(CLI_REPORT, email=invalid)
        assert "email" not in usage.codex_summary({**CODEX_BODY, "email": invalid})
    assert usage.claude_summary("Total cost: $0.00", email="enterprise@company.com") == {
        "provider": "claude",
        "windows": [],
        "email": "enterprise@company.com",
    }

    assert usage.codex_summary({**CODEX_BODY, "email": "codex@example.com"})["email"] == (
        "codex@example.com"
    )
    assert "email" not in usage.codex_summary({**CODEX_BODY, "email": "   "})
    assert "email" not in usage.codex_summary({**CODEX_BODY, "email": 123})

    assert usage.antigravity_summary({**ANTIGRAVITY_BODY, "email": "agy@example.com"})["email"] == (
        "agy@example.com"
    )
    nested = {
        "command": {
            "data": {
                "email": "nested@example.com",
                "groups": ANTIGRAVITY_BODY["command"]["data"]["groups"],
            }
        }
    }
    assert usage.antigravity_summary(nested)["email"] == "nested@example.com"


class _FakeAuthProc:
    def __init__(self, stdout="", *, timeout=False, running=True):
        self._stdout = stdout
        self._timeout = timeout
        self._running = running
        self.killed = False
        self.waited = False
        self.stdout = SimpleNamespace(closed=False, close=self._close_stdout)

    def _close_stdout(self):
        self.stdout.closed = True

    def communicate(self, timeout=None):
        if self._timeout:
            raise subprocess.TimeoutExpired("claude", timeout or 2)
        self._running = False
        return self._stdout, None

    def poll(self):
        return None if self._running else 0

    def kill(self):
        self.killed = True
        self._running = False

    def wait(self, timeout=None):
        self.waited = True
        return 0


def test_claude_usage_summary_fetches_email_best_effort(monkeypatch):
    run_calls = []
    popen_calls = []
    report_stdout = cli_json(CLI_REPORT)
    report_error = None
    next_proc = None

    def run(args, **kwargs):
        run_calls.append((args, kwargs))
        if report_error is not None:
            raise report_error
        return SimpleNamespace(stdout=report_stdout, stderr="", returncode=0)

    def popen(args, **kwargs):
        popen_calls.append((args, kwargs))
        if isinstance(next_proc, Exception):
            raise next_proc
        return next_proc

    monkeypatch.setenv("ANTHROPIC_API_KEY", "synthetic-key")
    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "/bin/claude")
    monkeypatch.setattr(usage.subprocess, "run", run)
    monkeypatch.setattr(usage.subprocess, "Popen", popen)

    # Happy path: email attached, env scrubbed for both commands, stdout closed.
    proc = _FakeAuthProc(json.dumps({"loggedIn": True, "email": "claude@example.com"}))
    next_proc = proc
    summary = usage.claude_usage_summary()
    assert summary["email"] == "claude@example.com"
    assert [w["key"] for w in summary["windows"]] == ["5h", "weekly"]
    assert run_calls[-1][1]["env"]["ANTHROPIC_API_KEY"] == ""
    assert popen_calls[-1][0] == ["/bin/claude", "auth", "status", "--json"]
    assert popen_calls[-1][1]["env"]["ANTHROPIC_API_KEY"] == ""
    assert not proc.killed
    assert proc.waited
    assert proc.stdout.closed

    # Timeout on auth status kills & reaps child without breaking usage.
    proc = _FakeAuthProc(timeout=True)
    next_proc = proc
    summary_timeout = usage.claude_usage_summary()
    assert "email" not in summary_timeout
    assert [w["key"] for w in summary_timeout["windows"]] == ["5h", "weekly"]
    assert proc.killed and proc.waited and proc.stdout.closed

    # Invalid JSON, non-bool loggedIn, loggedIn=False, and spawn OSError omit email cleanly.
    for candidate in (
        _FakeAuthProc("not json"),
        _FakeAuthProc(json.dumps({"loggedIn": "true", "email": "x@example.com"})),
        _FakeAuthProc(json.dumps({"loggedIn": False, "email": "stale@example.com"})),
        OSError("spawn failed"),
    ):
        next_proc = candidate
        assert "email" not in usage.claude_usage_summary()

    # Empty windows ("Total cost:", e.g. Enterprise plan) still returns active login email.
    report_stdout = cli_json("Total cost: $0.00")
    proc = _FakeAuthProc(json.dumps({"loggedIn": True, "email": "enterprise@company.com"}))
    next_proc = proc
    assert usage.claude_usage_summary() == {
        "provider": "claude",
        "windows": [],
        "email": "enterprise@company.com",
    }
    assert not proc.killed and proc.waited and proc.stdout.closed

    # Non-subscription /usage error while logged in attaches the active email to UsageUnavailable.
    report_stdout = cli_json("Usage is only available for Claude Pro and Max plans.", is_error=True)
    proc = _FakeAuthProc(json.dumps({"loggedIn": True, "email": "enterprise@company.com"}))
    next_proc = proc
    with pytest.raises(usage.UsageUnavailable, match="Pro and Max") as exc_info:
        usage.claude_usage_summary()
    assert exc_info.value.email == "enterprise@company.com"
    assert not proc.killed and proc.waited and proc.stdout.closed

    # Timeout in /usage while auth status is still running kills & reaps without waiting.
    report_error = subprocess.TimeoutExpired("claude", 30)
    proc = _FakeAuthProc(json.dumps({"loggedIn": True, "email": "claude@example.com"}))
    next_proc = proc
    with pytest.raises(usage.UsageUnavailable, match="did not answer") as exc_info:
        usage.claude_usage_summary()
    assert exc_info.value.email is None
    assert exc_info.value.timed_out is True
    assert proc.killed and proc.waited and proc.stdout.closed

    # Timeout in /usage when auth status already finished still attaches the email.
    proc = _FakeAuthProc(
        json.dumps({"loggedIn": True, "email": "claude@example.com"}), running=False
    )
    next_proc = proc
    with pytest.raises(usage.UsageUnavailable, match="did not answer") as exc_info:
        usage.claude_usage_summary()
    assert exc_info.value.email == "claude@example.com"
    assert exc_info.value.timed_out is True
    assert not proc.killed and proc.waited and proc.stdout.closed


def test_print_usage_json_emits_email_on_logged_in_usage_error(monkeypatch, capsys):
    def enterprise_error():
        raise usage.UsageUnavailable(
            "Usage is only available for Claude Pro and Max plans.",
            email="enterprise@company.com",
        )

    monkeypatch.setattr(usage, "claude_usage_summary", enterprise_error)
    assert usage.print_usage_json(["claude"]) == 1
    captured = capsys.readouterr()
    assert "Pro and Max" in captured.err
    assert json.loads(captured.out) == {
        "provider": "claude",
        "windows": [],
        "email": "enterprise@company.com",
    }


def test_print_usage_json_forwards_profile_env_to_claude_auth_status(monkeypatch, tmp_path, capsys):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    work = profiles.Profile(id="11111111-1111-1111-1111-111111111111", name="Work")
    profiles.save_profiles(profiles.ProfilesConfig(profiles=[profiles.default_profile(), work]))

    seen_auth_env = {}

    def run(args, **kwargs):
        return SimpleNamespace(stdout=cli_json(CLI_REPORT), stderr="", returncode=0)

    def popen(args, **kwargs):
        seen_auth_env.update(kwargs["env"])
        return _FakeAuthProc(json.dumps({"loggedIn": True, "email": "work@company.example"}))

    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "/bin/claude")
    monkeypatch.setattr(usage.subprocess, "run", run)
    monkeypatch.setattr(usage.subprocess, "Popen", popen)

    assert usage.print_usage_json(["claude", "--profile", work.id]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["email"] == "work@company.example"
    assert seen_auth_env["CLAUDE_CONFIG_DIR"] == str(profiles.profile_dir(work.id) / "claude")
