"""What `/status` says about a session, as label/value rows.

`SessionOverview` is a collaborator of `SessionController`, which holds one as
`controller.overview`. It only reads the session, and an attached terminal or
Pcode.app asks for its rows with the `session_overview` query.
"""

from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.controller import SessionController


class SessionOverview:
    """Describes a session: its model, usage, prompt overhead, and what it loaded."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller

    @property
    def runtime(self):
        return self.controller.runtime

    def rows(self) -> list[tuple[str, str]]:
        """Label/value rows describing the live conversation.

        One source for the `/status` notes and popup, so the
        two can never drift into describing the same session differently.
        """
        controller = self.controller
        if not controller.model:
            return [
                ("Model", "none · tools: none · network: none"),
                ("Preview turns", str(self.runtime.turns)),
                ("Mode", "Canned replies only. Pick a model with /model for a real agent."),
            ]
        team = controller.team
        totals = self.runtime.totals
        saved = self.runtime.session
        # What the session is called leads: it is what tells sessions apart,
        # and below the overhead rows it falls off a short terminal.
        from pcode.sandbox import is_enabled
        from pcode.trust import is_folder_trusted

        rows = [
            *([("Name", saved.info.name)] if saved and saved.info.name else []),
            *([("Title", saved.info.title)] if saved and saved.info.title else []),
            ("Model", controller.model),
            *(
                [("Answering", f"{controller.served_model} (swapped by the provider)")]
                if controller.served_model
                else []
            ),
            *([("Team", f"{team.spec}: {team.lead} → {team.worker}")] if team else []),
            ("Effort", controller.current_effort()),
            *([("Advisor", controller.advisor.name)] if controller.advisor.name else []),
            ("Sub-agents", controller.agents_overview_value()),
            ("Workspace", str(controller.workspace)),
            *(
                [("Trust", "untrusted (authority=none · /trust yes)")]
                if not is_folder_trusted(controller.workspace)
                else []
            ),
            ("Turns", str(self.runtime.turns)),
            ("Tokens in/out", f"{self.runtime.input_tokens}/{self.runtime.output_tokens}"),
            # A cache read costs a fraction of an uncached token and a write costs
            # more than one, so the split is the part worth watching.
            (
                "Input cached read/write",
                f"{totals.cache_read}/{totals.cache_write} (uncached {totals.uncached_input})",
            ),
            ("Tools", f"Coder tools enabled; {'sandboxed' if is_enabled() else 'no sandbox'}."),
            *self.overhead(),
            (
                "Automatic compaction",
                controller.context_limit.describe()
                + " · /compact [focus] · /autocompact on|off|200k|auto",
            ),
        ]
        if saved:
            rows += [
                ("Session", saved.info.id),
                ("Saved in", str(saved.directory)),
                ("Started", saved.info.created[:16]),
                ("Updated", saved.info.updated[:16]),
            ]
        elif self.runtime.session_factory is not None:
            rows.append(("Session", "Will be saved after your first prompt."))
        else:
            rows.append(("Session", "Saving disabled; in memory only."))
        tree = getattr(self.runtime, "tree", None)
        if tree and tree.nodes:
            rows.append(("Branches", f"{len(tree.nodes)} turns in /tree"))
        mcp = getattr(self.runtime, "mcp", None)
        if enabled := sorted(getattr(mcp, "enabled", ()) or ()):
            rows.append(("MCP", ", ".join(enabled)))
        return rows + self.context()

    def overhead(self) -> list[tuple[str, str]]:
        """Attribute the fixed part of the prompt: instructions, assets, tool schemas.

        Read from the last request rather than re-derived, so the rows describe
        what the provider was actually sent. Nothing is available before the
        first request, where the alternative would be a parallel guess at a
        system prompt only the agent flow can resolve.
        """
        from pcode.context_breakdown import overhead_rows
        from pcode.context_usage import context_window, measured_context
        from pcode.model_metadata import ContextWindowError

        parameters = getattr(self.runtime, "request_parameters", None)
        if parameters is None:
            return [("Prompt overhead", "Measured on the first model request.")]
        try:
            resolved = getattr(getattr(self.runtime, "agent", None), "model", None)
            window = context_window(resolved or self.controller.model)
        except ContextWindowError:
            window = None
        if window and (cap := self.controller.context_limit.cap()):
            # Measured against the budget compaction actually leaves, as the footer is.
            window = min(window, cap)
        rows = overhead_rows(parameters, window=window)
        # Compaction can discard the original request. Don't describe a retained
        # response as startup cost, or count conversation history as fixed overhead.
        from pydantic_ai.messages import ModelResponse

        history = getattr(self.runtime, "context_history", None)
        if history is None:
            history = getattr(self.runtime, "history", ())
        first = next((m for m in history if isinstance(m, ModelResponse)), None)
        if first and (used := measured_context(first)):
            # ACP bills multiple model calls per response, including repeated cache reads.
            rows.append(("First retained context", f"{used:,} tokens · provider-reported fill"))
        elif first and first.usage.input_tokens:
            usage = first.usage
            rows.append(
                (
                    "First retained input",
                    f"{usage.input_tokens:,} tokens incl. messages · "
                    f"{usage.cache_read_tokens:,} cached",
                )
            )
        return rows

    def context(self) -> list[tuple[str, str]]:
        """`/status` rows for what this session loaded beyond pcode's defaults."""
        rows = []
        files = getattr(self.runtime, "instruction_files", None)
        if files is not None and (labels := files()):
            rows.append(("Instructions", ", ".join(labels)))
        if self.controller.skill_command_names:
            rows.append(("Skills", ", ".join(self.controller.skill_command_names)))
        if self.controller.extensions is not None:
            # Shipped defaults are not news; /extensions lists everything.
            names = [
                extension.name
                for extension in self.controller.extensions.extensions
                if extension.enabled and extension.loaded and extension.scope != "bundled"
            ]
            if names:
                rows.append(("Extensions", ", ".join(names)))
        return rows
