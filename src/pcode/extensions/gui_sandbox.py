"""GUI Sandbox tools: open and drive apps on Pcode.app's virtual display.

macOS only, and only for the main conversation. The tools are deferred, so
they cost nothing until loaded; Pcode.app asks the user before a session
first uses an app, unless Settings > Agents > GUI Sandbox has decided. It quits what a
session launched when the session closes, and gives back what was already open, so there
is no close hook.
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
