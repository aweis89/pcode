"""app/scripts/local-identity.sh: rebuilds signed with it stay the same app to macOS."""

import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parent.parent / "app/scripts/local-identity.sh"

pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="needs macOS codesign")


def run(*args: str | Path) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, capture_output=True, text=True)
    assert result.returncode == 0, f"{args[0]} failed: {result.stderr}"
    return result


@pytest.fixture
def keychain(tmp_path):
    path = tmp_path / "signing.keychain-db"
    yield path
    subprocess.run(["security", "delete-keychain", path], capture_output=True)


def requirement(app: Path, version: str, identity: str, keychain: Path) -> str:
    binary = app / "Contents/MacOS/demo"
    binary.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile("/bin/echo", binary)
    binary.chmod(0o755)
    info = {
        "CFBundleIdentifier": "com.pcode.test.signing",
        "CFBundleExecutable": "demo",
        "CFBundleVersion": version,
    }
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    run("codesign", "--force", "--keychain", keychain, "--sign", identity, app)
    run("codesign", "--verify", "--strict", app)
    return run("codesign", "-d", "-r-", app).stdout


def test_two_builds_share_one_signing_requirement(tmp_path, keychain):
    searched = run("security", "list-keychains").stdout
    first_run = subprocess.run(["sh", SCRIPT, keychain], capture_output=True, text=True)
    if first_run.returncode == 3:
        pytest.skip("this macOS can't sign with a keychain off the search list")
    assert first_run.returncode == 0, first_run.stderr
    identity = first_run.stdout.strip()
    assert run("sh", SCRIPT, keychain).stdout.strip() == identity
    assert run("security", "list-keychains").stdout == searched

    first = requirement(tmp_path / "demo.app", "1", identity, keychain)
    second = requirement(tmp_path / "demo.app", "2", identity, keychain)
    assert first == second
    assert f'certificate leaf = H"{identity.lower()}"' in first


def test_a_keychain_without_the_certificate_is_not_replaced(keychain):
    run("security", "create-keychain", "-p", "pcode", keychain)
    result = subprocess.run(["sh", SCRIPT, keychain], capture_output=True, text=True)
    assert result.returncode == 1
    assert "delete that file" in result.stderr
    assert keychain.exists()
