"""Scrollable MCP confirmation sheet. A picker header may truncate the request."""

from prompt_toolkit.application import Application, get_app
from prompt_toolkit.filters import has_focus
from prompt_toolkit.key_binding import KeyBindings
from prompt_toolkit.layout import HSplit, Layout, VSplit
from prompt_toolkit.widgets import Button, Label

from pcode.frame import Dialog, ScrollingTextArea
from pcode.popup_ui import popup_container, popup_style


async def confirm(title, message, surface, style):
    request = ScrollingTextArea(text=message, read_only=True, scrollbar=True, wrap_lines=True)
    request.buffer.cursor_position = 0
    keys = KeyBindings()

    @keys.add("escape", eager=True)
    @keys.add("c-c")
    @keys.add("enter", filter=has_focus(request))
    def cancel(event):
        event.app.exit(result="cancel")

    buttons = VSplit(
        [
            Button(label, handler=lambda label=label: get_app().exit(result=label.lower()))
            for label in ("Cancel", "Decline", "Accept")
        ],
        padding=1,
    )
    body = HSplit(
        [request, Label("Scroll to review · Tab to choose · Esc to cancel"), buttons], padding=1
    )
    dialog = Dialog(title=title, body=body)
    app = Application(
        layout=Layout(popup_container(dialog), focused_element=request),
        key_bindings=keys,
        full_screen=True,
        input=surface.input,
        output=surface.output,
        style=popup_style(style),
    )
    return await app.run_async()
