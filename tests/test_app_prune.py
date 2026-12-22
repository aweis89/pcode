"""app/scripts/prune.sh: which installed Pcode.app bundles go, and when."""

import shutil
import subprocess
from pathlib import Path

import pytest

PRUNE = Path(__file__).parent.parent / "app/scripts/prune.sh"


@pytest.fixture
def checkout(tmp_path):
    scripts = tmp_path / "app/scripts"
    scripts.mkdir(parents=True)
    shutil.copy(PRUNE, scripts)
    for name in ("a", "b", "c", "now"):
        (tmp_path / f"builds/pcode-{name}.app/Contents").mkdir(parents=True)
    (tmp_path / "builds/current").symlink_to("pcode-now.app")
    return tmp_path


def prune(checkout: Path, *args: str) -> set[str]:
    subprocess.run(["sh", checkout / "app/scripts/prune.sh", *args], check=True)
    return {app.name for app in (checkout / "builds").glob("pcode-*.app")}


ALL = {"pcode-a.app", "pcode-b.app", "pcode-c.app", "pcode-now.app"}


def test_prunes_all_but_the_current_build(checkout):
    assert prune(checkout, "--dry-run") == ALL
    assert prune(checkout) == {"pcode-now.app"}


def test_over_waits_for_a_batch(checkout):
    assert prune(checkout, "--over", "3") == ALL
    assert prune(checkout, "--over", "2") == {"pcode-now.app"}


@pytest.mark.parametrize("count", ["--dry-run", "ten"])
def test_a_bad_count_prunes_nothing(checkout, count):
    with pytest.raises(subprocess.CalledProcessError):
        prune(checkout, "--over", count)
    assert prune(checkout, "--dry-run") == ALL
