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
from urllib.parse import unquote, urlsplit

from markdown_it.token import Token

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))


from pcode import chart_block, compare_block, drawing_block, svg_fence  # noqa: E402
from pcode.codex_login import credentials_path  # noqa: E402
from pcode.markdown import _PLAIN_PARSER  # noqa: E402

PROMPTS = ROOT / "dev" / "visual-prompts"
MODELS = ["claude:claude-opus-5-6", "openai-codex:gpt-6.3-astra", "antigravity:gemini-4-neon"]
SECONDS = 900

_PAGE = re.compile(r"((?:/|~/)[^)>\s|]+\.html?)\b")
_BLOCKS = {"chart", "compare", "svg", "mermaid"}
_FILES = {"html": "page", "htm": "page", "mp4": "clip", "mov": "clip", "m4v": "clip", "pdf": "pdf"}


def assess(prompt: dict, messages: list[str]) -> dict:
    """Score choice and syntax independently. A useful diagram can still repeat the table;
    only the reader can judge those two questions."""
    found: set[str] = set()
    broken: list[str] = []
    recovered = 0
    for message in messages:
        # A message before a question is visible too. Its fence cannot close in the reply.
        tokens = _PLAIN_PARSER.parse(message)
        lines = re.split(r"\r\n?|\n", message)
        if (repair := svg_fence.missing_before(lines, tokens)) is not None:
            recovered += 1
            # Score what the reader sees after the drawing too, including missing media.
            lines.insert(repair, "```")
            tokens = _PLAIN_PARSER.parse("\n".join(lines))
        for token in tokens:
            for child in token.children or ():
                if path := local_image(child):
                    found.add(_FILES.get(path.suffix[1:].lower(), "image"))
                    check_file(path, found, broken)
            if token.type != "fence" or not token.info.strip():
                continue
            kind = token.info.split()[0].lower()
            if kind not in _BLOCKS:
                continue
            found.add(kind)
            body = token.content
            # An opening line and the body alone leave no line for a closer.
            body_lines = body.count("\n") + int(bool(body) and not body.endswith("\n"))
            closed = token.map and token.map[1] - token.map[0] == body_lines + 2
            if kind == "compare":
                if _PAGE.search(body):
                    found.add("pages")
                sides = compare_block.parse(body)
                for side in sides or ():
                    check_file(Path(side.path).expanduser(), found, broken)
                valid = bool(sides)
            elif kind == "svg":
                valid = drawing_block.parse(body) is not None
            elif kind == "chart":
                valid = chart_block.parse(body) is not None
            else:
                # Only the apps parse Mermaid. Check the fence, not its contents.
                valid = True
            if not closed or not valid:
                broken.append(kind)

    kinds = set(prompt["kinds"])
    match prompt["visual"]:
        case "required":
            selected = bool(found & kinds)
        case "optional":
            selected = found <= kinds
        case "discouraged":
            selected = not found
        case other:
            raise ValueError(f"Unknown visual expectation: {other}")
    status = "valid" if found else "none"
    if broken:
        status = "unreadable"
    elif recovered:
        status = "recovered"
    return {
        "found": sorted(found),
        "selection": selected,
        "format": status,
        "broken": broken,
        "recovered": recovered,
        "review": {"added_value": None, "redundant": None} if found else None,
    }


def local_image(token: Token) -> Path | None:
    if token.type != "image":
        return None
    url = urlsplit(str(token.attrGet("src")))
    if url.netloc or url.scheme not in ("", "file"):
        return None
    path = Path(unquote(url.path)).expanduser()
    return path if path.is_absolute() else None


def check_file(path: Path, found: set[str], broken: list[str]) -> None:
    if not path.is_file():
        broken.append(str(path))
    elif path.suffix.lower() in compare_block.PAGES and _has_settings(path):
        found.add("settings")


def _has_settings(page: Path) -> bool:
    try:
        return "pcodeState" in page.expanduser().read_text(errors="replace")
    except OSError:
        return False


def shown(transcript: Path) -> list[str]:
    """All the text a session showed. A model may show its visuals first, ask which one is
    wanted, and end with a line that has none."""
    records = map(json.loads, transcript.read_text().splitlines())
    texts = [
        record.get("markdown")
        for record in records
        if record.get("kind") == "Message" and not record.get("parent_call_id")
    ]
    return list(filter(None, texts))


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


def keep_pages(messages: list[str], place: Path) -> list[str]:
    """Copy the pages the messages show to `place`, and name the copies. Models write theirs where
    another's may have the same name."""
    kept: dict[str, str] = {}
    for path in _PAGE.findall("\n".join(messages)):
        page = Path(path).expanduser()
        if path not in kept and page.is_file():
            folder = place / "pages" / str(len(kept))
            folder.mkdir(parents=True)
            kept[path] = str(shutil.copy(page, folder / page.name))
    return [_PAGE.sub(lambda found: kept.get(found[0], found[0]), msg) for msg in messages]


def ask(model: str, prompt: dict, out: Path) -> dict:
    """The answer to one prompt, and how it did."""
    row = {"model": model, "id": prompt["id"], "visual": prompt["visual"], "kinds": prompt["kinds"]}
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
    messages = [
        text
        for transcript in (place / "sessions").glob("*/transcript.jsonl")
        for text in shown(transcript)
    ]
    if done.returncode or not messages:
        return {"error": f"exit {done.returncode}, {len(messages)} messages"}
    messages = keep_pages(messages, place)
    (place / "answer.md").write_text("\n\n".join(messages))
    return assess(prompt, messages)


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
        label = f"{row['id']:11} {row['model']:27}"
        if "error" in row:
            print(f"{label}  error: {row['error']}")
            continue
        choice = "match" if row["selection"] else "miss"
        got = ", ".join(row["found"]) or "none"
        broken = ", ".join(row["broken"])
        print(f"{label}  {row['visual']:11} {choice} ({got})  format: {row['format']} {broken}")
    for model in models:
        mine = [row for row in rows if row["model"] == model and "error" not in row]
        matches = sum(row["selection"] for row in mine)
        recovered = sum(bool(row["recovered"]) for row in mine)
        broken = sum(row["format"] == "unreadable" for row in mine)
        print(
            f"{model}: selection {matches}/{len(mine)}, recovered {recovered}, "
            f"unreadable {broken}, errors {len(prompts) - len(mine)}"
        )
    print("Review each visual for added value and redundancy separately in results.json.")
    print(f"Answers in {out}")


if __name__ == "__main__":
    main()
