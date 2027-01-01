"""Retrying a turn that failed for want of a sign-in, once there is one.

`AuthRetry` is a collaborator of `SessionController`, which has one as
`controller.auth_retry`. The sign-in may be a `/login` here (`pcode.logins`) or,
for Google Cloud, one made in another terminal, which it watches the disk for.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING

from pcode.queue_holds import HoldKind

if TYPE_CHECKING:
    from pcode.controller import SessionController

# How often, and for how long, a session parked on expired Google Cloud
# credentials looks for fresh ones, and how long it lets the file settle.
WATCH_POLL_SECONDS = 2.0
WATCH_SETTLE_SECONDS = 0.5
WATCH_MAX_SECONDS = 1800.0


def reauth_provider_for_error(error: BaseException, model_spec: str | None) -> str | None:
    """Return the `/login` target that can resolve `error`, or `None`."""
    from pcode.accounts import _is_mcp_error, parse_model_spec
    from pcode.auth import LoginError
    from pcode.claude_sdk import failure_hint
    from pcode.diagnostics import PLAN_INVALID_USER_CODE, error_details, plan_error_code, refused
    from pcode.google_cloud_login import is_google_refresh_error
    from pcode.models import login_sources

    if _is_mcp_error(error):
        return None
    if plan_error_code(error) not in (None, PLAN_INVALID_USER_CODE) or refused(error):
        return None  # The sign-in is good; asking for another one would only loop.
    if is_google_refresh_error(error):
        return "google-cloud"
    hint = failure_hint(error)
    if hint and "/login claude" in hint:
        return "claude"
    sources = set(login_sources())
    parsed = parse_model_spec(model_spec) if model_spec else None

    def _spec_target() -> str | None:
        if parsed is None:
            return None
        if parsed.provider == "openai-codex" and parsed.profile and not parsed.is_wildcard:
            return f"openai-codex@{parsed.profile}"
        if parsed.provider in sources:
            return parsed.provider
        return None

    name = type(error).__name__
    if name == "CredentialsRefreshError" or (
        name == "UserError" and "Codex CLI credentials" in str(error)
    ):
        if (
            parsed is not None
            and parsed.provider == "openai-codex"
            and parsed.profile
            and not parsed.is_wildcard
        ):
            return f"openai-codex@{parsed.profile}"
        return "openai-codex"
    target = _spec_target()
    if target is None:
        return None
    if isinstance(error, LoginError):
        return target
    detail = error_details(error)
    while detail:
        if detail.get("status") == 401:
            return target
        dtype = detail.get("type", "")
        if dtype in {"AuthenticationError", "LoginError"} or (
            "Credential" in dtype or "Authentication" in dtype
        ):
            return target
        detail = detail.get("cause", detail.get("context", {}))
    return None


def provider_matches(failed_provider: str, login_source: str | None) -> bool:
    """Whether signing in to `login_source` is what `failed_provider` was missing."""
    if not failed_provider or not login_source:
        return False
    if failed_provider == login_source:
        return True
    from pcode.accounts import account_provider

    failed_base, failed_sep, _ = failed_provider.partition("@")
    if failed_sep:
        return False
    login_base, _, _ = login_source.partition("@")
    norm_failed = account_provider(failed_base)
    norm_login = account_provider(login_base)
    return bool(norm_failed) and norm_failed == norm_login


class AuthRetry:
    """Which provider the last turn failed to sign in to, and its retry."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        self._watch_task: asyncio.Task | None = None

    @property
    def activity(self):
        return self.controller.activity

    def turn_failed(self, provider: str) -> None:
        """A turn failed; `provider` is the one to sign in to again, "" if that is not why."""
        self.activity.failed_auth_provider = provider
        self.watch(provider)

    def clear(self) -> None:
        """Forget that a turn failed for a sign-in: what is asked next is not that turn."""
        self.activity.failed_auth_provider = ""
        self.stop_watching()

    def awaits(self, login_source: str | None) -> bool:
        """Whether the last turn failed for want of a sign-in to `login_source`."""
        return self.activity.turn_outcome == "failed" and provider_matches(
            self.activity.failed_auth_provider, login_source
        )

    def possible(self, login_source: str | None) -> bool:
        """Whether the turn that waited for `login_source` can be retried now."""
        controller = self.controller
        return (
            not controller.closing()
            and controller.running
            and self.awaits(login_source)
            and not controller.working()
            and not controller.queue.busy
            and not controller.holds.held(HoldKind.BRANCH)
            and controller.logins.task is None
        )

    def retry(self, message: str = "") -> bool:
        """Retry the failed turn once its provider is signed in again.

        After `/login` the sign-in's own "Signed in" note already explains the
        retry, and the retried turn marks itself (a continuation divider in the
        app, the prompt echoed again in the terminal), so `message` is only for
        a sign-in that happened out of sight.
        """
        controller = self.controller
        if not controller.model or not hasattr(controller.runtime, "resend_prompt"):
            return False
        try:
            controller.continue_turn("", before_queue=True)
        except ValueError:
            return False
        self.activity.failed_auth_provider = ""
        if message:
            controller.view.note(message)
        return True

    # --- Watching for a sign-in made in another terminal ---

    @property
    def watching(self) -> bool:
        return self._watch_task is not None and not self._watch_task.done()

    def watch(self, provider: str) -> None:
        """Watch Google Cloud ADC on disk while parked on a RefreshError."""
        self.stop_watching()
        controller = self.controller
        if (
            provider != "google-cloud"
            or not controller.running
            or controller.closing()
            or not controller.model
            or not hasattr(controller.runtime, "resend_prompt")
        ):
            return
        from pcode.google_cloud_login import adc_file_stamp

        self._watch_task = asyncio.create_task(self._watch_google_cloud_adc(adc_file_stamp()))

    def stop_watching(self) -> None:
        task, self._watch_task = self._watch_task, None
        if task is not None and not task.done():
            try:
                current = asyncio.current_task()
            except RuntimeError:
                current = None
            if task is not current:
                task.cancel()

    async def _watch_google_cloud_adc(self, initial_stamp: tuple[int, int] | None) -> None:
        from pcode.google_cloud_login import adc_file_stamp, reset_google_cloud_credentials

        loop = asyncio.get_running_loop()
        deadline = loop.time() + WATCH_MAX_SECONDS
        try:
            while loop.time() < deadline:
                await asyncio.sleep(WATCH_POLL_SECONDS)
                if not self.possible("google-cloud"):
                    return
                current = adc_file_stamp()
                if current is None or current == initial_stamp:
                    continue
                if WATCH_SETTLE_SECONDS > 0:
                    await asyncio.sleep(WATCH_SETTLE_SECONDS)
                if not self.possible("google-cloud") or adc_file_stamp() is None:
                    return
                agent = getattr(self.controller.runtime, "agent", None)
                if agent is not None:
                    reset_google_cloud_credentials(agent.model)
                await self.controller.session_model.refresh_async(changed_provider="google-cloud")
                if not self.possible("google-cloud"):
                    return
                # Nothing in the transcript said a sign-in happened (it ran in
                # another terminal), so say why the turn is starting again.
                self.retry("Google Cloud credentials refreshed; retrying the last request.")
                return
        finally:
            if self._watch_task is asyncio.current_task():
                self._watch_task = None
