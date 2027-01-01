"""Side questions (`/btw`): asking, following up, and bringing a thread into the conversation.

`SideQuestions` is a collaborator of `SessionController`, which holds one as
`controller.side_questions`. It runs the questions beside the conversation,
journals them as branches of its tree, and merges or summarizes a thread on
request. The records themselves are `pcode.aside.Asides`.

A terminal attached to a host has a `RemoteSideQuestions` in its place, with the
members the terminal uses. Which model a `$MODEL` word means is
`session_model.target_options` to say, since a turn can be sent to one too.
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
from typing import TYPE_CHECKING
from uuid import uuid4

from pcode.aside import (
    Aside,
    Asides,
    Bridge,
    SideReply,
    SideTarget,
    model_labels,
    parse_models,
    summary_message,
)
from pcode.error_report import error_message
from pcode.prompt_source import linked_source
from pcode.queue_holds import HoldKind
from pcode.runtime import Message

if TYPE_CHECKING:
    from pcode.controller import SessionController


class SideQuestions:
    """Runs a session's side questions, and what becomes of their threads."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # Side questions run beside the conversation instead of in it, so they
        # keep their own records and never enter the queue.
        self.asides = Asides()
        # The live panel spins a row per running question; share the list so
        # it needs no refresh hook of its own.
        self.activity.asides = self.asides.items
        self.asides.on_failure = self._record_failure
        self.asides.on_update = lambda aside: self.view.aside_changed(aside)
        self.asides.on_settle = self._settled
        # Journaling settled side questions, one at a time and in the order
        # they settled, so a follow-up's node always lands after its parent's.
        self._lock = asyncio.Lock()
        self._records: set[asyncio.Task] = set()
        # Side threads being summarized for the model (`start_summary`).
        self._summaries: set[asyncio.Task] = set()
        # Fan-outs (`Aside.fanout`) whose summary was already sent by the tool.
        self._fanouts_summarized: set[str] = set()

    @property
    def session_model(self):
        return self.controller.session_model

    @property
    def view(self):
        return self.controller.view

    @property
    def activity(self):
        return self.controller.activity

    @property
    def runtime(self):
        return self.controller.runtime

    async def ask(self, argument: str) -> None:
        """`/btw [$MODEL[+EFFORT] | +EFFORT ...] QUESTION` asks beside the turn.

        Bare `/btw` reads the answers.
        """
        if self.controller.conductor_mode:
            raise ValueError("/btw is not supported in Conductor.")
        models, question = parse_models(argument)
        if not question:
            if not self.asides.items:
                raise ValueError(
                    "No side threads yet. Start one with /side or /btw QUESTION; "
                    "it runs beside the conversation without interrupting it."
                )
            await self._apply_request(await self.view.read_asides())
            return
        if not self.controller.model:
            raise ValueError("/btw needs a model; this is a local UI preview.")
        if self.controller.startup_pending or self.controller.startup_error is not None:
            raise ValueError("/btw is unavailable until the agent has started.")
        for target in models:
            self.controller.effort.check(target)
        started = await self.start(question, models)
        if isinstance(started, list) and started:
            await self._apply_request(await self.view.read_asides(thread=started[-1].thread))

    async def start_thread(self, argument: str) -> str:
        """Start a side thread from `argument` without opening a terminal's viewer.

        Returns the new thread ID (the last one started if several models were named).
        """
        if self.controller.conductor_mode:
            raise ValueError("/btw is not supported in Conductor.")
        models, question = parse_models(argument)
        if not question:
            raise ValueError("Ask a side question first.")
        if not self.controller.model:
            raise ValueError("/btw needs a model; this is a local UI preview.")
        if self.controller.startup_pending or self.controller.startup_error is not None:
            raise ValueError("/btw is unavailable until the agent has started.")
        for target in models:
            self.controller.effort.check(target)
        started = await self.start(question, models)
        return started[-1].thread if started else ""

    async def start(self, question: str, models: list[SideTarget] | None = None) -> list[Aside]:
        """Run a side question in the background, on the context available now.

        With `models`, one side question starts per target. The conversation's
        own model takes the default path, which shares its prompt cache; every
        other one is resolved first, so a bad name fails the command before
        anything starts. An effort on the conversation's own model stays on
        that path, with the effort applied to its settings for that question.
        """
        models = models or [SideTarget()]
        options = [await self.session_model.target_options(target) for target in models]
        labels = model_labels(models)
        tree = getattr(self.runtime, "tree", None)
        fanout = uuid4().hex if len(models) > 1 else ""
        started: list[Aside] = []
        for target, chosen in zip(models, options):
            started.append(
                self.asides.start(
                    question,
                    self._work(question, chosen),
                    model=target.model,
                    label=labels[target],
                    effort=target.effort,
                    conversation=getattr(self.runtime, "conversation_id", ""),
                    base=tree.active if tree is not None else None,
                    fanout=fanout,
                )
            )
        return started

    def _work(
        self,
        question: str,
        options: dict,
        target: SideTarget | None = None,
        follows: Aside | None = None,
    ):
        """The background run for one side question, streaming into its record.

        `target` is resolved in the run, so a follow-up naming a model it
        cannot use fails in its thread, where it was asked. So is what a
        follow-up to `follows` continues from, read back from its node when
        the thread came from the journal.
        """

        async def work(aside):
            from pcode.aside import retire_reply

            def report(answer: str, activity: str) -> None:
                self.asides.update(aside, answer=answer, activity=activity)

            await self.controller.workspace_keeper.start_side_question()
            chosen = options
            temporary_after = None
            try:
                if follows is not None:
                    after_reply = await self.side_reply(follows, resolve_model=target is None)
                    if after_reply is not follows.reply:
                        temporary_after = after_reply
                    chosen = {**chosen, "after": after_reply}
                if target is not None:
                    chosen = {
                        **chosen,
                        **await self.session_model.target_options(target),
                    }
                result = await self.runtime.aside(
                    question, report=report, steers=aside.steers, thread=aside.thread, **chosen
                )
            except BaseException:
                retire_reply(temporary_after)
                if follows is not None and follows.reply is not None:
                    # Read back for this run; journaled, so let it go again.
                    follows.reply = follows.reply.released()
                raise
            retire_reply(temporary_after, keep=result)
            return result

        return work

    async def side_reply(self, follows: Aside, *, resolve_model: bool = True) -> SideReply:
        """What a follow-up to `follows` continues from: its reply, else its saved node."""
        if (held := follows.reply) is not None:
            # A journaled reply released its messages; it is the same reply
            # (model and all) with them read back, so it replaces the held one.
            reply = await held.restored()
            if follows.reply is held:
                follows.reply = reply
            if (
                resolve_model
                and self.session_model.adopting
                and follows.model == ""
                and reply.model is None
            ):
                chosen = await self.session_model.target_options(SideTarget(effort=follows.effort))
                model = chosen.get("model")
                conv_fn = getattr(self.runtime, "_model_conversation", None)
                conversation_id = (
                    conv_fn(model, "btw")
                    if callable(conv_fn)
                    else getattr(self.runtime, "conversation_id", "")
                )
                return SideReply(
                    answer=reply.answer,
                    messages=reply.messages,
                    conversation_id=conversation_id,
                    model=model,
                    settings=chosen.get("settings"),
                )
            return reply
        messages = await self.runtime.side_history(follows.id)
        chosen = (
            await self.session_model.target_options(SideTarget(follows.model, follows.effort))
            if resolve_model
            else {}
        )
        return SideReply(
            answer=follows.answer,
            messages=messages,
            conversation_id=follows.session_id or getattr(self.runtime, "conversation_id", ""),
            model=chosen.get("model"),
            settings=chosen.get("settings"),
        )

    def follow_up(self, thread: str, question: str, mode: str = "steering") -> None:
        """Ask `question` as a follow-up in a side question's thread.

        While the thread's newest answer runs, `question` steers it: the model
        gets it with its next request. `mode="queue"` asks it once that answer
        ends instead, as does naming a `$MODEL` or `+EFFORT`, which a running
        answer can't switch to.

        It continues from the thread's newest answer, on the model and effort
        that answered it unless the question holds a `$MODEL[+EFFORT]`
        or `+EFFORT` of its own, as `/btw` does; see `AgentRuntime.aside`.
        Raises `ValueError` when there is nothing to continue yet, or the
        target is unusable, which the viewer shows as is.
        """
        asked = question
        models, question = parse_models(question)
        if len(models) > 1:
            raise ValueError("A follow-up asks one model; start a new /btw to ask several.")
        if (running := self.asides.running_in(thread)) is not None:
            if models:
                self.controller.effort.check(models[0])
                question = asked
            self.asides.steer(running, question, queue=mode == "queue" or bool(models))
            return
        follows = self.asides.follows(thread)
        target = self.follow_up_target(follows, models[0]) if models else None
        options = {}
        if target is not None:
            options["fresh"] = True
        self.asides.start(
            question,
            self._work(question, options, target, follows),
            model=target.model if target else follows.model,
            label=model_labels([target])[target] if target else follows.label,
            effort=target.effort if target else follows.effort,
            thread=thread,
            parent=follows.id,
        )

    def follow_up_target(self, follows: Aside, target: SideTarget) -> SideTarget | None:
        """Where a follow-up naming `target` runs, read against its thread; `None` stays put.

        A bare `+EFFORT` keeps the thread's model, and naming the
        conversation's model means it, not whatever the thread is on. Naming
        exactly where the thread already runs changes nothing, so the follow-up
        keeps the thread's cache rather than starting a new session.
        """
        model = target.model or follows.model
        target = SideTarget("" if model == self.controller.model else model, target.effort)
        stale_home = (
            follows.model == ""
            and follows.reply is not None
            and follows.reply.model is None
            and (
                self.session_model.adopting
                or (
                    follows.reply.agent is not None
                    and follows.reply.agent is not getattr(self.runtime, "agent", None)
                )
            )
        )
        if not stale_home and (target.model, target.effort) == (follows.model, follows.effort):
            return None
        self.controller.effort.check(target)
        return target

    def cancel(self) -> int:
        """Stop the running side questions and summaries alone; a running turn carries on."""
        if stopped := self.asides.cancel():
            self.view.flash(f"Stopped {stopped} side question(s).")
        return stopped + self.cancel_summaries()

    def cancel_thread(self, thread: str = "") -> int:
        """Stop running side question(s) in `thread`, or all side questions if empty."""
        if not thread:
            return self.cancel()
        if stopped := self.asides.cancel(thread):
            self.view.flash("Stopped side question.")
        return stopped

    def _send_waiting(self, thread: str, waiting: list[tuple[str, str]]) -> None:
        """Ask what was sent too late to join an answer, or was queued behind it.

        The first is a follow-up of its own; the rest go to its answer the way
        they were sent.
        """
        for mode, text in waiting:
            try:
                self.follow_up(thread, text, mode)
            except ValueError as error:
                self.view.warning(f"Side follow-up not sent: {error}. It was: {text}")

    def _settled(self, aside) -> None:
        waiting = [("steering", text) for text in aside.steers]
        waiting += [("queue", text) for text in aside.queued]
        aside.steers.clear()
        aside.queued.clear()
        self.record(aside)
        if aside.status == "answered":
            self.view.aside_answered(aside)
            self._send_waiting(aside.thread, waiting)
            # The user asked the thread to send itself (`send_to_host` to self).
            if summary := getattr(aside.reply, "summary", ""):
                if aside.fanout and aside.fanout in self._fanouts_summarized:
                    self.view.note(
                        f"Another model already sent this side question's summary; "
                        f"{aside.label or 'this one'}'s was not sent."
                    )
                else:
                    if aside.fanout:
                        self._fanouts_summarized.add(aside.fanout)
                    self._track_summary(self.send_summary(aside, summary))
            return
        unsent = "".join(f" Not sent: {text}" for _, text in waiting)
        if aside.status == "cancelled":
            self.view.note(f"Side question stopped.{unsent}")
        else:
            on = f" on {aside.label}" if aside.label else ""
            self.view.warning(f"Side question{on} {aside.status}. {aside.error}{unsent}".strip())
            saved = getattr(self.runtime, "session", None)
            if saved is not None and (saved.directory / "errors.log").exists():
                self.view.note(f"Diagnostics: {saved.directory / 'errors.log'}")
        # Not just a redraw: an attached terminal mirrors the status, and would
        # otherwise count a stopped or failed question as running forever.
        self.view.aside_changed(aside)

    def record(self, aside) -> None:
        """Journal a settled side question as a branch of the conversation tree.

        In the background, since a question settles from a callback; see
        `AgentRuntime.record_aside`. A thread whose questions were not
        recorded still works here, but is gone once the session closes.
        """
        record = getattr(self.runtime, "record_aside", None)
        if record is None:
            return
        root = (self.asides.thread(aside.thread) or [aside])[0]

        async def run():
            async with self._lock:
                try:
                    aside.recorded = await record(aside, root.conversation)
                except Exception as error:
                    # The answer is still on screen; only its journal entry is lost.
                    with suppress(Exception):
                        self._record_failure(aside, error)
                    return
            if aside.recorded:
                # A terminal attached to a host learns it can be followed up.
                self.view.aside_changed(aside)

        task = asyncio.create_task(run())
        self._records.add(task)
        task.add_done_callback(self._records.discard)

    def _record_failure(self, aside, error: BaseException) -> None:
        """Keep a failed side question's frames beside the session's turn failures.

        The viewer shows only the error summary, and nothing about a side
        question is journaled, so without this its traceback is simply lost.
        """
        from pcode.diagnostics import provider_context

        saved = getattr(self.runtime, "session", None)
        if saved is None:
            return
        ctx_model = aside.model or self.session_model.requested
        saved.record_error(
            error,
            run_id=f"aside {aside.id}",
            provider_context=provider_context(ctx_model) if ctx_model is not None else None,
            detail=f"Side question ({aside.status}"
            + (f" on {aside.model}" if aside.model else "")
            + (f" at {aside.effort} effort" if aside.effort else "")
            + f"): {aside.question}",
        )

    async def records_settled(self) -> None:
        """Wait until every settled side question is in the journal."""
        if self._records:
            await asyncio.gather(*self._records, return_exceptions=True)

    def restore(self) -> None:
        """Read the conversation's side threads back from its tree into `/btw`.

        After a resume: each recorded question returns as it settled, read,
        and a follow-up continues from its saved history (`side_reply`).
        """
        from time import monotonic

        if self.controller.conductor_mode:
            return
        tree = getattr(self.runtime, "tree", None)
        if tree is None:
            return
        conversation = getattr(self.runtime, "conversation_id", "")
        restored = []
        for node in tree.nodes.values():
            side = node.side
            if not side:
                continue
            status = side.get("status") or {"completed": "answered"}.get(node.status, node.status)
            aside = Aside(
                question=node.prompt,
                id=node.id,
                model=side.get("model", ""),
                label=side.get("label", ""),
                effort=side.get("effort", ""),
                status=status,
                answer=node.response,
                activity="",
                error=side.get("error", ""),
                read=True,
                thread=side.get("thread") or node.id,
                conversation=conversation,
                parent=node.parent,
                bridged=side.get("kept", ""),
                recorded=True,
                session_id=side.get("session_id", ""),
            )
            if aside.thread == aside.id:
                aside.base = node.parent
            aside.finished = monotonic()
            aside.started = aside.finished - float(side.get("elapsed") or 0)
            restored.append(aside)
        for aside in self.asides.restore(restored):
            self.view.aside_changed(aside)

    async def _apply_request(self, request) -> None:
        if request is None:
            return
        if request.action == "merge":
            await self.merge_thread(request.thread)
        else:
            self.start_summary(request)

    def check_bridge(self, thread: str, action: str = "merge") -> Aside:
        """The answer a thread would be brought into the conversation from.

        Raises `ValueError` saying why it cannot be yet: like forking in
        /tree, a merge moves the conversation and so waits for the running
        turn, and a thread from another conversation has nowhere here to go.
        A summary goes as a message, so it never waits.
        """
        if action == "merge" and (self.activity.busy or self.activity.queued):
            raise ValueError("Merging into the conversation waits for the running turn")
        if action == "merge" and self.controller.holds.held(HoldKind.BRANCH):
            raise ValueError("The conversation is already changing branch; try again in a moment")
        if action == "merge" and self.controller.holds.held(HoldKind.MOVE):
            raise ValueError("The session is moving to another process; try again once it has")
        follows = self.asides.follows(thread)
        root = self.asides.thread(thread)[0]
        tree = getattr(self.runtime, "tree", None)
        if (
            tree is None
            or root.conversation != getattr(self.runtime, "conversation_id", None)
            or (root.base is not None and root.base not in tree.nodes)
        ):
            raise ValueError("This thread was asked in another conversation")
        return follows

    async def keep_thread(self, thread: str, action: str, instructions: str = "") -> None:
        """Bring a side thread into the conversation from the /btw thread view.

        `action` is "merge" or "summary", as the viewer's `Bridge` says; a
        `ValueError` says why it cannot be yet.
        """
        if action == "merge":
            self.check_bridge(thread)
            # Not beside a slash command, which may be swapping the conversation.
            await self.controller.holds.until_free(HoldKind.COMMAND)
            await self.merge_thread(thread)
        elif action == "summary":
            self.start_summary(Bridge(thread, "summary", instructions))
        else:
            raise ValueError(f"Unknown way to keep a side thread: {action}")

    async def merge_thread(self, thread: str) -> None:
        """Continue the conversation from a side thread, which is already a branch of it.

        Asked for in the drawer it runs outside the command queue, so it holds back
        messages and commands: none may read or rewrite the history while it moves.
        """
        follows = self.check_bridge(thread)
        with self.controller.holds.take(HoldKind.BRANCH):
            await self._merge(follows)

    async def _merge(self, follows: Aside) -> None:
        from pcode.diagnostics import strip_controls

        thread = follows.thread
        await self.records_settled()
        if not follows.recorded:
            raise ValueError("This thread is not in the conversation tree, so it cannot be merged")
        root = self.asides.thread(thread)[0]
        moved = await self.runtime.merge_aside(follows.id, root.base)
        if not moved:
            self.view.note(
                "This side thread is a branch in /tree where it was asked, and the "
                "conversation has moved on since, so it stays where it is. /tree switches to it."
            )
            return
        follows.bridged = "merged"
        self.view.aside_changed(follows)
        tree = self.runtime.tree
        steps = [
            tree.nodes[identity]
            for identity in tree.path(follows.id)
            if tree.nodes[identity].side.get("thread") == thread
        ]
        for node in steps:
            self.view.user(strip_controls(node.prompt))
            self.view.show_events((Message(strip_controls(node.response)),))
        count = f"{len(steps)} side question{'s' if len(steps) > 1 else ''}"
        self.view.flash(f"Merged {count} into the conversation.")
        self.view.session_changed()

    def start_summary(self, request) -> None:
        """Summarize a side thread beside whatever runs, then send it to the model.

        Like a side question it only reads the conversation, so it neither
        waits for a running turn nor holds prompts back; the summary is sent
        as steering once it is ready (see `summarize_thread`).
        """
        follows = self.check_bridge(request.thread, "summary")
        self.view.flash("Summarizing the side thread for the model.")
        self._track_summary(self.summarize_thread(follows, request.instructions))

    def _track_summary(self, work) -> None:
        """Run `work`, which sends a side thread's summary, reporting how it ended."""

        def finished(task):
            self._summaries.discard(task)
            if task.cancelled():
                self.view.flash("Side thread summary stopped; nothing was sent.")
            elif (error := task.exception()) is not None:
                self.view.error(error_message(error), title="Side thread summary failed")

        task = asyncio.create_task(work)
        self._summaries.add(task)
        task.add_done_callback(finished)

    async def summarize_thread(self, follows: Aside, instructions: str) -> None:
        """Summarize `follows`'s thread and send the summary to the model.

        Sent as steering: it joins a running turn at its next request, or
        starts one when the session is idle, so the model acts on it without
        the user having to say so.
        """
        from pcode.aside import retire_reply

        with self.activity.waiting("Summarizing side thread"):
            reply = None
            try:
                reply = await self.side_reply(follows)
                summary = await self.runtime.summarize_aside(reply, instructions)
            finally:
                if reply is not None and reply is not follows.reply:
                    retire_reply(reply)
                if follows.reply is not None:
                    # Read back for the summary; journaled, so let it go again.
                    follows.reply = follows.reply.released()
        await self.send_summary(follows, summary)

    async def send_summary(self, follows: Aside, summary: str) -> None:
        """Send `summary` of `follows`'s thread to the model and mark the thread summarized."""
        # Its node may still be on its way to the journal, where the mark goes.
        await self.records_settled()
        try:
            # /new or /resume while it was written leaves it nowhere to go.
            self.check_bridge(follows.thread, "summary")
        except ValueError as error:
            self.view.warning(f"Side thread summary not sent: {error}.")
            return
        self.controller.submit(
            summary_message(summary), "steering", source=linked_source("side", follows.thread)
        )
        follows.bridged = "summarized"
        if follows.recorded:
            self.runtime.mark_side(follows.id, "summarized")
        self.view.aside_changed(follows)

    def cancel_summaries(self) -> int:
        """Stop the side-thread summaries still being written; returns how many."""
        return sum(task.cancel() for task in list(self._summaries) if not task.cancelling())

    @property
    def summarizing(self) -> bool:
        return bool(self._summaries)
