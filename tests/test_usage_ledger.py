"""Tests for local subscription usage ledger and retail API cost estimates."""

import asyncio
import json
import os
import sqlite3
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai.messages import ModelResponse, TextPart
from pydantic_ai.usage import RequestUsage

from pcode import usage, usage_ledger
from pcode.profiles import DEFAULT_PROFILE_ID, Profile, ProfilesConfig, save_profiles
from pcode.sessions import SessionInfo
from pcode.token_accounting import TokenAccounting


def test_normalize_and_retail_provider_mapping():
    assert usage_ledger.normalize_model_name("claude:claude-opus-5-5[1m]") == "claude-opus-5-5"
    assert usage_ledger.normalize_model_name("antigravity:gemini-4-neon+high") == "gemini-4-neon"
    assert usage_ledger.retail_provider_for("claude", "claude-opus-5-5") == "anthropic"
    assert usage_ledger.retail_provider_for("openai-codex", "gpt-6.2-astra") == "openai"
    assert usage_ledger.retail_provider_for("antigravity", "gemini-4-neon") == "google"
    assert usage_ledger.retail_provider_for("antigravity", "claude-opus-5-5") == "anthropic"
    assert usage_ledger.retail_provider_for("antigravity", "gpt-6.2-sol") == "openai"


def test_estimate_api_cost_respects_cache_splits_and_base_tier():
    # claude-opus-5-5: $4/M input, $20/M output, $0.20/M cache read, $5/M 5m write, $8/M 1h write
    cost = usage_ledger.estimate_api_cost_usd(
        provider="claude",
        model="claude-opus-5-5",
        input_tokens=1_000_000,
        output_tokens=100_000,
        cache_read_tokens=800_000,
        cache_write_tokens=100_000,
    )
    # 100k*$4 + 800k*$0.2 + 100k*$5 + 100k*$20 = 0.40 + 0.16 + 0.50 + 2.00 = $3.06
    assert cost == pytest.approx(3.06, rel=1e-6)

    cost_1h = usage_ledger.estimate_api_cost_usd(
        provider="claude",
        model="claude-opus-5-5",
        input_tokens=1_000_000,
        output_tokens=0,
        cache_read_tokens=0,
        cache_write_tokens=1_000_000,
        cache_write_1h_tokens=1_000_000,
    )
    assert cost_1h == pytest.approx(8.0, rel=1e-6)

    # Malformed cache_read > input_tokens clamps cleanly instead of raising.
    clamped = usage_ledger.estimate_api_cost_usd(
        provider="claude",
        model="claude-opus-5-5",
        input_tokens=100,
        output_tokens=0,
        cache_read_tokens=1_000_000,
    )
    assert clamped == pytest.approx(0.20, rel=1e-6)

    # Unknown models return None rather than crashing.
    assert (
        usage_ledger.estimate_api_cost_usd(
            provider="antigravity",
            model="totally-unknown-future-model-99",
            input_tokens=10_000,
            output_tokens=1_000,
        )
        is None
    )

    # Aggregated Antigravity turns use base tier rather than falsely triggering >200k tiers.
    single = usage_ledger.estimate_api_cost_usd(
        provider="antigravity",
        model="gemini-3.1-pro-preview",
        input_tokens=100_000,
        output_tokens=10_000,
        cache_read_tokens=80_000,
        aggregated=False,
    )
    fifty_sum = usage_ledger.estimate_api_cost_usd(
        provider="antigravity",
        model="gemini-3.1-pro-preview",
        input_tokens=5_000_000,
        output_tokens=500_000,
        cache_read_tokens=4_000_000,
        aggregated=True,
    )
    assert single is not None and fifty_sum is not None
    assert fifty_sum == pytest.approx(single * 50, rel=1e-6)


def test_record_and_query_5h_weekly_profiles_and_groups(tmp_path):
    db = tmp_path / "ledger.sqlite3"
    now = 1_800_000_000.0
    reset_5h = now + 2 * 3600  # window started 3h ago
    reset_wk = now + 4 * 86400  # window started 3d ago

    # Non-subscription provider is ignored.
    assert not usage_ledger.record_usage(
        provider="anthropic",
        model="claude-opus-5-5",
        usage=RequestUsage(input_tokens=100_000, output_tokens=10_000),
        timestamp=now - 60,
        path=db,
    )

    req = RequestUsage(
        input_tokens=1_000_000,
        output_tokens=100_000,
        cache_read_tokens=800_000,
        cache_write_tokens=100_000,
    )  # $3.06 on claude-opus-5-5

    # Inside both 5h and weekly (1h ago)
    assert usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=now - 3600, path=db
    )
    # Inside weekly only (2 days ago)
    assert usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=now - 2 * 86400, path=db
    )
    # Older than weekly window (8 days ago) -> excluded
    assert usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=now - 8 * 86400, path=db
    )
    # Different profile inside 5h -> excluded from default profile
    assert usage_ledger.record_usage(
        provider="claude",
        model="claude-opus-5-5",
        usage=req,
        timestamp=now - 600,
        profile_id="WORK-PROFILE-1",
        path=db,
    )
    # Unpriced model inside 5h -> marks partial=True
    assert usage_ledger.record_usage(
        provider="claude",
        model="claude-unreleased-99",
        usage=req,
        timestamp=now - 300,
        path=db,
    )

    cost_5h = usage_ledger.query_window_cost(
        provider="claude", window_key="5h", reset_at=reset_5h, now=now, path=db, backfill=False
    )
    assert cost_5h is not None
    assert cost_5h.usd == pytest.approx(3.06, rel=1e-6)
    assert cost_5h.priced_requests == 1
    assert cost_5h.unpriced_requests == 1
    assert cost_5h.partial

    cost_wk = usage_ledger.query_window_cost(
        provider="claude", window_key="weekly", reset_at=reset_wk, now=now, path=db, backfill=False
    )
    assert cost_wk is not None
    assert cost_wk.usd == pytest.approx(6.12, rel=1e-6)
    assert cost_wk.priced_requests == 2
    assert cost_wk.partial

    work_5h = usage_ledger.query_window_cost(
        provider="claude",
        window_key="5h",
        reset_at=reset_5h,
        now=now,
        profile_id="WORK-PROFILE-1",
        path=db,
        backfill=False,
    )
    assert work_5h is not None
    assert work_5h.usd == pytest.approx(3.06, rel=1e-6)
    assert not work_5h.partial

    # Expired or missing reset_at returns None.
    assert (
        usage_ledger.query_window_cost(
            provider="claude", window_key="5h", reset_at=now - 10, now=now, path=db, backfill=False
        )
        is None
    )
    assert (
        usage_ledger.query_window_cost(
            provider="claude", window_key="5h", reset_at=None, now=now, path=db, backfill=False
        )
        is None
    )

    # Antigravity splits Gemini vs Claude/GPT quota groups.
    assert usage_ledger.record_usage(
        provider="antigravity",
        model="gemini-4-neon",
        usage=RequestUsage(
            input_tokens=1_000_000, output_tokens=100_000, cache_read_tokens=800_000
        ),
        timestamp=now - 120,
        path=db,
    )
    assert usage_ledger.record_usage(
        provider="antigravity",
        model="claude-opus-5-5",
        usage=req,
        timestamp=now - 120,
        path=db,
    )
    gem = usage_ledger.query_window_cost(
        provider="antigravity",
        window_key="5h",
        reset_at=reset_5h,
        now=now,
        group_name="Gemini Models",
        path=db,
        backfill=False,
    )
    cg = usage_ledger.query_window_cost(
        provider="antigravity",
        window_key="5h",
        reset_at=reset_5h,
        now=now,
        group_name="Claude and GPT models",
        path=db,
        backfill=False,
    )
    assert gem is not None and cg is not None
    assert gem.priced_requests == 1
    assert cg.priced_requests == 1
    assert cg.usd == pytest.approx(3.06, rel=1e-6)
    assert gem.usd != cg.usd


def _make_session_with_responses(
    sessions_dir: Path,
    session_id: str,
    workspace: Path,
    messages: list[tuple[str, dict]],
    *,
    mtime: float,
) -> None:
    sdir = sessions_dir / session_id
    sdir.mkdir(parents=True, exist_ok=True)
    iso = datetime.fromtimestamp(mtime, tz=UTC).isoformat()
    info = SessionInfo(
        id=session_id,
        model="claude:claude-opus-5-5",
        workspace=str(workspace),
        created=iso,
        updated=iso,
        packages={},
    )
    (sdir / "session.json").write_text(info.model_dump_json())
    steps = sdir / "steps.sqlite3"
    conn = sqlite3.connect(steps)
    conn.execute(
        "CREATE TABLE snapshot_messages ("
        "sha256 TEXT PRIMARY KEY, message TEXT NOT NULL) WITHOUT ROWID"
    )
    conn.executemany(
        "INSERT INTO snapshot_messages (sha256, message) VALUES (?, ?)",
        [(sha, json.dumps(msg)) for sha, msg in messages],
    )
    conn.commit()
    conn.close()
    os.utime(steps, (mtime, mtime))


def test_backfill_deduplicates_forks_resolves_profiles_and_skips_live(tmp_path):
    sessions_dir = tmp_path / "sessions"
    db = tmp_path / "ledger.sqlite3"
    work_dir = tmp_path / "work-repo"
    personal_dir = tmp_path / "personal-repo"
    work_dir.mkdir()
    personal_dir.mkdir()

    work_profile = Profile(
        id="11111111-1111-1111-1111-111111111111", name="Work", directories=[str(work_dir)]
    )
    save_profiles(
        ProfilesConfig(profiles=[Profile(id=DEFAULT_PROFILE_ID, name="Default"), work_profile])
    )

    now = 1_800_000_000.0
    ts_old = now - 3600
    ts_live = now - 60

    # Record one live event first; backfill must skip responses >= ts_live - 2s.
    live_usage = RequestUsage(
        input_tokens=1_000_000,
        output_tokens=100_000,
        cache_read_tokens=800_000,
        cache_write_tokens=100_000,
    )
    assert usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=live_usage, timestamp=ts_live, path=db
    )

    shared_msg = {
        "kind": "response",
        "provider_name": "claude",
        "model_name": "claude-opus-5-5",
        "timestamp": datetime.fromtimestamp(ts_old, tz=UTC).isoformat(),
        "usage": {
            "input_tokens": 1_000_000,
            "output_tokens": 100_000,
            "cache_read_tokens": 800_000,
            "cache_write_tokens": 100_000,
            "cache_write_1h_tokens": 0,
        },
    }
    live_dup_msg = {
        **shared_msg,
        "timestamp": datetime.fromtimestamp(ts_live, tz=UTC).isoformat(),
    }
    work_msg = {
        **shared_msg,
        "timestamp": datetime.fromtimestamp(ts_old - 60, tz=UTC).isoformat(),
    }

    # Two forked personal sessions carry the exact same sha256 -> counted once!
    _make_session_with_responses(
        sessions_dir,
        "s-orig",
        personal_dir,
        [("sha-shared", shared_msg), ("sha-live", live_dup_msg)],
        mtime=now,
    )
    _make_session_with_responses(
        sessions_dir, "s-fork", personal_dir, [("sha-shared", shared_msg)], mtime=now
    )
    _make_session_with_responses(
        sessions_dir, "s-work", work_dir, [("sha-work", work_msg)], mtime=now
    )

    inserted = usage_ledger.backfill_from_sessions(sessions_dir=sessions_dir, path=db, now=now)
    assert inserted == 2  # sha-shared (once) + sha-work; sha-live skipped

    # Second run inserts 0 because sha256 is unique.
    assert usage_ledger.backfill_from_sessions(sessions_dir=sessions_dir, path=db, now=now) == 0

    default_cost = usage_ledger.query_window_cost(
        provider="claude", window_key="5h", reset_at=now + 3600, now=now, path=db, backfill=False
    )
    assert default_cost is not None
    # 1 live ($3.06) + 1 backfilled ($3.06) = $6.12
    assert default_cost.usd == pytest.approx(6.12, rel=1e-6)
    assert default_cost.priced_requests == 2

    work_cost = usage_ledger.query_window_cost(
        provider="claude",
        window_key="5h",
        reset_at=now + 3600,
        now=now,
        profile_id=work_profile.id,
        path=db,
        backfill=False,
    )
    assert work_cost is not None
    assert work_cost.usd == pytest.approx(3.06, rel=1e-6)


def test_token_accounting_writes_subscription_responses_to_ledger(monkeypatch, tmp_path):
    db = tmp_path / "ledger.sqlite3"
    monkeypatch.setenv("PCODE_USAGE_LEDGER", str(db))
    now = datetime(2026, 12, 5, 12, 0, tzinfo=UTC)
    resp = ModelResponse(
        parts=[TextPart("ok")],
        usage=RequestUsage(
            input_tokens=1_000_000,
            output_tokens=100_000,
            cache_read_tokens=800_000,
            cache_write_tokens=100_000,
        ),
        model_name="claude-opus-5-5",
        provider_name="claude",
        timestamp=now,
    )
    seen = []
    cap = TokenAccounting(record=seen.append)
    result = asyncio.run(
        cap.after_model_request(SimpleNamespace(), request_context=SimpleNamespace(), response=resp)
    )
    assert result is resp
    assert len(seen) == 1

    cost = usage_ledger.query_window_cost(
        provider="claude",
        window_key="5h",
        reset_at=now.timestamp() + 3600,
        now=now.timestamp() + 10,
        path=db,
        backfill=False,
    )
    assert cost is not None
    assert cost.usd == pytest.approx(3.06, rel=1e-6)


def test_attach_api_equivalents_enriches_5h_and_weekly_only(tmp_path):
    db = tmp_path / "ledger.sqlite3"
    now = 1_800_000_000.0
    req = RequestUsage(
        input_tokens=1_000_000,
        output_tokens=100_000,
        cache_read_tokens=800_000,
        cache_write_tokens=100_000,
    )
    usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=now - 1800, path=db
    )
    usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=now - 2 * 86400, path=db
    )

    summary = {
        "provider": "claude",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 12, "reset_at": now + 3 * 3600},
            {"key": "weekly", "label": "wk", "used_percent": 34, "reset_at": now + 4 * 86400},
            {
                "key": "extra_usage",
                "label": "extra",
                "used_percent": 10,
                "reset_at": now + 15 * 86400,
                "used_amount": 5.0,
                "limit_amount": 50.0,
                "currency": "USD",
            },
        ],
    }
    enriched = usage.attach_api_equivalents(summary, now=now, ledger_path=db, backfill=False)
    assert enriched["windows"][0]["api_equivalent_usd"] == pytest.approx(3.06, rel=1e-4)
    assert enriched["windows"][1]["api_equivalent_usd"] == pytest.approx(6.12, rel=1e-4)
    assert "api_equivalent_usd" not in enriched["windows"][2]

    lines = usage._annotate_claude_lines(
        [
            "Current session: 12% used · resets in 3h",
            "Current week (all models): 34% used · resets in 4d",
        ],
        enriched,
    )
    assert lines == [
        "Current session: 12% used · resets in 3h (~$3.06 API value)",
        "Current week (all models): 34% used · resets in 4d (~$6.12 API value)",
    ]

    # Model-specific weekly line before `all models` must not steal the weekly annotation.
    reordered = usage._annotate_claude_lines(
        [
            "Current week (Sonnet only): 5% used · resets in 4d",
            "Current week (all models): 34% used · resets in 4d",
        ],
        enriched,
    )
    assert reordered == [
        "Current week (Sonnet only): 5% used · resets in 4d",
        "Current week (all models): 34% used · resets in 4d (~$6.12 API value)",
    ]


def test_tiny_nonzero_cost_codex_and_antigravity_annotations(tmp_path):
    db = tmp_path / "ledger.sqlite3"
    now = 1_800_000_000.0

    # Tiny non-zero usage (< $0.0001) keeps a positive floor in JSON so Python and Swift agree.
    usage_ledger.record_usage(
        provider="openai-codex@work",
        model="gpt-6-luna",
        usage=RequestUsage(input_tokens=100, output_tokens=20),
        timestamp=now - 60,
        path=db,
    )
    codex_body = {
        "plan_type": "plus",
        "rate_limit": {
            "primary_window": {
                "used_percent": 5,
                "limit_window_seconds": 5 * 3600,
                "reset_at": now + 3 * 3600,
            },
            "secondary_window": {
                "used_percent": 10,
                "limit_window_seconds": 7 * 86400,
                "reset_at": now + 5 * 86400,
            },
        },
    }
    codex_sum = usage.attach_api_equivalents(
        usage.codex_summary(codex_body), now=now, ledger_path=db, backfill=False
    )
    assert codex_sum["windows"][0]["api_equivalent_usd"] == 0.0001
    codex_text = usage.codex_lines(codex_body, now=now, api_equivalents=codex_sum)
    assert any("(<$0.01 API value)" in line for line in codex_text)

    # Antigravity multi-group enrichment and text annotation.
    usage_ledger.record_usage(
        provider="antigravity",
        model="gemini-4-neon",
        usage=RequestUsage(
            input_tokens=1_000_000, output_tokens=100_000, cache_read_tokens=800_000
        ),
        timestamp=now - 60,
        path=db,
    )
    usage_ledger.record_usage(
        provider="antigravity",
        model="claude-opus-5-5",
        usage=RequestUsage(
            input_tokens=1_000_000,
            output_tokens=100_000,
            cache_read_tokens=800_000,
            cache_write_tokens=100_000,
        ),
        timestamp=now - 60,
        path=db,
    )
    r5_iso = datetime.fromtimestamp(now + 2 * 3600, tz=UTC).isoformat()
    rw_iso = datetime.fromtimestamp(now + 5 * 86400, tz=UTC).isoformat()
    agy_body = {
        "command": {
            "data": {
                "groups": [
                    {
                        "name": "Gemini Models",
                        "buckets": [
                            {"window": "5h", "remaining_fraction": 0.8, "reset_time": r5_iso},
                            {"window": "weekly", "remaining_fraction": 0.9, "reset_time": rw_iso},
                        ],
                    },
                    {
                        "name": "Claude and GPT models",
                        "buckets": [
                            {"window": "5h", "remaining_fraction": 0.7, "reset_time": r5_iso},
                        ],
                    },
                ]
            }
        }
    }
    agy_sum = usage.attach_api_equivalents(
        usage.antigravity_summary(agy_body), now=now, ledger_path=db, backfill=False
    )
    assert agy_sum["groups"][0]["windows"][0]["api_equivalent_usd"] == pytest.approx(2.22, rel=1e-4)
    assert agy_sum["groups"][1]["windows"][0]["api_equivalent_usd"] == pytest.approx(3.06, rel=1e-4)
    # Default windows stay in sync with groups[0].
    assert agy_sum["windows"][0]["api_equivalent_usd"] == pytest.approx(2.22, rel=1e-4)
    agy_text = usage.antigravity_lines(agy_body, now=now, api_equivalents=agy_sum)
    assert any("Gemini Models (5h)" in line and "(~$2.22 API value)" in line for line in agy_text)
    assert any(
        "Claude and GPT models (5h)" in line and "(~$3.06 API value)" in line for line in agy_text
    )


def test_ensure_backfilled_idempotent_and_reads_wal_mtime(tmp_path):
    sessions_dir = tmp_path / "sessions"
    db = tmp_path / "ledger.sqlite3"
    ws = tmp_path / "repo"
    ws.mkdir()

    now = 1_800_000_000.0
    ancient = now - 30 * 86400
    msg = {
        "kind": "response",
        "provider_name": "claude",
        "model_name": "claude-opus-5-5",
        "timestamp": datetime.fromtimestamp(now - 600, tz=UTC).isoformat(),
        "usage": {
            "input_tokens": 1_000_000,
            "output_tokens": 100_000,
            "cache_read_tokens": 800_000,
            "cache_write_tokens": 100_000,
        },
    }
    # Main steps.sqlite3 has an old mtime, but steps.sqlite3-wal was touched recently.
    _make_session_with_responses(sessions_dir, "s-wal", ws, [("sha-wal", msg)], mtime=ancient)
    wal = sessions_dir / "s-wal" / "steps.sqlite3-wal"
    wal.write_bytes(b"")
    os.utime(wal, (now, now))

    inserted = usage_ledger.backfill_from_sessions(sessions_dir=sessions_dir, path=db, now=now)
    assert inserted == 1

    # Add another session after backfill_v1 was marked; ensure_backfilled is a no-op.
    _make_session_with_responses(sessions_dir, "s-after", ws, [("sha-after", msg)], mtime=now)
    usage_ledger.ensure_backfilled(path=db, sessions_dir=sessions_dir)
    cost = usage_ledger.query_window_cost(
        provider="claude", window_key="5h", reset_at=now + 3600, now=now, path=db, backfill=False
    )
    assert cost is not None
    assert cost.priced_requests == 1


def test_session_naming_records_subscription_usage(monkeypatch, tmp_path):
    from contextlib import asynccontextmanager

    from pcode import session_naming

    db = tmp_path / "ledger.sqlite3"
    monkeypatch.setenv("PCODE_USAGE_LEDGER", str(db))
    now = datetime(2026, 12, 5, 12, 0, tzinfo=UTC)
    resp = ModelResponse(
        parts=[TextPart("Fix login bug")],
        usage=RequestUsage(input_tokens=500, output_tokens=20),
        model_name="claude-haiku-5-5",
        provider_name="claude",
        timestamp=now,
    )

    class FakeStream:
        def __aiter__(self):
            return self

        async def __anext__(self):
            raise StopAsyncIteration

        def get(self):
            return resp

    @asynccontextmanager
    async def fake_stream(*args, **kwargs):
        yield FakeStream()

    monkeypatch.setattr(
        "pcode.agent.side_model",
        lambda model, effort: SimpleNamespace(model=SimpleNamespace(system="claude"), settings={}),
    )
    monkeypatch.setattr("pydantic_ai.direct.model_request_stream", fake_stream)

    title = asyncio.run(session_naming.suggest_title("claude:claude-haiku-5-5", "fix login"))
    assert title == "Fix login bug"
    cost = usage_ledger.query_window_cost(
        provider="claude",
        window_key="5h",
        reset_at=now.timestamp() + 3600,
        now=now.timestamp() + 10,
        path=db,
        backfill=False,
    )
    assert cost is not None
    assert cost.priced_requests == 1
    assert cost.has_cost


def test_compaction_summarize_records_subscription_usage(monkeypatch, tmp_path):
    from pydantic_ai.messages import ModelRequest, UserPromptPart
    from pydantic_ai.usage import RunUsage

    from pcode import compaction

    db = tmp_path / "ledger.sqlite3"
    monkeypatch.setenv("PCODE_USAGE_LEDGER", str(db))

    async def fake_compact_now(strategy, messages, *, model, focus, usage):
        if usage is not None:
            usage.incr(
                RequestUsage(
                    input_tokens=1_000_000,
                    output_tokens=100_000,
                    cache_read_tokens=800_000,
                    cache_write_tokens=100_000,
                )
            )
        return messages  # unchanged -> returns early after finally records usage

    monkeypatch.setattr(compaction, "compact_now", fake_compact_now)

    async def noop_refresh(model):
        return None

    monkeypatch.setattr("pcode.model_metadata.refresh_context", noop_refresh)

    class FakeModel:
        model_id = "claude@personal:claude-opus-5-5"
        system = "claude"
        model_name = "claude-opus-5-5"
        provider = None

    fake_model = FakeModel()
    run_usage = RunUsage()
    result = asyncio.run(
        compaction.summarize(
            [ModelRequest(parts=[UserPromptPart("hello")])],
            model=fake_model,
            usage=run_usage,
            window=200_000,
        )
    )
    assert not result.changed
    now = datetime.now(tz=UTC).timestamp()
    cost = usage_ledger.query_window_cost(
        provider="claude",
        window_key="5h",
        reset_at=now + 3600,
        now=now + 10,
        path=db,
        backfill=False,
    )
    assert cost is not None
    assert cost.usd == pytest.approx(3.06, rel=1e-6)


def _make_legacy_pcode_messages_session(
    sessions_dir: Path,
    session_id: str,
    workspace: Path,
    messages: list[tuple[str, dict]],
    *,
    mtime: float,
) -> None:
    import zlib

    sdir = sessions_dir / session_id
    sdir.mkdir(parents=True)
    iso = datetime.fromtimestamp(mtime, tz=UTC).isoformat()
    info = SessionInfo(
        id=session_id,
        workspace=str(workspace),
        project=str(workspace),
        model="claude:claude-opus-5-5",
        created=iso,
        updated=iso,
        packages={},
    )
    (sdir / "session.json").write_text(info.model_dump_json())
    steps = sdir / "steps.sqlite3"
    conn = sqlite3.connect(steps)
    conn.execute(
        "CREATE TABLE pcode_messages (hash TEXT PRIMARY KEY, body BLOB NOT NULL) WITHOUT ROWID"
    )
    conn.executemany(
        "INSERT INTO pcode_messages (hash, body) VALUES (?, ?)",
        [(h, zlib.compress(json.dumps(msg).encode("utf-8"))) for h, msg in messages],
    )
    conn.commit()
    conn.close()
    os.utime(steps, (mtime, mtime))


def test_query_total_cost_and_usage_json_total(monkeypatch, tmp_path, capsys):
    db = tmp_path / "ledger.sqlite3"
    monkeypatch.setenv("PCODE_USAGE_LEDGER", str(db))
    # Empty ledger returns None and $0 JSON payload.
    assert usage_ledger.query_total_cost(path=db, backfill=False) is None
    assert usage.total_usage_summary(ledger_path=db, backfill=False) == {"api_equivalent_usd": 0.0}

    now = 1_800_000_000.0
    old_ts = now - 120 * 86400  # > 90 days ago — must never be pruned!
    req = RequestUsage(
        input_tokens=1_000_000,
        output_tokens=100_000,
        cache_read_tokens=800_000,
        cache_write_tokens=100_000,
    )
    assert usage_ledger.record_usage(
        provider="claude", model="claude-opus-5-5", usage=req, timestamp=old_ts, path=db
    )
    assert usage_ledger.record_usage(
        provider="antigravity",
        model="gemini-4-neon",
        usage=RequestUsage(input_tokens=500_000, output_tokens=50_000),
        timestamp=now - 3600,
        path=db,
    )
    # Unpriced model marks total as partial.
    assert usage_ledger.record_usage(
        provider="openai-codex",
        model="mystery-unpriced-model-xyz",
        usage=RequestUsage(input_tokens=10_000, output_tokens=1_000),
        timestamp=now - 1800,
        path=db,
    )
    # Other profile must be excluded from default profile's total.
    assert usage_ledger.record_usage(
        provider="claude",
        model="claude-opus-5-5",
        usage=req,
        timestamp=now - 600,
        profile_id="11111111-1111-1111-1111-111111111111",
        path=db,
    )

    total = usage_ledger.query_total_cost(path=db, backfill=False)
    assert total is not None
    assert total.priced_requests == 2
    assert total.unpriced_requests == 1
    assert total.partial
    assert total.since_ts == pytest.approx(old_ts, abs=1e-3)
    assert set(total.by_provider) == {"claude", "antigravity"}
    assert total.usd == pytest.approx(
        total.by_provider["claude"] + total.by_provider["antigravity"], rel=1e-6
    )

    # CLI `--usage-json total` prints the structured total without needing a network call.
    monkeypatch.setattr(usage_ledger, "ensure_backfilled", lambda **kw: None)
    assert usage.print_usage_json(["total"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["api_equivalent_usd"] == pytest.approx(total.usd, rel=1e-4)
    assert payload["api_equivalent_partial"] is True
    assert payload["since"] == pytest.approx(old_ts, abs=1e-2)
    assert list(payload["by_provider"]) == ["claude", "antigravity"]

    # `/usage` all report includes the all-time total section with provider breakdown.
    monkeypatch.setattr(usage, "claude_usage", lambda: ["Plan: max"])
    monkeypatch.setattr(usage, "codex_usage", lambda: ["Plan: plus"])
    monkeypatch.setattr(usage, "antigravity_usage", lambda: ["Gemini Models (5h): 5% used"])
    report = usage.usage_report()
    assert report[-2] == "All-time total"
    assert "API value" in report[-1]
    assert "Claude Code" in report[-1]
    assert "Antigravity" in report[-1]


def test_full_history_backfill_reads_legacy_pcode_messages_and_deduplicates(tmp_path):
    sessions_dir = tmp_path / "sessions"
    db = tmp_path / "ledger.sqlite3"
    ws = tmp_path / "repo"
    ws.mkdir()

    now = 1_800_000_000.0
    ts_old = now - 120 * 86400  # 120 days ago (older than old 90d retention & 8d backfill)
    ts_dup = now - 30 * 86400
    ts_recent = now - 3600

    def _resp(ts: float, provider: str = "claude") -> dict:
        return {
            "kind": "response",
            "provider_name": provider,
            "model_name": "claude-opus-5-5",
            "timestamp": datetime.fromtimestamp(ts, tz=UTC).isoformat(),
            "usage": {
                "input_tokens": 1_000_000,
                "output_tokens": 100_000,
                "cache_read_tokens": 800_000,
                "cache_write_tokens": 100_000,
            },
        }

    # Legacy compressed `pcode_messages` session with:
    # - an old response (120d ago),
    # - a response also migrated into `snapshot_messages` (30d ago),
    # - a recent response (1h ago) that `backfill_v1` will already insert via `s-modern`.
    _make_legacy_pcode_messages_session(
        sessions_dir,
        "s-legacy",
        ws,
        [
            ("pm-old", _resp(ts_old)),
            ("pm-dup", _resp(ts_dup)),
            ("pm-recent-dup", _resp(ts_recent)),
        ],
        mtime=ts_old,
    )
    # Modern `snapshot_messages` session with a re-serialized duplicate of `ts_dup`
    # under a second sha256 (matching resumed migrated sessions in `sessions._store_once`).
    _make_session_with_responses(
        sessions_dir,
        "s-modern",
        ws,
        [
            ("sha-dup-1", _resp(ts_dup)),
            ("sha-dup-2", _resp(ts_dup)),
            ("sha-recent", _resp(ts_recent)),
        ],
        mtime=ts_recent,
    )
    # Interrupted migration session: both an empty `snapshot_messages` table and
    # a populated legacy `pcode_messages` table coexist in the same DB.
    ts_interrupted = now - 95 * 86400
    _make_legacy_pcode_messages_session(
        sessions_dir,
        "s-interrupted",
        ws,
        [("pm-interrupted", _resp(ts_interrupted))],
        mtime=ts_interrupted,
    )
    interrupted_conn = sqlite3.connect(sessions_dir / "s-interrupted" / "steps.sqlite3")
    interrupted_conn.execute(
        "CREATE TABLE snapshot_messages ("
        "sha256 TEXT PRIMARY KEY, message TEXT NOT NULL) WITHOUT ROWID"
    )
    interrupted_conn.commit()
    interrupted_conn.close()

    # Bounded `max_age_days=8` backfill stamps `backfill_v1` (NOT `backfill_v2_all`).
    inserted_v1 = usage_ledger.backfill_from_sessions(
        sessions_dir=sessions_dir, path=db, max_age_days=8, now=now
    )
    assert inserted_v1 == 1

    # Window-only `ensure_backfilled(require_full=False)` sees `backfill_v1` and returns
    # without scanning full history.
    usage_ledger.ensure_backfilled(path=db, sessions_dir=sessions_dir, require_full=False)
    pre_upgrade = usage_ledger.query_total_cost(path=db, backfill=False)
    assert pre_upgrade is not None
    assert pre_upgrade.priced_requests == 1

    # Full `ensure_backfilled(require_full=True)` upgrades to `backfill_v2_all` without
    # duplicating `sha-recent`/`pm-recent-dup` or `sha-dup-1`/`sha-dup-2`/`pm-dup`,
    # while still picking up `pm-old` and `pm-interrupted`.
    usage_ledger.ensure_backfilled(path=db, sessions_dir=sessions_dir, require_full=True)
    total = usage_ledger.query_total_cost(path=db, backfill=False)
    assert total is not None
    # Exactly 4 distinct responses: ts_old + ts_interrupted + ts_dup + ts_recent (each $3.06).
    assert total.priced_requests == 4
    assert total.usd == pytest.approx(12.24, rel=1e-6)
    assert total.since_ts == pytest.approx(ts_old, abs=1e-3)


def test_ledger_handles_relative_paths(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    rel_db = Path("rel_ledger.sqlite3")
    rel_sessions = Path("rel_sessions")
    ws = tmp_path / "repo"
    ws.mkdir()
    now = 1_800_000_000.0
    _make_session_with_responses(
        rel_sessions,
        "s1",
        ws,
        [
            (
                "sha-rel",
                {
                    "kind": "response",
                    "provider_name": "claude",
                    "model_name": "claude-opus-5-5",
                    "timestamp": datetime.fromtimestamp(now - 600, tz=UTC).isoformat(),
                    "usage": {
                        "input_tokens": 1_000_000,
                        "output_tokens": 100_000,
                        "cache_read_tokens": 800_000,
                        "cache_write_tokens": 100_000,
                    },
                },
            )
        ],
        mtime=now,
    )
    usage_ledger.ensure_backfilled(path=rel_db, sessions_dir=rel_sessions)
    total = usage_ledger.query_total_cost(path=rel_db, backfill=False)
    assert total is not None
    assert total.priced_requests == 1
    assert total.usd == pytest.approx(3.06, rel=1e-6)
