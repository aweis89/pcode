"""Which models the user picks and writes to most, so the pickers can list those first.

`model-usage.json` in the state directory holds two times per `/model` entry (a model,
`team:NAME`, `chain:NAME` or `auto`): `last`, when it was last used, and `score`, its
frecency. Uses fade with a half-life, and the score is stored as the moment at which it
will have faded to one use. That moment only moves when the model is used, so entries
compare without knowing the time; Pcode.app reads the same file (`ModelUsage.swift`).
"""

import json
import math
import time
from collections.abc import Collection, Sequence
from pathlib import Path

from filelock import FileLock

from pcode.preferences import write_json

HALF_LIFE = 3 * 24 * 3600.0
# Faded to a sixteenth of a use: no longer worth listing.
FORGET_AFTER = 4 * HALF_LIFE
# The most models listed first.
LIMIT = 5
# How many of those are the latest used, however little: the ones being switched between.
LATEST = 2


def _path() -> Path:
    from pcode.antigravity import _state_dir

    return _state_dir() / "model-usage.json"


def _read(path: Path) -> dict[str, dict[str, float]]:
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    if not isinstance(data, dict):
        return {}
    return {
        spec: entry
        for spec, entry in data.items()
        if isinstance(entry, dict)
        and all(type(entry.get(key)) in (int, float) for key in ("score", "last"))
    }


def record(spec: str, *, now: float | None = None) -> None:
    """Count one use of `spec`: a pick, or a message sent to it."""
    now = time.time() if now is None else now
    path = _path()
    path.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(path) + ".lock", timeout=1):
        used = {key: e for key, e in _read(path).items() if now - e["score"] < FORGET_AFTER}
        faded = 0.0
        if spec in used:
            faded = 2 ** ((used[spec]["score"] - now) / HALF_LIFE)
        used[spec] = {"score": now + HALF_LIFE * math.log2(faded + 1), "last": now}
        write_json(path, used)


def frequent(
    models: Collection[str], providers: Collection[str] = (), *, now: float | None = None
) -> list[str]:
    """The entries used most of late, best first: ones in `models`, or typed IDs of `providers`."""
    now = time.time() if now is None else now
    used = {
        spec: entry
        for spec, entry in _read(_path()).items()
        if now - entry["score"] < FORGET_AFTER
        and (spec in models or spec.partition(":")[0] in providers)
    }
    by_score = sorted(used, key=lambda spec: -used[spec]["score"])
    latest = sorted(used, key=lambda spec: -used[spec]["last"])[:LATEST]
    others = [spec for spec in by_score if spec not in latest]
    chosen = {*latest, *others[: LIMIT - len(latest)]}
    return [spec for spec in by_score if spec in chosen]


def frequent_first(models: Sequence[str], providers: Collection[str] = ()) -> list[str]:
    """`models` with the frequent ones moved (or, for a typed ID, added) to the front."""
    first = frequent(models, providers)
    return [*first, *(model for model in models if model not in first)]
