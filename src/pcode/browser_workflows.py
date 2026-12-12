"""Short, in-memory pane procedures. Never record typed text, page URLs or field values."""

from __future__ import annotations

import hashlib
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Any, Literal

Result = dict[str, Any]
RPC = Callable[[str, Result | None], Awaitable[Result]]


@dataclass(frozen=True)
class _Step:
    action: str
    target: bytes
    checked: bool = False
    submit: bool = False


def _targets(page: Result) -> dict[str, bytes]:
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
                key = f"{page['url']}\0{label}\0{destination}"
                targets[ref] = hashlib.sha256(key.encode()).digest()
    return targets


class PaneWorkflows:
    def __init__(self, rpc: RPC):
        self.rpc = rpc
        self.saved: dict[str, tuple[_Step, ...]] = {}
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
            if action not in {"click", "type", "check", "select", "hover", "scroll_to"} or (
                len(self.steps) >= 20 or args.get("wait_for")
            ):
                return {"ok": False, "error": "Stop recording before this action (max 20 steps)."}
            page = await self.rpc("snapshot", {"workflow": True})
            targets = _targets(page)
            ref = "@" + str(args.get("ref", "")).lstrip("@")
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
        """Record up to 20 click/type/select/check/hover/scroll_to actions in memory.

        Start on the desired page, stop to save. Replay on that same page with fresh
        nonsensitive values for each type/select in order. Requires human approval.
        Never record credentials, approval prompts, or irreversible operations.
        """
        if self.busy:
            return "Error: Workflow busy."
        if operation == "list":
            return (
                "\n".join(f"{n}: {len(s)} steps" for n, s in self.saved.items()) or "No workflows."
            )
        if operation in {"cancel", "stop"}:
            if not self.recording:
                return "Error: No recording."
            current, self.recording = self.recording, ""
            if operation == "stop" and self.steps:
                self.saved[current] = tuple(self.steps)
                return f"Saved {current}: {len(self.steps)} steps."
            return "Recording discarded."
        if self.recording:
            return "Error: Stop or cancel recording first."
        if operation == "start":
            if not name.strip() or len(name) > 64 or name in self.saved or len(self.saved) >= 20:
                return "Error: Choose a new short name (max 20 workflows)."
            self.recording, self.steps = name, []
            return f"Recording {name}."
        steps = self.saved.get(name)
        if not steps:
            return "Error: Unknown workflow."
        if operation == "delete":
            del self.saved[name]
            return "Deleted."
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
                targets = _targets(page)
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
