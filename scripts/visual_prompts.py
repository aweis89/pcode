#!/usr/bin/env python3
"""Ask models the prompts in dev/visual-prompts and say which visuals they answered with.

Says whether models reach for the right kind of visual, the same way for everyone: each prompt
runs in a fresh copy of a small sample project, without the settings, extensions, memories or
AGENTS.md of whoever runs it. Whether a visual is any good takes a look at the answers, which
are kept in the output folder. It uses the logins, and the quota, of whoever runs it.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))


from pcode import chart_block, compare_block, drawing_block  # noqa: E402
from pcode.codex_login import credentials_path  # noqa: E402

PROMPTS = ROOT / "dev" / "visual-prompts"
MODELS = ["claude:claude-opus-5-6", "openai-codex:gpt-6.3-astra", "antigravity:gemini-4-neon"]
SECONDS = 900

# One that is never closed takes in the rest of the answer, as it does in the apps.
_FENCE = re.compile(r"^```(\w+)[^\n]*\n(.*?)(?:^```|\Z)", re.M | re.S)
_FILE = re.compile(r"!\[[^\]]*\]\(<?(?:/|~/|file:)[^)>]*\.(\w+)>?\)")
_PAGE = re.compile(r"((?:/|~/)[^)>\s|]+\.html?)\b")
_BLOCKS = {"chart", "compare", "svg", "mermaid"}
_FILES = {"html": "page", "htm": "page", "mp4": "clip", "mov": "clip", "m4v": "clip", "pdf": "pdf"}


def visuals(answer: str) -> set[str]:
    """The kinds of visuals `answer` has. `pages` compares pages; `settings` is a page whose
    settings can be sent back."""
    found = set()
    for language, body in _FENCE.findall(answer):
        if language in _BLOCKS:
            found.add(language)
        if language == "compare" and re.search(r"\.html?\b", body):
            found.add("pages")
    prose = _FENCE.sub("", answer)
    for suffix in _FILE.findall(prose):
        found.add(_FILES.get(suffix.lower(), "image"))
    for path in _PAGE.findall(answer):
        if found & {"page", "pages"} and _has_settings(Path(path)):
            found.add("settings")
    return found


def unreadable(answer: str) -> list[str]:
    """The blocks the apps would show as code, and files that aren't there. Mermaid isn't
    checked: only the apps read it."""
    readers = {"chart": chart_block, "compare": compare_block, "svg": drawing_block}
    broken = []
    for language, body in _FENCE.findall(answer):
        if language in readers and not (read := readers[language].parse(body)):
            broken.append(language)
        elif language == "compare":
            broken += [side.path for side in read if not Path(side.path).expanduser().is_file()]
    return broken


def _has_settings(page: Path) -> bool:
    try:
        return "pcodeState" in page.expanduser().read_text(errors="replace")
    except OSError:
        return False


def shown(transcript: Path) -> str:
    """All the text a session showed. A model may show its visuals first, ask which one is
    wanted, and end with a line that has none."""
    records = map(json.loads, transcript.read_text().splitlines())
    texts = [
        record.get("markdown")
        for record in records
        if record.get("kind") == "Message" and not record.get("parent_call_id")
    ]
    return "\n\n".join(filter(None, texts))


def environment(place: Path) -> dict[str, str]:
    """What a session runs with: the logins of whoever runs this, and nothing else of theirs."""
    config = place / "config"
    config.mkdir()
    # The default looks in the home folder.
    (config / "preferences.json").write_text(json.dumps({"skill_dirs": ""}))
    # A profile that the new config doesn't have would take the logins away.
    kept = {name: value for name, value in os.environ.items() if not name.startswith("PCODE_")}
    return kept | {
        "PCODE_CONFIG_DIR": str(config),
        # Where it is, never a copy: a copy that renews the login would end the real one.
        "PCODE_CODEX_CREDENTIALS_FILE": str(credentials_path()),
        "PCODE_SESSION_DIR": str(place / "sessions"),
        "PCODE_HOST_DIR": str(place / "hosts"),
        # Memories, tasks, schedules and usage.
        "XDG_STATE_HOME": str(place / "state"),
    }


def keep_pages(answer: str, place: Path) -> str:
    """Copy the pages `answer` shows to `place`, and name the copies. Models write theirs where
    another's may have the same name."""
    kept: dict[str, str] = {}
    for path in _PAGE.findall(answer):
        page = Path(path).expanduser()
        if path not in kept and page.is_file():
            folder = place / "pages" / str(len(kept))
            folder.mkdir(parents=True)
            kept[path] = str(shutil.copy(page, folder / page.name))
    return _PAGE.sub(lambda found: kept.get(found[0], found[0]), answer)


def ask(model: str, prompt: dict, out: Path) -> dict:
    """The answer to one prompt, and how it did."""
    row = {"model": model, "id": prompt["id"], "wanted": prompt["wanted"]}
    try:
        return row | _ask(model, prompt, out / re.sub(r"[^\w.-]+", "-", model) / prompt["id"])
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        return row | {"error": str(error)}


def _ask(model: str, prompt: dict, place: Path) -> dict:
    work = place / "project"
    if "project" in prompt:
        shutil.copytree(PROMPTS / prompt["project"], work)
    else:
        work.mkdir(parents=True)
    # As nobody in particular: a signature or a hook of the user's could stop it.
    git = ["git", "-c", "user.name=Sample", "-c", "user.email=sample@example.com"]
    git += ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]
    for arguments in (["init"], ["add", "-A"], ["commit", "-q", "--allow-empty", "-m", "Start"]):
        subprocess.run([*git, *arguments], cwd=work, check=True, capture_output=True)
    command = [str(ROOT / ".venv/bin/pcode"), "--model", model, "--no-worktree", "-p"]
    with (place / "log.txt").open("w") as log:
        done = subprocess.run(
            [*command, prompt["prompt"]],
            cwd=work, env=environment(place), stdout=log, stderr=log, timeout=SECONDS,
        )  # fmt: skip
    said = "\n\n".join(filter(None, map(shown, (place / "sessions").glob("*/transcript.jsonl"))))
    if done.returncode or not said:
        return {"error": f"exit {done.returncode}, {len(said)} characters of answer"}
    said = keep_pages(said, place)
    (place / "answer.md").write_text(said)
    found = visuals(said)
    broken = unreadable(said)
    is_right = bool(found & set(prompt["wanted"])) if prompt["wanted"] else not found
    return {"found": sorted(found), "right": is_right and not broken, "broken": broken}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--model", action="append", help=f"default: {', '.join(MODELS)}")
    parser.add_argument("--only", action="append", metavar="ID", help="a prompt; may be repeated")
    parser.add_argument("--out", type=Path, help="a new folder for the answers")
    parser.add_argument("--jobs", type=int, default=6, help="how many to ask at once")
    options = parser.parse_args()
    prompts = json.loads((PROMPTS / "prompts.json").read_text())
    if unknown := set(options.only or ()) - {prompt["id"] for prompt in prompts}:
        parser.error(f"no prompt named {', '.join(sorted(unknown))}")
    if options.only:
        prompts = [prompt for prompt in prompts if prompt["id"] in options.only]
    # Outside the checkout and the home folder, whose AGENTS.md files a session would read.
    out = (options.out or Path(tempfile.mkdtemp(prefix="visual-prompts-", dir="/tmp"))).resolve()
    if out.is_relative_to(Path.home()) or out.is_relative_to(ROOT):
        parser.error("--out must be outside the home folder and the checkout, such as in /tmp")
    models = options.model or MODELS
    with ThreadPoolExecutor(options.jobs) as pool:
        # One model after another on a prompt: together, they may write to the same file in /tmp.
        asked = [
            pool.submit(lambda prompt: [ask(model, prompt, out) for model in models], prompt)
            for prompt in prompts
        ]
        rows = [row for answers in asked for row in answers.result()]
    (out / "results.json").write_text(json.dumps(rows, indent=2))
    for row in rows:
        mark = "error" if "error" in row else "right" if row["right"] else "wrong"
        got = row.get("error") or ", ".join(row["found"]) or "none"
        wanted = " or ".join(row["wanted"]) or "none"
        broken = f"  BROKEN {', '.join(row['broken'])}" if row.get("broken") else ""
        print(f"{mark:5}  {row['id']:11} {row['model']:27} {got} (wanted {wanted}){broken}")
    for model in models:
        mine = [row for row in rows if row["model"] == model]
        print(f"{model}: {sum(bool(row.get('right')) for row in mine)} of {len(mine)} right")
    print(f"Answers in {out}")


if __name__ == "__main__":
    main()
