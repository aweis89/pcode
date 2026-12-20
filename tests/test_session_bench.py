"""Validate benchmark accounting without sampling the machine running the tests."""

from pathlib import Path
from unittest.mock import Mock

import pytest


@pytest.mark.parametrize(
    ("native", "expected"),
    [
        ((True, True), "2 MiB footprint"),
        ((False, False), "6 MiB RSS"),
        ((True, False), "6 MiB RSS"),
    ],
)
def test_session_sample_uses_consistent_memory_units(monkeypatch, capsys, native, expected):
    monkeypatch.syspath_prepend(str(Path(__file__).parents[1] / "dev"))
    import session_bench

    processes = [Mock(), Mock()]
    for process in processes:
        process.memory_info.return_value.rss = 3 * 2**20
    snapshots = [(0, 2**20, 0, 0) if ok else (0, 3 * 2**20, None, None) for ok in native]
    monkeypatch.setattr(session_bench, "counters", Mock(side_effect=snapshots * 2))
    session_bench.sample({"host": processes}, lambda: None)
    output = capsys.readouterr().out
    assert expected in output
    assert ("energy unavailable" in output) == (not all(native))
