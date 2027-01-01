import json
import stat
import subprocess
import sys
from datetime import UTC, datetime
from io import StringIO
from pathlib import Path
from types import SimpleNamespace

import pytest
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
    assert "--output-format" in args
    assert args[args.index("--output-format") + 1] == "stream-json"
    assert "--verbose" in args
    assert "--no-session-persistence" in args
    # No user or project hooks run, and the CLI never waits on input.
    assert args[-2:] == ["--setting-sources", ""]
    assert kwargs["stdin"] is subprocess.DEVNULL
    # An API key must not answer for the subscription.
    assert kwargs["env"]["ANTHROPIC_API_KEY"] == ""


def test_claude_usage_without_a_subscription_login(monkeypatch):
    fake_cli(monkeypatch, cli_json("Total cost:            $0.0000\nUsage: 0 input, 0 output"))
    assert usage.claude_usage() == ["No Claude subscription login; run /login claude."]
    fake_cli(monkeypatch, cli_json("Estimated cost:        $0.0000\nUsage: 0 input, 0 output"))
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


def test_chatgpt_usage_directs_to_settings(monkeypatch):
    with pytest.raises(usage.UsageUnavailable, match="/login openai-codex"):
        usage.codex_usage()
    monkeypatch.setattr("pcode.accounts.configured_profiles", lambda _: ["work"])
    lines = usage.codex_usage()
    assert "chatgpt.com" in lines[0]
    assert "codex login" in lines[1]
    summary = usage.usage_summary("openai-codex")
    assert summary["windows"] == [] and summary["manage_url"].startswith("https://chatgpt.com/")
    assert "codex login" in summary["manage_hint"]


def _fake_codex_app_server(tmp_path: Path, body: str) -> str:
    script = tmp_path / "codex"
    script.write_text(f"#!{sys.executable}\n{body}")
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return str(script)


def test_chatgpt_usage_reads_live_meters_from_matching_codex_cli(monkeypatch, tmp_path):
    codex_home = tmp_path / "codex-home"
    codex_home.mkdir()
    monkeypatch.setenv("CODEX_HOME", str(codex_home))
    monkeypatch.setattr("pcode.accounts.configured_profiles", lambda _: ["default"])
    monkeypatch.setattr("pcode.codex_login.stored_email", lambda: "dev@example.com")
    fake = _fake_codex_app_server(
        tmp_path,
        """
import json, sys
for raw in sys.stdin:
    msg = json.loads(raw)
    mid, method = msg.get("id"), msg.get("method")
    if method == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "method": "notice", "params": {}}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "method": "server/ping"}), flush=True)
        print(json.dumps({"id": True, "result": {"ignored": True}}), flush=True)
        print(json.dumps({"id": mid, "result": {"codexHome": "/tmp"}, "error": None}), flush=True)
    elif method == "account/read":
        acct = {"type": "chatgpt", "email": "DEV@example.com", "planType": "prolite"}
        print(json.dumps({"id": mid, "result": {"account": acct}, "error": None}), flush=True)
    elif method == "account/rateLimits/read":
        res = {
            "rateLimits": {
                "limitId": "codex",
                "planType": "prolite",
                "primary": {"usedPercent": 33, "windowDurationMins": 10080, "resetsAt": 1799370728},
                "secondary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1798785000},
                "credits": {"hasCredits": True, "unlimited": False, "balance": "$5.00"},
                "individualLimit": {
                    "used": "$2.00",
                    "limit": "$10.00",
                    "remainingPercent": 80,
                    "resetsAt": 1799999999,
                },
                "spendControlReached": False,
            },
            "rateLimitsByLimitId": {
                "codex": {
                    "limitId": "codex",
                    "primary": {"usedPercent": 33, "windowDurationMins": 10080},
                },
                "spark": {
                    "limitId": "spark",
                    "limitName": "Spark",
                    "primary": {"usedPercent": 5, "windowDurationMins": 300},
                },
            },
        }
        sys.stdout.write(json.dumps({"id": mid, "result": res}))
        sys.stdout.flush()
        break
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: fake if name == "codex" else None)

    summary = usage.codex_usage_summary()
    assert summary["provider"] == "openai-codex"
    assert summary["email"] == "dev@example.com"
    assert summary["manage_url"].startswith("https://chatgpt.com/")
    assert "manage_hint" not in summary
    assert summary["windows"] == [
        {"key": "5h", "label": "5h", "used_percent": 12, "reset_at": 1798785000.0},
        {"key": "weekly", "label": "wk", "used_percent": 33, "reset_at": 1799370728.0},
    ]

    lines = usage.codex_usage()
    assert lines[0] == "Plan: prolite"
    assert any("Weekly limit: 33% used" in line for line in lines)
    assert any("5-hour limit: 12% used" in line for line in lines)
    assert any("Spark 5-hour limit: 5% used" in line for line in lines)
    assert "Credits: $5.00" in lines
    assert "Spend: $2.00 of $10.00 (20% used)" in lines


def test_chatgpt_usage_refreshes_expired_codex_cli_token_and_falls_back(monkeypatch, tmp_path):
    codex_home = tmp_path / "codex-home"
    codex_home.mkdir()
    monkeypatch.setenv("CODEX_HOME", str(codex_home))
    monkeypatch.setattr("pcode.accounts.configured_profiles", lambda _: ["default"])
    monkeypatch.setattr("pcode.codex_login.stored_email", lambda: "dev@example.com")

    # 1. Missing codex binary -> install hint.
    monkeypatch.setattr(usage.shutil, "which", lambda _name: None)
    summary = usage.codex_usage_summary()
    assert summary["windows"] == []
    assert "install" in summary["manage_hint"].lower() and "codex login" in summary["manage_hint"]

    # 2. Mismatched account -> sign into this account hint, never leaks other account's limits.
    mismatch = _fake_codex_app_server(
        tmp_path,
        """
import json, sys
for raw in sys.stdin:
    msg = json.loads(raw)
    mid, method = msg.get("id"), msg.get("method")
    if method == "initialize":
        print(json.dumps({"id": mid, "result": {}}), flush=True)
    elif method == "account/read":
        acct = {"type": "chatgpt", "email": "other@example.com"}
        print(json.dumps({"id": mid, "result": {"account": acct}}), flush=True)
    elif method == "account/rateLimits/read":
        raise SystemExit(9)
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: mismatch if name == "codex" else None)
    summary = usage.codex_usage_summary()
    assert summary["windows"] == []
    assert "this account" in summary["manage_hint"]

    # 3. 401 on first rateLimits/read -> refreshes token via account/read and succeeds.
    refresh_ok = _fake_codex_app_server(
        tmp_path,
        """
import json, sys
refreshed = False
for raw in sys.stdin:
    msg = json.loads(raw)
    mid, method = msg.get("id"), msg.get("method")
    if method == "initialize":
        print(json.dumps({"id": mid, "result": {}}), flush=True)
    elif method == "account/read":
        if (msg.get("params") or {}).get("refreshToken"):
            refreshed = True
        acct = {"type": "chatgpt", "email": "dev@example.com"}
        print(json.dumps({"id": mid, "result": {"account": acct}}), flush=True)
    elif method == "account/rateLimits/read":
        if not refreshed:
            err = {"code": -32603, "message": "401 Unauthorized token_expired"}
            print(json.dumps({"id": mid, "error": err}), flush=True)
        else:
            res = {"rateLimits": {"primary": {"usedPercent": 42, "windowDurationMins": 10080}}}
            print(json.dumps({"id": mid, "result": res}), flush=True)
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: refresh_ok if name == "codex" else None)
    summary = usage.codex_usage_summary()
    assert summary["windows"] == [{"key": "weekly", "label": "wk", "used_percent": 42}]

    # 4. Expired refresh token -> falls back to codex login hint.
    expired = _fake_codex_app_server(
        tmp_path,
        """
import json, sys
for raw in sys.stdin:
    msg = json.loads(raw)
    mid, method = msg.get("id"), msg.get("method")
    if method == "initialize":
        print(json.dumps({"id": mid, "result": {}}), flush=True)
    elif method == "account/read":
        is_refresh = (msg.get("params") or {}).get("refreshToken")
        acct = None if is_refresh else {"type": "chatgpt", "email": "dev@example.com"}
        print(json.dumps({"id": mid, "result": {"account": acct}}), flush=True)
    elif method == "account/rateLimits/read":
        err = {"code": -32603, "message": "401 token_expired"}
        print(json.dumps({"id": mid, "error": err}), flush=True)
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: expired if name == "codex" else None)
    summary = usage.codex_usage_summary()
    assert summary["windows"] == []
    assert "codex login" in summary["manage_hint"]
    lines = usage.codex_usage()
    assert "chatgpt.com" in lines[0] and "codex login" in lines[1]

    # 5. Non-auth error during refresh retry -> raises UsageUnavailable with manage_url so
    # callers keep cached meters; CLI /usage still shows the ChatGPT link + error.
    transient = _fake_codex_app_server(
        tmp_path,
        """
import json, sys
for raw in sys.stdin:
    msg = json.loads(raw)
    mid, method = msg.get("id"), msg.get("method")
    if method == "initialize":
        print(json.dumps({"id": mid, "result": {}}), flush=True)
    elif method == "account/read":
        if (msg.get("params") or {}).get("refreshToken"):
            err = {"code": -32603, "message": "HTTP 503"}
            print(json.dumps({"id": mid, "error": err}), flush=True)
        else:
            acct = {"type": "chatgpt", "email": "dev@example.com"}
            print(json.dumps({"id": mid, "result": {"account": acct}}), flush=True)
    elif method == "account/rateLimits/read":
        err = {"code": -32603, "message": "ChatGPT authentication required"}
        print(json.dumps({"id": mid, "error": err}), flush=True)
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: transient if name == "codex" else None)
    with pytest.raises(usage.UsageUnavailable, match="Could not read") as exc_info:
        usage.codex_usage_summary()
    assert exc_info.value.email == "dev@example.com"
    assert exc_info.value.manage_url and exc_info.value.manage_url.startswith(
        "https://chatgpt.com/"
    )
    lines = usage.codex_usage()
    assert "chatgpt.com" in lines[0] and "Could not read" in lines[1]

    # 6. Hung server times out cleanly and kills child even if it ignores SIGTERM.
    hung = _fake_codex_app_server(
        tmp_path,
        """
import signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
time.sleep(30)
""",
    )
    monkeypatch.setattr(usage.shutil, "which", lambda name: hung if name == "codex" else None)
    monkeypatch.setattr("pcode.codex_usage.CODEX_USAGE_TIMEOUT", 0.2)
    with pytest.raises(usage.UsageUnavailable, match="did not answer") as timeout_exc:
        usage.codex_usage_summary()
    assert timeout_exc.value.timed_out is True
    assert timeout_exc.value.manage_url and timeout_exc.value.manage_url.startswith("https://")


def test_chatgpt_usage_profile_missing_codex_home_and_window_dedup(monkeypatch, tmp_path):
    monkeypatch.setattr("pcode.accounts.configured_profiles", lambda _: ["default"])
    monkeypatch.setattr("pcode.codex_login.stored_email", lambda: "dev@example.com")
    fake_home = tmp_path / "home"
    fake_home.mkdir()
    monkeypatch.setattr(Path, "home", classmethod(lambda cls: fake_home))

    # Missing profile CODEX_HOME without ~/.codex short-circuits without spawning codex.
    profile_id = "11111111-1111-1111-1111-111111111111"
    profile_codex = tmp_path / "config" / "profiles" / profile_id / "codex"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.setenv("CODEX_HOME", str(profile_codex))
    called = []
    monkeypatch.setattr(
        usage.shutil, "which", lambda name: "/fake/codex" if name == "codex" else None
    )
    monkeypatch.setattr(usage.subprocess, "Popen", lambda *a, **k: called.append(a))
    summary = usage.codex_usage_summary()
    assert not called
    assert summary["windows"] == [] and "codex login" in summary["manage_hint"]

    # When ~/.codex exists, missing profile CODEX_HOME drops CODEX_HOME so codex reads ~/.codex.
    (fake_home / ".codex").mkdir()
    env, has_home = usage._codex_child_env()
    assert has_home and env is not None and "CODEX_HOME" not in env

    # Relative and ~ CODEX_HOME paths are resolved before running in tempfile.gettempdir().
    rel_dir = tmp_path / "rel-codex"
    rel_dir.mkdir()
    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("CODEX_HOME", "rel-codex")
    env, has_home = usage._codex_child_env()
    assert has_home and env is not None and env["CODEX_HOME"] == str(rel_dir.resolve())

    # Default login with missing email gives a re-login hint rather than "need a default login".
    monkeypatch.setattr("pcode.codex_login.stored_email", lambda: None)
    monkeypatch.setattr("pcode.codex_login.have_credentials", lambda: True)
    summary = usage.codex_usage_summary()
    assert "/login openai-codex" in summary["manage_hint"]

    # Null-duration combinations never drop or duplicate windows in summary or CLI lines.
    null_primary = {
        "rateLimits": {
            "primary": {"usedPercent": 10, "windowDurationMins": None},
            "secondary": {"usedPercent": 90, "windowDurationMins": 300},
        }
    }
    assert usage.codex_summary(null_primary)["windows"] == [
        {"key": "5h", "label": "5h", "used_percent": 90},
        {"key": "weekly", "label": "wk", "used_percent": 10},
    ]
    assert usage.codex_lines(null_primary, now=NOW) == [
        "5-hour limit: 90% used",
        "Weekly limit: 10% used",
    ]

    null_secondary = {
        "rateLimits": {
            "planType": "pro",
            "primary": {"usedPercent": 33, "windowDurationMins": 10080},
            "secondary": {"usedPercent": 15, "windowDurationMins": None},
        }
    }
    assert [w["key"] for w in usage.codex_summary(null_secondary)["windows"]] == ["5h", "weekly"]
    assert usage.codex_lines(null_secondary, now=NOW) == [
        "Plan: pro",
        "5-hour limit: 15% used",
        "Weekly limit: 33% used",
    ]

    # Monthly (28-31 day) windows map to "monthly"/"mo"/"Monthly limit".
    monthly = {"rateLimits": {"primary": {"usedPercent": 45, "windowDurationMins": 43200}}}
    assert usage.codex_summary(monthly)["windows"] == [
        {"key": "monthly", "label": "mo", "used_percent": 45}
    ]
    assert usage.codex_lines(monthly, now=NOW) == ["Monthly limit: 45% used"]

    # Plan-only payload with no windows/credits/spend returns empty lines so /usage links settings.
    assert usage.codex_lines({"rateLimits": {"planType": "pro"}}) == []
    assert (
        usage.codex_lines(
            {
                "rateLimits": {
                    "planType": "pro",
                    "credits": {"hasCredits": True, "balance": ""},
                    "individualLimit": {"used": "", "limit": ""},
                }
            }
        )
        == []
    )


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


GROK_BODY = {
    "status": "ok",
    "plan": "Team",
    "period": "monthly",
    "usedPercent": 8.777,
    "resetsAt": "2027-01-19T16:14:40Z",
    "payAsYouGo": {"mode": "limited", "usedCents": 0, "limitCents": 1000},
    "partialFailure": None,
}
GROK_RESET = datetime(2027, 1, 19, 16, 14, 40, tzinfo=UTC).timestamp()


def test_grok_summary_and_lines():
    plan = {"key": "monthly", "label": "mo", "used_percent": 9, "reset_at": GROK_RESET}
    assert usage.grok_summary(GROK_BODY) == {"provider": "grok", "windows": [plan]}
    assert usage.grok_lines(GROK_BODY, now=GROK_RESET - 3600) == [
        "Plan: Team",
        "Monthly: 9% used, resets in 1h",
        "Pay-as-you-go: $0.00 of $10.00",
    ]

    # Pay-as-you-go gets its own bar once some of it is spent.
    spent = {**GROK_BODY, "payAsYouGo": {"usedCents": 250, "limitCents": 1000}}
    assert usage.grok_summary(spent)["windows"][1] == {
        "key": "extra_usage",
        "label": "extra",
        "used_percent": 25,
        "used_amount": 2.5,
        "limit_amount": 10.0,
        "currency": "USD",
        "reset_at": GROK_RESET,
    }

    managed = {"status": "managedByTeam"}
    assert usage.grok_summary(managed) == {"provider": "grok", "windows": []}
    assert usage.grok_lines(managed) == ["Usage limits are managed by your team."]
    assert usage.grok_lines({}) == ["No limits reported for this login."]


def test_grok_usage_runs_the_cli_without_api_keys(monkeypatch, tmp_path):
    monkeypatch.setenv("XAI_API_KEY", "synthetic-key")
    payload = tmp_path / "payload.json"
    payload.write_text(json.dumps(GROK_BODY))
    grok = _script(
        tmp_path / "grok",
        f'echo "[$XAI_API_KEY]|$*" > "$(dirname "$0")/call"\ncat "{payload}"\n',
    )
    monkeypatch.setattr(usage.shutil, "which", lambda _: grok)
    assert usage.grok_usage_summary()["windows"][0]["used_percent"] == 9
    assert (tmp_path / "call").read_text().strip() == "[]|--no-auto-update usage --json"


def test_grok_usage_without_limits_is_not_a_signed_out_answer(monkeypatch):
    monkeypatch.setattr(usage, "_fetch_grok_data", lambda: {"status": "managedByTeam"})
    with pytest.raises(usage.UsageUnavailable, match="managed by your team"):
        usage.grok_usage_summary()


def test_grok_usage_errors(monkeypatch, tmp_path):
    monkeypatch.setattr(usage.shutil, "which", lambda _: None)
    with pytest.raises(usage.UsageUnavailable, match="not installed.*run /login grok"):
        usage.grok_usage()

    for body, message in (
        ('echo "Error: Not signed in. To authenticate:" >&2; exit 1', "No Grok login; run /login"),
        ('echo "Error: too old" >&2; exit 1', r"failed \(exit 1\): Error: too old"),
    ):
        grok = _script(tmp_path / "grok", body + "\n")
        monkeypatch.setattr(usage.shutil, "which", lambda _, grok=grok: grok)
        with pytest.raises(usage.UsageUnavailable, match=message):
            usage.grok_usage()


def test_report_keeps_going_when_one_provider_fails(monkeypatch):
    def broken():
        raise usage.UsageUnavailable("No Claude Code login.")

    monkeypatch.setattr(usage, "claude_usage", broken)
    monkeypatch.setattr(usage, "codex_usage", lambda: ["Plan: plus"])
    monkeypatch.setattr(usage, "antigravity_usage", lambda: ["Gemini Models (5h): 10% used"])
    monkeypatch.setattr(usage, "grok_usage", lambda: ["Monthly: 9% used"])
    assert usage.usage_report() == [
        "Claude Code",
        "  No Claude Code login.",
        "ChatGPT",
        "  Plan: plus",
        "Antigravity",
        "  Gemini Models (5h): 10% used",
        "Grok Build",
        "  Monthly: 9% used",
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
        ("grok:grok-4.7", "/usage", "grok"),
        ("anthropic:claude-sonnet-5", "/usage", None),
        ("antigravity:gemini-4-neon", "/usage all", None),
        ("antigravity:gemini-4-neon", "/usage claude", "claude"),
    ):
        buffer = StringIO()
        runtime = SimpleNamespace(agent=SimpleNamespace(model=None), history=[])
        app = PreviewApp(model=model, runtime=runtime, console=Console(file=buffer))
        app.handle(command)
        assert f"Report:{expected or 'all'}" in buffer.getvalue()

    assert seen == ["antigravity", "claude", "openai-codex", "grok", None, None, "claude"]

    buffer = StringIO()
    runtime = SimpleNamespace(agent=SimpleNamespace(model=None), history=[])
    app = PreviewApp(
        model="antigravity:gemini-4-neon", runtime=runtime, console=Console(file=buffer)
    )
    app.handle("/usage bogus")
    assert "Usage: /usage [claude|openai-codex|antigravity|grok|all]" in buffer.getvalue()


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
    assert usage.claude_summary("Total cost: $0.00", email="enterprise@company.com") == {
        "provider": "claude",
        "windows": [],
        "email": "enterprise@company.com",
    }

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


def test_claude_summary_asks_for_limits_without_the_transcript_scan(monkeypatch):
    limits = {
        "limits": [
            {"kind": "session", "percent": 5, "resets_at": "2026-12-25T07:50:00+00:00"},
            {"kind": "weekly_all", "percent": 18, "resets_at": "2026-12-29T01:00:00+00:00"},
        ]
    }
    init = json.dumps({"type": "system", "subtype": "init"})

    def answer(response):
        reply = {"type": "control_response", "response": response}
        return f"{init}\nnot json\n[]\n{json.dumps(reply)}\n"

    monkeypatch.setattr(usage, "_start_claude_auth_status", lambda *_: None)
    calls = fake_cli(monkeypatch, answer({"response": {"rate_limits": limits}}))
    windows = usage.claude_usage_summary()["windows"]
    assert [(w["key"], w["used_percent"]) for w in windows] == [("5h", 5), ("weekly", 18)]
    ((args, kwargs),) = calls
    assert "/usage" not in args and args[-2:] == ["--setting-sources", ""]
    assert json.loads(kwargs["input"])["request"] == {
        "subtype": "get_usage",
        "skip_behaviors": True,
    }

    # An older CLI, or a login with no limits to report: `/usage` says why.
    for response in (
        {"subtype": "error", "error": "Unsupported control request"},
        {"response": {"rate_limits": None}},
        {"response": {"rate_limits": {"limits": []}}},
        {
            "response": {
                "rate_limits": {
                    "extra_usage": {"is_enabled": True, "monthly_limit": None, "used_credits": 5}
                }
            }
        },
    ):
        calls = fake_cli(monkeypatch, answer(response) + cli_json(CLI_REPORT))
        assert [w["key"] for w in usage.claude_usage_summary()["windows"]] == ["5h", "weekly"]
        assert ["/usage" in args for args, _ in calls] == [False, True]
        # The app allows the whole command 35 seconds.
        assert sum(kwargs["timeout"] for _, kwargs in calls) <= 30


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


def _cli_stream(result: str, usage_report: dict | None = None, *, is_error: bool = False) -> str:
    events: list[dict] = [{"type": "system", "subtype": "init"}]
    assistant: dict = {"type": "assistant", "message": {"role": "assistant", "content": result}}
    if usage_report is not None:
        assistant["usage_report"] = usage_report
    events.append(assistant)
    events.append({"type": "result", "is_error": is_error, "num_turns": 0, "result": result})
    return "\n".join(json.dumps(event) for event in events)


def test_claude_enterprise_monthly_spend_from_stream_json(monkeypatch):
    enterprise_text = (
        "You are currently using your subscription to power your Claude Code usage\n\n"
        "What's contributing to your usage?\n"
        "Last 24h · 10 requests · 2 sessions\n"
    )
    usage_report = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": 523,
                "utilization": 0.65375,
                "currency": "USD",
            },
        }
    }
    dec_now = datetime(2026, 12, 1, 21, 0, tzinfo=UTC).timestamp()
    jan_reset = datetime(2027, 1, 1, 0, 0, tzinfo=UTC).timestamp()

    assert usage.claude_summary(
        enterprise_text,
        now=dec_now,
        email="user@company.example",
        usage_report=usage_report,
    ) == {
        "provider": "claude",
        "windows": [
            {
                "key": "monthly",
                "label": "mo",
                "used_percent": 1,
                "reset_at": jan_reset,
                "used_amount": 5.23,
                "limit_amount": 800.0,
                "currency": "USD",
            }
        ],
        "email": "user@company.example",
    }

    assert usage.claude_lines(enterprise_text, usage_report=usage_report, now=dec_now) == [
        "You are currently using your subscription to power your Claude Code usage",
        "Monthly limit: $5.23 / $800.00 (1% used), resets in 30d 3h",
    ]

    # End-to-end through _fetch_claude_report / claude_usage_summary with NDJSON stream-json.
    fake_cli(monkeypatch, _cli_stream(enterprise_text, usage_report))
    auth_json = json.dumps({"loggedIn": True, "email": "user@company.example"})
    monkeypatch.setattr(usage.subprocess, "Popen", lambda *a, **kw: _FakeAuthProc(auth_json))
    summary = usage.claude_usage_summary()
    assert summary["email"] == "user@company.example"
    assert len(summary["windows"]) == 1
    assert summary["windows"][0]["key"] == "monthly"
    assert summary["windows"][0]["used_amount"] == 5.23
    assert summary["windows"][0]["limit_amount"] == 800.0
    assert summary["windows"][0]["currency"] == "USD"


def test_claude_structured_limits_and_extra_usage_variants():
    mar_now = datetime(2026, 3, 15, 12, 0, tzinfo=UTC).timestamp()
    apr_reset = datetime(2026, 4, 1, 0, 0, tzinfo=UTC).timestamp()
    weekly_iso = "2026-03-22T01:00:00+00:00"
    weekly_ts = datetime(2026, 3, 22, 1, 0, tzinfo=UTC).timestamp()

    # Subscription with structured limits + enabled extra usage appends an extra_usage window.
    sub_report = {
        "rate_limits": {
            "limits": [
                {"kind": "session", "group": "session", "percent": 12, "resets_at": None},
                {"kind": "weekly_all", "group": "weekly", "percent": 34, "resets_at": weekly_iso},
                {"kind": "weekly_scoped", "group": "weekly", "percent": 5, "resets_at": weekly_iso},
            ],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 5000,
                "used_credits": 1250,
                "utilization": None,
                "currency": "EUR",
            },
        }
    }
    assert usage.claude_summary("", now=mar_now, usage_report=sub_report) == {
        "provider": "claude",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 12},
            {"key": "weekly", "label": "wk", "used_percent": 34, "reset_at": weekly_ts},
            {
                "key": "extra_usage",
                "label": "extra",
                "used_percent": 25,
                "reset_at": apr_reset,
                "used_amount": 12.5,
                "limit_amount": 50.0,
                "currency": "EUR",
            },
        ],
    }

    # Disabled extra usage is omitted even when monthly_limit is populated.
    disabled_extra = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": False,
                "monthly_limit": 10000,
                "used_credits": 0,
                "utilization": 0,
                "currency": "USD",
            },
        }
    }
    assert usage.claude_summary("No limits", now=mar_now, usage_report=disabled_extra) == {
        "provider": "claude",
        "windows": [],
    }

    # Unlimited monthly spend: CLI prints spend line; summary keeps bounded windows empty.
    unlimited = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": None,
                "used_credits": 4250,
                "utilization": None,
                "currency": "CAD",
            },
        }
    }
    assert usage.claude_summary("", now=mar_now, usage_report=unlimited)["windows"] == []
    assert usage.claude_lines("", usage_report=unlimited, now=mar_now) == [
        "Monthly spend: 42.50 CAD (no monthly limit)"
    ]

    # Zero-decimal currency (JPY) converts without dividing by 100.
    jpy_report = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": 500,
                "utilization": None,
                "currency": "jpy",
            },
        }
    }
    jpy_summary = usage.claude_summary("", now=mar_now, usage_report=jpy_report)
    assert jpy_summary["windows"][0]["used_amount"] == 500
    assert jpy_summary["windows"][0]["limit_amount"] == 80000
    assert jpy_summary["windows"][0]["currency"] == "JPY"
    assert usage.claude_lines("", usage_report=jpy_report, now=mar_now) == [
        "Monthly limit: ¥500 / ¥80,000 (1% used), resets in 16d 12h"
    ]

    # Logged-out "Estimated cost:" report without usage_report or with empty usage_report.
    assert usage.claude_summary("Estimated cost: $0.0000") == {"provider": "claude", "windows": []}
    for empty_ur in ({}, {"rate_limits": None}, {"rate_limits": {"limits": []}}):
        assert usage.claude_summary("Estimated cost: $0.0000", usage_report=empty_ur) == {
            "provider": "claude",
            "windows": [],
        }
        assert usage.claude_lines("Estimated cost: $0.0000", usage_report=empty_ur) == [
            "No Claude subscription login; run /login claude."
        ]

    # Zero or negative monthly_limit is NOT misreported as unlimited.
    for bad_limit in (0, -100, "80000"):
        bad_report = {
            "rate_limits": {
                "limits": [],
                "extra_usage": {
                    "is_enabled": True,
                    "monthly_limit": bad_limit,
                    "used_credits": 0,
                    "currency": "USD",
                },
            }
        }
        assert usage.claude_summary("", now=mar_now, usage_report=bad_report)["windows"] == []
        assert usage.claude_lines("", usage_report=bad_report, now=mar_now) == [
            "No limits reported for this login."
        ]

    # used_credits=None with a positive monthly_limit defaults to $0.00 used.
    fresh_seat = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": None,
                "utilization": None,
                "currency": "USD",
            },
        }
    }
    fresh_win = usage.claude_summary("", now=mar_now, usage_report=fresh_seat)["windows"][0]
    assert fresh_win["used_amount"] == 0.0
    assert fresh_win["limit_amount"] == 800.0
    assert fresh_win["used_percent"] == 0

    # Near-100% spend ($797 / $800) caps at 99% while under cap; over-cap clamps to 100%.
    near_cap = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": 79700,
                "utilization": 99.625,
                "currency": "USD",
            },
        }
    }
    assert (
        usage.claude_summary("", now=mar_now, usage_report=near_cap)["windows"][0]["used_percent"]
        == 99
    )
    over_cap = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": 85000,
                "utilization": 106.25,
                "currency": "USD",
            },
        }
    }
    assert (
        usage.claude_summary("", now=mar_now, usage_report=over_cap)["windows"][0]["used_percent"]
        == 100
    )

    # Explicit extra_usage.resets_at takes precedence over synthesized 1st-of-next-month UTC.
    custom_reset_iso = "2026-03-25T00:00:00+00:00"
    custom_reset_ts = datetime(2026, 3, 25, 0, 0, tzinfo=UTC).timestamp()
    custom_reset_report = {
        "rate_limits": {
            "limits": [],
            "extra_usage": {
                "is_enabled": True,
                "monthly_limit": 80000,
                "used_credits": 500,
                "currency": "USD",
                "resets_at": custom_reset_iso,
            },
        }
    }
    assert (
        usage.claude_summary("", now=mar_now, usage_report=custom_reset_report)["windows"][0][
            "reset_at"
        ]
        == custom_reset_ts
    )

    # Numberless prose mentioning "extra usage" does not suppress the spend line,
    # whereas a line with digits and "Spend limit" deduplicates cleanly.
    prose = "Extra usage is enabled for your organization"
    assert len(usage.claude_lines(prose, usage_report=fresh_seat, now=mar_now)) == 2
    already_shown = "Spend limit: $0.00 / $800.00 spent"
    assert usage.claude_lines(already_shown, usage_report=fresh_seat, now=mar_now) == [
        already_shown
    ]

    # Non-ASCII 3-letter currency falls back to USD (matching Swift).
    assert usage._currency_code("ÜSD") == "USD"

    # NDJSON parsing does not split on Unicode U+2028 inside JSON strings.
    unicode_stream = "\n".join(
        [
            json.dumps({"type": "assistant", "text": "a\u2028b", "usage_report": fresh_seat}),
            json.dumps({"type": "result", "is_error": False, "result": "ok\u2028still ok"}),
        ]
    )
    res, ur = usage._parse_claude_output(unicode_stream)
    assert res is not None and res["result"] == "ok\u2028still ok"
    assert ur == fresh_seat
