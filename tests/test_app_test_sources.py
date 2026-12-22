"""Which Swift test files `make app-test ONLY=...` compiles (app/scripts/test_sources.py)."""

import importlib.util
import re
from pathlib import Path

import pytest

REPO = Path(__file__).parent.parent
spec = importlib.util.spec_from_file_location("test_sources", REPO / "app/scripts/test_sources.py")
test_sources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(test_sources)

SOURCES = {
    "Bundle.swift": "final class PCodeTestBundle: NSObject {\n}\n",
    "A.swift": "@Suite struct ATests {\n    @Test func a() { Fake().run() } // BTests\n}\n",
    "AMore.swift": "extension ATests {\n    @Test func more() { window.settle() }\n}\n",
    "B.swift": "struct BTests {\n    static func make() -> Int { 1 }\n}\n",
    "BMore.swift": "extension BTests {\n    static func special() -> Int { shared() }\n}\n",
    "C.swift": 'struct CTests {\n    @Test func c() { print("\\(BTests.special())") }\n}\n',
    "Fake.swift": "final class Fake {\n    func run() {}\n}\n",
    "Global.swift": "@MainActor func shared() -> Int { 2 }\n",
    "Window.swift": "extension NSWindow {\n    func settle() {}\n}\n",
}


def test_a_suite_brings_its_extensions_and_the_helpers_they_use():
    assert test_sources.needed(SOURCES, {"ATests"}) == {
        "Bundle.swift",
        "A.swift",
        "AMore.swift",
        "Fake.swift",
        "Window.swift",
    }


def test_another_suites_extension_comes_along_only_when_its_members_are_used():
    assert test_sources.needed(SOURCES, {"CTests"}) == {
        "Bundle.swift",
        "C.swift",
        "B.swift",
        "BMore.swift",
        "Global.swift",
    }
    assert "BMore.swift" not in test_sources.needed(
        SOURCES | {"C.swift": "struct CTests {\n    let n = BTests.make()\n}\n"}, {"CTests"}
    )


def test_a_suite_that_does_not_exist_is_an_error():
    with pytest.raises(SystemExit, match="no test suite named DTests"):
        test_sources.needed(SOURCES, {"ATests", "DTests"})


def test_an_extension_in_any_form_brings_its_file():
    for extension in (
        "extension ATests { @Test func x() {} }\n",
        "extension ATests: Fakes\nwhere Self: Sendable {\n}\n",
        "@available(macOS 15, *) extension ATests {\n}\n",
    ):
        files = test_sources.needed(SOURCES | {"AExtra.swift": extension}, {"ATests"})
        assert "AExtra.swift" in files


def test_no_suite_loses_an_extension():
    # A file left out of the build is silent: its tests just don't run.
    sources = {p.name: p.read_text() for p in (REPO / "app/macos/Tests").rglob("*.swift")}
    extensions = {
        (suite, name)
        for name, text in sources.items()
        for suite in re.findall(r"^extension (\w+Tests)\b", text, re.M)
    }
    assert extensions
    for suite, name in extensions:
        assert name in test_sources.needed(sources, {suite})


def test_every_suite_in_the_makefile_exists():
    suites = set(re.findall(r"PcodeTests/(\w+)", (REPO / "Makefile").read_text()))
    sources = {p.name: p.read_text() for p in (REPO / "app/macos/Tests").rglob("*.swift")}
    assert suites
    test_sources.needed(sources, suites)
