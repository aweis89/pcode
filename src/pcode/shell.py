"""Sanitized UI projections of the shell tool's output events.

Execution, polling and process ownership live in `pcode.jobs`; this module only
accumulates the bounded output events for the transient preview, and splits a
job result's output from its control envelope.
"""

import re

from pydantic_ai_harness.shell import (
    CommandFinishedEvent,
    CommandOutputEvent,
    CommandStartedEvent,
)

from pcode.runtime import CommandOutput
from pcode.tool_display import command_text

REDUCED_SHELL_OUTPUT = "[Shell output reduced; full output remains in the command log.]"


# What a live preview keeps of a command's output: its end, like a terminal.
PREVIEW_CHARS = 16_000

# The controls a progress display redraws itself with. Colors and the rest are
# left for `command_text` to remove.
_REDRAW = re.compile(r"\n|\r|\x08|\x1b\[(\d*)([ABGJK])")
_REDRAWS = re.compile(r"\r|\x08|\x1b\[\d*[ABGJK]")
_LINE_MOVES = re.compile(r"\x1b\[\d*[AB]")
_OTHER_ESCAPES = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]")
_HALF_ESCAPE = re.compile(r"\x1b(?:\[[0-?]*[ -/]*|\][^\x07\x1b]*\x1b?)?\Z")


def redrawn(text: str) -> str:
    """What `text` leaves on a terminal: a progress bar's last frame, not every frame.

    Columns count characters, so a redraw over wide characters may be off by a
    few. Moves past the first line stop there: it may be the start of a tail.
    """
    text = text.replace("\r\n", "\n")
    if not _REDRAWS.search(text):
        return text
    # Colors take no column, so they go before anything is placed in one.
    text = _OTHER_ESCAPES.sub(lambda m: m[0] if _REDRAW.fullmatch(m[0]) else "", text)
    lines, row, column, position = [""], 0, 0, 0

    def write(piece: str) -> None:
        nonlocal column
        if piece:
            line = lines[row].ljust(column)
            lines[row] = line[:column] + piece + line[column + len(piece) :]
            column += len(piece)

    for match in _REDRAW.finditer(text):
        write(text[position : match.start()])
        position = match.end()
        control, count = match[2], int(match[1] or 0)
        if match[0] == "\n":
            row, column = row + 1, 0
        elif match[0] == "\r":
            column = 0
        elif match[0] == "\x08":
            column = max(0, column - 1)
        elif control == "A":
            row = max(0, row - max(1, count))
        elif control == "B":
            row = min(len(lines) - 1, row + max(1, count))
        elif control == "G":
            column = min(max(1, count), 1000) - 1
        elif control == "J" and count >= 2:
            lines, row, column = [""], 0, 0
        elif control == "K" and count == 2:
            lines[row] = ""
        elif control == "K" and count == 1:
            lines[row] = " " * column + lines[row][column:]
        elif count == 0:  # Erase to the end of the line (K), or of the screen (J).
            lines[row] = lines[row][:column]
            if control == "J":
                del lines[row + 1 :]
        if row == len(lines):
            lines.append("")
    write(text[position:])
    return "\n".join(lines)


def clipped(text: str, size: int) -> str:
    """The end of `text` from its first line break or redraw, that character included.

    Leading with it keeps the end apart from whatever it is joined to: a new
    line after a line, and a new frame over an old one. One endless line has
    neither inside it, so it is cut anywhere and led by a line break.
    """
    text = text[-size:]
    start = re.search(r"[\r\n](?=.)", text, re.DOTALL)
    return text[start.start() :] if start else "\n" + text


def preview_text(text: str) -> str:
    """Command output as a terminal would show it, an unfinished last line included."""
    return command_text(redrawn(_HALF_ESCAPE.sub("", text))).rstrip()[-131072:]


# Every job result ends with a `[jN · outcome · elapsed]` marker and, while the
# command runs, the lines telling the model how to get back to it. That block
# is control information, never command output, so it survives reduction while
# the body above it may not.
_JOB_MARKER = re.compile(r"^\[j\d+ · (?:running|stopped|exit -?\d+) · [^]]*\]", re.MULTILINE)


def split_envelope(content):
    """Split a job result into its command output and its control envelope.

    Returns `None` when there is no marker, which means the text is not a job
    result and must be left exactly as it is.
    """
    marker = None
    for marker in _JOB_MARKER.finditer(content):
        pass  # The last marker belongs to this call.
    if marker is None:
        return None
    return content[: marker.start()], content[marker.start() :]


def shown_result(content):
    """A command's result for the screen, with its progress displays redrawn."""
    if not isinstance(content, str) or not _REDRAWS.search(content):
        return content
    output, envelope = split_envelope(content) or (content, "")
    # pcode's own notice is not output, so a redraw must not reach it.
    notice = REDUCED_SHELL_OUTPUT + "\n"
    if output.startswith(notice):
        return notice + redrawn(output.removeprefix(notice)) + envelope
    return redrawn(output) + envelope


class ShellPreview:
    def __init__(self):
        self.commands = {}
        self.output = {}

    def update(self, event):
        call_id = event.tool_call_id or ""
        if isinstance(event, CommandStartedEvent):
            self.commands[call_id] = command_text(event.command)
            self.output[call_id] = ""
            return None
        if call_id not in self.commands:
            return None
        if isinstance(event, CommandOutputEvent):
            output = self.output[call_id] + event.text
            if len(output) > PREVIEW_CHARS:
                # Frames a progress bar has drawn over go first, so they never push out
                # the lines above it. The last frame stays as printed, since the cursor
                # may still be inside it; a display that moves between lines all does.
                if (last := output.rfind("\r")) > 0 and not _LINE_MOVES.search(output):
                    output = redrawn(output[:last]) + output[last:]
            if len(output) > PREVIEW_CHARS:
                # From a whole line, so the cut never leaves half an escape sequence.
                output = clipped(output, PREVIEW_CHARS)[1:]
            self.output[call_id] = output
            text = preview_text(self.output[call_id])
        elif isinstance(event, CommandFinishedEvent):
            text = preview_text(self.output.pop(call_id))
            command = self.commands.pop(call_id)
            return CommandOutput(call_id, command, text)
        else:
            return None
        return CommandOutput(call_id, self.commands[call_id], text) if text else None
