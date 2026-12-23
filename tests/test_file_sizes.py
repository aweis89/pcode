"""scripts/file_sizes.py: line limits that only go down."""

import importlib.util
import json
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "file_sizes.py"
spec = importlib.util.spec_from_file_location("file_sizes", SCRIPT)
file_sizes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(file_sizes)

BIG = "src/pcode/big.py"


@pytest.fixture
def check(tmp_path):
    source = tmp_path / BIG
    source.parent.mkdir(parents=True)
    baseline = tmp_path / "sizes.json"

    def run(lines, ceilings, *args):
        source.write_text("x\n" * lines)
        baseline.write_text(json.dumps(ceilings))
        status = file_sizes.main(["--root", str(tmp_path), "--baseline", str(baseline), *args])
        return status, json.loads(baseline.read_text())

    return run


@pytest.mark.parametrize(
    ("lines", "ceilings", "status"),
    [
        (1500, {}, 0),
        (1501, {}, 1),
        (2000, {BIG: 2000}, 0),
        (2001, {BIG: 2000}, 1),
        (1701, {BIG: 2000}, 0),
        (1700, {BIG: 2000}, 1),
        # A little under the general limit is no reason to nag yet.
        (1490, {BIG: 1600}, 0),
    ],
)
def test_a_file_must_fit_its_ceiling_and_keep_what_it_shed(check, lines, ceilings, status):
    assert check(lines, ceilings)[0] == status


def test_update_lowers_and_drops_ceilings(check):
    assert check(1710, {BIG: 2400}, "--update") == (0, {BIG: 1800})
    assert check(1200, {BIG: 2400}, "--update") == (0, {})
    assert check(10, {"src/pcode/gone.py": 2400}, "--update") == (0, {})


def test_update_never_raises_or_adds_a_ceiling(check):
    assert check(2500, {BIG: 2400}, "--update") == (1, {BIG: 2400})
    assert check(2500, {}, "--update") == (1, {})


def test_the_repository_fits_its_limits():
    assert file_sizes.main([]) == 0
