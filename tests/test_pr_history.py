import json
import subprocess
from pathlib import Path

import pytest

from pcode import pr_history
from pcode.tasks import project_key, task_root

STAMP = "2025-02-01T01:02:03+00:00"
URL = "https://github.com/owner/repo/pull/8"
PUSH = " * [new branch]      topic -> topic\n"
CONFIG = '[remote "origin"]\n\turl = git@github.com:Owner/repo.git\n'


def receipt(**changes):
    return (
        dict(
            kind="ToolSummary",
            time=STAMP,
            name="shell",
            command="gh pr create --fill",
            exit_code=0,
            result=URL,
            outcome="success",
        )
        | changes
    )


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    project = tmp_path.resolve() / "checkout"
    (project / ".git").mkdir(parents=True)
    (project / ".git/config").write_text(CONFIG)
    return project


def save(checkout: Path, sid: str, *records, **changes):
    directory = pr_history.session_root() / sid
    directory.mkdir(parents=True)
    info = (
        dict(
            id=sid,
            status="complete",
            workspace=str(checkout),
            model="test",
            packages={},
            created=STAMP,
            updated=STAMP,
        )
        | changes
    )
    (directory / "session.json").write_text(json.dumps(info))
    (directory / "transcript.jsonl").write_text("".join(json.dumps(r) + "\n" for r in records))
    return directory


def history(capsys, *ids):
    assert pr_history.main(list(ids)) == 0
    return [json.loads(line) for line in capsys.readouterr().out.splitlines()]


def test_history_read_only_requested_sessions(project, capsys, monkeypatch):
    save(project, "ignored", receipt())
    save(
        project,
        "a",
        receipt(time="2025-02-02T00:00:00Z"),
        receipt(),
        receipt(result=URL + "2", parent_call_id="worker"),
        workspace=str(project.parent / "removed"),
        project=str(project),
    )
    save(project, "b", receipt())
    original = pr_history.read_info

    def read_info(path):
        assert path.name in ("a", "b")
        return original(path)

    monkeypatch.setattr(pr_history, "read_info", read_info)
    monkeypatch.setattr(subprocess, "Popen", lambda *a, **kw: pytest.fail("subprocess"))

    def snapshot():
        return {p: p.stat().st_mtime_ns for p in project.parent.rglob("*")}

    before = snapshot()
    row = dict(sessionID="a", project=str(project), repo="Owner/repo", number=8, recordedAt=STAMP)
    assert history(capsys, "a", "b", "a", "../ignored", "missing") == [
        row,
        row | {"number": 82},
        row | {"sessionID": "b"},
    ]
    assert snapshot() == before


def test_eligibility(project, capsys):
    bad = [
        dict(archived_at=STAMP),
        dict(forked_from="x"),
        dict(status="running"),
        dict(id="wrong"),
        dict(workspace="relative"),
        dict(project="relative"),
    ]
    ids = [f"bad{i}" for i in range(len(bad))]
    for sid, metadata in zip(ids, bad):
        save(project, sid, receipt(), **metadata)
    save(project, "hidden", receipt())
    tasks = task_root() / project_key(str(project))
    tasks.mkdir(parents=True)
    (tasks / "task.md").write_text("---\ntitle: Hidden\nsession_id: hidden\narchived: true\n---\n")
    assert history(capsys, *ids, "hidden") == []
    assert pr_history.main([]) == 2
    assert pr_history.main(["x"] * 513) == 2


@pytest.mark.parametrize(
    "name", ["session.json", "transcript.jsonl", ".git/config", ".git", "session"]
)
def test_symlinks(project, capsys, name):
    directory = save(project, "session", receipt())
    path = (
        project / name
        if name.startswith(".git")
        else directory
        if name == "session"
        else directory / name
    )
    moved = path.rename(path.with_name("elsewhere"))
    path.symlink_to(moved)
    assert history(capsys, "session") == []


@pytest.mark.parametrize(
    "config",
    [
        CONFIG + "url = https://github.com/owner/repo",
        CONFIG + '[includeIf "gitdir:~/"]\npath = elsewhere',
        "[include]\npath = elsewhere\n" + CONFIG,
        CONFIG.replace("origin", "upstream"),
        CONFIG.replace("git@github.com:", "https://user@github.com/"),
        CONFIG.replace("Owner", "other"),
        CONFIG.replace("repo", ".."),
        CONFIG.replace("github.com", "github.com.example"),
    ],
)
def test_no_untrusted_origin(project, config, capsys):
    (project / ".git/config").write_text(config)
    save(project, "a", receipt())
    assert history(capsys, "a") == []


def test_skips_side_runs_and_bad_lines(project, capsys):
    path = (
        save(
            project,
            "a",
            dict(kind="turn_started", run_id="side", side=True),
            receipt(run_id="side"),
            receipt(time="bad"),
            receipt(run_id=[]),
            receipt(kind="Message"),
            receipt(kind="ToolStarted"),
            receipt(name="read_file"),
            receipt(failed=True),
            receipt(outcome="error"),
            receipt(exit_code=False),
            receipt(exit_code=None),
            receipt(exit_code=1),
        )
        / "transcript.jsonl"
    )
    with path.open("a") as stream:
        stream.write("broken /pull/\n[]\n")
        stream.write(json.dumps(receipt(run_id="main", result=URL + "1")))
    assert [r["number"] for r in history(capsys, "a")] == [81]


@pytest.mark.parametrize(
    "command",
    [
        "direnv exec . gh pr create --body-file /tmp/body",
        "gh api -X POST repos/owner/repo/pulls -f title=x -f head=y -f base=z",
        "direnv exec ~/path gh pr create --title 'a; b'",
        "url=$(gh api repos/owner/repo/pulls -f title=One -f head=two -f base=main --jq .html_url)",
        'echo test && "$PR" publish title',
        'cat <<EOF\nbody\nEOF\n"$PR" publish title',
        "cd path; ./pr-helper publish test",
    ],
)
def test_real_publication_shapes(command):
    result = f"related: {URL}9\n{URL}\n[j4 · exit 0 · 2s]"
    assert (
        pr_history._receipt(receipt(command=command, result=result, exit_code=None), "Owner/repo")
        == 8
    )


@pytest.mark.parametrize("name", ["run_command", "start_command"])
def test_push_and_pr_before_later_failure(name):
    command = '"$P" commit changes && "$P" publish title; false'
    record = receipt(
        name=name,
        kind="JobFinished",
        command=command,
        result=PUSH + URL + "\n[exit code: 1]",
        exit_code=None,
    )
    assert pr_history._receipt(record, "owner/repo") == 8
    assert not pr_history._receipt(record | {"result": URL, "exit_code": 0}, "owner/repo")
    unrelated = record | {"result": PUSH + "separate job\n" + URL, "exit_code": 1}
    assert not pr_history._receipt(unrelated, "owner/repo")


@pytest.mark.parametrize(
    "command",
    [
        "gh pr view",
        "gh pr comment 8",
        "gh api repos/owner/repo/pulls",
        "gh api -X GET repos/owner/repo/pulls -f title=x -f head=y -f base=z",
        "cat <<DOC > script\ngh pr create\nDOC",
        "gh pr create --dry-run",
        "gh pr create --web",
        "gh pr create || true",
        "gh pr create >/dev/null; gh pr view --json url",
        '"$P" publish title && direnv exec . gh pr list',
        'echo "gh pr create"',
        "echo text # gh pr create",
        "cat <<'EOF'\ngh pr create\nEOF",
        "printf 'a; gh pr create'",
        "npm publish",
        "echo publish",
        f"gh pr create; echo {URL}",
    ],
)
def test_not_publication(command):
    assert not pr_history._receipt(receipt(command=command, result=PUSH + URL), "owner/repo")


@pytest.mark.parametrize(
    "result",
    [
        "see " + URL,
        URL + "?x",
        URL + "/files",
        URL + "\n" + URL + "2",
        URL + "; echo",
        URL[:-1] + "0",
        URL[:-1] + "2147483648",
        URL.replace("https", "http"),
        URL.replace("repo", ".."),
        URL.replace("github.com", "github.com.example"),
    ],
)
def test_not_a_single_link(result):
    assert not pr_history._receipt(receipt(result=result), "owner/repo")


@pytest.mark.parametrize(
    "command",
    [
        "gh api repos/owner/repo/pulls/8 --jq .html_url || gh pr create --fill",
        "./lookup ||\n direnv exec . gh pr create --fill",
        "gh pr create --fill; true",
        "gh pr create --fill\ngh api repos/owner/repo/pulls/8 --jq .html_url",
        "gh pr create --fill | cat saved-url",
        "gh pr create --fill | tail -1; cat saved-url",
        "gh pr create --fill 2>&1 | grep -v warning saved-url",
        "gh pr create --fill | tail -2 || true",
    ],
)
def test_unrelated_success_is_not_publication(command):
    assert not pr_history._receipt(receipt(command=command), "owner/repo")


@pytest.mark.parametrize("suffix", ["tail -1", "grep -v already", "tail -2 | tail -1"])
def test_existing_pr_diagnostic_cannot_be_filtered_away(suffix):
    command = f"gh pr create --fill 2>&1 | {suffix}"
    assert not pr_history._receipt(receipt(command=command), "owner/repo")


def test_filtered_create_needs_same_turn_new_head(project, capsys):
    push = receipt(command="git push -u origin topic", result=PUSH, run_id="a")
    create = receipt(command="gh pr create --head topic 2>&1 | tail -1", run_id="a")
    save(project, "match", push, create)
    save(project, "different", push, create | {"run_id": "b"})
    save(project, "other", push, create | {"command": "gh pr create --head other 2>&1 | tail -1"})
    save(project, "failed", push | {"exit_code": 1}, create)
    save(project, "late", create, push)
    rows = history(capsys, "match", "different", "other", "failed", "late")
    assert [r["sessionID"] for r in rows] == ["match"]


def test_filtered_publication_is_not_a_later_pipeline():
    for suffix in ["tail -2", "grep -v direnv"]:
        command = f"gh pr create --fill 2>&1 | {suffix}"
        assert pr_history._receipt(receipt(command=command), "owner/repo") == 8
        error = f"a pull request for this branch already exists:\n{URL}"
        assert not pr_history._receipt(receipt(command=command, result=error), "owner/repo")
    command = "\"$PR\" publish title | tail -2; git status | awk '{print $1}'"
    assert pr_history._receipt(receipt(command=command, result=PUSH + URL), "owner/repo") == 8
    command = '"$PR" publish title 2>&1 | tail -1\ncat > job <<EOF\ntrue\nEOF\nsh job'
    assert (
        pr_history._receipt(receipt(command=command, result=URL + "\njob output"), "owner/repo")
        == 8
    )


def test_publish_then_lookup_needs_distinct_matching_receipts():
    publish = '"$P" publish title'
    lookup = "gh pr list --head topic --json number,url"
    confirmation = json.dumps([{"number": 8, "url": URL}])
    command = f"{publish} && {lookup}"
    result = f"{PUSH}{URL}\n{confirmation}"
    assert pr_history._receipt(receipt(command=command, result=result), "owner/repo") == 8
    for cmd, output in [
        (command, PUSH + URL),
        (command, result.replace(PUSH, "")),
        (command, result.replace('"number": 8', '"number": 9')),
        (command, result.replace(confirmation, confirmation.replace(URL, URL + "1"))),
        (f"{lookup}; {publish}", result),
        (f"{publish}; gh pr view", result),
    ]:
        assert not pr_history._receipt(receipt(command=cmd, result=output), "owner/repo")


def test_api_literal_repository_alias():
    api = "gh api $R/pulls -f head=$branch -f base=dev -f title='fix: title' --jq .html_url"
    setup = 'cd /path && token="$(script -x x)" && export token && R=repos/Owner/Repo && branch=x/y'
    assert pr_history._receipt(receipt(command=f"{setup} &&\n{api}"), "owner/repo") == 8
    for prefix in (
        "",
        "R=repos/other/repo",
        "R=repos/$repo",
        "r=repos/owner/repo",
        "R=repos/owner/repo; R=repos/other/repo",
        "echo R=repos/owner/repo",
    ):
        assert not pr_history._receipt(receipt(command=f"{prefix}\n{api}"), "owner/repo")
