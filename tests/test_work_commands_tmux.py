"""Slash routing and live WORK.md discovery through the real command prompt."""

import shutil
from pathlib import Path

import pytest
from test_tmux import capture
from test_tmux import pane as pane

pytestmark = pytest.mark.skipif(shutil.which("tmux") is None, reason="tmux is not installed")


# Preview mode has no extension registry. Start the actual runtime with an
# offline model; all three inputs below are local command handlers.
SCRIPT = """
import sys
from pcode.app import main
sys.argv.extend(['--model', 'test', '--no-host'])
main()
"""


@pytest.mark.parametrize("pane", [SCRIPT], indirect=True)
def test_work_types_refresh_without_a_restart_or_a_model_request(pane):
    def submit(command, expected):
        pane("send-keys", "-t", "preview:0.0", "-l", command)
        pane("send-keys", "-t", "preview:0.0", "Enter")
        capture(pane, expected)

    capture(pane, "steering")
    submit("/work", "investigation (builtin)")
    file = Path.home() / ".agents/work-types/test-example/WORK.md"
    file.parent.mkdir(parents=True)
    file.write_text("Collect the three alternatives.")
    submit("/work test-example", "Collect the three alternatives.")
    file.write_text("Ask for feedback on the shortlist.")
    submit("/work test-example", "Ask for feedback on the shortlist.")
    submit("/add-work-type", "Usage: /add-work-type")
