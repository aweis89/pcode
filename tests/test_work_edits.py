import io
import json
import subprocess
import sys

import pytest

from pcode import trust, work_edits
from pcode.work import main
from pcode.work_edits import WorkEditor, propose, version
from pcode.work_items import WorkStore
from pcode.work_types import discover, load, type_root


def test_native_editor_cli(tmp_path, capsys, monkeypatch):
    def invoke(*args, stdin="", ok=True):
        monkeypatch.setattr(sys, "stdin", io.StringIO(stdin))
        code = main(["--project", str(tmp_path), *args])
        out, err = capsys.readouterr()
        if ok:
            assert (code, err) == (0, "")
            return json.loads(out) if "--json" in args else out
        assert code == 1 and err.startswith("pcode work:")
        return err

    source = "---\nname: RFC\nboard: false\n---\n\n## Outcome\nAsk me.\n"
    definition = invoke("catalog", "--json")
    assert definition["policy"] == "suggest" and not definition["proposals"]
    invoke("save", "rfc", "--version", "", stdin=source)
    assert invoke("show", "rfc") == source
    assert "changed" in invoke("save", "rfc", stdin="stale", ok=False)
    row = next(t for t in invoke("catalog", "--json")["types"] if t["slug"] == "rfc")
    assert not row["board"] and row["inbox"] and row["scope"] == "project"
    assert row["markdown"] == source
    invoke("save", "rfc", "--version", row["version"], stdin="Updated")
    assert "rfc (project)" in invoke("catalog")
    newest, original = invoke("history", "rfc", "--json")
    assert "-Ask me." in newest["diff"] and "+Updated" in newest["diff"]
    assert original["id"] in invoke("history", "rfc")
    current = version(load(tmp_path, "rfc"))
    invoke("restore", "rfc", newest["id"], "--version", current)
    assert invoke("show", "rfc") == source
    assert "changed" in invoke("restore", "rfc", original["id"], "--version", current, ok=False)
    invoke("policy", "never")
    assert invoke("catalog", "--json")["policy"] == "never"
    item = WorkStore(tmp_path).create("s", "rfc", "Test")
    assert invoke("items", "--json") == [item.to_dict()]
    assert "rfc" in invoke("items", "--session", "s")
    assert not invoke("items", "--session", "other")
    assert "brought forward: 0" in invoke("signal", "ci:unrelated")
    assert "nonempty" in invoke("signal", " ", ok=False)


def test_proposal_apply_helpers_and_undo(tmp_path):
    editor = WorkEditor(tmp_path)
    scripts = {"check.py": "raise AssertionError('never executed on load')\n"}
    proposal = propose(tmp_path, "example", "One", scripts=scripts, session_id="lead")
    assert proposal["status"] == "proposed"
    root = type_root(tmp_path, "project") / "example"
    assert not root.exists()
    (pending,) = editor.catalog()["proposals"]
    assert "+One" in pending["diff"] and "scripts/check.py" in pending["diff"]
    assert pending["id"] == proposal["id"]
    assert main(["--project", str(tmp_path), "accept", pending["id"]]) == 0
    assert not editor.catalog()["proposals"]
    script = root / "scripts" / "check.py"
    assert script.read_text() == scripts["check.py"]
    assert not script.stat().st_mode & 0o111
    first = load(tmp_path, "example")
    editor.save("example", "Two", version(first))
    second = load(tmp_path, "example")
    assert second.body == "Two"
    latest, original = editor.history("example")
    editor.restore("example", latest["id"], version(second))
    assert first == load(tmp_path, "example")
    script.write_text("local edits")
    with pytest.raises(ValueError, match="edited outside"):
        editor.restore("example", original["id"], version(first))
    script.write_text(scripts["check.py"])
    editor.restore("example", original["id"], version(first))
    assert not script.exists() and "example" not in discover(tmp_path)


def test_no_clobber_of_manual_edits_or_another_proposal(tmp_path):
    editor = WorkEditor(tmp_path)
    first = propose(tmp_path, "demo", "One", session_id="s1")
    second = propose(tmp_path, "demo", "Two", session_id="s2")
    editor.decide(first["id"], accept=True)
    with pytest.raises(ValueError, match="changed"):
        editor.decide(second["id"], accept=True)
    assert main(["--project", str(tmp_path), "reject", second["id"]]) == 0
    assert not editor.catalog()["proposals"]
    item = load(tmp_path, "demo")
    assert item.body == "One"
    pending = propose(tmp_path, "demo", "after", session_id="s1", scripts={"check.py": ""})
    (item.path.parent / "scripts").mkdir()
    (item.path.parent / "scripts/check.py").write_text("manual")
    with pytest.raises(ValueError, match="changed"):
        editor.decide(pending["id"], accept=True)
    item.path.write_text("---\ninvalid\n---")
    with pytest.raises(ValueError):
        editor.save("demo", "New", "")
    assert "invalid" in item.path.read_text()


def test_only_local_overrides_change(tmp_path):
    editor = WorkEditor(tmp_path)
    builtin = load(tmp_path, "investigation")
    editor.save(builtin.slug, "Local only", version(builtin))
    local = load(tmp_path, builtin.slug)
    assert local.scope == "project" and local.body == "Local only"
    editor.restore(builtin.slug, editor.history(builtin.slug)[0]["id"], version(local))
    assert load(tmp_path, builtin.slug) == builtin
    personal = type_root(tmp_path, "user") / "personal/WORK.md"
    personal.parent.mkdir(parents=True)
    personal.write_text("Personal")
    editor.save("personal", "Local", version(load(tmp_path, "personal")))
    assert personal.read_text() == "Personal"
    assert load(tmp_path, "personal").body == "Local"


def test_agent_policy_auto_requires_trust_and_never_blocks_proposals(tmp_path, monkeypatch):
    editor = WorkEditor(tmp_path)
    editor.set_policy("never")
    with pytest.raises(ValueError, match="never"):
        propose(tmp_path, "demo", "No", session_id="s")
    editor.set_policy("auto")
    monkeypatch.setattr(trust, "is_folder_trusted", lambda _: False)
    assert propose(tmp_path, "demo", "One", session_id="s")["status"] == "proposed"
    assert "demo" not in discover(tmp_path)
    monkeypatch.setattr(trust, "is_folder_trusted", lambda _: True)
    assert propose(tmp_path, "demo", "Two", session_id="s")["status"] == "applied"
    assert load(tmp_path, "demo").body == "Two"
    assert len(editor.history("demo")) == 1


@pytest.mark.parametrize("name", ["../out.py", "/script.sh", "WORK.md", ".env", "a/b.py", "a.txt"])
def test_no_agent_controlled_paths(tmp_path, name):
    with pytest.raises(ValueError):
        propose(tmp_path, "demo", "Source", session_id="s", scripts={name: "x"})
    assert not type_root(tmp_path, "project").exists()


@pytest.mark.parametrize("part", [".agents", ".agents/work-types", ".agents/work-types/demo"])
def test_no_symlinked_edit_directories(tmp_path, part):
    path = tmp_path / part
    path.parent.mkdir(parents=True, exist_ok=True)
    target = tmp_path / "elsewhere"
    target.mkdir()
    path.symlink_to(target, target_is_directory=True)
    with pytest.raises(OSError):
        WorkEditor(tmp_path).save("demo", "Don't write", "")
    assert not list(target.iterdir())


def test_undo_partial_helper_write(tmp_path, monkeypatch):
    editor = WorkEditor(tmp_path)
    pending = propose(tmp_path, "demo", "One", session_id="s", scripts={"check.py": "x"})
    original = work_edits._replace

    def fail_brief(path, slug, name, text):
        if name == "WORK.md":
            raise OSError("disk full")
        original(path, slug, name, text)

    monkeypatch.setattr(work_edits, "_replace", fail_brief)
    with pytest.raises(OSError, match="disk full"):
        editor.decide(pending["id"], accept=True)
    assert not (type_root(tmp_path, "project") / "demo/scripts/check.py").exists()
    assert not editor.history("demo")
    assert editor.catalog()["proposals"]


def test_auto_maintenance_requires_the_observed_revision_and_helper(tmp_path, monkeypatch):
    monkeypatch.setattr(trust, "is_folder_trusted", lambda _: True)
    editor = WorkEditor(tmp_path)
    editor.set_policy("auto")
    first = propose(tmp_path, "demo", "One", scripts={"check.py": "original"}, session_id="s")
    assert first["status"] == "applied"
    file = load(tmp_path, "demo").path
    helper = file.parent / "scripts/check.py"
    helper.chmod(0o755)
    base = work_edits.read_draft(tmp_path, "demo", ["check.py"])
    assert base["markdown"] == "One" and base["scripts"] == {"check.py": "original"}

    def edit(version):
        return propose(
            tmp_path,
            "demo",
            "Two",
            scripts={"check.py": "next"},
            session_id="s",
            base_version=version,
        )

    assert edit("")["status"] == "proposed"
    file.write_text("human edits")
    assert edit(base["base_version"])["status"] == "proposed"
    assert file.read_text() == "human edits"
    file.write_text("One")
    helper.write_text("other edits")
    assert edit(base["base_version"])["status"] == "proposed"
    assert helper.read_text() == "other edits"
    fresh = work_edits.read_draft(tmp_path, "demo", ["check.py"])
    assert edit(fresh["base_version"])["status"] == "applied"
    assert helper.read_text() == "next" and helper.stat().st_mode & 0o777 == 0o755
    editor.restore("demo", editor.history("demo")[0]["id"], version(load(tmp_path, "demo")))
    assert helper.read_text() == "other edits" and helper.stat().st_mode & 0o777 == 0o755


def test_nonstandard_line_endings_and_empty_sources_have_visible_diffs(tmp_path):
    editor = WorkEditor(tmp_path)
    first = propose(
        tmp_path, "demo", "Source", scripts={"check.sh": "# note\necho hello\n"}, session_id="s"
    )
    editor.decide(first["id"], accept=True)
    propose(
        tmp_path,
        "demo",
        "Source",
        scripts={"check.sh": "# note\recho hello\n", "empty.py": ""},
        session_id="s",
    )
    diff = editor.catalog()["proposals"][0]["diff"]
    assert r"+# note\recho hello" in diff and "+++ b/scripts/empty.py" in diff
    with pytest.raises(ValueError, match="case"):
        propose(
            tmp_path, "demo", "Source", scripts={"Check.py": "a", "check.py": "b"}, session_id="s"
        )


def test_real_cli_entry_point(tmp_path):
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            "from pcode.cli import main; main()",
            "work",
            "--project",
            str(tmp_path),
            "catalog",
            "--json",
        ],
        capture_output=True,
        text=True,
        timeout=20,
        check=True,
    )
    assert "pull-request" in {t["slug"] for t in json.loads(result.stdout)["types"]}
