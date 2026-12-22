"""scripts/swift_boundaries.py: the app's Swift coupling ratchet."""

import importlib.util
import json
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "swift_boundaries.py"
spec = importlib.util.spec_from_file_location("swift_boundaries", SCRIPT)
assert spec and spec.loader
boundaries = importlib.util.module_from_spec(spec)
spec.loader.exec_module(boundaries)


@pytest.fixture
def tree(tmp_path):
    root = tmp_path / "PCode"
    root.mkdir()
    (root / "PCodeWorkspace.swift").write_text("final class PCodeWorkspace {}\n")
    (root / "PCodeBrowserTab.swift").write_text(
        "struct PCodeBrowserTab { let w: PCodeWorkspace }\n"
    )
    baseline = tmp_path / "boundaries.json"
    assert boundaries.main(["--root", str(root), "--baseline", str(baseline), "--update"]) == 0
    return root, baseline


def check(root, baseline):
    return boundaries.main(["--root", str(root), "--baseline", str(baseline)])


def test_the_baseline_records_cross_area_references(tree):
    _, baseline = tree
    assert json.loads(baseline.read_text())["edges"] == {"Browser -> Core": ["PCodeWorkspace"]}


def test_a_new_cross_area_reference_fails_until_the_baseline_is_updated(tree, capsys):
    root, baseline = tree
    (root / "PCodeSidebarView.swift").write_text(
        '// PCodeBrowserTab in a comment is fine\nstruct S { let t = "PCodeBrowserTab" }\n'
    )
    assert check(root, baseline) == 0
    (root / "PCodeSidebarView.swift").write_text("struct S { let t: PCodeBrowserTab }\n")
    assert check(root, baseline) == 1
    assert "new Core -> Browser reference: PCodeBrowserTab" in capsys.readouterr().err
    boundaries.main(["--root", str(root), "--baseline", str(baseline), "--update"])
    assert check(root, baseline) == 0


def test_references_within_an_area_and_removed_ones_pass(tree):
    root, baseline = tree
    (root / "PCodeBrowserTab.swift").write_text("struct PCodeBrowserTab {}\n")
    (root / "PCodeBrowserSplit.swift").write_text(
        "struct PCodeBrowserSplit { let t: PCodeBrowserTab }\n"
    )
    assert check(root, baseline) == 0


def test_views_read_theme_colours_instead_of_observing_the_app(tree, capsys):
    root, baseline = tree
    (root / "PCodeToast.swift").write_text(
        "struct T { @EnvironmentObject var ghostty: Ghostty.App }\n"
    )
    assert check(root, baseline) == 1
    assert "PCodeToast.swift observes Ghostty.App" in capsys.readouterr().err


@pytest.mark.parametrize(
    "source",
    [
        'let g = "src/*.swift"\nlet t: PCodeBrowserTab\nlet z = "a*/b"\n',
        'let u = "https://x"; let t: PCodeBrowserTab\n',
        'let s = "tab \\(PCodeBrowserTab.self) open"\n',
        'let m = """\n  a " quote\n  """\nlet t: PCodeBrowserTab\n',
        "/* outer /* nested */ still a comment */ let t: PCodeBrowserTab\n",
    ],
)
def test_literals_and_comments_never_hide_code_after_them(tree, source):
    root, baseline = tree
    (root / "PCodeSidebarView.swift").write_text(source)
    assert check(root, baseline) == 1


def test_names_only_in_comments_and_strings_are_not_references(tree):
    root, baseline = tree
    (root / "PCodeSidebarView.swift").write_text(
        '/* PCodeBrowserTab */ // PCodeBrowserTab\nlet a = "PCodeBrowserTab \\(1 + (2)) x"\n'
        'let b = """\nPCodeBrowserTab\n"""\n'
    )
    assert check(root, baseline) == 0


def test_listed_observers_pass_and_update_never_allows_environment_objects(tree, capsys):
    root, baseline = tree
    (root / "PCodeDock.swift").write_text(
        "struct D { @EnvironmentObject var ghostty: Ghostty.App }\n"
    )
    (root / "PCodeWorkspaceController.swift").write_text(
        "let b = view.environmentObject(ghostty)\n"
    )
    boundaries.main(["--root", str(root), "--baseline", str(baseline), "--update"])
    saved = json.loads(baseline.read_text())
    assert saved["ghostty_observers"] == ["PCodeDock.swift"]
    assert "env_objects" not in saved
    capsys.readouterr()
    assert check(root, baseline) == 1
    err = capsys.readouterr().err
    assert "PCodeDock" not in err
    assert ".environmentObject()" in err
    assert "--update" not in err


def test_roots_hand_out_the_app_through_pcode_ghostty(tree, capsys):
    root, baseline = tree
    (root / "PCodeSurfaceColors.swift").write_text("let a = content.environmentObject(ghostty)\n")
    assert check(root, baseline) == 0
    (root / "PCodeWorkspaceController.swift").write_text(
        "let b = view.environmentObject(ghostty)\n"
    )
    assert check(root, baseline) == 1
    assert ".pcodeGhostty(ghostty)" in capsys.readouterr().err


def test_strip_reads_past_raw_strings():
    text = r'a #"x " \(No) \#(Yes("k")) \"# B ##"z"# "## C "q\"" D'
    assert boundaries.strip(text).split() == ["a", '""Yes("")', "B", '""', "C", '""', "D"]
