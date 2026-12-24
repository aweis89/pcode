"""Which model runs next, at which effort, and why: switches, failovers and sessions meeting.

Everything is driven the way a user or a turn drives it (slash commands, a
limit hit mid-turn) and read where a terminal reads it (`session_state`), the
session's manifest and the agent the next request goes to.
"""

from __future__ import annotations

import asyncio
import inspect
from io import StringIO
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.models.function import FunctionModel
from rich.console import Console

from pcode import profiles
from pcode.agent import build_failover_model
from pcode.app import PreviewApp
from pcode.aside import SideTarget
from pcode.fallback_chains import FailoverModel, save_chain
from pcode.live import AgentRuntime
from pcode.preferences import load_preferences, model_efforts, save_model_effort, save_preferences
from pcode.sessions import SavedSession, read_info
from pcode.ui import TerminalOutput

CLAUDE = "claude:claude-opus-4-6"
CODEX = "openai-codex:gpt-5.4"
GEMINI = "antigravity:gemini-4-neon"
ASTRA = "openai-codex:gpt-6.3-astra"


class Session:
    """A saved session on `CLAUDE`, whose backup models are `CODEX` then `GEMINI`."""

    def __init__(self, tmp_path, monkeypatch, *, model=CLAUDE, backups=(CODEX, GEMINI), effort=""):
        self.monkeypatch = monkeypatch
        self.workspace = tmp_path
        self.root = tmp_path / "sessions"
        profile = profiles.Profile(
            id=profiles.DEFAULT_PROFILE_ID, name="Default", fallback_models=list(backups)
        )
        profiles.save_profiles(profiles.ProfilesConfig(profiles=[profile]))
        save_preferences(model=model)
        # Models that refuse with a rate limit, and specs whose agent cannot be built.
        self.limited: set[str] = set()
        self.broken: set[str] = set()
        # Set to hold a turn open after its first words, or an agent's build.
        self.answering: asyncio.Event | None = None
        self.release = asyncio.Event()
        self.building: dict[str, tuple[asyncio.Event, asyncio.Event]] = {}
        self.retired: list[str] = []
        self.side_asked: list[tuple[str, str]] = []
        monkeypatch.setattr("pcode.agent.create_agent", self._create_agent)
        monkeypatch.setattr(
            "pcode.agent.resolve_candidate_model", lambda spec, *, side=False: self._model(spec)
        )
        monkeypatch.setattr("pcode.agent.side_model", self._side_model)
        self.saved = SavedSession.create(model, tmp_path, self.root)
        self.output = StringIO()
        self.app = PreviewApp(
            model=model,
            workspace=tmp_path,
            session_dir=self.root,
            runtime=AgentRuntime(Agent(self._model(model)), self.saved),
            session_effort=effort or None,
            console=Console(file=self.output, color_system=None, width=300),
        )
        self.app.output = TerminalOutput(
            self.app.transcript.console, SimpleNamespace(invalidate=lambda: None)
        )
        self.controller = self.app.controller
        self.controller.runtime.retry_attempts = 0
        # What a terminal would have shown each time the session changed.
        self.shown: list[tuple[str | None, str]] = []
        monkeypatch.setattr(self.controller.names, "start_naming", lambda *_args: None)
        session_changed = self.app.session_changed

        def record():
            state = self.state
            self.shown.append((state["model"], state["rate_limit_fallback_from"]))
            session_changed()

        monkeypatch.setattr(self.app, "session_changed", record)

    def _model(self, spec):
        async def answer(_messages, _info):
            if spec in self.limited:
                raise ModelHTTPError(status_code=429, model_name=spec)
            yield f"answered by {spec} "
            if self.answering is not None:
                self.answering.set()
                await self.release.wait()
                yield "done"

        model = FunctionModel(
            stream_function=answer,
            model_name=spec.partition(":")[2],
            # What /effort asks the resolved model before setting a level.
            profile={"anthropic_supports_effort": True},
        )
        model._pcode_model_spec = spec
        model.retire = lambda: self.retired.append(spec)
        return model

    def _create_agent(self, spec, *_args, **_kwargs):
        if spec in self.building:
            entered, release = self.building[spec]
            self.loop.call_soon_threadsafe(entered.set)
            asyncio.run_coroutine_threadsafe(release.wait(), self.loop).result(5)
        if spec in self.broken:
            raise ValueError(f"no agent for {spec}")
        return Agent(self._model(spec))

    def _side_model(self, name, effort="", session=None):
        from pcode.agent import SideModel

        self.side_asked.append((name, effort))
        return SideModel(name, self._model(name), None)

    def hold_build(self, spec) -> tuple[asyncio.Event, asyncio.Event]:
        """Hold the next agents for `spec`: (its build began, let it finish)."""
        self.building[spec] = (asyncio.Event(), asyncio.Event())
        return self.building[spec]

    def run(self, work):
        async def main():
            self.loop = asyncio.get_running_loop()
            try:
                await asyncio.wait_for(work(), 5)
            finally:
                await self.controller.side_questions.asides.close()

        try:
            asyncio.run(main())
        finally:
            self.controller.runtime.close()

    async def command(self, text):
        name, _, argument = text.partition(" ")
        result = self.controller.registry.find(name).handler(argument)
        if inspect.isawaitable(result):
            await result

    async def turn(self, text="hello"):
        return await self.controller.run_turn(text)

    async def start_failover(self) -> asyncio.Task:
        """A turn that has just moved to `CODEX` and is still answering there."""
        self.limited.add(CLAUDE)
        self.answering = asyncio.Event()
        turn = asyncio.create_task(self.turn())
        await self.answering.wait()
        assert self.now == (CODEX, CLAUDE)
        assert self.agent == CLAUDE
        return turn

    async def finish(self, turn):
        self.release.set()
        await turn

    @property
    def state(self) -> dict:
        return self.controller.session_state()

    @property
    def now(self) -> tuple[str | None, str]:
        """The model shown as in use, and the one a rate limit moved the session off."""
        return self.state["model"], self.state["rate_limit_fallback_from"]

    @property
    def agent(self) -> str:
        """The model the runtime's agent holds."""
        return self.controller.runtime.agent.model._pcode_model_spec

    @property
    def on_disk(self) -> tuple[str, str | None]:
        info = read_info(self.controller.runtime.session.directory)
        return info.model, info.rate_limit_fallback_from

    def settled_on(self, model, fallback_from=""):
        """Every record of the choice agrees."""
        assert self.now == (model, fallback_from)
        assert self.agent == model
        assert self.on_disk == (model, fallback_from or None)


@pytest.fixture
def session(tmp_path, monkeypatch):
    return Session(tmp_path, monkeypatch)


# --- A limit hit mid-turn ---


def test_a_limit_shows_the_backup_at_once_and_adopts_it_when_the_turn_ends(session):
    async def work():
        turn = await session.start_failover()
        assert session.shown[-1] == (CODEX, CLAUDE)
        # The manifest and the default wait for the adoption, or never move.
        assert session.on_disk == (CLAUDE, None)
        await session.finish(turn)
        session.settled_on(CODEX, CLAUDE)
        assert load_preferences()["model"] == CLAUDE

    session.run(work)


def test_a_backup_limited_too_moves_on_to_the_next(session):
    async def work():
        session.limited |= {CLAUDE, CODEX}
        await session.turn()
        session.settled_on(GEMINI, CLAUDE)

    session.run(work)


def test_a_second_limit_in_a_later_turn_names_the_model_it_left(session):
    async def work():
        session.limited.add(CLAUDE)
        await session.turn()
        session.settled_on(CODEX, CLAUDE)
        session.limited.add(CODEX)
        await session.turn()
        session.settled_on(GEMINI, CODEX)

    session.run(work)


def test_backups_that_run_out_leave_the_session_where_it_was(session):
    async def work():
        session.limited |= {CLAUDE, CODEX, GEMINI}
        assert not await session.turn()
        session.settled_on(CLAUDE)
        assert session.app.activity.turn_outcome == "failed"
        # Nothing is remembered of it: once the limit lifts, the model answers again.
        session.limited.clear()
        assert await session.turn()
        session.settled_on(CLAUDE)

    session.run(work)


def test_a_chain_that_runs_out_stays_the_choice(tmp_path, monkeypatch):
    from pcode.fallback_chains import FailoverModel, save_chain

    save_chain("work", [CLAUDE, CODEX])
    session = Session(tmp_path, monkeypatch, model="chain:work", backups=())
    chain = FailoverModel.from_models(
        "chain:work", [(CLAUDE, session._model(CLAUDE)), (CODEX, session._model(CODEX))]
    )
    session.controller.runtime.agent.model = chain

    async def work():
        session.limited |= {CLAUDE, CODEX}
        assert not await session.turn()
        assert session.now == ("chain:work", "")
        assert session.controller.runtime.agent.model is chain
        assert session.on_disk == ("chain:work", None)

    session.run(work)


def test_a_backup_that_cannot_be_adopted_gives_the_model_back(session):
    async def work():
        session.broken.add(CODEX)
        session.limited.add(CLAUDE)
        await session.turn()
        session.settled_on(CLAUDE)
        assert f"Could not switch session to fallback model {CODEX}" in session.output.getvalue()
        # The turn's answer stands, and the next limit fails over again.
        assert session.app.activity.turn_outcome == "done"
        session.broken.clear()
        await session.turn()
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


def test_a_failed_adoption_on_a_backup_gives_back_what_it_fell_back_from(session):
    async def work():
        session.limited.add(CLAUDE)
        await session.turn()
        session.broken.add(GEMINI)
        session.limited.add(CODEX)
        await session.turn()
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


@pytest.mark.parametrize("signed_in_to", ["openai-codex", "claude"])
def test_a_login_during_a_failover_leaves_the_agent_on_the_model_it_may_give_back(
    session, monkeypatch, signed_in_to
):
    """What the login rebuilds is the agent's own model, not the backup the session shows."""
    monkeypatch.setattr("pcode.agent.resolve_model", session._model)

    async def work():
        turn = await session.start_failover()
        before = session.controller.runtime.agent.model
        await session.controller.session_model.refresh_async(changed_provider=signed_in_to)
        rebuilt = session.controller.runtime.agent.model is not before
        assert rebuilt == (signed_in_to == "claude")
        session.broken.add(CODEX)
        await session.finish(turn)
        session.settled_on(CLAUDE)

    session.run(work)


@pytest.mark.parametrize("adopted", [True, False])
def test_a_chain_edited_during_a_failover_stays_the_agents_model(tmp_path, monkeypatch, adopted):
    save_chain("work", [CLAUDE, CODEX])
    session = Session(tmp_path, monkeypatch, model="chain:work")
    session.controller.runtime.agent.model = build_failover_model("chain:work")

    async def work():
        session.limited.add(CLAUDE)
        session.answering = asyncio.Event()
        turn = asyncio.create_task(session.turn())
        await session.answering.wait()
        assert session.now[0] == CODEX
        await session.command(f"/chain add work {CLAUDE} {CODEX} {GEMINI}")
        chain = session.controller.runtime.agent.model
        assert isinstance(chain, FailoverModel)
        assert [candidate.spec for candidate in chain.candidates] == [CLAUDE, CODEX, GEMINI]
        if not adopted:
            session.broken.add(CODEX)
        await session.finish(turn)
        if adopted:
            session.settled_on(CODEX, CLAUDE)
        else:
            assert session.now == ("chain:work", "")
            assert session.controller.runtime.agent.model is chain

    session.run(work)


def test_a_borrowed_turn_that_hits_a_limit_moves_nothing(session):
    async def work():
        session.limited.add(GEMINI)
        await session.turn(f"${GEMINI} hello")
        session.settled_on(CLAUDE)

    session.run(work)


def test_a_cancelled_turn_still_adopts_the_backup_it_reached(session):
    async def work():
        turn = await session.start_failover()
        turn.cancel()
        await asyncio.gather(turn, return_exceptions=True)
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


# --- Picking a model while a failover is pending ---


@pytest.mark.parametrize("picked", [CLAUDE, CODEX, GEMINI])
def test_a_model_picked_during_a_failover_wins(session, picked):
    """The first model, the backup itself, or another: the turn's end changes nothing."""

    async def work():
        turn = await session.start_failover()
        await session.command(f"/model {picked}")
        session.settled_on(picked)
        assert load_preferences()["model"] == CLAUDE
        await session.finish(turn)
        session.settled_on(picked)

    session.run(work)


def test_a_pick_that_fails_during_a_failover_leaves_it_to_finish(session):
    async def work():
        turn = await session.start_failover()
        session.broken.add(GEMINI)
        with pytest.raises(ValueError, match="no agent"):
            await session.command(f"/model {GEMINI}")
        assert session.now == (CODEX, CLAUDE)
        await session.finish(turn)
        session.settled_on(CODEX, CLAUDE)
        assert load_preferences()["model"] == CLAUDE

    session.run(work)


def test_a_pick_during_the_adoption_discards_it(session):
    async def work():
        entered, release = session.hold_build(CODEX)
        session.limited.add(CLAUDE)
        turn = asyncio.create_task(session.turn())
        await entered.wait()
        await session.command(f"/model {GEMINI}")
        release.set()
        await turn
        session.settled_on(GEMINI)
        # The agent built for nothing lets go of its model.
        assert session.retired.count(CODEX) >= 1

    session.run(work)


def test_an_adoption_during_a_switch_loses_to_it(session):
    """The turn ends, and its backup is adopted, while the picked model's agent builds."""

    async def work():
        entered, release = session.hold_build(GEMINI)
        turn = await session.start_failover()
        pick = asyncio.create_task(session.command(f"/model {GEMINI}"))
        await entered.wait()
        await session.finish(turn)
        session.settled_on(CODEX, CLAUDE)
        release.set()
        await pick
        session.settled_on(GEMINI)

    session.run(work)


def test_confirming_an_adopted_backup_makes_it_the_choice(session):
    async def work():
        session.limited.add(CLAUDE)
        await session.turn()
        agent = session.controller.runtime.agent
        await session.command(f"/model {CODEX}")
        session.settled_on(CODEX)
        assert session.controller.runtime.agent is agent
        assert load_preferences()["model"] == CLAUDE
        # Saving the model in use needs no other name for it.
        await session.command("/model --save")
        assert load_preferences()["model"] == CODEX

    session.run(work)


# --- Runs beside a pending failover ---


def test_side_runs_follow_a_pending_failover_and_the_agent_after_it(session):
    async def work():
        save_model_effort(CODEX, "high")
        assert await session.controller.session_model.target_options(SideTarget()) == {}
        turn = await session.start_failover()
        await session.controller.session_model.target_options(SideTarget())
        await session.controller.session_model.target_options(SideTarget("", "low"))
        await session.controller.session_model.target_options(SideTarget(GEMINI))
        assert session.side_asked == [(CODEX, "high"), (CODEX, "low"), (GEMINI, "")]
        await session.finish(turn)
        assert await session.controller.session_model.target_options(SideTarget()) == {}

    session.run(work)


def test_workers_keep_the_team_through_a_failover(session):
    from pcode.teams import save_team

    async def work():
        save_team("duo", CLAUDE, GEMINI)
        await session.command("/model team:duo")
        team = session.state["team"]
        assert team == {"name": "duo", "lead": CLAUDE, "worker": GEMINI}
        turn = await session.start_failover()
        assert session.state["team"] == team
        assert session.controller.runtime.team.as_dict() == team
        await session.finish(turn)
        assert session.state["team"] == team
        assert session.controller.runtime.team.as_dict() == team
        assert read_info(session.saved.directory).team == team
        # Leaving it on a backup does not make the backup the default.
        await session.command("/team off")
        assert session.state["team"] is None
        assert load_preferences()["model"] == CLAUDE
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


# --- Another conversation ---


def test_new_after_a_failover_stays_on_the_backup_and_records_why(session):
    async def work():
        session.limited.add(CLAUDE)
        await session.turn()
        await session.command("/new")
        assert session.now == (CODEX, CLAUDE)
        assert session.agent == CODEX
        await session.turn()
        assert session.controller.runtime.session.info.id != session.saved.info.id
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


def test_resume_after_a_failover_restores_each_sessions_own_choice(session):
    async def work():
        other = SavedSession.create(GEMINI, session.workspace, session.root)
        other.close()
        session.limited.add(CLAUDE)
        await session.turn()
        await session.controller.resume_session(other.info.id)
        session.settled_on(GEMINI)
        await session.controller.resume_session(session.saved.info.id)
        session.settled_on(CODEX, CLAUDE)

    session.run(work)


def test_resume_during_an_adoption_keeps_the_resumed_sessions_model(session):
    async def work():
        other = SavedSession.create(GEMINI, session.workspace, session.root)
        other.close()
        entered, release = session.hold_build(CODEX)
        session.limited.add(CLAUDE)
        turn = asyncio.create_task(session.turn())
        await entered.wait()
        await session.controller.resume_session(other.info.id)
        release.set()
        await turn
        session.settled_on(GEMINI)
        assert read_info(session.saved.directory).model == CLAUDE

    session.run(work)


# --- Effort ---


def test_effort_is_each_models_own_across_a_switch_and_back(session):
    async def work():
        await session.command("/effort high --save")
        await session.command(f"/model {CODEX}")
        assert session.state["effort"] == "default"
        await session.command("/effort low --save")
        await session.command(f"/model {CLAUDE}")
        assert session.state["effort"] == "high"
        assert model_efforts() == {CLAUDE: "high", CODEX: "low"}

    session.run(work)


def test_a_choice_stays_in_its_session_until_saved(session):
    async def work():
        await session.command(f"/model {CODEX}")
        await session.command("/effort low")
        assert load_preferences()["model"] == CLAUDE and model_efforts() == {}
        assert "This session only." in session.output.getvalue()
        # Saving the model saves the effort picked for it too.
        await session.command("/model --save")
        assert load_preferences()["model"] == CODEX and model_efforts() == {CODEX: "low"}
        # It was for the model left, which a resume must not give it to.
        await session.command(f"/model {CLAUDE}")
        assert session.state["effort"] == "default"

    session.run(work)


def test_defaults_saved_elsewhere_reach_no_open_or_resumed_session(session):
    async def work():
        from pcode import agent_policy

        def workers():
            return agent_policy.load_policy(session.controller.runtime.session.directory).model

        other = SavedSession.create(CLAUDE, session.workspace, session.root)
        other.close()
        await session.controller.resume_session(other.info.id)
        assert session.state["effort"] == "default"
        agent_policy.set_global("model", CODEX)
        save_model_effort(CLAUDE, "xhigh")
        assert workers() == "same"
        assert session.controller.effort.for_model(CLAUDE) != "xhigh"
        # A resumed session's /new starts on the defaults, or what was picked, as any does.
        await session.command("/new")
        await session.turn()
        assert session.controller.runtime.session.info.id != other.info.id
        agent_policy.set_global("model", GEMINI)
        assert workers() == "same"
        assert session.controller.runtime.session.info.effort == "default"

    session.run(work)


def test_saving_the_model_saves_the_effort_in_use(tmp_path, monkeypatch):
    session = Session(tmp_path, monkeypatch, effort="low")
    save_model_effort(CLAUDE, "high")

    async def work():
        await session.command("/model --save")
        assert model_efforts() == {CLAUDE: "low"}

    session.run(work)


def test_a_tasks_effort_ends_with_a_switch_but_not_with_a_failed_one(tmp_path, monkeypatch):
    session = Session(tmp_path, monkeypatch, effort="xhigh")

    async def work():
        assert session.state["effort"] == "xhigh"
        await session.command(f"/model {CLAUDE}")
        session.broken.add(CODEX)
        with pytest.raises(ValueError, match="no agent"):
            await session.command(f"/model {CODEX}")
        assert session.state["effort"] == "xhigh"
        assert session.controller.effort.restart_level == "xhigh"
        session.broken.clear()
        await session.command(f"/model {CODEX}")
        assert session.state["effort"] == "default"
        await session.command(f"/model {CLAUDE}")
        assert session.state["effort"] == "default"
        assert session.controller.effort.restart_level is None

    session.run(work)


def test_effort_set_during_a_failover_is_the_backups(session):
    async def work():
        await session.command("/effort high --save")
        before = session.controller.runtime.agent.model_settings
        turn = await session.start_failover()
        assert session.state["effort"] == "default"
        await session.command("/effort low --save")
        assert session.state["effort"] == "low"
        # The agent is still the first model's, so it is left alone.
        assert session.controller.runtime.agent.model_settings is before
        await session.finish(turn)
        assert session.state["effort"] == "low"
        assert model_efforts() == {CLAUDE: "high", CODEX: "low"}
        # Tuning a backup does not make it the default model.
        assert load_preferences()["model"] == CLAUDE

    session.run(work)


def test_persistent_mode_waits_for_a_pending_failover(tmp_path, monkeypatch):
    session = Session(tmp_path, monkeypatch, backups=(ASTRA,))

    async def work():
        session.limited.add(CLAUDE)
        session.answering = asyncio.Event()
        turn = asyncio.create_task(session.turn())
        await session.answering.wait()
        await session.command("/persistent on")
        assert session.state["effort"] == "default"
        await session.finish(turn)
        await session.command("/persistent on")
        assert session.state["effort"] == "persistent"
        assert session.controller.effort.restart_level == "default"
        await session.command("/new")
        assert session.state["effort"] == "default"
        assert session.controller.effort.restart_level is None

    session.run(work)


# --- Switches that fail half way, or race ---


def test_a_switch_that_cannot_be_saved_changes_nothing(session):
    async def work():
        session.limited.add(CLAUDE)
        await session.turn()

        def full(**_kwargs):
            raise OSError("disk full")

        await session.command("/effort low")
        effort = session.saved.info.effort
        assert effort == "low"
        with session.monkeypatch.context() as patch:
            patch.setattr(session.saved, "save_info", full)
            with pytest.raises(OSError, match="disk full"):
                await session.command(f"/model {GEMINI}")
        session.settled_on(CODEX, CLAUDE)
        assert session.saved.info.model == CODEX
        assert session.saved.info.rate_limit_fallback_from == CLAUDE
        assert session.saved.info.effort == effort

    session.run(work)


def test_an_unknown_team_changes_nothing(session):
    async def work():
        with pytest.raises(ValueError):
            await session.command("/model team:nobody")
        session.settled_on(CLAUDE)
        assert session.state["team"] is None

    session.run(work)


@pytest.mark.parametrize("last", [CODEX, GEMINI])
def test_of_two_racing_switches_the_last_built_wins_everywhere(session, last):
    async def work():
        builds = {spec: session.hold_build(spec) for spec in (CODEX, GEMINI)}
        picks = {
            spec: asyncio.create_task(session.controller.session_model.switch(spec))
            for spec in builds
        }
        for entered, _release in builds.values():
            await entered.wait()
        first = CODEX if last == GEMINI else GEMINI
        for spec in (first, last):
            builds[spec][1].set()
            await picks[spec]
            session.settled_on(spec)

    session.run(work)


def test_a_failed_adoption_gives_the_sessions_own_effort_back(tmp_path, monkeypatch):
    session = Session(tmp_path, monkeypatch, effort="xhigh")

    async def work():
        session.broken.add(CODEX)
        session.limited.add(CLAUDE)
        await session.turn()
        session.settled_on(CLAUDE)
        assert session.state["effort"] == "xhigh"
        # What the next agent built for this model runs at, here or after a restart.
        assert session.controller.effort.restart_level == "xhigh"

    session.run(work)


def test_delete_ends_a_tasks_effort_as_new_does(tmp_path, monkeypatch):
    session = Session(tmp_path, monkeypatch, effort="xhigh")

    async def work():
        await session.command("/delete")
        assert session.state["effort"] == "default"
        assert session.controller.effort.restart_level is None

    session.run(work)


def test_a_failed_adoption_applies_the_thinking_mode_chosen_meanwhile(tmp_path, monkeypatch):
    # `claude:` returns readable thinking whatever the mode; `anthropic:` is asked for it.
    model = "anthropic:claude-opus-4-6"
    session = Session(tmp_path, monkeypatch, model=model, backups=(CODEX,))

    async def work():
        controller = session.controller
        controller.set_thinking("off")
        session.limited.add(model)
        session.broken.add(CODEX)
        session.answering = asyncio.Event()
        turn = asyncio.create_task(session.turn())
        await session.answering.wait()
        controller.set_thinking("scrollback")
        # The agent is still the first model's, so it is left alone until it is back.
        assert "anthropic_thinking" not in (controller.runtime.agent.model_settings or {})
        await session.finish(turn)
        session.settled_on(model)
        assert "anthropic_thinking" in (controller.runtime.agent.model_settings or {})

    session.run(work)
