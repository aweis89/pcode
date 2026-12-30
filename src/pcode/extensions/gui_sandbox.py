"""GUI Sandbox tools: launch and drive dev apps on Pcode.app's virtual display.

macOS only, and only for the main conversation. The tools are deferred, so
they cost nothing until loaded; Pcode.app asks the user before each session's
first use, unless Settings > Agents > GUI Sandbox allows it outright or is off. It
quits a session's apps when the session closes, so there is no close hook.
Antigravity and Grok Build get the tools through pcode's MCP bridge.
"""

from __future__ import annotations

import sys

from pcode.gui_sandbox import gui_sandbox_capability


def setup(pcode) -> None:
    if pcode.is_worker or sys.platform != "darwin":
        return
    pcode.bridge_to_acp = True
    pcode.add_capability(gui_sandbox_capability(pcode))
