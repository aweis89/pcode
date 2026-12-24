"""A session's MCP servers: `/mcp`, default servers, and Pcode.app's MCP popover.

`McpServers` is a collaborator of `SessionController`, which holds one as
`controller.mcp_servers`. It owns the one MCP change that may run at a time and
what is known about each server (being enabled, needs a sign-in, failed). The
servers themselves live in `runtime.mcp` (see `pcode.mcp`).

What an MCP change holds back is the queue's to know: it is told when one starts
and ends (`MessageQueue.mcp_started`), and which steering still reaches a running
turn follows from that.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING

from pcode.queue_holds import HoldKind

if TYPE_CHECKING:
    from pcode.controller import SessionController


class McpServers:
    """Enables, disables and signs out of a session's MCP servers, and reports on them."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # The MCP change in progress: enabling servers, or signing out of one.
        self.task: asyncio.Task | None = None
        # Whether a turn was running as it started: then nothing queued waits on it.
        self._beside_turn = False
        # The status row for that work, restored if a turn beside it ends first.
        self.status = ""
        # Servers marked enabled in mcp.json, enabled without a browser after a
        # conversation starts (startup, /new, resume).
        self.defaults_requested = False
        # They wait for the change in progress, or a move, and start as it ends.
        self._defaults_wait = False
        # Per-session MCP status details for Pcode.app's native indicator and popover.
        self._enabling_defaults = False
        self._enabling_names: set[str] = set()
        self._needs_sign_in: set[str] = set()
        self._errors: dict[str, str] = {}

    @property
    def view(self):
        return self.controller.view

    @property
    def activity(self):
        return self.controller.activity

    @property
    def runtime(self):
        return self.controller.runtime

    def _sign_in_needed(self, name: str) -> bool:
        """Whether enabling stopped at a sign-in, or an enabled server's stopped working."""
        state = getattr(self.runtime, "mcp", None)
        return name in self._needs_sign_in or (
            name in (getattr(state, "enabled", None) or {})
            and name in getattr(state, "needs_sign_in", ())
        )

    def arguments(self) -> tuple[str, ...]:
        from pcode.mcp import configured_servers, default_servers

        state = getattr(self.runtime, "mcp", None)
        enabled = state.enabled if state else {}
        try:
            names = configured_servers()
            default_on = set(default_servers())
        except ValueError:
            names, default_on = {}, set()
        oauth = [
            name
            for name, raw in sorted(names.items())
            if isinstance(raw, dict) and raw.get("auth") == "oauth"
        ]
        disable = []
        for name in sorted(enabled.keys() | default_on):
            if name in enabled:
                disable.append(f"disable {name}")
            if name in names:
                disable.append(f"disable {name} --save")
        return (
            "list",
            *(("enable-all",) if names else ()),
            *(
                item
                for name in sorted(names)
                for item in (f"enable {name}", f"enable {name} --save")
                if not (item.endswith("--save") and name in default_on and name in enabled)
            ),
            *disable,
            *(f"logout {name}" for name in oauth),
        )

    def manage(self, argument: str) -> None:
        from pcode.mcp import (
            active_profile_id,
            config_path,
            configured_servers,
            default_state,
            profile_defaults,
        )

        parts = argument.split()
        save = parts[-1:] == ["--save"]
        if save:
            parts = parts[:-1]
        state = getattr(self.runtime, "mcp", None)
        enabled = state.enabled if state else {}
        if not save and (not parts or parts == ["list"]):
            self.view.note(f"MCP config: {config_path()}")
            try:
                names = configured_servers()
            except ValueError as error:
                self.view.error(str(error))
                names = {}
            overrides = profile_defaults(active_profile_id())
            for name in sorted(names.keys() | enabled.keys()):
                status = "enabled" if name in enabled else "off"
                on, source = default_state(names.get(name), name, overrides)
                if on:
                    status += (
                        " (default on for this profile)"
                        if source == "profile"
                        else (" (default on)")
                    )
                elif source == "profile":
                    status += " (default off for this profile)"
                if self._sign_in_needed(name):
                    status += f", needs sign-in: /mcp enable {name}"
                self.view.note(f"{name}: {status}")
            if not names and not enabled:
                self.view.note("No MCP servers configured. Add an mcpServers object here.")
            self.view.note(
                'MCP defaults to off unless a server sets "enabled": true. '
                "Use /mcp enable NAME, /mcp enable-all, /mcp disable NAME, or /mcp logout NAME. "
                "Add --save to enable or disable to change the default too."
            )
            return
        if (parts != ["enable-all"] or save) and (
            len(parts) != 2
            or parts[0] not in ({"enable", "disable"} if save else {"enable", "disable", "logout"})
        ):
            raise ValueError(
                "Usage: /mcp list | /mcp enable NAME [--save] | /mcp enable-all "
                "| /mcp disable NAME [--save] | /mcp logout NAME"
            )
        # Slash commands precede queued prompts, and queued and steering
        # messages wait for MCP work, so an enable + prompt submitted in one
        # input batch authenticates first. A running turn sees the change from
        # its next model request.
        if self.task is not None:
            raise ValueError("Another MCP change is still in progress. Wait for it, then retry.")
        if state is None:
            raise ValueError("MCP requires a live model. Start pcode with -m PROVIDER:MODEL.")
        if parts == ["enable-all"]:
            self.start_enable_all()
            return
        action, name = parts
        if action == "enable":
            if name not in enabled or self._sign_in_needed(name):
                self.start_enable(name, save=save)
                return
            self.view.note(f"MCP '{name}' is already enabled.")
        elif action == "logout":
            self.start_logout(name)
            return
        elif name in enabled or not save:
            state.disable(name)
            self._needs_sign_in.discard(name)
            self._errors.pop(name, None)
            self.view.note(
                f"MCP '{name}' disabled{self.mid_turn()}. Earlier results remain in history."
            )
            self.view.session_changed()
        if save:
            self.save_default(name, action == "enable")

    def save_default(self, name: str, enabled: bool) -> None:
        from pcode.mcp import save_default
        from pcode.profiles import active_profile_name

        try:
            path = save_default(name, enabled)
        except Exception as error:
            # Best effort after the change itself succeeded: never report it as a failure.
            self.view.warning(f"Could not save the MCP default ({error}); this applies only here.")
            return
        default = "on in every new conversation" if enabled else "off by default"
        if profile := active_profile_name():
            default += f" for profile {profile}"
        self.view.note(f"MCP '{name}' is now {default} ({path}).")
        self.view.session_changed()

    def set_enabled(self, name: str, enabled: bool) -> None:
        """Enable or disable one MCP server from Pcode.app's popover without scrollback noise."""
        from pcode import remote_profile

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        profile = remote_profile.active()
        if enabled and profile is not None and not profile.mcp:
            self.activity.flash("MCP is disabled in this remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        if enabled:
            # Retrying an enabled server whose latest connection failed re-enables it cleanly.
            if name in state.enabled and not self._sign_in_needed(name):
                unavailable = getattr(state, "unavailable", None)
                if unavailable and name in unavailable:
                    state.disable(name)
                else:
                    self._needs_sign_in.discard(name)
                    self._errors.pop(name, None)
                    self.view.session_changed()
                    return
            self.start_enable(name, quiet=True)
            return
        if name in state.enabled:
            state.disable(name)
        self._needs_sign_in.discard(name)
        self._errors.pop(name, None)
        self.view.session_changed()

    def set_default(self, name: str, enabled: bool) -> None:
        """Persist a server's default-on state from Pcode.app's native popover."""
        from pcode import remote_profile
        from pcode.mcp import save_default

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        if remote_profile.active() is not None:
            self.activity.flash("MCP defaults cannot be changed in a remote session.")
            self.view.session_changed()
            return
        try:
            save_default(name, enabled)
        except Exception as error:
            self.activity.flash(f"Could not save MCP default: {error}")
        self.view.session_changed()

    def logout_ui(self, name: str) -> None:
        """Sign out and disable an OAuth MCP server from Pcode.app's native popover."""
        from pcode import remote_profile

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        if remote_profile.active() is not None:
            self.activity.flash("MCP sign-ins cannot be changed in a remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        self.start_logout(name, quiet=True)

    def enable_all_ui(self) -> None:
        """Enable every configured MCP server from Pcode.app's native popover."""
        from pcode import remote_profile

        profile = remote_profile.active()
        if profile is not None and not profile.mcp:
            self.activity.flash("MCP is disabled in this remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        try:
            self.start_enable_all(quiet=True)
        except ValueError as error:
            self.activity.flash(str(error))
            self.view.session_changed()

    def state(self) -> dict:
        from pcode import remote_profile
        from pcode.mcp import (
            active_profile_id,
            config_path,
            configured_servers,
            default_state,
            profile_defaults,
        )

        profile = remote_profile.active()
        remote_locked = profile is not None and not profile.mcp
        state = getattr(self.runtime, "mcp", None)
        enabled_map = getattr(state, "enabled", None) or {}
        unavailable_map = getattr(state, "unavailable", None) or {}
        descriptions_map = getattr(state, "descriptions", None) or {}
        path = str(config_path())
        config_error = ""
        try:
            configured = configured_servers()
        except ValueError as error:
            configured = {}
            config_error = str(error)
        overrides = profile_defaults(active_profile_id())
        enabling_names = set(self._enabling_names)
        servers = []
        for name in sorted(configured.keys() | enabled_map.keys()):
            sign_in = self._sign_in_needed(name)
            raw = configured.get(name)
            is_dict = isinstance(raw, dict)
            default_on, default_source = default_state(raw, name, overrides)
            transport = "stdio" if (is_dict and "command" in raw) else "http"
            url = raw.get("url") if (is_dict and isinstance(raw.get("url"), str)) else ""
            raw_desc = raw.get("description") if is_dict else None
            description = (
                raw_desc
                if isinstance(raw_desc, str) and raw_desc
                else (descriptions_map.get(name) or "")
            )
            oauth = bool(is_dict and raw.get("auth") == "oauth")
            servers.append(
                {
                    "name": name,
                    "enabled": name in enabled_map,
                    "default_on": default_on,
                    "default_source": default_source,
                    "transport": transport,
                    "url": url,
                    "description": description,
                    "oauth": oauth,
                    "enabling": name in enabling_names,
                    "needs_sign_in": sign_in,
                    # The client words a needed sign-in itself, and offers it.
                    "error": self._errors.get(name)
                    or ("" if sign_in else unavailable_map.get(name))
                    or "",
                    "configured": name in configured,
                }
            )
        return {
            "available": state is not None and not remote_locked,
            "locked": remote_locked,
            "can_edit_defaults": profile is None,
            "config_path": path,
            "config_error": config_error,
            "busy": self.task is not None,
            "enabling_defaults": self._enabling_defaults,
            "status": self.status,
            "servers": servers,
        }

    def clear_status(self) -> None:
        self._enabling_defaults = False
        self._enabling_names.clear()
        self._needs_sign_in.clear()
        self._errors.clear()

    def start_enable(self, name: str, *, save: bool = False, quiet: bool = False) -> None:
        if name in self.runtime.mcp.enabled:
            # Its sign-in stopped working. Only a new toolset may open a browser; until
            # that succeeds the server is off, and still says what it needs.
            self._needs_sign_in.add(name)
            self.runtime.mcp.disable(name)
        if not quiet:
            self.view.note(
                f"Enabling MCP '{name}'. OAuth sign-in happens now if needed; "
                f"{self.cancels()} No model request is made."
            )
        self._errors.pop(name, None)
        self.start_task(
            name,
            self.enable(name, save=save, quiet=quiet),
            status=f"Enabling MCP '{name}' — complete browser sign-in if prompted…",
            cancelled=f"MCP '{name}' sign-in cancelled; server remains off.",
            names=(name,),
            quiet=quiet,
        )

    def start_enable_all(self, *, quiet: bool = False) -> None:
        """Enable every configured server not already on."""
        from pcode.mcp import configured_servers

        names = [
            name for name in sorted(configured_servers()) if name not in self.runtime.mcp.enabled
        ]
        if not names:
            if not quiet:
                self.view.note("Every configured MCP server is already enabled.")
            return
        if not quiet:
            self.view.note(
                f"Enabling MCP {', '.join(names)}. OAuth sign-in happens now if needed; "
                f"{self.cancels()} No model request is made."
            )
        for name in names:
            self._errors.pop(name, None)
        self.start_task(
            ", ".join(names),
            self.enable_each(names, quiet=quiet),
            status="Enabling all MCP servers — complete browser sign-in if prompted…",
            cancelled="MCP enable cancelled; servers not yet enabled remain off.",
            names=names,
            quiet=quiet,
        )

    def start_for_skill(self, skill: str, names) -> None:
        """Enable what `skill` declares before its prompt, which waits on MCP work."""
        from pcode.mcp import config_path, configured_servers

        state = getattr(self.runtime, "mcp", None)
        if state is None:
            return
        try:
            configured = configured_servers()
        except ValueError as error:
            self.view.error(str(error))
            return
        if unknown := [name for name in names if name not in configured]:
            self.view.warning(
                f"The {skill} skill asks for MCP {', '.join(unknown)}, "
                f"not configured in {config_path()}."
            )
        wanted = [name for name in names if name in configured and name not in state.enabled]
        if not wanted:
            return
        # Same rule as /mcp enable: one MCP change at a time.
        if self.task is not None:
            listed = " ".join(f"`/mcp enable {name}`" for name in wanted)
            self.view.warning(
                f"The {skill} skill asks for MCP {', '.join(wanted)}, which cannot be "
                f"enabled while another MCP change is in progress. Run {listed} after it."
            )
            return
        self.view.note(
            f"Enabling MCP {', '.join(wanted)} for the {skill} skill. "
            f"OAuth sign-in happens now if needed; {self.cancels()}"
        )
        self.start_task(
            ", ".join(wanted),
            self.enable_each(wanted, reason=f" for the {skill} skill"),
            status=f"Enabling MCP for the {skill} skill — complete sign-in if prompted…",
            cancelled=f"MCP sign-in for the {skill} skill cancelled; its prompt was not sent.",
            names=wanted,
        )

    def start_defaults(self) -> None:
        self.defaults_requested = False
        if self.task is not None or self.controller.holds.held(HoldKind.MOVE):
            # One change at a time, so that Ctrl+C and a move find all there is.
            # After a move they are the next process's to start (`resume_here`).
            self._defaults_wait = True
            return
        if self.controller.conductor_mode or getattr(self.runtime, "mcp", None) is None:
            return
        from pcode.mcp import default_servers

        try:
            names = default_servers()
        except ValueError as error:
            self.view.error(str(error))
            return
        if not names:
            return
        self.start_task(
            "defaults",
            self.enable_defaults(names),
            status="Enabling default MCP servers…",
            cancelled="Default MCP enable cancelled; remaining servers stay off.",
            names=names,
            enabling_defaults=True,
        )

    def start_waiting_defaults(self) -> None:
        """What they waited for is over: nothing changes any more, or no move is made."""
        if self._defaults_wait and self.task is None and not self.controller.superseded:
            self._defaults_wait = False
            self.start_defaults()

    def drop_waiting_defaults(self) -> None:
        """A cancel stops those asked for before it, not any asked for since."""
        if self._defaults_wait:
            self._defaults_wait = False
            self.view.warning("Default MCP enable cancelled; those servers stay off.")

    def start_logout(self, name: str, *, quiet: bool = False) -> None:
        self.start_task(
            name,
            self.logout(name, quiet=quiet),
            status=f"Signing out of MCP '{name}'…",
            cancelled=f"MCP '{name}' sign-out cancelled.",
            names=(name,),
            quiet=quiet,
        )

    def _for_enable(self):
        # Default-on servers skip interactive OAuth, not later tool confirmations.
        state = self.runtime.mcp
        if self.controller.interactive:
            state.confirm = getattr(self.view, "mcp_confirm", None)
        return state

    async def enable(self, name: str, *, save: bool = False, quiet: bool = False) -> None:
        """Authorize outside the model loop; publish only a successfully enabled server."""
        await self._for_enable().enable(name, workspace=self.controller.workspace)
        self._needs_sign_in.discard(name)
        self._errors.pop(name, None)
        if not quiet:
            self.view.note(
                f"MCP '{name}' enabled for this conversation{self.mid_turn()}. "
                "Its tools can perform actions with the server's permissions. "
                "OAuth sign-ins are saved for future sessions; /mcp logout NAME forgets one."
            )
        if save:
            self.save_default(name, True)

    async def enable_each(self, names: list[str], *, reason: str = "", quiet: bool = False) -> None:
        """Enable servers in order; one that fails stays off, the rest proceed."""
        for name in names:
            try:
                await self._for_enable().enable(name, workspace=self.controller.workspace)
            except Exception as error:
                if quiet:
                    self._record_quiet_error(name, error)
                else:
                    self.report_error(name, error)
            else:
                self._needs_sign_in.discard(name)
                self._errors.pop(name, None)
                if not quiet:
                    self.view.note(f"MCP '{name}' enabled{reason}{self.mid_turn()}.")
            finally:
                self._enabling_names.discard(name)
                self.view.session_changed()

    async def enable_defaults(self, names: list[str]) -> None:
        """Enable `"enabled": true` servers, using saved sign-ins but never a browser.

        Successful default-on servers stay silent in the transcript (like loaded
        instructions, skills, and extensions): they are expected steady state and
        appear in Pcode.app's MCP indicator, the terminal footer, and `/mcp list`.
        """
        from pcode.mcp_oauth import SignInRequired

        for name in names:
            try:
                await self._for_enable().enable(
                    name, interactive=False, workspace=self.controller.workspace
                )
            except SignInRequired:
                self._needs_sign_in.add(name)
                self._errors.pop(name, None)
                self.view.warning(f"MCP '{name}' needs a browser sign-in; run /mcp enable {name}.")
            except Exception as error:
                self.report_error(name, error)
            else:
                self._needs_sign_in.discard(name)
                self._errors.pop(name, None)
            finally:
                self._enabling_names.discard(name)
                self.view.session_changed()

    async def logout(self, name: str, *, quiet: bool = False) -> None:
        await self.runtime.mcp.forget(name)
        self._needs_sign_in.discard(name)
        self._errors.pop(name, None)
        if not quiet:
            self.view.note(
                f"MCP '{name}' signed out and disabled. The next /mcp enable {name} opens a "
                "browser. This does not revoke the server-side grant."
            )

    def start_task(
        self,
        name,
        coroutine,
        *,
        status: str,
        cancelled: str,
        names: tuple[str, ...] | list[str] = (),
        quiet: bool = False,
        enabling_defaults: bool = False,
    ) -> None:
        """Run MCP work outside the model loop; queued prompts wait for it.

        A running turn carries on beside it and sees the change from its next
        model request. It keeps its status line and, should this fail, the
        messages queued behind it, which were not waiting on this change.
        """
        work = self.controller.queue.mcp_started()
        self.status = status
        self._enabling_defaults = enabling_defaults
        self._enabling_names = set(names)
        beside_turn = self._beside_turn = self.controller.turns.running

        def finished(task):
            success = False
            try:
                task.result()
                success = True
            except asyncio.CancelledError:
                if quiet:
                    self.activity.flash(cancelled)
                else:
                    self.view.warning(cancelled)
            except Exception as error:
                if quiet:
                    self._record_quiet_error(name, error)
                else:
                    self.report_error(name, error)
            finally:
                # One asked to stop saw to the queue then: what was sent since stays.
                if not success and not task.cancelling() and not beside_turn:
                    self.controller.clear_queue()
                self.task = None
                if not self.controller.turns.running:
                    self.activity.status = ""
                self.status = ""
                self._enabling_defaults = False
                self._enabling_names.clear()
                self.start_waiting_defaults()  # Before what waits for this may go.
                self.controller.queue.mcp_ended(work)
                self.controller.refresh_busy()
                self.view.redraw()
                self.view.session_changed()

        self.task = asyncio.create_task(coroutine)
        # A done callback also handles cancellation before the coroutine starts.
        self.task.add_done_callback(finished)
        # Publish MCP task metadata before the session reads as busy so clients see
        # `enabling_defaults` before `busy: true` and never flash a turn spinner.
        self.view.session_changed()
        if not beside_turn:
            self.activity.status = status
        self.controller.refresh_busy()

    def cancel(self) -> None:
        """Cancel only the in-flight MCP task without interrupting any running model turn."""
        if self.task is None or self.task.done() or self.task.cancelling():
            return
        if not self._beside_turn:
            self.controller.clear_queue()  # It waited for this.
        self.drop_waiting_defaults()
        self.task.cancel()

    def cancels(self) -> str:
        """How to abandon MCP work, which Ctrl+C stops along with any turn."""
        return (
            "Ctrl+C cancels it and the running turn."
            if self.controller.turns.running
            else "Ctrl+C cancels."
        )

    def mid_turn(self) -> str:
        """Says when an MCP change reaches a turn already running."""
        return (
            ", from the running turn's next model request" if self.controller.turns.running else ""
        )

    def report_error(self, name: str, error: Exception) -> None:
        """Keep MCP setup tracebacks even though no model turn was started."""
        from pcode.diagnostics import error_report
        from pcode.mcp_errors import error_message, registration_message

        message = error_message(error)
        self._store_error(name, message)
        self.view.error(f"MCP '{name}' remains off: {message}")
        saved = getattr(self.runtime, "session", None)
        path = saved.record_error(error, run_id=f"mcp:{name}") if saved else None
        if path is not None:
            self.view.note(f"MCP diagnostics: {path}")
        elif not registration_message(error):
            # Registration tracebacks can contain arbitrary server response text.
            # --no-save and failed writes still need actionable frames, but must
            # not create a session or silently persist a separate diagnostics file.
            self.view.note(error_report(error))

    def _record_quiet_error(self, name: str, error: Exception) -> None:
        """Record an MCP failure for Pcode.app's popover without writing into the transcript."""
        from pcode.mcp_errors import error_message

        message = error_message(error)
        self._store_error(name, message)
        saved = getattr(self.runtime, "session", None)
        if saved is not None:
            saved.record_error(error, run_id=f"mcp:{name}")
        first_line = message.splitlines()[0] if message else type(error).__name__
        self.activity.flash(f"MCP '{name}' failed: {first_line[:90]}")

    def _store_error(self, name: str, message: str) -> None:
        """Store an error for a configured or enabled server without leaking unknown RPC names."""
        from pcode.mcp import configured_servers

        state = getattr(self.runtime, "mcp", None)
        enabled = getattr(state, "enabled", None) or {}
        try:
            configured = configured_servers()
        except ValueError:
            configured = {}
        if name in configured or name in enabled:
            self._errors[name] = message
        self._needs_sign_in.discard(name)
