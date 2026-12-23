"""Provider sign-in and sign-out for a session: `/login` and `/logout`.

`Logins` is a collaborator of `SessionController`, which holds one as
`controller.logins`. The commands only record what was asked for
(`controller.login_requested` / `logout_requested`); the controller's command
loop runs the browser or secret-entry flow once the handler returns.

Supports both default single-account logins (`/login openai-codex`, `/login claude`,
`/login antigravity`) and named multi-account profiles (`/login PROVIDER@PROFILE`,
`/logout PROVIDER@PROFILE`).
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.controller import SessionController


class Logins:
    """Signs a session in to, and out of, the providers pcode can store logins for."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller

    @property
    def view(self):
        return self.controller.view

    def resolve_target(self, argument: str) -> str | None:
        """Resolve a `/login` argument to its canonical target without side effects."""
        from pcode.accounts import (
            account_provider,
            base_provider,
            supports_named_profiles,
            validate_profile_name,
        )
        from pcode.models import login_sources

        raw = argument.strip()
        if "@" in raw:
            provider_raw, _, profile_raw = raw.partition("@")
            if not supports_named_profiles(provider_raw):
                return None
            try:
                profile = validate_profile_name(profile_raw)
            except ValueError:
                return None
            return f"{account_provider(provider_raw)}@{profile}"

        sources = login_sources()
        current = base_provider(self.controller.model or "")
        default = current if current in sources else sources[0]
        source = raw or default
        return source if source in sources else None

    def login(self, argument: str) -> None:
        # Signing in does not require the conversation to already be on that
        # provider; a session on another provider keeps its own model.
        from pcode.accounts import (
            account_provider,
            base_provider,
            supports_named_profiles,
            validate_profile_name,
        )
        from pcode.models import login_sources

        raw = argument.strip()
        if "@" in raw:
            provider_raw, _, profile_raw = raw.partition("@")
            if not supports_named_profiles(provider_raw):
                self.view.note(
                    "Named profiles are supported for openai-codex and API-key providers "
                    f"(e.g. openai@work, anthropic@personal), not '{provider_raw}'."
                )
                return
            try:
                profile = validate_profile_name(profile_raw)
            except ValueError as error:
                self.view.error(str(error))
                return
            self.controller.login_requested = f"{account_provider(provider_raw)}@{profile}"
            return

        sources = login_sources()
        current = base_provider(self.controller.model or "")
        default = current if current in sources else sources[0]
        source = raw or default
        if source not in sources:
            self.view.note(f"Usage: /login [{'|'.join(sources)}] (or PROVIDER@PROFILE)")
            return
        self.controller.login_requested = source

    def logout(self, argument: str) -> None:
        from pcode.accounts import (
            account_provider,
            supports_named_profiles,
            validate_profile_name,
        )
        from pcode.models import logout_sources

        raw = argument.strip()
        if "@" in raw:
            provider_raw, _, profile_raw = raw.partition("@")
            if not supports_named_profiles(provider_raw):
                self.view.note(
                    f"No stored profile support for '{provider_raw}'. "
                    "Usage: /logout [openai-codex | PROVIDER@PROFILE]"
                )
                return
            try:
                profile = validate_profile_name(profile_raw, allow_default=True)
            except ValueError as error:
                self.view.error(str(error))
                return
            self.controller.logout_requested = f"{account_provider(provider_raw)}@{profile}"
            return

        sources = logout_sources()
        source = raw or sources[0]
        if source not in sources:
            self.view.note(f"Usage: /logout [{'|'.join(sources)}] (or PROVIDER@PROFILE)")
            return
        self.controller.logout_requested = source

    async def perform_login(self, source: str | None, *, beside: bool = False) -> bool:
        """Sign in; `beside` says a turn or queued prompt carries on meanwhile.

        Either way the conversation's next model request uses the new login,
        mid-turn included: a `claude:` model's CLI rereads its keychain item
        at least every 30 seconds (checked against Claude Code 2.1.300), and
        the Codex and Google Cloud models are rebuilt here, which `FollowAgent`
        reads per request. Returns whether sign-in succeeded.
        """
        # Ctrl+C stops the work in front first; see `SessionController.cancel`.
        cancel = "Ctrl+C cancels once nothing else runs" if beside else "Ctrl+C cancels"
        if source and "@" in source:
            provider, _, profile = source.partition("@")
            if provider == "openai-codex":
                return await self.login_codex(cancel, profile=profile)
            if beside:
                self.view.warning(
                    "Wait for active work and queued messages to finish before running "
                    f"/login {source} (it opens a secret-entry prompt)."
                )
                return False
            return await self.login_api_key(provider, profile)
        if source == "openai-codex":
            return await self.login_codex(cancel)
        if source == "google-cloud":
            return await self.login_google_cloud(cancel)
        if source == "antigravity":
            if beside:
                self.view.warning(
                    "Wait for active work and queued messages to finish before running "
                    "/login antigravity (it opens a code-entry prompt)."
                )
                return False
            return await self.login_antigravity(cancel)
        if source == "grok":
            return await self.login_grok(cancel)
        return await self.login_claude(cancel)

    async def login_api_key(self, provider: str, profile: str) -> bool:
        """Prompt for an API key and store it as `provider@profile` (owner-only)."""
        from pcode.accounts import save_api_key_profile
        from pcode.models import PROVIDERS

        shown = PROVIDERS.get(provider, provider)
        detail = (
            f"Enter the API key for {provider}@{profile}.\n"
            "It will be saved owner-only (0600) in pcode's config directory."
        )
        try:
            key = await self.view.read_secret(f"{shown} ({profile}) API key", "API key: ", detail)
        except asyncio.CancelledError:
            self.view.note(f"{shown} ({profile}) sign-in cancelled.")
            raise
        if key is None:
            self.view.note(f"{shown} ({profile}) sign-in cancelled.")
            return False
        try:
            path = await asyncio.to_thread(save_api_key_profile, provider, profile, key)
        except ValueError as error:
            self.view.error(str(error))
            return False
        except OSError:
            self.view.error(f"Could not save credentials for {provider}@{profile}.")
            return False
        await self.controller.session_model.refresh_async(
            changed_provider=provider, changed_profile=profile
        )
        self.view.note(
            f"Saved API key for {provider}@{profile} in {path} (owner-only). "
            f"Use {provider}@{profile}:MODEL or {provider}@*:MODEL; "
            f"/logout {provider}@{profile} removes it."
        )
        return True

    async def login_claude(self, cancel: str = "Ctrl+C cancels") -> bool:
        """Run Claude Code's own sign-in for `claude:` models, with the CLI they run."""
        import os
        from pathlib import Path

        from pcode.auth import LoginError
        from pcode.claude_sdk import LOGIN_ENV, MISSING_SDK, cli_path
        from pcode.claude_sdk.login import claude_login
        from pcode.models import claude_sdk_installed
        from pcode.profiles import active_profile_name, ensure_private_dir

        if not claude_sdk_installed():
            self.view.error(MISSING_SDK)
            return False
        profile_name = active_profile_name()
        profile_tag = f" (profile: {profile_name})" if profile_name else ""
        cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
        if cfg_dir:
            ensure_private_dir(Path(cfg_dir))
        try:
            self.view.note(
                f"Signing in to Claude Code{profile_tag} with `claude auth login`. "
                f"Finish in the browser ({cancel})."
            )
            # Scrubbed as the requests are, so an API key cannot pass for the login.
            status = await claude_login(self.view.note, cli_path(), extra_env=LOGIN_ENV)
            plan = status.get("subscriptionType")
            self.view.note(
                f"Signed in to Claude Code{profile_tag}"
                + (f" ({plan} plan)" if plan else "")
                + ". claude: models switch to it within about 30 seconds, mid-turn included; "
                "pcode stores nothing."
            )
            return True
        except asyncio.CancelledError:
            self.view.note("Claude sign-in cancelled.")
            raise
        except LoginError as error:
            self.view.error(str(error))
            return False
        except Exception:
            self.view.error("Claude sign-in failed. No credential details were logged.")
            return False

    async def login_google_cloud(self, cancel: str = "Ctrl+C cancels") -> bool:
        """Run `gcloud auth application-default login` and reload live Google Cloud clients."""
        from pcode.auth import LoginError
        from pcode.google_cloud_login import (
            google_cloud_login,
            reset_google_cloud_credentials,
        )

        try:
            self.view.note(f"Signing in to Google Cloud in the browser ({cancel}).")
            await google_cloud_login(self.view.note)
            agent = getattr(self.controller.runtime, "agent", None)
            if agent is not None:
                reset_google_cloud_credentials(agent.model)
            await self.controller.session_model.refresh_async(changed_provider="google-cloud")
            self.view.note("Signed in to Google Cloud (credentials stay with gcloud).")
            return True
        except asyncio.CancelledError:
            self.view.note("Google Cloud sign-in cancelled.")
            raise
        except LoginError as error:
            self.view.error(str(error))
            return False
        except Exception:
            self.view.error("Google Cloud sign-in failed. No credential details were logged.")
            return False

    async def login_codex(
        self, cancel: str = "Ctrl+C cancels", *, profile: str | None = None
    ) -> bool:
        from pcode.accounts import profile_credentials_path, register_profile
        from pcode.auth import LoginError
        from pcode.codex_login import credentials_path, login
        from pcode.profiles import active_profile_name

        controller = self.controller
        if profile is not None:
            target_path = profile_credentials_path("openai-codex", profile)
            profile_tag = f" (profile: {profile})"
        else:
            target_path = credentials_path()
            profile_name = active_profile_name()
            profile_tag = f" (profile: {profile_name})" if profile_name else ""
        self.view.note(
            f"Sign in with your ChatGPT account{profile_tag} in the browser. "
            f"If no browser opens, visit this URL ({cancel}):"
        )
        try:
            if profile is not None:
                await login(path=target_path, notify=self.view.note)
                await asyncio.to_thread(register_profile, "openai-codex", profile)
            else:
                await login(notify=self.view.note)
            # Codex credentials are read when the model is built, so a Codex
            # conversation (including wildcard/chain models) must rebuild its
            # model to adopt the new sign-in. A running turn's next request goes
            # to it (`FollowAgent`), unless the turn borrowed another model.
            await controller.session_model.refresh_async(
                changed_provider="openai-codex", changed_profile=profile
            )
            if profile is not None:
                self.view.note(
                    f"Signed in to OpenAI Codex profile '{profile}'. Credentials are stored in "
                    f"{target_path} (owner-only) and refreshed automatically; "
                    f"/logout openai-codex@{profile} removes them."
                )
            else:
                self.view.note(
                    f"Signed in to OpenAI Codex. Credentials are stored in {target_path} "
                    "(owner-only) and refreshed automatically; /logout openai-codex removes them."
                )
            return True
        except asyncio.CancelledError:
            self.view.note("OpenAI Codex sign-in cancelled.")
            raise
        except LoginError as error:
            self.view.error(str(error))
            return False
        except Exception:
            self.view.error("OpenAI Codex sign-in failed. No credential details were logged.")
            return False

    async def login_antigravity(self, cancel: str = "Ctrl+C cancels") -> bool:
        """Run `agy acp --login` and feed the pasted authorization code to it."""
        import os
        from pathlib import Path

        from pcode.antigravity import AcpModel
        from pcode.antigravity_login import antigravity_login
        from pcode.auth import LoginError
        from pcode.profiles import (
            ANTIGRAVITY_APP_DATA_DIR_ENV,
            active_profile_name,
            ensure_private_dir,
        )

        profile_name = active_profile_name()
        profile_tag = f" (profile: {profile_name})" if profile_name else ""
        app_dir = os.environ.get(ANTIGRAVITY_APP_DATA_DIR_ENV, "").strip()
        if app_dir:
            ensure_private_dir(Path(app_dir))

        seen_url = ""

        def on_notice(text: str) -> None:
            nonlocal seen_url
            if text.startswith("https://") and not seen_url:
                seen_url = text
            self.view.note(text)

        async def read_code() -> str | None:
            detail = (
                f"Finish signing in at:\n{seen_url}\n\n"
                "Then paste the authorization code or callback URL below."
                if seen_url
                else "Paste the authorization code or callback URL below."
            )
            return await self.view.read_secret("Antigravity sign-in", "Code: ", detail)

        self.view.note(
            f"Signing in to Antigravity{profile_tag} with `agy acp --login`. "
            f"Open the link in your browser ({cancel}):"
        )
        try:
            await antigravity_login(on_notice, read_code, cancel=cancel)
            model = getattr(getattr(self.controller.runtime, "agent", None), "model", None)
            from pcode.fallback_chains import FailoverModel

            if isinstance(model, (AcpModel, FailoverModel)):
                model.reset()
            self.view.note(
                "Signed in to Antigravity. Next turn uses the new login; pcode stores nothing."
            )
            return True
        except asyncio.CancelledError:
            self.view.note("Antigravity sign-in cancelled.")
            raise
        except LoginError as error:
            self.view.error(str(error))
            return False
        except Exception:
            self.view.error("Antigravity sign-in failed. No credential details were logged.")
            return False

    async def login_grok(self, cancel: str = "Ctrl+C cancels") -> bool:
        """Run Grok Build's own sign-in for `grok:` models."""
        from pcode.auth import LoginError
        from pcode.grok_login import grok_login

        self.view.note(
            f"Signing in to Grok Build with `grok login`. Finish in the browser ({cancel})."
        )
        try:
            await grok_login(self.view.note)
        except asyncio.CancelledError:
            self.view.note("Grok Build sign-in cancelled.")
            raise
        except LoginError as error:
            self.view.error(str(error))
            return False
        except Exception:
            self.view.error("Grok Build sign-in failed. No credential details were logged.")
            return False
        from pcode.antigravity import AcpModel
        from pcode.fallback_chains import FailoverModel

        model = getattr(getattr(self.controller.runtime, "agent", None), "model", None)
        if isinstance(model, (AcpModel, FailoverModel)):
            model.reset()
        self.view.note(
            "Signed in to Grok Build. Next turn uses the new login; pcode stores nothing."
        )
        from pcode import grok_models

        # The account may have changed, and with it the models it offers. Last, so
        # cancelling the wait can't leave the old account's process in use.
        await asyncio.to_thread(grok_models.refresh, force=True)
        self.controller.model_commands.forget_suggestions()
        return True

    async def perform_logout(self) -> None:
        from pcode.accounts import remove_profile
        from pcode.auth import LoginError
        from pcode.codex_login import credentials_path, delete_credentials

        requested, self.controller.logout_requested = self.controller.logout_requested, None
        if requested and "@" in requested:
            provider, _, profile = requested.partition("@")
            try:
                removed = await asyncio.to_thread(remove_profile, provider, profile)
            except (LoginError, ValueError) as error:
                self.view.error(str(error))
                return
            if removed:
                await self.controller.session_model.refresh_async(
                    changed_provider=provider, changed_profile=profile, failover_only=True
                )
            self.view.note(
                f"Removed stored profile {provider}@{profile}."
                if removed
                else f"No stored profile {provider}@{profile} to remove."
            )
            return
        try:
            removed = await asyncio.to_thread(delete_credentials, credentials_path())
        except LoginError as error:
            self.view.error(str(error))
            return
        if removed:
            await self.controller.session_model.refresh_async(
                changed_provider="openai-codex", failover_only=True
            )
        self.view.note(
            "Removed pcode's stored OpenAI Codex login. "
            "New models fall back to the CLI login, if present; that login was not removed. "
            "The current model retains its in-memory token until it expires."
            if removed
            else "No stored pcode OpenAI Codex login to remove. CLI login is unchanged."
        )
