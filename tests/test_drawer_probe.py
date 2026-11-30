"""The startup probe's drawer and popup query (`pcode;?`), and who it is sent to."""

import os
import pty
import select
import sys
import threading

import pytest

from pcode import drawer, theme
from pcode.startup_input import TerminalReplyParser

REPLY = b"\x1b_pcode;ok;1\x1b\\"
BACKGROUND = b"\x1b]11;rgb:0000/0000/0000\x1b\\"
DA1 = b"\x1b[?62;22c"


@pytest.mark.parametrize(
    "env, asked",
    [
        ({"TERM": "xterm-ghostty"}, True),
        ({"TERM": "xterm-256color", "TERM_PROGRAM": "ghostty"}, True),
        # Inherited by terminals started from a Ghostty shell: not enough.
        ({"TERM": "xterm-256color", "GHOSTTY_RESOURCES_DIR": "/x"}, False),
        ({"TERM": "xterm-ghostty", "TMUX": "/tmp/tmux,1,0"}, False),
        ({"TERM": "xterm-256color"}, False),
        ({"TERM": "xterm-kitty"}, False),
    ],
)
def test_only_ghostty_outside_tmux_is_asked(env, asked):
    assert drawer.maybe_ghostty(env) is asked


def _probe(monkeypatch, *, term="xterm-ghostty", answer=b"", probe_drawer=True, late=b""):
    """Run the startup query on a pty; return what was sent and the leftover input."""
    master, slave = pty.openpty()
    monkeypatch.setenv("TERM", term)
    monkeypatch.delenv("TMUX", raising=False)
    monkeypatch.delenv("TERM_PROGRAM", raising=False)
    monkeypatch.delenv("PCODE_EDITOR_ONLY", raising=False)
    monkeypatch.setattr(theme, "_drawer_protocol", None)
    monkeypatch.setattr(theme, "_popup_protocol", None)
    monkeypatch.setattr(theme, "_pending_input", bytearray())
    received = []

    def terminal():
        if select.select([master], [], [], 2)[0]:
            received.append(os.read(master, 1024))
            # The device attributes reply answers the probe's fence.
            os.write(master, answer + BACKGROUND + late + DA1)

    worker = threading.Thread(target=terminal)
    try:
        with os.fdopen(os.dup(slave), "r") as stdin, os.fdopen(os.dup(slave), "w") as stdout:
            monkeypatch.setattr(sys, "stdin", stdin)
            monkeypatch.setattr(sys, "stdout", stdout)
            worker.start()
            assert theme._query_background(1.0, probe_drawer=probe_drawer) == "dark"
            worker.join(2)
    finally:
        worker.join(2)
        os.close(master)
        os.close(slave)
    return b"".join(received), bytes(theme._pending_input)


def test_probe_finds_a_terminal_with_a_drawer(monkeypatch):
    sent, left = _probe(monkeypatch, answer=REPLY + b"\x1b_pcode;popup;5\x1b\\")
    # Ahead of OSC 11, and fenced by device attributes.
    assert sent.startswith(drawer.QUERY + drawer.POPUP_QUERY)
    assert sent.endswith(b"\x1b[c")
    assert theme.drawer_supported() and theme.native_toast_supported()
    assert left == b""


def test_probe_waits_for_a_reply_that_follows_the_background_one(monkeypatch):
    # The fence, not the background reply, ends the wait once a capability
    # was asked, so a terminal that answers out of order is still heard.
    _, left = _probe(monkeypatch, late=REPLY)
    assert theme.drawer_supported()
    assert left == b""


@pytest.mark.parametrize("term, probe_drawer", [("xterm-256color", True), ("xterm-ghostty", False)])
def test_the_drawer_is_not_asked_after_unless_wanted(monkeypatch, term, probe_drawer):
    sent, _ = _probe(monkeypatch, term=term, probe_drawer=probe_drawer)
    assert b"pcode;" not in sent and not theme.drawer_supported()
    # No capability query, so no fence to wait for either.
    assert b"\x1b[c" not in sent


@pytest.mark.parametrize("reply", [REPLY.decode(), "\x1b_pcode;popup;5\x1b\\", "\x1b[?62;22;52c"])
def test_a_late_reply_is_kept_out_of_typing(reply):
    text = "ab" + reply + "c\x1b[A"
    for split in range(len(text) + 1):
        keys = []
        parser = TerminalReplyParser(keys.append)
        parser.feed(text[:split])
        parser.feed(text[split:])
        parser.flush()
        typed = [key.data for key in keys]
        assert "".join(typed) == "abc\x1b[A", split
        assert "\x1b[A" in typed, split
