"""Short pane procedures. Never record typed text, page URLs or field values.

Saved workflows persist in `$XDG_STATE_HOME/pcode/browser-workflows.json`, shared by
every session: the side-pane browser is app-wide and a workflow binds to pages, not to
a project. A step on disk is only its action, a target digest and two flags; replay
always asks for fresh type/select values. Digests are HMAC-SHA256 under a random
per-install key kept beside the file (`browser-workflows.key`), so the file alone
can't confirm a guessed page or label.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import tempfile
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Literal

Result = dict[str, Any]
RPC = Callable[[str, Result | None], Awaitable[Result]]

MAX_WORKFLOWS = 20
MAX_STEPS = 20
MAX_NAME = 64
_RECORDABLE = frozenset({"click", "type", "check", "select", "hover", "scroll_to"})
_FRAME_REF_RE = re.compile(r"^@?f[1-9]\d*:e[1-9]\d*$")
_FORMAT_VERSION = 1
_KEY_BYTES = 32


def workflows_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "browser-workflows.json"


def _digest_key(path: Path) -> bytes:
    """The per-install HMAC key beside `path`, created on first use.

    Without a usable key file, a random key for this process only: workflows then
    don't replay in later sessions, which is the safe failure.
    """
    key_path = path.with_suffix(".key")
    for _ in range(2):
        try:
            key = key_path.read_bytes()
            return key if len(key) == _KEY_BYTES else os.urandom(_KEY_BYTES)
        except FileNotFoundError:
            pass
        except OSError:
            break
        key = os.urandom(_KEY_BYTES)
        try:
            key_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        except FileExistsError:
            continue  # Another session created it first; read theirs.
        except OSError:
            break
        with os.fdopen(fd, "wb") as handle:
            handle.write(key)
        return key
    return os.urandom(_KEY_BYTES)


@dataclass(frozen=True)
class _Step:
    action: str
    target: bytes
    checked: bool = False
    submit: bool = False

    def to_json(self) -> Result:
        return {
            "action": self.action,
            "target": self.target.hex(),
            "checked": self.checked,
            "submit": self.submit,
        }

    @classmethod
    def from_json(cls, data: Any) -> _Step | None:
        if not isinstance(data, dict) or data.get("action") not in _RECORDABLE:
            return None
        checked, submit, target = data.get("checked"), data.get("submit"), data.get("target")
        if not (isinstance(checked, bool) and isinstance(submit, bool)):
            return None
        try:
            digest = bytes.fromhex(target) if isinstance(target, str) else b""
        except ValueError:
            return None
        if len(digest) != hashlib.sha256().digest_size:
            return None
        return cls(data["action"], digest, checked, submit)


def _valid_name(name: Any) -> bool:
    return isinstance(name, str) and bool(name.strip()) and len(name) <= MAX_NAME


def _load(path: Path) -> dict[str, tuple[_Step, ...]] | None:
    """Saved workflows; a missing, unreadable or corrupt file (or entry) is skipped.

    None for a file from another format version, which must not be overwritten.
    """
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError, ValueError, RecursionError:
        return {}
    if isinstance(data, dict) and data.get("version", _FORMAT_VERSION) != _FORMAT_VERSION:
        return None
    entries = data.get("workflows") if isinstance(data, dict) else None
    if not isinstance(entries, dict):
        return {}
    saved: dict[str, tuple[_Step, ...]] = {}
    for name, raw in entries.items():
        if len(saved) >= MAX_WORKFLOWS:
            break
        if not _valid_name(name) or not isinstance(raw, list) or not 0 < len(raw) <= MAX_STEPS:
            continue
        steps = tuple(_Step.from_json(step) for step in raw)
        if all(steps):
            saved[name] = steps  # type: ignore[assignment]
    return saved


def _save(path: Path, saved: dict[str, tuple[_Step, ...]]) -> None:
    """Atomically replace the file (owner-only), so a crash never leaves it half written."""
    payload = {
        "version": _FORMAT_VERSION,
        "workflows": {name: [s.to_json() for s in steps] for name, steps in saved.items()},
    }
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=path.parent, prefix=".tmp-", delete=False
        ) as handle:
            temporary = Path(handle.name)
            os.fchmod(handle.fileno(), 0o600)
            json.dump(payload, handle, indent=1)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _targets(page: Result, key: bytes) -> dict[str, bytes]:
    """Bind a target to its exact page and semantic row, never a reusable ref number."""
    if (
        not page.get("ok")
        or not page.get("tab_id")
        or not page.get("url")
        or "[truncated:" in page.get("elements", "")
    ):
        return {}
    targets = {}
    for row in page.get("elements", "").splitlines():
        ref, _, label = row.partition(" ")
        if ref.startswith("@e") and label and "[REDACTED]" not in label:
            # Focusing an otherwise identical sibling must not make it look unique.
            label = label.removesuffix(" focused").replace(" focused ", " ")
            destination = page.get("target_ids", {}).get(ref)
            if destination:
                bound = f"{page['url']}\0{label}\0{destination}"
                targets[ref] = hmac.digest(key, bound.encode(), "sha256")
    return targets


class PaneWorkflows:
    def __init__(self, rpc: RPC, path: Path | None = None):
        self.rpc = rpc
        self.path = path or workflows_path()
        self.key = _digest_key(self.path)
        self.saved: dict[str, tuple[_Step, ...]] = {}
        self.writable = True
        self._reload()
        self.recording = ""
        self.steps: list[_Step] = []
        self.busy = False

    async def call(self, action: str, params: Result | None = None) -> Result:
        if self.busy:
            return {"ok": False, "error": "A workflow is running."}
        if not self.recording or action in {"snapshot", "screenshot", "wait_for", "scroll"}:
            return await self.rpc(action, params)
        args = params or {}
        self.busy = True
        try:
            if action not in _RECORDABLE or len(self.steps) >= MAX_STEPS or args.get("wait_for"):
                return {"ok": False, "error": "Stop recording before this action (max 20 steps)."}
            raw_ref = str(args.get("ref", "")).strip()
            if _FRAME_REF_RE.match(raw_ref):
                return {
                    "ok": False,
                    "error": (
                        "Workflow recording only supports main-frame refs (@eN), "
                        "not cross-origin frame refs (@fN:eM)."
                    ),
                }
            page = await self.rpc("snapshot", {"workflow": True})
            targets = _targets(page, self.key)
            ref = "@" + raw_ref.lstrip("@")
            target = targets.get(ref)
            if not target or list(targets.values()).count(target) != 1:
                return {"ok": False, "error": "Recording requires a unique, nonsensitive target."}
            result = await self.rpc(action, dict(args, tab_id=page["tab_id"]))
            if result.get("ok") and not result.get("auth_wall"):
                self.steps.append(
                    _Step(action, target, args.get("checked", True), args.get("submit", False))
                )
            else:
                self.recording = ""
                result = dict(result, message="Recording cancelled. " + result.get("message", ""))
            return result
        finally:
            self.busy = False

    async def browser_workflow(
        self,
        operation: Literal["start", "stop", "cancel", "list", "replay", "delete"],
        name: str = "",
        values: list[str] | None = None,
    ) -> str:
        """Record up to 20 click/type/select/check/hover/scroll_to actions.

        Start on the desired page, stop to save (kept across sessions, never typed
        values). Replay on that same page with fresh nonsensitive values for each
        type/select in order. Requires human approval. Supports main-frame `@eN` refs
        only (not cross-origin `@fN:eM` frame refs).
        Never record credentials, approval prompts, or irreversible operations.
        """
        if self.busy:
            return "Error: Workflow busy."
        self._reload()
        if operation == "list":
            return (
                "\n".join(f"{n}: {len(s)} steps" for n, s in self.saved.items()) or "No workflows."
            )
        if operation in {"cancel", "stop"}:
            if not self.recording:
                return "Error: No recording."
            current, self.recording = self.recording, ""
            if operation == "stop" and self.steps:
                if current in self.saved:
                    return f"Error: Another session saved {current}; recording discarded."
                if len(self.saved) >= MAX_WORKFLOWS:
                    return "Error: Too many workflows (max 20); recording discarded."
                saved = dict(self.saved, **{current: tuple(self.steps)})
                return self._persist(saved, f"Saved {current}: {len(self.steps)} steps.")
            return "Recording discarded."
        if self.recording:
            return "Error: Stop or cancel recording first."
        if operation == "start":
            if not _valid_name(name) or name in self.saved or len(self.saved) >= MAX_WORKFLOWS:
                return "Error: Choose a new short name (max 20 workflows)."
            self.recording, self.steps = name, []
            return f"Recording {name}."
        steps = self.saved.get(name)
        if not steps:
            return "Error: Unknown workflow."
        if operation == "delete":
            saved = {n: s for n, s in self.saved.items() if n != name}
            return self._persist(saved, "Deleted.")
        if operation != "replay":
            return "Error: Unknown workflow operation."
        inputs = values or []
        if len(inputs) != sum(s.action in {"type", "select"} for s in steps):
            return "Error: Provide one fresh value per type/select step."
        self.busy = True
        try:
            sequence = ", ".join(s.action for s in steps)
            approval = await self.rpc(
                "request_human",
                {
                    "kind": "approval",
                    "reason": f"Approve replay of {name}: {sequence}?",
                },
            )
            if not approval.get("ok") or approval.get("status") != "resumed":
                return "Replay cancelled."
            replacement = iter(inputs)
            approved_tab = approval.get("tab_id")
            if not approved_tab:
                return "Replay cancelled: missing approved tab."
            for i, step in enumerate(steps, 1):
                page = await self.rpc("snapshot", {"workflow": True, "tab_id": approved_tab})
                if page.get("tab_id") != approved_tab:
                    return f"Stopped before step {i}: tab changed."
                targets = _targets(page, self.key)
                matches = [ref for ref, digest in targets.items() if digest == step.target]
                if len(matches) != 1:
                    return f"Stopped before step {i}: page or target changed."
                args: Result = {"ref": matches[0], "tab_id": approved_tab}
                if step.action == "type":
                    args.update(text=next(replacement), submit=step.submit)
                elif step.action == "select":
                    args.update(value=next(replacement))
                elif step.action == "check":
                    args.update(checked=step.checked)
                result = await self.rpc(step.action, args)
                if not result.get("ok") or result.get("auth_wall"):
                    return f"Stopped at step {i}. Inspect the page before continuing."
            return f"Replayed {len(steps)} steps."
        finally:
            self.busy = False

    def _reload(self) -> None:
        """Re-read the file: another session may have saved or deleted workflows."""
        loaded = _load(self.path)
        self.saved, self.writable = loaded or {}, loaded is not None

    def _persist(self, saved: dict[str, tuple[_Step, ...]], message: str) -> str:
        """Write `saved` and adopt it, or leave everything as it was and say why."""
        if not self.writable:
            return f"Error: {self.path} is from another pcode version; not changed."
        try:
            _save(self.path, saved)
        except OSError as error:
            return f"Error: could not save workflows to {self.path} ({error})."
        self.saved = saved
        return message
