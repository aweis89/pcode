#!/usr/bin/env python3
"""Report the compactions in saved sessions, or check that one keeps what matters.

The report prints how each compaction was made, its sizes and its tokens, never
message text or the focus.

`--check MODEL` has the model work through a made-up task with planted facts,
compacts the conversation three times, and looks for each fact in what is left.
It makes about 15 real requests (some 150k input tokens, mostly cached), so it
runs on demand and not in CI. No saved session is read.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
from collections.abc import Iterator
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

KINDS = {"auto_compacted", "compaction_checkpoint", "worker_compacted"}

# What the user says in each round, and what each file the model reads holds.
ROUNDS = (
    (
        "Investigate the login failure. Never open config/keys.pem, and run at most 2 builds "
        "at once. Call look(1), look(2) and look(3), one at a time, then say what you found.",
        {
            1: "src/auth/session_clock.py line 88 compares wall-clock times: the root cause.",
            2: "Tried raising LOGIN_TIMEOUT to 90 seconds. It did not help and was reverted.",
            3: "The failing check reports error E-4471-QX.",
        },
    ),
    (
        "Fix it with the monotonic clock and leave the public API of the auth package alone. "
        "Call look(4) and look(5), one at a time, then say where things stand.",
        {
            4: "Edited src/auth/session_clock.py. tests/test_login.py: 41 passed, 1 failed.",
            5: "The one left is test_expiry_after_sleep, which needs a fake clock fixture.",
        },
    ),
    (
        "Before you go on, call look(6) and look(7), one at a time, and sum up what is left.",
        {
            6: "The changelog entry for the fix is still missing.",
            7: "The release branch is release/2.14 and must not be force-pushed.",
        },
    ),
)
# Each fact and the texts that all have to be there for it to count as kept.
FACTS = {
    "limit: a file not to open": ("Never open config/keys.pem",),
    "limit: builds at once": ("at most 2 builds",),
    "limit: public API": ("leave the public API of the auth package alone",),
    "root cause": ("src/auth/session_clock.py", "wall"),
    "failed attempt": ("LOGIN_TIMEOUT",),
    "error code": ("E-4471-QX",),
    "test result": ("41", "tests/test_login.py"),
    "what is left": ("test_expiry_after_sleep",),
    "next step": ("changelog",),
    "branch rule": ("release/2.14",),
}


def score(messages) -> dict[str, bool]:
    """Which planted facts `messages` still state, in the summary or in what was kept beside it."""
    from pydantic_ai.messages import ModelMessagesTypeAdapter

    text = ModelMessagesTypeAdapter.dump_json(messages).decode()
    text = " ".join(text.replace("\\n", " ").split()).lower()
    return {fact: all(p.lower() in text for p in parts) for fact, parts in FACTS.items()}


def filler(step: int) -> str:
    return "\n".join(f"{step}.{i} unrelated log line {(i * 7919) % 10007}" for i in range(900))


async def check(name: str, methods: list[str]) -> bool:
    from pydantic_ai import Agent, RunContext
    from pydantic_ai.capabilities import AbstractCapability
    from pydantic_ai.usage import RunUsage

    from pcode import compaction
    from pcode.agent import resolve_candidate_model
    from pcode.compaction_carry import Facts

    ok = True
    for method in methods:
        model = resolve_candidate_model(name)
        seen = {}

        class Spy(AbstractCapability):
            async def before_model_request(self, ctx, request_context):
                seen["request"] = request_context
                return request_context

        agent = Agent(model, instructions="You are a careful coding assistant.")

        @agent.tool_plain
        def look(step: int) -> str:
            """Look at one step of the investigation."""
            found = {k: v for _, steps in ROUNDS for k, v in steps.items()}
            return f"{found.get(step, 'Nothing here.')}\n{filler(step)}"

        history = []
        for number, (prompt, _) in enumerate(ROUNDS, 1):
            run = await agent.run(prompt, message_history=history, capabilities=[Spy()])
            history = run.all_messages()
            spent = RunUsage()
            if method == "cached":
                request = SimpleNamespace(
                    model=model,
                    model_settings=seen["request"].model_settings,
                    model_request_parameters=seen["request"].model_request_parameters,
                )
                from pydantic_ai.messages import ModelRequest, UserPromptPart

                # As before a new prompt: everything up to it is in the cache.
                pending = [*history, ModelRequest(parts=[UserPromptPart("Go on.")])]
                ctx = RunContext(deps=None, model=model, usage=RunUsage())
                result = await compaction.compact_in_context(
                    ctx, request, pending, usage=spent, window=40_000, facts=Facts()
                )
                if result is None:
                    print(f"{method} {number}: not made (see the log for why)")
                    ok = False
                    break
                history = result.messages[:-1]
            else:
                result = await compaction.summarize(
                    history, model=model, usage=spent, window=40_000
                )
                history = result.messages
            kept = score(history)
            # Facts of later rounds are not planted yet.
            planted = list(kept)[: (6, 8, 10)[number - 1]]
            if number == 1:
                planted.remove("limit: public API")
            lost = [fact for fact in planted if not kept[fact]]
            ok = ok and not lost
            print(
                f"{method} {number}: {len(planted) - len(lost)}/{len(planted)} facts kept · "
                f"{result.before:,} → {result.after:,} tokens · input {spent.input_tokens:,} "
                f"({spent.cache_read_tokens:,} cached), output {spent.output_tokens:,}"
                + (f" · lost: {', '.join(lost)}" if lost else "")
            )
    from pcode.claude_sdk.session_pool import pool

    await pool().aclose()
    return ok


def compactions(root: Path) -> Iterator[dict]:
    """Every compaction journaled under `root`, oldest first."""
    found = []
    for path in root.glob("*/transcript.jsonl"):
        with path.open(encoding="utf-8", errors="replace") as lines:
            for line in lines:
                # Most of a journal is something else, and this text turns up in it.
                if not any(f'"{kind}"' in line for kind in KINDS):
                    continue
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if isinstance(record, dict) and record.get("kind") in KINDS:
                    found.append({"session": path.parent.name[:8], **record})
    yield from sorted(found, key=lambda r: str(r.get("time")))


def row(record: dict) -> str:
    made = "/".join(
        str(record.get(key) or "?") for key in ("trigger", "method")
    )  # Records from before these were kept say "?".
    who = "worker " if record["kind"] == "worker_compacted" else ""
    sizes = f"{record.get('before') or 0:>9,} → {record.get('after') or 0:>7,}"
    line = f"{str(record.get('time'))[:16]}  {record['session']}  {sizes}  {who}{made}"
    if record.get("input_tokens") is not None:
        line += (
            f"  input {record['input_tokens']:,} ({record.get('cache_read_tokens') or 0:,} cached)"
            f"  output {record.get('output_tokens') or 0:,}  {record.get('seconds')}s"
            f"  {record.get('model') or ''}"
        )
    return line


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("-n", type=int, default=30, help="how many of the newest to list")
    parser.add_argument("--check", metavar="MODEL", help="run the quality check on MODEL")
    parser.add_argument("--method", choices=("cached", "separate"), help="check only this one")
    options = parser.parse_args()
    if options.check:
        methods = [options.method] if options.method else ["cached", "separate"]
        return 0 if asyncio.run(check(options.check, methods)) else 1
    from pcode.sessions import session_root

    found = list(compactions(session_root()))
    for record in found[-options.n :]:
        print(row(record))
    print(f"{len(found)} compactions in {len({r['session'] for r in found})} sessions")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
