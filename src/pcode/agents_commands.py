"""`/agents`: how this session delegates, and what its workers run on.

`AgentsCommands` is a collaborator of `SessionController`, which holds one as
`controller.agents_commands`. The settings themselves, and how a session's own and
the defaults combine, are `pcode.agent_policy`.
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
from typing import TYPE_CHECKING

from pcode import agent_policy
from pcode.preferences import SAVE_FLAG, subagent_models

if TYPE_CHECKING:
    from pcode.controller import SessionController

AGENTS_USAGE = (
    "Usage: /agents [off | auto | prefer | inherit | model [same|inherit|MODEL] [--save] | "
    "effort [LEVEL] [--save] | status]"
)
AGENTS_MODEL_USAGE = "Usage: /agents model [same | inherit | MODEL] [--save]"
AGENTS_EFFORT_USAGE = "Usage: /agents effort [default | low | medium | high | xhigh] [--save]"


class AgentsCommands:
    """Runs `/agents`, and keeps the session's workers across /new."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller

    @property
    def view(self):
        return self.controller.view

    def _change(self, **changes: str | None) -> agent_policy.AgentPolicy:
        """Write (or clear, with None) keys in this session's `agents.json`."""
        clearing = all(value is None for value in changes.values())
        directory = self.controller._session_directory_for_policy(create=not clearing)
        if directory is None:
            if clearing:
                return agent_policy.load_policy(None)
            raise ValueError(
                "Session sub-agent overrides require a saved session "
                "(saving is disabled; edit global agents.json instead)."
            )
        try:
            policy = agent_policy.update_session(directory, changes)
        except OSError as error:
            raise ValueError(f"Could not save sub-agent settings: {error}") from error
        self.view.session_changed()
        return policy

    def _set_workers(self, *, save: bool, **changes: str) -> agent_policy.AgentPolicy:
        """Change this session's workers; `save` also makes them the default for new ones."""
        directory = self.controller._session_directory_for_policy(create=bool(changes))
        if save and directory is None:
            # Nothing of this session's is saved, so it follows the default.
            policy = agent_policy.load_policy(None)
        elif changes:
            # Both keys, so the one not named can't follow a later default.
            now = agent_policy.load_policy(directory)
            kept = {key: getattr(now, key) for key in agent_policy.WORKER_KEYS}
            policy = self._change(**(kept if now.invalid_model is None else {}) | changes)
        else:
            policy = agent_policy.load_policy(directory)
        if save:
            chosen = {key: getattr(policy, key) for key in agent_policy.WORKER_KEYS} | changes
            try:
                agent_policy.update_global(chosen)
            except OSError as error:
                raise ValueError(f"Could not save the default workers: {error}") from error
            self.view.session_changed()
        return policy

    def _effective_worker(self) -> agent_policy.EffectiveWorkerModel:
        return agent_policy.effective_worker_model(
            self.controller._policy_session_model(),
            directory=self.controller._session_directory_for_policy(create=False),
            team=self.controller.team,
        )

    def _workers_note(self, *, saved: bool) -> None:
        """Say what new workers run on now, and which sessions that reaches."""
        eff = self._effective_worker()
        if eff.source == "off":
            workers = "off (delegation is off)"
        else:
            workers = eff.model or "the session's model"
            if eff.policy.model != workers:
                workers += f" ({eff.reason})"
            if eff.policy.worker_effort != "default":
                workers += f", {eff.policy.worker_effort} effort"
            if not eff.allowed:
                self.view.warning(eff.blocked_reason)
        from pcode.session_model import scope

        self.view.note(f"Workers: {workers}. {scope(saved)}")

    def _show_model(self) -> None:
        """Show current worker model policy, effective target, and options."""
        eff = self._effective_worker()
        pol = eff.policy
        effective = (
            "none (delegation off)"
            if eff.source == "off"
            else f"{eff.model or 'session model'} ({eff.reason})"
            + (f" — blocked: {eff.blocked_reason}" if not eff.allowed else "")
        )
        default = agent_policy.load_policy(None)
        lines = [
            f"Sub-agent worker model: {pol.model} ({pol.sources.get('model', 'default')})",
            f"  Worker effort: {pol.worker_effort}",
            f"  Effective: {effective}",
            f"  New sessions: {default.model}",
        ]
        if pol.invalid_allowed_models:
            lines.append("  Allowed models: malformed (delegation blocked until fixed)")
        elif pol.allowed_models:
            lines.append(f"  Allowed models: {', '.join(pol.allowed_models)}")
        same_detail = f" ({self.controller.model})" if self.controller.model else ""
        lines.append(f"  Options: same{same_detail} | inherit (global: {default.model}) | MODEL")
        lines.append(f"  Add {SAVE_FLAG} to use the choice for new sessions too.")
        lines.append(f"  {AGENTS_MODEL_USAGE}")
        self.view.note("\n".join(lines))

    def _show_status(self) -> None:
        """Show effective sub-agent policy, overrides, routing, and config paths."""
        directory = self.controller._session_directory_for_policy(create=False)
        worker_tokens = getattr(self.controller.runtime, "worker_tokens", None)
        spent = (
            worker_tokens()
            if callable(worker_tokens)
            and getattr(self.controller.runtime, "agent", None) is not None
            else None
        )
        active = sum(1 for w in self.controller.activity.workers.items if w.running) or None
        lines = [
            agent_policy.format_policy_status(
                self.controller._policy_session_model(),
                directory=directory,
                team=self.controller.team,
                spent_tokens=spent,
                active_workers=active,
            )
        ]
        if legacy := subagent_models():
            lines.append(f"Legacy /subagents list: {', '.join(legacy)}")
        session_cfg = (
            agent_policy.session_policy_path(directory)
            if directory is not None
            else "(not saved yet)"
        )
        lines.extend(
            [
                f"Global config: {agent_policy.global_policy_path()}",
                f"Session config: {session_cfg}",
                "Overrides: /agents off|auto|prefer|inherit · "
                "/agents model same|inherit|MODEL [--save] · /agents effort LEVEL [--save]",
            ]
        )
        self.view.note("\n".join(lines))

    async def run(self, argument: str) -> None:
        """`/agents` controls (`off|auto|prefer|inherit`, `model`, `effort`, `status`)."""
        tokens = argument.split()
        action = tokens[0].lower() if tokens else "status"
        if action == "status":
            if len(tokens) > 1:
                raise ValueError("Usage: /agents status")
            self._show_status()
            return
        if action in agent_policy.USAGE_VALUES:
            if len(tokens) != 1:
                raise ValueError(AGENTS_USAGE)
            self._change(usage=action)
            self.view.note(
                f"Sub-agents for this session: {action}. "
                "Use /agents inherit to follow global settings."
            )
            return
        if action == "inherit":
            if len(tokens) != 1:
                raise ValueError("Usage: /agents inherit")
            eff = self._change(usage=None)
            self.view.note(f"Sub-agents for this session: inherit (effective: {eff.usage}).")
            return
        if action not in ("model", "effort"):
            raise ValueError(AGENTS_USAGE)
        save = SAVE_FLAG in tokens[1:]
        values = [token for token in tokens[1:] if token != SAVE_FLAG]
        if len(values) > 1:
            raise ValueError(AGENTS_MODEL_USAGE if action == "model" else AGENTS_EFFORT_USAGE)
        if not values:
            if save:
                self._set_workers(save=True)
                self._workers_note(saved=True)
            else:
                self._show_model()
            return
        if action == "effort":
            self._set_workers(save=save, worker_effort=values[0])
            self._workers_note(saved=save)
            return
        # `auto` was "no choice at this layer", which is just clearing the override.
        if values[0].lower() in ("inherit", "auto"):
            if save:
                raise ValueError(f"Use /agents model same|MODEL {SAVE_FLAG} to set the default.")
            default = agent_policy.load_policy(None)
            if default.invalid_model is not None:
                raise ValueError(f"The default worker model is invalid: {default.invalid_model}.")
            if self.controller._session_directory_for_policy(create=False) is not None:
                self._change(model=default.model, worker_effort=default.worker_effort)
            self._workers_note(saved=False)
            return
        spec = values[0].lower() if values[0].lower() == "same" else None
        spec = spec or self._worker_spec(values[0])
        # The effort was for the model it was set on.
        current = agent_policy.load_policy(
            self.controller._session_directory_for_policy(create=False)
        )
        effort = current.worker_effort if spec == current.model else "default"
        self._set_workers(save=save, model=spec, worker_effort=effort)
        if spec != "same":
            await self._warn_unknown_worker(spec)
        self._workers_note(saved=save)

    def keep_workers(self, before: agent_policy.AgentPolicy) -> None:
        """After /new, stay on the workers picked here, as the lead and its effort do."""
        default = agent_policy.load_policy(None)
        changes = {key: getattr(before, key) for key in agent_policy.WORKER_KEYS}
        if before.invalid_model or changes == {key: getattr(default, key) for key in changes}:
            return
        with suppress(ValueError):
            self._change(**changes)

    def _worker_spec(self, raw: str) -> str:
        """Validate a worker model for `/agents model`; a bare name takes the session provider."""
        from pcode.fallback_chains import get_chain, is_chain_spec, parse_chain_name
        from pcode.models import qualify_model

        session = self.controller._policy_session_model()
        spec = agent_policy.validate_policy_value("model", qualify_model(raw, session))
        if spec in agent_policy.MODEL_MODES:
            raise ValueError(AGENTS_MODEL_USAGE)
        if is_chain_spec(spec) and get_chain(parse_chain_name(spec) or "") is None:
            raise ValueError(f"Unknown fallback chain: {spec}. List with /chain.")
        current = agent_policy.load_policy(
            self.controller._session_directory_for_policy(create=False)
        )
        allowed_ok, _, blocked_reason = agent_policy.check_model_allowed(
            current, spec, session=session
        )
        if not allowed_ok:
            raise ValueError(blocked_reason)
        return spec

    async def _warn_unknown_worker(self, spec: str) -> None:
        from pcode.fallback_chains import is_chain_spec

        if not is_chain_spec(spec) and "@" not in spec and self.controller.model:
            known = set(await asyncio.to_thread(self.controller.model_suggestions))
            if known and spec not in known:
                self.view.warning(f"Not in the /model catalog, so check the spelling: {spec}")
