"""Local SQLite ledger of subscription token usage and estimated retail API cost.

Subscription providers (`claude`, `openai-codex`, `antigravity`) report quota
percentages and reset times, not token counts or retail dollar equivalents.
Recording each completed model response as it arrives lets `/usage` and the
native Plan Usage card estimate how much standard API credit value pcode has
used in the current 5-hour and weekly windows.

Costs are calculated per response at write time via `genai-prices` so models
with tiered long-context pricing are evaluated per request rather than on a
week's summed tokens. Antigravity is the one exception: `agy acp` reports one
aggregated usage blob per prompt across all internal tool steps, so tiered
Antigravity models are evaluated at their base tier to avoid inflating multi-
step prompts into long-context pricing.
"""

from __future__ import annotations

import functools
import json
import logging
import math
import os
import re
import sqlite3
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from filelock import FileLock, Timeout

log = logging.getLogger(__name__)

LEDGER_ENV = "PCODE_USAGE_LEDGER"
SUBSCRIPTION_PROVIDERS = frozenset({"claude", "openai-codex", "antigravity"})
WINDOW_LENGTHS: dict[str, float] = {
    "5h": 5.0 * 3600.0,
    "weekly": 7.0 * 86400.0,
}
_RECENT_BACKFILL_META_KEY = "backfill_v1"
_BACKFILL_META_KEY = "backfill_v2_all"
_RECENT_BACKFILL_DAYS = 8
_SQLITE_TIMEOUT = 5.0
_BACKFILL_LOCK_TIMEOUT = 30.0
_WINDOW_BACKFILL_LOCK_TIMEOUT = 2.0
_BACKFILL_WORKERS = 8

_MODEL_SUFFIX_RE = re.compile(r"(?:\[[^\]]*\]|\+[^\s]+)+$")
_OPENAI_FAMILY_RE = re.compile(r"(?:^|[-_/])(?:gpt|o1|o3|o4|codex)(?:[-_.\d]|$)")

_SCHEMA = """
CREATE TABLE IF NOT EXISTS usage_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ts REAL NOT NULL,
    profile_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    cache_write_1h_tokens INTEGER NOT NULL DEFAULT 0,
    api_cost_usd REAL,
    source_hash TEXT UNIQUE
);
CREATE INDEX IF NOT EXISTS idx_usage_events_lookup
    ON usage_events (profile_id, provider, ts);
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""


@dataclass(frozen=True)
class WindowCost:
    """Estimated retail API cost for pcode requests inside one quota window."""

    usd: float
    priced_requests: int
    unpriced_requests: int = 0

    @property
    def partial(self) -> bool:
        return self.unpriced_requests > 0

    @property
    def has_cost(self) -> bool:
        return self.priced_requests > 0 and self.usd > 0.0


@dataclass(frozen=True)
class LedgerTotal:
    """All-time estimated retail API cost across subscription providers for one profile."""

    usd: float
    priced_requests: int
    unpriced_requests: int = 0
    since_ts: float | None = None
    by_provider: dict[str, float] = field(default_factory=dict)

    @property
    def partial(self) -> bool:
        return self.unpriced_requests > 0

    @property
    def has_cost(self) -> bool:
        return self.priced_requests > 0 and self.usd > 0.0


def ledger_path() -> Path:
    """Path to the local usage ledger SQLite database."""
    if override := os.environ.get(LEDGER_ENV, "").strip():
        return Path(override).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local" / "state"))
    return state / "pcode" / "usage_ledger.sqlite3"


def _connect(path: Path) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    new_file = not path.exists()
    conn = sqlite3.connect(path, timeout=_SQLITE_TIMEOUT)
    try:
        if new_file:
            try:
                os.chmod(path, 0o600)
            except OSError:
                pass
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute(f"PRAGMA busy_timeout={int(_SQLITE_TIMEOUT * 1000)}")
        conn.executescript(_SCHEMA)
    except Exception:
        conn.close()
        raise
    return conn


def _connect_readonly(path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(f"{path.resolve().as_uri()}?mode=ro", uri=True, timeout=_SQLITE_TIMEOUT)
    try:
        conn.execute(f"PRAGMA busy_timeout={int(_SQLITE_TIMEOUT * 1000)}")
    except Exception:
        conn.close()
        raise
    return conn


def normalize_model_name(model: str) -> str:
    """Strip any `provider:` prefix and trailing `[1m]` / `+effort` qualifiers."""
    cleaned = model.strip()
    if ":" in cleaned:
        _, _, cleaned = cleaned.partition(":")
    cleaned = _MODEL_SUFFIX_RE.sub("", cleaned).strip()
    return cleaned


def retail_provider_for(provider: str, model: str) -> str:
    """Map a subscription provider name to its `genai-prices` retail API provider ID."""
    if provider == "claude":
        return "anthropic"
    if provider == "openai-codex":
        return "openai"
    if provider == "antigravity":
        lowered = normalize_model_name(model).lower()
        if "claude" in lowered:
            return "anthropic"
        if _OPENAI_FAMILY_RE.search(lowered):
            return "openai"
        return "google"
    return provider


def model_matches_group(model: str, group_name: str | None) -> bool:
    """Whether `model` belongs to an Antigravity quota group (e.g. Gemini vs. Claude/GPT)."""
    if not group_name:
        return True
    group = group_name.lower()
    lowered = normalize_model_name(model).lower()
    wants_claude_gpt = "claude" in group or "gpt" in group
    wants_gemini = "gemini" in group
    if wants_claude_gpt and not wants_gemini:
        return "claude" in lowered or bool(_OPENAI_FAMILY_RE.search(lowered))
    if wants_gemini and not wants_claude_gpt:
        return "gemini" in lowered
    return True


def _non_negative_int(value: Any) -> int:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    if not math.isfinite(value) or value <= 0:
        return 0
    return int(value)


@functools.lru_cache(maxsize=256)
def _resolve_model_price(retail_provider: str, norm_model: str, *, base_only: bool) -> Any | None:
    """Resolve and cache a model's `genai-prices` `ModelPrice` (optionally base-tier only)."""
    from genai_prices import Usage, calc_price
    from genai_prices.types import ModelPrice, TieredPrices

    from pcode.models import unlisted_openai_model

    if retail_provider == "openai" and (unlisted := unlisted_openai_model(norm_model)):
        norm_model = unlisted[0]  # Priced like its twin until genai-prices lists it.
    try:
        mp = calc_price(
            Usage(input_tokens=1, output_tokens=1),
            norm_model,
            provider_id=retail_provider,
        ).model_price
    except LookupError, ValueError:
        return None

    if not base_only:
        return mp

    has_tiers = any(
        isinstance(val, TieredPrices) for key, val in mp.__dict__.items() if not key.startswith("_")
    )
    if not has_tiers:
        return mp
    flat_kwargs = {
        key: (val.base if isinstance(val, TieredPrices) else val)
        for key, val in mp.__dict__.items()
        if not key.startswith("_") and val is not None
    }
    return ModelPrice(**flat_kwargs)


def estimate_api_cost_usd(
    *,
    provider: str,
    model: str,
    input_tokens: int,
    output_tokens: int,
    cache_read_tokens: int = 0,
    cache_write_tokens: int = 0,
    cache_write_1h_tokens: int = 0,
    timestamp: datetime | None = None,
    aggregated: bool = False,
) -> float | None:
    """Estimate standard retail API credit cost (USD) for one request's token usage.

    Returns `None` when the model is unknown to `genai-prices` or has no usage.
    """
    del timestamp  # Current standard API pricing is used; cached lookup avoids regex scans.
    norm_model = normalize_model_name(model)
    if not norm_model:
        return None

    in_tok = _non_negative_int(input_tokens)
    out_tok = _non_negative_int(output_tokens)
    read_tok = _non_negative_int(cache_read_tokens)
    write_tok = _non_negative_int(cache_write_tokens)
    write_1h_tok = min(_non_negative_int(cache_write_1h_tokens), write_tok)
    # Pydantic AI defines `input_tokens` as including cached reads and writes;
    # clamp up if a provider reports inconsistent counts so `genai-prices` stays valid.
    in_tok = max(in_tok, read_tok + write_tok)
    if in_tok == 0 and out_tok == 0:
        return 0.0

    retail_provider = retail_provider_for(provider, norm_model)
    mp = _resolve_model_price(retail_provider, norm_model, base_only=aggregated)
    if mp is None:
        return None

    from genai_prices import Usage

    usage = Usage(
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=read_tok,
        cache_write_tokens=write_tok,
        cache_write_1h_tokens=write_1h_tok,
    )
    try:
        return float(mp.calc_price(usage)["total_price"])
    except ValueError:
        return None


def record_usage(
    *,
    provider: str | None,
    model: str | None,
    usage: Any,
    timestamp: datetime | float | None = None,
    profile_id: str | None = None,
    path: Path | None = None,
) -> bool:
    """Append one completed subscription request to the local usage ledger.

    Never raises: ledger failures are logged so they cannot interrupt a model turn.
    Returns True if a row was written.
    """
    if not provider:
        return False
    provider = provider.partition("@")[0]
    if provider not in SUBSCRIPTION_PROVIDERS:
        return False
    norm_model = normalize_model_name(model or "")
    if not norm_model:
        return False

    in_tok = _non_negative_int(getattr(usage, "input_tokens", 0))
    out_tok = _non_negative_int(getattr(usage, "output_tokens", 0))
    read_tok = _non_negative_int(getattr(usage, "cache_read_tokens", 0))
    write_tok = _non_negative_int(getattr(usage, "cache_write_tokens", 0))
    write_1h_tok = min(_non_negative_int(getattr(usage, "cache_write_1h_tokens", 0)), write_tok)
    in_tok = max(in_tok, read_tok + write_tok)
    if in_tok == 0 and out_tok == 0:
        return False

    if isinstance(timestamp, datetime):
        ts = timestamp.timestamp()
        ts_dt = timestamp
    elif isinstance(timestamp, (int, float)) and math.isfinite(timestamp):
        ts = float(timestamp)
        ts_dt = datetime.fromtimestamp(ts, tz=UTC)
    else:
        ts = time.time()
        ts_dt = datetime.fromtimestamp(ts, tz=UTC)

    if profile_id is None:
        from pcode.profiles import active_profile_id

        resolved_profile = active_profile_id()
    else:
        resolved_profile = profile_id.strip().upper()

    cost_usd = estimate_api_cost_usd(
        provider=provider,
        model=norm_model,
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=read_tok,
        cache_write_tokens=write_tok,
        cache_write_1h_tokens=write_1h_tok,
        timestamp=ts_dt,
        aggregated=(provider == "antigravity"),
    )

    db_path = path or ledger_path()
    try:
        conn = _connect(db_path)
        try:
            conn.execute(
                """
                INSERT INTO usage_events (
                    ts, profile_id, provider, model,
                    input_tokens, output_tokens, cache_read_tokens,
                    cache_write_tokens, cache_write_1h_tokens, api_cost_usd
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    ts,
                    resolved_profile,
                    provider,
                    norm_model,
                    in_tok,
                    out_tok,
                    read_tok,
                    write_tok,
                    write_1h_tok,
                    cost_usd,
                ),
            )
            conn.commit()
        finally:
            conn.close()
    except OSError, sqlite3.Error:
        log.warning("Could not write usage ledger at %s", db_path, exc_info=True)
        return False
    return True


def record_response(
    response: Any, *, profile_id: str | None = None, path: Path | None = None
) -> bool:
    """Record a `ModelResponse` from `TokenAccounting.after_model_request`."""
    provider = getattr(response, "provider_name", None)
    model = getattr(response, "model_name", None)
    usage = getattr(response, "usage", None)
    timestamp = getattr(response, "timestamp", None)
    if usage is None:
        return False
    return record_usage(
        provider=provider,
        model=model,
        usage=usage,
        timestamp=timestamp,
        profile_id=profile_id,
        path=path,
    )


def _parse_iso_ts(raw: Any) -> float | None:
    if not isinstance(raw, str) or not raw:
        return None
    try:
        return datetime.fromisoformat(raw).timestamp()
    except ValueError:
        return None


def _parse_response_tuple(
    raw_msg: str,
    *,
    source_hash: str,
    profile_id: str,
    cutoff: float | None,
    upper_ts: float | None,
) -> tuple[float, str, str, str, int, int, int, int, int, str] | None:
    if '"kind":"response"' not in raw_msg and '"kind": "response"' not in raw_msg:
        return None
    try:
        msg = json.loads(raw_msg)
    except ValueError:
        return None
    if not isinstance(msg, dict) or msg.get("kind") != "response":
        return None
    raw_provider = msg.get("provider_name")
    if not isinstance(raw_provider, str):
        return None
    provider = raw_provider.partition("@")[0]
    if provider not in SUBSCRIPTION_PROVIDERS:
        return None
    ts = _parse_iso_ts(msg.get("timestamp"))
    if ts is None:
        return None
    if cutoff is not None and ts < cutoff:
        return None
    if upper_ts is not None and ts >= upper_ts:
        return None
    norm_model = normalize_model_name(str(msg.get("model_name") or ""))
    if not norm_model:
        return None
    usage = msg.get("usage")
    if not isinstance(usage, dict):
        return None
    in_tok = _non_negative_int(usage.get("input_tokens"))
    out_tok = _non_negative_int(usage.get("output_tokens"))
    read_tok = _non_negative_int(usage.get("cache_read_tokens"))
    write_tok = _non_negative_int(usage.get("cache_write_tokens"))
    write_1h_tok = min(_non_negative_int(usage.get("cache_write_1h_tokens")), write_tok)
    in_tok = max(in_tok, read_tok + write_tok)
    if in_tok == 0 and out_tok == 0:
        return None
    return (
        ts,
        profile_id,
        provider,
        norm_model,
        in_tok,
        out_tok,
        read_tok,
        write_tok,
        write_1h_tok,
        source_hash,
    )


def _decode_legacy_body(body: Any) -> str | None:
    if isinstance(body, str):
        return body
    if not isinstance(body, (bytes, bytearray, memoryview)):
        return None
    raw_bytes = bytes(body)
    try:
        return zlib.decompress(raw_bytes).decode("utf-8")
    except zlib.error, UnicodeDecodeError:
        try:
            return raw_bytes.decode("utf-8")
        except UnicodeDecodeError:
            return None


def _scan_session_steps(
    steps_db: Path,
    profile_id: str,
    cutoff: float | None,
    upper_ts: float | None,
    existing_hashes: frozenset[str],
) -> tuple[
    list[tuple[float, str, str, str, int, int, int, int, int, str]],
    list[tuple[float, str, str, str, int, int, int, int, int, str]],
]:
    """Read subscription responses from one session's `steps.sqlite3`.

    Supports both modern `snapshot_messages` and legacy compressed `pcode_messages`,
    scanning both if an interrupted migration left both tables present.
    Returns `(modern_tuples, legacy_tuples)`.
    """
    modern: list[tuple[float, str, str, str, int, int, int, int, int, str]] = []
    legacy: list[tuple[float, str, str, str, int, int, int, int, int, str]] = []
    try:
        sconn = sqlite3.connect(f"{steps_db.resolve().as_uri()}?mode=ro", uri=True, timeout=0.5)
    except OSError, ValueError, sqlite3.Error:
        return modern, legacy
    try:
        tables = {
            row[0]
            for row in sconn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' "
                "AND name IN ('snapshot_messages', 'pcode_messages')"
            )
        }
        if "snapshot_messages" in tables:
            query = (
                "SELECT sha256, message FROM snapshot_messages "
                'WHERE instr(message, \'"kind":"response"\') > 0 '
                'OR instr(message, \'"kind": "response"\') > 0'
            )
            for sha256, raw_msg in sconn.execute(query):
                source_hash = str(sha256)
                if source_hash in existing_hashes or not isinstance(raw_msg, str):
                    continue
                item = _parse_response_tuple(
                    raw_msg,
                    source_hash=source_hash,
                    profile_id=profile_id,
                    cutoff=cutoff,
                    upper_ts=upper_ts,
                )
                if item is not None:
                    modern.append(item)

        if "pcode_messages" in tables:
            for msg_hash, body in sconn.execute("SELECT hash, body FROM pcode_messages"):
                source_hash = f"pm:{msg_hash}"
                if source_hash in existing_hashes:
                    continue
                raw_msg = _decode_legacy_body(body)
                if raw_msg is None:
                    continue
                item = _parse_response_tuple(
                    raw_msg,
                    source_hash=source_hash,
                    profile_id=profile_id,
                    cutoff=cutoff,
                    upper_ts=upper_ts,
                )
                if item is not None:
                    legacy.append(item)
    except sqlite3.Error:
        return modern, legacy
    finally:
        sconn.close()
    return modern, legacy


def backfill_from_sessions(
    *,
    sessions_dir: Path | None = None,
    path: Path | None = None,
    max_age_days: int | None = None,
    now: float | None = None,
) -> int:
    """One-time backfill of subscription responses from saved `steps.sqlite3` files.

    When `max_age_days` is `None` (the default), scans all saved history across
    both modern `snapshot_messages` and legacy `pcode_messages` tables.
    Deduplicates on both `source_hash` and response content signature so forked
    and migrated sessions are never double-counted. Returns the number of inserted rows.
    """
    from pcode.profiles import DEFAULT_PROFILE_ID, load_profiles, resolve_profile
    from pcode.sessions import read_info, session_root

    root = sessions_dir or session_root()
    now_ts = time.time() if now is None else now
    cutoff = None if max_age_days is None else now_ts - max_age_days * 86400.0
    db_path = path or ledger_path()

    # Fast pre-scan bounds: skip responses newer than live recording, hashes
    # already backfilled, and content signatures already in `usage_events`
    # (preventing duplicates when a legacy `pcode_messages` row or re-serialized
    # migrated `snapshot_messages` row carries a different hash).
    upper_ts: float | None = None
    existing_hashes: set[str] = set()
    seen_dedupe_keys: set[tuple[float, str, str, int, int, int, int, int]] = set()
    if db_path.exists():
        try:
            probe = _connect_readonly(db_path)
            try:
                row = probe.execute(
                    "SELECT MIN(ts) FROM usage_events WHERE source_hash IS NULL"
                ).fetchone()
                if row and row[0] is not None:
                    upper_ts = float(row[0]) - 2.0
                for (
                    ts,
                    prov,
                    model,
                    in_t,
                    out_t,
                    read_t,
                    write_t,
                    write_1h_t,
                    src_hash,
                ) in probe.execute(
                    """
                    SELECT ts, provider, model, input_tokens, output_tokens,
                           cache_read_tokens, cache_write_tokens, cache_write_1h_tokens,
                           source_hash
                    FROM usage_events
                    """
                ):
                    if src_hash is not None:
                        existing_hashes.add(str(src_hash))
                    seen_dedupe_keys.add(
                        (
                            float(ts),
                            str(prov),
                            str(model),
                            int(in_t),
                            int(out_t),
                            int(read_t),
                            int(write_t),
                            int(write_1h_t),
                        )
                    )
            finally:
                probe.close()
        except OSError, ValueError, sqlite3.Error:
            pass

    work_items: list[tuple[Path, str]] = []
    if root.is_dir():
        try:
            profiles_cfg = load_profiles()
        except Exception:
            profiles_cfg = None

        for entry in sorted(root.iterdir(), key=lambda p: p.name):
            if not entry.is_dir() or entry.is_symlink():
                continue
            steps_db = entry / "steps.sqlite3"
            try:
                latest_mtime = steps_db.stat().st_mtime
            except OSError:
                continue
            if cutoff is not None:
                # Resumed sessions in WAL mode update `steps.sqlite3-wal` before checkpointing.
                wal_path = entry / "steps.sqlite3-wal"
                try:
                    latest_mtime = max(latest_mtime, wal_path.stat().st_mtime)
                except OSError:
                    pass
                if latest_mtime < cutoff:
                    continue

            profile_id = DEFAULT_PROFILE_ID
            try:
                info = read_info(entry)
                if profiles_cfg is not None:
                    scope = info.project or info.workspace
                    if scope:
                        profile_id = resolve_profile(scope, config=profiles_cfg).profile.id
            except Exception:
                pass

            work_items.append((steps_db, profile_id))

    frozen_existing = frozenset(existing_hashes)
    modern_items: list[tuple[float, str, str, str, int, int, int, int, int, str]] = []
    legacy_items: list[tuple[float, str, str, str, int, int, int, int, int, str]] = []
    if len(work_items) == 1:
        modern_batch, legacy_batch = _scan_session_steps(
            work_items[0][0], work_items[0][1], cutoff, upper_ts, frozen_existing
        )
        modern_items.extend(modern_batch)
        legacy_items.extend(legacy_batch)
    elif len(work_items) > 1:
        workers = min(_BACKFILL_WORKERS, len(work_items))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for modern_batch, legacy_batch in pool.map(
                lambda item: _scan_session_steps(
                    item[0], item[1], cutoff, upper_ts, frozen_existing
                ),
                work_items,
            ):
                modern_items.extend(modern_batch)
                legacy_items.extend(legacy_batch)

    seen_hashes = set(existing_hashes)
    rows_to_insert: list[tuple[Any, ...]] = []

    def append_unique(
        items: list[tuple[float, str, str, str, int, int, int, int, int, str]],
    ) -> None:
        for item in items:
            (
                ts,
                profile_id,
                provider,
                norm_model,
                in_tok,
                out_tok,
                read_tok,
                write_tok,
                write_1h_tok,
                source_hash,
            ) = item
            if source_hash in seen_hashes:
                continue
            dedupe_key = (
                ts,
                provider,
                norm_model,
                in_tok,
                out_tok,
                read_tok,
                write_tok,
                write_1h_tok,
            )
            if dedupe_key in seen_dedupe_keys:
                continue
            seen_hashes.add(source_hash)
            seen_dedupe_keys.add(dedupe_key)
            cost_usd = estimate_api_cost_usd(
                provider=provider,
                model=norm_model,
                input_tokens=in_tok,
                output_tokens=out_tok,
                cache_read_tokens=read_tok,
                cache_write_tokens=write_tok,
                cache_write_1h_tokens=write_1h_tok,
                timestamp=datetime.fromtimestamp(ts, tz=UTC),
                aggregated=(provider == "antigravity"),
            )
            rows_to_insert.append(
                (
                    ts,
                    profile_id,
                    provider,
                    norm_model,
                    in_tok,
                    out_tok,
                    read_tok,
                    write_tok,
                    write_1h_tok,
                    cost_usd,
                    source_hash,
                )
            )

    # Process modern `snapshot_messages` first so migrated forks keep their sha256
    # hash and duplicate re-serialized or legacy copies are skipped by content key.
    append_unique(modern_items)
    append_unique(legacy_items)

    inserted = 0
    try:
        conn = _connect(db_path)
        try:
            # Acquire the write lock before re-checking earliest live ts so a live
            # request that landed during the scan cannot be inserted twice.
            conn.isolation_level = None
            conn.execute("BEGIN IMMEDIATE")
            try:
                row = conn.execute(
                    "SELECT MIN(ts) FROM usage_events WHERE source_hash IS NULL"
                ).fetchone()
                if row and row[0] is not None:
                    live_cutoff = float(row[0]) - 2.0
                    rows_to_insert = [r for r in rows_to_insert if r[0] < live_cutoff]
                if rows_to_insert:
                    before = conn.total_changes
                    conn.executemany(
                        """
                        INSERT OR IGNORE INTO usage_events (
                            ts, profile_id, provider, model,
                            input_tokens, output_tokens, cache_read_tokens,
                            cache_write_tokens, cache_write_1h_tokens, api_cost_usd,
                            source_hash
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        rows_to_insert,
                    )
                    inserted = conn.total_changes - before
                if max_age_days is None:
                    conn.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                        (_BACKFILL_META_KEY, str(int(now_ts))),
                    )
                else:
                    conn.execute(
                        "INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)",
                        (_RECENT_BACKFILL_META_KEY, str(int(now_ts))),
                    )
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
        finally:
            conn.close()
    except OSError, sqlite3.Error:
        log.warning("Could not backfill usage ledger at %s", db_path, exc_info=True)
        return 0
    return inserted


def _has_backfill_marker(db_path: Path, *, require_full: bool) -> bool:
    if not db_path.exists():
        return False
    try:
        conn = _connect_readonly(db_path)
    except OSError, ValueError, sqlite3.Error:
        return False
    try:
        if require_full:
            return (
                conn.execute("SELECT 1 FROM meta WHERE key = ?", (_BACKFILL_META_KEY,)).fetchone()
                is not None
            )
        return (
            conn.execute(
                "SELECT 1 FROM meta WHERE key IN (?, ?)",
                (_BACKFILL_META_KEY, _RECENT_BACKFILL_META_KEY),
            ).fetchone()
            is not None
        )
    except sqlite3.Error:
        return False
    finally:
        conn.close()


def ensure_backfilled(
    *,
    path: Path | None = None,
    sessions_dir: Path | None = None,
    require_full: bool = True,
    timeout: float | None = None,
) -> None:
    """Run the one-time session backfill if this ledger hasn't run it yet.

    With `require_full=True` (used for all-time totals), backfills full history
    (`backfill_v2_all`). With `require_full=False` (used for 5h/weekly windows),
    returns immediately if recent (`backfill_v1`) or full backfill already ran,
    and otherwise runs a fast 8-day backfill with a short lock timeout so
    provider quota fetches never time out waiting behind a full-history scan.
    """
    db_path = path or ledger_path()
    lock_timeout = (
        timeout
        if timeout is not None
        else (_BACKFILL_LOCK_TIMEOUT if require_full else _WINDOW_BACKFILL_LOCK_TIMEOUT)
    )
    try:
        if _has_backfill_marker(db_path, require_full=require_full):
            return
        db_path.parent.mkdir(parents=True, exist_ok=True)
        lock = FileLock(db_path.with_suffix(".lock"), mode=0o600)
        with lock.acquire(timeout=lock_timeout):
            if _has_backfill_marker(db_path, require_full=require_full):
                return
            backfill_from_sessions(
                sessions_dir=sessions_dir,
                path=db_path,
                max_age_days=None if require_full else _RECENT_BACKFILL_DAYS,
            )
    except OSError, sqlite3.Error, Timeout:
        return


def window_bounds(
    window_key: str, reset_at: float | None, now: float
) -> tuple[float, float] | None:
    """`(start_ts, end_ts)` for a `5h` or `weekly` window, or `None` if not computable."""
    length = WINDOW_LENGTHS.get(window_key)
    if length is None or reset_at is None or not math.isfinite(reset_at):
        return None
    remaining = reset_at - now
    # Match PCodeUsageWindow.evenPacePercent: reject expired or wildly distant resets.
    if remaining <= 0.0 or remaining > length * 1.02:
        return None
    start = reset_at - length
    return start, max(now, reset_at)


def _resolve_profile_id(profile_id: str | None) -> str:
    if profile_id is None:
        from pcode.profiles import active_profile_id

        return active_profile_id()
    return profile_id.strip().upper()


def query_window_cost(
    *,
    provider: str,
    window_key: str,
    reset_at: float | None,
    now: float | None = None,
    profile_id: str | None = None,
    group_name: str | None = None,
    path: Path | None = None,
    backfill: bool = True,
) -> WindowCost | None:
    """Sum estimated API cost (USD) for pcode usage inside one `5h` or `weekly` window."""
    if provider not in SUBSCRIPTION_PROVIDERS:
        return None
    now_ts = time.time() if now is None else now
    bounds = window_bounds(window_key, reset_at, now_ts)
    if bounds is None:
        return None
    start_ts, end_ts = bounds

    db_path = path or ledger_path()
    if backfill:
        ensure_backfilled(path=db_path, require_full=False)
    if not db_path.exists():
        return None

    resolved_profile = _resolve_profile_id(profile_id)

    try:
        conn = _connect_readonly(db_path)
        try:
            rows = conn.execute(
                """
                SELECT model, api_cost_usd
                FROM usage_events
                WHERE profile_id = ? AND provider = ? AND ts >= ? AND ts <= ?
                """,
                (resolved_profile, provider, start_ts, end_ts),
            ).fetchall()
        finally:
            conn.close()
    except OSError, sqlite3.Error:
        log.warning("Could not query usage ledger at %s", db_path, exc_info=True)
        return None

    total_usd = 0.0
    priced = 0
    unpriced = 0
    for model, cost in rows:
        if provider == "antigravity" and group_name and not model_matches_group(model, group_name):
            continue
        if cost is None or not math.isfinite(cost):
            unpriced += 1
        else:
            total_usd += float(cost)
            priced += 1

    if priced == 0 and unpriced == 0:
        return None
    return WindowCost(usd=total_usd, priced_requests=priced, unpriced_requests=unpriced)


def query_total_cost(
    *,
    profile_id: str | None = None,
    path: Path | None = None,
    backfill: bool = True,
) -> LedgerTotal | None:
    """Sum all-time estimated API cost (USD) across subscription providers for one profile."""
    db_path = path or ledger_path()
    if backfill:
        ensure_backfilled(path=db_path, require_full=True)
    if not db_path.exists():
        return None

    resolved_profile = _resolve_profile_id(profile_id)
    providers = tuple(sorted(SUBSCRIPTION_PROVIDERS))
    placeholders = ",".join("?" for _ in providers)

    try:
        conn = _connect_readonly(db_path)
        try:
            rows = conn.execute(
                f"""
                SELECT
                    provider,
                    COALESCE(
                        SUM(CASE WHEN api_cost_usd IS NOT NULL THEN api_cost_usd ELSE 0.0 END),
                        0.0
                    ),
                    SUM(CASE WHEN api_cost_usd IS NOT NULL THEN 1 ELSE 0 END),
                    SUM(CASE WHEN api_cost_usd IS NULL THEN 1 ELSE 0 END),
                    MIN(ts)
                FROM usage_events
                WHERE profile_id = ? AND provider IN ({placeholders})
                GROUP BY provider
                """,
                (resolved_profile, *providers),
            ).fetchall()
        finally:
            conn.close()
    except OSError, sqlite3.Error:
        log.warning("Could not query total usage ledger at %s", db_path, exc_info=True)
        return None

    total_usd = 0.0
    priced = 0
    unpriced = 0
    since_ts: float | None = None
    by_provider: dict[str, float] = {}
    for provider, raw_usd, raw_priced, raw_unpriced, raw_min_ts in rows:
        p_priced = int(raw_priced or 0)
        p_unpriced = int(raw_unpriced or 0)
        priced += p_priced
        unpriced += p_unpriced
        if isinstance(raw_usd, (int, float)) and math.isfinite(raw_usd) and raw_usd > 0.0:
            usd_val = float(raw_usd)
            total_usd += usd_val
            by_provider[str(provider)] = usd_val
        if isinstance(raw_min_ts, (int, float)) and math.isfinite(raw_min_ts):
            ts_val = float(raw_min_ts)
            since_ts = ts_val if since_ts is None else min(since_ts, ts_val)

    if priced == 0 and unpriced == 0:
        return None
    return LedgerTotal(
        usd=total_usd,
        priced_requests=priced,
        unpriced_requests=unpriced,
        since_ts=since_ts,
        by_provider=by_provider,
    )
