"""Rapid popup shortcuts must not leave another modal waiting behind the first."""

import shutil

import pytest
from test_inspector_tmux import modal
from test_tmux import capture
from test_tmux import pane as pane

pytestmark = pytest.mark.skipif(shutil.which("tmux") is None, reason="tmux is not installed")

SCRIPT = r"""
from unittest.mock import patch
from pcode.app import PreviewApp
from pcode.commands import Command

app = PreviewApp()

async def confirm(_):
    message = "Read sample A1?" + "\nmore context" * 50 + "\nAccept sends confirm = true"
    answer = await app.mcp_confirm("sample", message)
    app.transcript.note("MCP answer: " + answer)

app.registry.register(Command(
    "/ask-mcp", "Test MCP confirmation",
    lambda arg: app.prompt_session.app.create_background_task(confirm(arg)),
))
app.registry.register(Command(
    "/after", "Mark the end of the command queue",
    lambda _: app.transcript.note("Queued commands finished"),
))
with patch("pcode.models.active_providers", return_value={"anthropic"}):
    app.run()
"""


@pytest.mark.parametrize("pane", [SCRIPT], indirect=True)
def test_mcp_confirmation_defaults_to_cancel(pane):
    capture(pane, "❯")
    pane("send-keys", "-t", "preview:0.0", "/ask-mcp", "Enter")
    screen = modal(pane, "Read sample A1?")
    for text in ("MCP request: sample", "Cancel", "Decline", "Accept"):
        assert text in screen
    assert "Accept sends confirm = true" not in screen
    pane("send-keys", "-t", "preview:0.0", "C-End")
    modal(pane, "Accept sends confirm = true")
    pane("send-keys", "-t", "preview:0.0", "Enter")
    capture(pane, "MCP answer: cancel")
    pane("send-keys", "-t", "preview:0.0", "/ask-mcp", "Enter")
    modal(pane, "Read sample A1?")
    pane("send-keys", "-t", "preview:0.0", "Tab", "Tab", "Enter")
    capture(pane, "MCP answer: decline")


@pytest.mark.parametrize("pane", [SCRIPT], indirect=True)
def test_double_ctrl_l_opens_only_one_picker(pane):
    capture(pane, "❯")
    pane("send-keys", "-t", "preview:0.0", "C-l", "C-l", "/after", "Enter", "draft")
    modal(pane, "Choose model")
    pane("send-keys", "-t", "preview:0.0", "Escape")
    # This marker runs after both requests: don't mistake a transient editor
    # repaint between the first and second picker for successful dismissal.
    after = capture(pane, "Queued commands finished")
    assert "draft" in after
    pane("send-keys", "-t", "preview:0.0", "C-l")
    modal(pane, "Choose model")
    pane("send-keys", "-t", "preview:0.0", "Escape")
    capture(pane, "draft")
