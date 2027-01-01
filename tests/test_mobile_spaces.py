"""Which of Pcode.app's Spaces a phone is told each session is in."""

import json
import os
from pathlib import Path

import pytest
from test_mobile import now, saved_session

from pcode import mobile
from pcode.mobile_spaces import SpaceIndex, spaces_path
from pcode.profiles import Profile, ProfilesConfig, save_profiles


def space(name, *, includes_all=False, **rules) -> dict:
    return {"id": name, "name": name, "projectScope": {"includesAll": includes_all, **rules}}


def save(*spaces) -> None:
    path = spaces_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    stamp = path.stat().st_mtime_ns + 1_000_000 if path.exists() else None
    path.write_text(json.dumps({"spaces": list(spaces), "activeSpaceID": "x"}))
    if stamp:
        os.utime(path, ns=(stamp, stamp))


@pytest.fixture
def index() -> SpaceIndex:
    return SpaceIndex()


def spaces_of(index: SpaceIndex, project: str) -> list[str]:
    index.refresh()
    return index.of(project)


def test_a_space_includes_what_the_mac_says_it_does(index):
    save(
        space("all but one", includes_all=True, excludedPaths=["/code/work"]),
        space("picked", paths=["/code/work"]),
        space("folder", directories=["/code"], excludedPaths=["/code/play"]),
        space("empty"),
    )
    assert spaces_of(index, "/code/work") == ["picked", "folder"]
    assert spaces_of(index, "/code/play") == ["all but one"]
    assert spaces_of(index, "/codex") == ["all but one"], "not inside /code"
    assert spaces_of(index, "") == ["all but one"]


def test_a_space_can_go_by_profile_and_follows_it(index):
    work = Profile(id="0A", name="Work", directories=["/clients"])
    save_profiles(ProfilesConfig(profiles=[work]))
    save(space("work", profileIDs=["0a"]))
    assert spaces_of(index, "/clients/acme") == ["work"]
    assert spaces_of(index, "/home") == []
    work.directories = ["/clients", "/home"]
    save_profiles(ProfilesConfig(profiles=[work]))
    assert spaces_of(index, "/home") == ["work"]


def test_symlinked_projects_are_the_same_project(index, tmp_path):
    (tmp_path / "real").mkdir()
    (tmp_path / "link").symlink_to(tmp_path / "real")
    save(space("a", paths=[str(tmp_path / "link")]))
    assert spaces_of(index, str(tmp_path / "real")) == ["a"]


@pytest.mark.parametrize("scope", [None, {}, {"includesAll": False, "paths": "/a"}])
def test_rules_that_cannot_be_read_include_everything(index, scope):
    save({"id": "odd", "projectScope": scope}, space("none"), {"name": "no ID"})
    assert spaces_of(index, "/a") == ["odd"]
    assert [row["name"] for row in index.rows()] == ["Space", "none"]


def test_there_is_nothing_to_choose_without_rules(index):
    index.refresh()
    assert index.rows() == []
    save(space("Personal", includes_all=True), space("Work", includes_all=True))
    index.refresh()
    assert index.rows() == []


def test_the_list_says_which_spaces_a_session_is_in(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setenv("PCODE_HOST_DIR", str(tmp_path / "hosts"))
    for name in ("app", "site"):
        saved_session(
            tmp_path, title=name, turns=1, status="complete", updated=now(), project=f"/code/{name}"
        )
    listed = mobile.SessionIndex()
    save(space("Work", paths=["/code/app"]), space("Home", includes_all=True))
    rows, spaces = listed.listing()
    assert [row["id"] for row in spaces] == ["Work", "Home"]
    found = {row["title"]: row["spaces"] for row in rows}
    assert found == {"app": ["Work", "Home"], "site": ["Home"]}

    save(space("Work", paths=["/code/site"]), space("Home", includes_all=True))
    found = {row["title"]: row["spaces"] for row in listed.listing()[0]}
    assert found == {"app": ["Home"], "site": ["Work", "Home"]}


def test_a_project_says_which_spaces_it_is_in(tmp_path, monkeypatch):
    monkeypatch.setattr(mobile.tempfile, "gettempdir", lambda: "/nowhere")
    monkeypatch.setattr(mobile, "SCRATCH", Path("/nowhere"))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    for name in ("app", "site"):
        (tmp_path / name).mkdir()
        saved_session(
            tmp_path, turns=1, status="complete", updated=now(), project=str(tmp_path / name)
        )
    save(space("Work", paths=[str(tmp_path / "app")]))
    found = {project["name"]: project["spaces"] for project in mobile.list_projects()}
    assert found == {"app": ["Work"], "site": []}
