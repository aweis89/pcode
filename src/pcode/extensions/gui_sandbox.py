"""GUI Sandbox tools: launch and drive dev apps on Pcode.app's virtual display.

macOS only, and only for the main conversation. The tools are deferred, so
they cost nothing until loaded; Pcode.app keeps the feature off until the user
turns on Settings > Agents > GUI Sandbox and approves each session. The app
quits a session's apps when the session closes, so there is no close hook.
"""

from __future__ import annotations

import sys

from pcode.gui_sandbox import gui_sandbox_capability


def setup(pcode) -> None:
    if pcode.is_worker or sys.platform != "darwin":
        return
    pcode.add_capability(gui_sandbox_capability(pcode))
