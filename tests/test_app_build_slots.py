"""Pcode.app's shared build slots (app/scripts/build_slot.py and build.sh), with a fake Xcode."""

import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).parent.parent / "app/scripts"
PINS = "app/macos/Pcode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"


@pytest.fixture
def builds():
    """Start stand-ins for running builds; whatever is left is killed at the end."""
    started = []

    def start() -> subprocess.Popen:
        started.append(subprocess.Popen(["sleep", "60"]))
        return started[-1]

    yield start
    for build in started:
        build.kill()
        build.wait()


def claim(root: Path, build: subprocess.Popen, checkout: str, count: int = 2):
    result = subprocess.run(
        [sys.executable, SCRIPTS / "build_slot.py", root, str(count), str(build.pid), checkout],
        capture_output=True,
        text=True,
    )
    assert result.returncode in (0, 75), result.stderr
    return int(result.stdout) if result.returncode == 0 else result.stdout.strip()


def release(root: Path, slot: int) -> None:
    (root / str(slot) / "owner").unlink()


def test_builds_beyond_the_slots_wait_in_order(tmp_path, builds):
    one, two, three, four = (builds() for _ in range(4))
    assert claim(tmp_path, one, "/w/one") == 1
    assert claim(tmp_path, two, "/w/two") == 2
    assert claim(tmp_path, three, "/w/three") == "0 ahead; building: one, two"
    assert claim(tmp_path, four, "/w/four") == "1 ahead; building: one, two"
    release(tmp_path, 1)
    # The later arrival asks first and still waits.
    assert claim(tmp_path, four, "/w/four") == "1 ahead; building: two"
    assert claim(tmp_path, three, "/w/three") == 1


def test_a_checkout_goes_back_to_the_slot_it_warmed(tmp_path, builds):
    assert claim(tmp_path, builds(), "/w/one") == 1
    assert claim(tmp_path, builds(), "/w/two") == 2
    release(tmp_path, 1)
    release(tmp_path, 2)
    assert claim(tmp_path, builds(), "/w/two") == 2


def test_a_new_checkout_takes_a_warm_slot_over_an_empty_one(tmp_path, builds):
    assert claim(tmp_path, builds(), "/w/one") == 1
    release(tmp_path, 1)
    assert claim(tmp_path, builds(), "/w/two") == 1


def test_dead_builds_give_up_their_slot_and_place(tmp_path, builds):
    owner, waiter, last = builds(), builds(), builds()
    assert claim(tmp_path, owner, "/w/one", count=1) == 1
    assert claim(tmp_path, waiter, "/w/two", count=1) == "0 ahead; building: one"
    assert claim(tmp_path, last, "/w/three", count=1) == "1 ahead; building: one"
    for build in (owner, waiter):
        build.kill()
        build.wait()
    assert claim(tmp_path, last, "/w/three", count=1) == 1


def test_a_reused_pid_does_not_hold_a_slot(tmp_path, builds):
    old, new = builds(), builds()
    assert claim(tmp_path, old, "/w/one", count=1) == 1
    (tmp_path / "1/owner").write_text(f"{old.pid}\nThu Jan  1 00:00:00 1970\n")
    assert claim(tmp_path, new, "/w/two", count=1) == 1


def test_a_build_in_another_timezone_sees_the_same_owner(tmp_path, builds, monkeypatch):
    monkeypatch.setenv("TZ", "Asia/Tokyo")
    assert claim(tmp_path, builds(), "/w/one", count=1) == 1
    monkeypatch.setenv("TZ", "America/Denver")
    assert claim(tmp_path, builds(), "/w/two", count=1) == "0 ahead; building: one"


@pytest.mark.parametrize("ios", [False, True])
def test_a_slot_stays_taken_until_its_xcodebuild_exits(tmp_path, builds, ios):
    assert claim(tmp_path, builds(), "/w/one", count=1) == 1
    derived = tmp_path / ("ios-build/abc" if ios else "1/derived")
    marker = tmp_path / "1/ios-derived"
    if ios:
        marker.write_text(f"{derived}\n")
    release(tmp_path, 1)
    following = builds()
    xcodebuild = subprocess.Popen(
        [sys.executable, "-c", "import time; time.sleep(60)", "xcodebuild"]
        + ["-derivedDataPath", derived, "test"]
    )
    try:
        assert claim(tmp_path, following, "/w/two", count=1) == "0 ahead; building: one"
    finally:
        xcodebuild.kill()
        xcodebuild.wait()
    assert claim(tmp_path, following, "/w/two", count=1) == 1
    assert not marker.exists()


FAKE_XCODEBUILD = """#!/bin/sh
case "$*" in *-resolvePackageDependencies*) exit 0 ;; esac
echo "$PWD" >> "$FAKE_LOG"
echo "$PWD/app/macos/Sources/A.swift:1: error: nope"
printf '\\377 not UTF-8\\n'
while [ -e "$FAKE_HOLD" ]; do sleep 0.1; done
exit "${FAKE_EXIT:-0}"
"""


@pytest.mark.skipif(sys.platform != "darwin", reason="build.sh only runs on macOS")
class TestBuildScript:
    @pytest.fixture
    def env(self, tmp_path):
        fakes = tmp_path / "bin"
        fakes.mkdir()
        for name, body in {
            "xcodebuild": FAKE_XCODEBUILD,
            "xcrun": """#!/bin/sh
if [ "$2" = list ]; then
    echo '{"devices":{"ios":[{"name":"iPhone","udid":"test","state":"Booted"}]}}'
fi
""",
            "xcode-select": "#!/bin/sh\necho /Applications/Xcode.app/Contents/Developer\n",
        }.items():
            (fakes / name).write_text(body)
            (fakes / name).chmod(0o755)
        env = {k: v for k, v in os.environ.items() if not k.startswith("PCODE_")}
        return env | {
            "HOME": str(tmp_path / "home"),
            "PATH": f"{fakes}:/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "PCODE_BUILD_ON": "local",
            "FAKE_LOG": str(tmp_path / "log"),
            "FAKE_HOLD": str(tmp_path / "hold"),
        }

    def checkout(self, tmp_path: Path, name: str) -> Path:
        root = tmp_path / name
        (root / "app/scripts").mkdir(parents=True)
        for script in (
            "build.sh",
            "build_queue.sh",
            "ios.sh",
            "compile_here.sh",
            "remote_mac.py",
            "build_slot.py",
            "test_sources.py",
        ):
            shutil.copy(SCRIPTS / script, root / "app/scripts")
        (root / "app/ios").mkdir()
        (root / "scripts").mkdir()
        shutil.copy(SCRIPTS.parent.parent / "scripts/swift_boundaries.py", root / "scripts")
        kit = root / "app/scripts/ghosttykit.sh"
        kit.write_text("#!/bin/sh\nln -sfn /kit app/macos/GhosttyKit\n")
        kit.chmod(0o755)
        for file in (
            "app/macos/Sources/A.swift",
            "app/macos/Sources/B.swift",
            "app/ghostty.lock",
            "tests/data/x.json",
            PINS,
        ):
            (root / file).parent.mkdir(parents=True, exist_ok=True)
            (root / file).write_text("same\n")
        return root

    def build(self, root: Path, env: dict, *args: str, **extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [root / "app/scripts/build.sh", *(args or ("--test",))],
            env=env | extra,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=60,
        )

    def test_github_builds_when_it_can_and_this_mac_otherwise(self, tmp_path, env):
        root = self.checkout(tmp_path, "one")
        remote = root / "app/scripts/remote_mac.py"
        for status, builds_here in ((0, False), (1, False), (75, True)):
            remote.write_text(f"import sys; print(sys.argv[1:]); sys.exit({status})")
            done = self.build(root, env)
            assert "['test']" in done.stdout
            assert (tmp_path / "log").exists() == builds_here, done.stderr
            assert done.returncode == (status if not builds_here else 0)
            (tmp_path / "log").unlink(missing_ok=True)

        # Strips -only-testing:PcodeTests/ remotely; falls back locally on --clean or other args.
        (root / "app/macos/Tests").mkdir(parents=True, exist_ok=True)
        (root / "app/macos/Tests/ATests.swift").write_text("struct ATests {}\n")
        remote.write_text("import sys; print(sys.argv[1:]); sys.exit(0)")
        done = self.build(root, env, "--test", "--", "-only-testing:PcodeTests/ATests")
        assert "['test', 'ATests']" in done.stdout and not (tmp_path / "log").exists()
        done = self.build(root, env, "--no-install", "--debug")
        assert "['build', 'debug']" in done.stdout and not (tmp_path / "log").exists()
        done = self.build(root, env, "--clean", "--test")
        assert (tmp_path / "log").exists() and done.returncode == 0

    def test_switching_checkouts_touches_only_what_differs(self, tmp_path, env):
        one, two = self.checkout(tmp_path, "one"), self.checkout(tmp_path, "two")
        assert self.build(one, env).returncode == 0
        slot = tmp_path / "home/Library/Caches/pcode/build-slots/1"
        sources = slot / "src/app/macos/Sources"
        (sources / "Gone.swift").write_text("another checkout's file")
        for file in sources.iterdir():
            os.utime(file, (1, 1))
        (two / "app/macos/Sources/A.swift").write_text("diff\n")  # same size

        assert self.build(two, env).returncode == 0
        assert (sources / "A.swift").read_text() == "diff\n"
        assert (sources / "A.swift").stat().st_mtime > 1
        assert (sources / "B.swift").stat().st_mtime == 1
        assert not (sources / "Gone.swift").exists()
        assert os.readlink(slot / "src/app/macos/GhosttyKit") == "/kit"
        assert not (slot / "owner").exists()

    def test_failures_keep_their_status_and_name_the_checkouts_files(self, tmp_path, env):
        one = self.checkout(tmp_path, "one")
        result = self.build(one, env, FAKE_EXIT="65")
        assert result.returncode == 65
        assert f"{one.resolve()}/app/macos/Sources/A.swift:1: error: nope" in result.stdout
        assert "build-slots/1/src" not in result.stdout

    @pytest.mark.parametrize("slots", [1, 2])
    def test_only_as_many_builds_run_as_there_are_slots(self, tmp_path, env, slots):
        log, hold = tmp_path / "log", tmp_path / "hold"
        hold.touch()
        if slots != 1:
            env["PCODE_BUILD_SLOTS"] = str(slots)
        running = [
            subprocess.Popen(
                [self.checkout(tmp_path, f"w{n}") / "app/scripts" / script, arg],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            for n, (script, arg) in enumerate([("build.sh", "--test"), ("ios.sh", "test")] * 2)
        ]
        try:
            deadline = time.monotonic() + 40
            while not log.exists() or len(log.read_text().splitlines()) < slots:
                assert time.monotonic() < deadline
                time.sleep(0.1)
            time.sleep(3)  # longer than a waiting build sleeps between attempts
            assert len(set(log.read_text().splitlines())) == slots
            assert len(log.read_text().splitlines()) == slots
        finally:
            hold.unlink()
        assert [build.wait(timeout=60) for build in running] == [0] * 4
        assert len(log.read_text().splitlines()) == 4
