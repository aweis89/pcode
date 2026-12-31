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

_FENCE = re.compile(r"^```(\w+)[^\n]*\n(.*?)^```", re.M | re.S)
_FILE = re.compile(r"!\[[^\]]*\]\(<?(?:/|~/|file:)[^)>]*\.(\w+)>?\)")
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
    for path in re.findall(r"(/[^)>\s|]+\.html?)\b", answer):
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
        return "pcodeState" in page.read_text(errors="replace")
    except OSError:
        return False


def shown(session: Path) -> str:
    """All the text a session showed. A model may show its visuals first, ask which one is
    wanted, and end with a line that has none."""
    records = map(json.loads, (session / "transcript.jsonl").read_text().splitlines())
    texts = [record.get("markdown") for record in records if record.get("kind") == "Message"]
    return "\n\n".join(filter(None, texts))


def ask(model: str, prompt: dict, out: Path) -> dict:
    """The answer to one prompt, and how it did."""
    place = out / model.partition(":")[2] / prompt["id"]
    work = place / "project"
    if "project" in prompt:
        shutil.copytree(PROMPTS / prompt["project"], work)
    else:
        work.mkdir(parents=True)
    commit = ["-c", "user.name=Sample", "-c", "user.email=sample@example.com", "commit", "-q"]
    for arguments in (["init", "-q"], ["add", "-A"], [*commit, "--allow-empty", "-m", "Start"]):
        subprocess.run(["git", *arguments], cwd=work, check=True)
    env = os.environ | {
        "PCODE_CONFIG_DIR": str(place / "config"),
        # Where it is, never a copy: a copy that renews the login would end the real one.
        "PCODE_CODEX_CREDENTIALS_FILE": str(credentials_path()),
        "PCODE_SESSION_DIR": str(place / "sessions"),
        "PCODE_HOST_DIR": str(place / "hosts"),
    }
    command = [str(ROOT / ".venv/bin/pcode"), "--model", model, "--no-worktree", "-p"]
    row = {"model": model, "id": prompt["id"], "wanted": prompt["wanted"]}
    try:
        done = subprocess.run(
            [*command, prompt["prompt"]],
            cwd=work, env=env, capture_output=True, text=True, timeout=SECONDS,
        )  # fmt: skip
    except subprocess.TimeoutExpired:
        return row | {"error": f"no answer in {SECONDS} s"}
    (place / "log.txt").write_text(done.stdout + done.stderr)
    said = "\n\n".join(filter(None, map(shown, (place / "sessions").glob("*-*"))))
    if done.returncode or not said:
        return row | {"error": f"exit {done.returncode}, {len(said)} characters of answer"}
    (place / "answer.md").write_text(said)
    found = visuals(said)
    is_right = bool(found & set(prompt["wanted"])) if prompt["wanted"] else not found
    return row | {"found": sorted(found), "right": is_right, "broken": unreadable(said)}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--model", action="append", help=f"default: {', '.join(MODELS)}")
    parser.add_argument("--only", action="append", metavar="ID", help="a prompt; may be repeated")
    parser.add_argument("--out", type=Path, help="a new folder for the answers")
    parser.add_argument("--jobs", type=int, default=6, help="how many to ask at once")
    options = parser.parse_args()
    prompts = json.loads((PROMPTS / "prompts.json").read_text())
    if options.only:
        prompts = [prompt for prompt in prompts if prompt["id"] in options.only]
    # Outside the checkout and the home folder, whose AGENTS.md files a session would read.
    out = options.out or Path(tempfile.mkdtemp(prefix="visual-prompts-", dir="/tmp"))
    models = options.model or MODELS
    with ThreadPoolExecutor(options.jobs) as pool:
        asked = [pool.submit(ask, model, prompt, out) for prompt in prompts for model in models]
        rows = [answer.result() for answer in asked]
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
