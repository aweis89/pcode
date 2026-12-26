"""The popups that read the conversation: tools, diffs, links, copy, tree, workers, jobs.

`ConversationPickers` is a collaborator of the terminal (`PreviewApp`), which
holds one as `conversation_pickers` and runs these as the steps of its commands
(`run_next`), but for `browse_jobs`, which the session's `/jobs` asks for. It
keeps what this process saw change, for a conversation with no journal to read
it from.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from contextlib import ExitStack
from typing import TYPE_CHECKING

from pcode.popups import Popups, PopupSuperseded
from pcode.runtime import EditCompleted, in_host
from pcode.tool_display import plain

if TYPE_CHECKING:
    from pcode.controller import SessionController
    from pcode.ui import Activity, Transcript


class ConversationPickers:
    """Browses the session on screen, and acts on what is picked in it.

    `prompt` gives the editor's session. It and `controller` are asked for each
    time: the editor starts after this does, and /attach swaps the controller.
    """

    def __init__(
        self,
        transcript: Transcript,
        activity: Activity,
        popups: Popups,
        *,
        prompt: Callable[[], object],
        controller: Callable[[], SessionController],
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.popups = popups
        self._prompt = prompt
        self._controller = controller
        # Unsaved conversations have no journal to re-read, so keep their changes.
        self.edits: list[EditCompleted] = []
        # The checkpoint last marked reviewed, for a session with no saved id to key it by.
        self.reviewed_checkpoint = None

    @property
    def controller(self) -> SessionController:
        return self._controller()

    @property
    def runtime(self):
        return self.controller.runtime

    def forget_changes(self) -> None:
        """Another conversation is on screen: its edits and its review start afresh."""
        self.edits.clear()
        self.reviewed_checkpoint = None

    async def inspect_tools(self, argument: str = "") -> None:
        from pcode.inspection import ToolArchive
        from pcode.inspector_ui import ToolInspector

        session = self._prompt()
        if in_host(self.runtime):
            # A host's journal is re-read when a turn ends (or on an edit), so
            # mid-turn the tree could still end at the previous turn, and the branch filter
            # below would drop every call the running turn has made.
            self.runtime.refresh()
        saved = getattr(self.runtime, "session", None)
        if saved is not None or hasattr(self.runtime, "inspections"):
            # The browser owns a snapshot, never the archive streaming mutates.
            # File indexing can then run off-thread, including saved history.
            from copy import deepcopy

            archive = deepcopy(getattr(self.runtime, "inspections", None) or ToolArchive())
            if saved is not None:
                await asyncio.to_thread(archive.update, saved.directory / "transcript.jsonl")
            self.add_running_tools(archive)
        else:
            archive = ToolArchive()
            for call in self.activity.tools.calls:
                archive.event(call.event)
            for change in self.edits:
                archive.event(change)
            archive.settle("unknown")
        tree = getattr(self.runtime, "tree", None)
        if tree is not None:
            selected = set(tree.path(tree.active))
            archive.calls = [call for call in archive.calls if call.run_id in selected]
        async with self.popups.open(title="Tools") as surface:
            inspector = ToolInspector(
                archive,
                failed=argument == "failed",
                edits=argument == "edits",
                rich_theme=self.transcript.rich_theme,
                code_theme=self.transcript.code_theme,
                delta=self.transcript.delta,
                dedent=self.transcript.diff_dedent,
                color_system=self.transcript.console.color_system,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
            )
            await inspector.run()

    def add_running_tools(self, archive) -> None:
        """The journal says what finished; the tools panel, what still runs.

        A journal read mid-turn cannot tell a running call from an abandoned one,
        so it marks both `unknown`.
        """
        running = [call.event for call in self.activity.tools.calls if call.settled is None]
        listed = {call.call_id: call for call in archive.calls}
        for event in running:
            if (call := listed.get(event.call_id)) is None:
                archive.event(event)
            elif call.state == "unknown":
                call.state = "running"

    async def browse_diffs(self) -> None:
        from pcode.edit_ui import DIFF_CHROME, DiffBrowser, notes_prompt, render_review
        from pcode.git_diff import GitDiffError

        session = self._prompt()
        delta, dedent = self.transcript.delta, self.transcript.diff_dedent
        # The diff pane's width: the screen less its frame and scrollbar. A
        # popup on an overlay of another width lays it out again (`rewidth`).
        width = max(1, session.app.output.get_size().columns - DIFF_CHROME)

        def load():
            review = self.load_review()
            return review, render_review(review, delta, width, dedent=dedent) if review else {}

        try:
            review, rendered = await asyncio.to_thread(load)
        except GitDiffError as error:
            self.transcript.error(f"git diff unavailable: {plain(str(error), limit=160)}")
            return
        if review is None:
            self.transcript.note(
                "/diffs reviews git changes, and this workspace is not in a git repository."
                " Each file tool's edits are in /tools edits."
            )
            return
        async with self.popups.open(title="Diffs") as surface:
            browser = DiffBrowser(
                review,
                reload=self.load_review,
                mark=self.mark_reviewed,
                code_theme=self.transcript.code_theme,
                delta=delta,
                rendered=rendered,
                width=width,
                dedent=dedent,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
                handoff=self.popups.appearance_paused,
            )
            await browser.run()
        if prompt := notes_prompt(browser.notes):
            buffer = session.default_buffer
            draft = buffer.text.rstrip()
            buffer.text = f"{draft}\n\n{prompt}" if draft else prompt
            buffer.cursor_position = len(buffer.text)
            count = len(browser.notes)
            self.transcript.flash(f"Added {count} review note{'s' * (count != 1)} to the prompt.")

    def recorded_edits(self) -> list[EditCompleted]:
        """Prefer the saved journal on the active branch; fall back to this process."""
        from pcode.edits import change_from_record

        saved = getattr(self.runtime, "session", None)
        if saved is None:
            return list(self.edits)
        return [
            change_from_record(record)
            for record in saved.active_records()
            if record.get("kind") == "EditCompleted"
        ]

    def review_key(self) -> str | None:
        """The session id its review checkpoint is kept under; None for an unsaved one."""
        info = getattr(getattr(self.runtime, "session", None), "info", None)
        return getattr(info, "id", None)

    def load_review(self):
        """The session's git review for /diffs, or None outside a git repository."""
        from pcode import git_diff

        info = getattr(getattr(self.runtime, "session", None), "info", None)
        key = self.review_key()
        workspace = self.controller.workspace
        reviewed = git_diff.reviewed(workspace, key) if key else self.reviewed_checkpoint
        return git_diff.load_review(
            workspace,
            [edit.path for edit in self.recorded_edits()],
            getattr(info, "start_commit", None),
            getattr(info, "created", None),
            reviewed,
        )

    def mark_reviewed(self, checkpoint) -> None:
        """Record a checkpoint: in git for a saved session, else for this process."""
        from pcode import git_diff

        if (key := self.review_key()) is not None:
            git_diff.mark_reviewed(self.controller.workspace, key, checkpoint)
        self.reviewed_checkpoint = checkpoint

    async def choose_link(self) -> None:
        from pcode import btw_view, links_ui
        from pcode.links import conversation_links, link_editor_command, open_link

        session = self._prompt()
        tree = getattr(self.runtime, "tree", None)
        if thread := btw_view.current(self.activity):
            from pcode.aside_ui import thread_links

            # With a /btw thread open, /links reads that thread.
            links = message_links = thread_links(thread)
        else:
            has_tree = tree is not None and tree.nodes
            links = conversation_links(tree) if has_tree else []
            message_links = conversation_links(tree, include_tools=False) if has_tree else []
        if not links:
            self.transcript.flash(
                "No links in this side thread yet."
                if thread
                else "No links in this conversation yet."
            )
            return
        url: str | None = None
        command: list[str] | None = None
        editor_error: str | None = None
        # ExitStack keeps appearance queries paused until the popup restores raw mode.
        with ExitStack() as stack:
            async with self.popups.open(layout="sheet", title=links_ui.TITLE, pick=True) as surface:
                url = await links_ui.pick_link(surface, links, message_links, session.app.style)
                if url is not None:
                    try:
                        command = link_editor_command(url)
                    except RuntimeError as error:
                        editor_error = str(error)
                if command is not None and surface.full_screen is not None:
                    # A native list has no terminal: $EDITOR takes pcode's own, as
                    # on the full screen, while this popup still holds the lock.
                    surface.leave_native()
                    async with surface.full_screen():
                        editor_error = await self.popups.run_editor(command, stack)
                elif command is not None:
                    editor_error = await self.popups.run_editor(command, stack)
        if url is None:
            return
        if editor_error is not None:
            self.transcript.error(f"Could not open {url}: {editor_error}")
            return
        if command is not None:
            self.transcript.flash(f"Opened {url}")
            return
        try:
            open_link(url)
        except (OSError, RuntimeError) as error:
            self.transcript.error(f"Could not open {url}: {error}")
            return
        self.transcript.flash(f"Opened {url}")

    async def choose_copy(self) -> None:
        from pcode import btw_view
        from pcode.clipboard import copy as copy_to_clipboard
        from pcode.copy_ui import answers
        from pcode.tree_ui import copy_dialog

        session = self._prompt()
        tree = getattr(self.runtime, "tree", None)
        if thread := btw_view.current(self.activity):
            from pcode.aside_ui import thread_tree

            # With a /btw thread open, /copy reads that thread.
            tree = thread_tree(thread)
        history = answers(tree) if tree is not None else []
        if not history:
            self.transcript.flash("No response to copy yet.")
            return
        choices = history[0].snippets()
        choice = choices[0]
        if len(history) > 1 or len(choices) > 1:
            async with self.popups.open(title="Copy") as surface:
                dialog = copy_dialog(
                    tree,
                    rich_theme=self.transcript.rich_theme,
                    code_theme=self.transcript.code_theme,
                    color_system=self.transcript.console.color_system,
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                )
                choice = await dialog.run_async()
            if choice is None:
                return
        copied, truncated = copy_to_clipboard(choice.text, session.app.output if session else None)
        name = choice.kind
        limit = " (truncated)" if truncated else ""
        if copied:
            self.transcript.flash(f"Copied {name}{limit}.")
        else:
            self.transcript.error(f"Could not copy {name}.")

    async def choose_tree(self) -> None:
        from pcode.tree_ui import tree_dialog

        session = self._prompt()
        tree = getattr(self.runtime, "tree", None)
        if tree is None or not tree.nodes:
            self.transcript.flash("No conversation turns yet. Send a message to start a tree.")
            return
        # Reading the tree is safe at any time; switching context is not, because
        # a running turn owns the history it would be replaced with. Browse now,
        # fork when the turn ends — or ask the branch a side question with /btw.
        navigable = not (self.activity.busy or self.activity.queued)
        async with self.popups.open(title="Conversation tree") as surface:
            dialog = tree_dialog(
                tree,
                navigable=navigable,
                rich_theme=self.transcript.rich_theme,
                code_theme=self.transcript.code_theme,
                color_system=self.transcript.console.color_system,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
            )
            selection = await dialog.run_async()
        if selection is not None:
            identity, edit = selection
            draft = await self.controller.navigate_tree(identity, edit=edit)
            # A cancelled picker leaves the editor alone. Only user selection prefills it.
            if edit:
                session.default_buffer.text = draft
                session.default_buffer.cursor_position = len(draft)

    async def read_workers(self) -> None:
        from pcode.worker_ui import WorkerBrowser

        session = self._prompt()
        async with self.popups.open(title="Sub-agents") as surface:
            browser = WorkerBrowser(
                self.activity.workers,
                rich_theme=self.transcript.rich_theme,
                code_theme=self.transcript.code_theme,
                color_system=self.transcript.console.color_system,
                show_thinking=self.activity.show_thinking,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
            )
            prefill = await browser.run()
        if prefill:
            # "Answer for w2: " and friends: the user finishes it, the parent
            # relays it. A draft already typed is kept after it.
            buffer = session.default_buffer
            draft = buffer.text
            buffer.text = f"{prefill}{draft}"
            buffer.cursor_position = len(prefill)

    async def browse_jobs(self) -> None:
        from pcode.jobs_ui import JobBrowser

        session = self._prompt()
        try:
            async with self.popups.open(title="Jobs") as surface:
                browser = JobBrowser(
                    self.runtime.jobs,
                    stop=lambda job: self.controller.stop_jobs([job.id]),
                    watch=lambda job: self.controller.watch_job(job.id if job else None),
                    watched=lambda: self.activity.watched_job,
                    rich_theme=self.transcript.rich_theme,
                    code_theme=self.transcript.code_theme,
                    color_system=self.transcript.console.color_system,
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                )
                await browser.run()
        except PopupSuperseded:
            pass
