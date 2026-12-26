"""What the agent is told about the box it ticked or the field it filled in."""

import asyncio

import pytest
from test_browser_tab_mark import _launch

from pcode.browser import BrowserState
from pcode.browser_controls import describe

FORM = """
<title>Form</title>
<label><input type=checkbox id=keep> Remember me</label>
<label for=mail>Email</label><input id=mail type=email>
<input type=password id=pass placeholder=Password>
<select id=land aria-label=Country><option>Peru<option>Chad</select>
<button id=menu aria-expanded=false
  onclick="this.setAttribute('aria-expanded', 'true')">More</button>
<label><input type=checkbox id=stuck onclick="return false"> Terms</label>
<div id=app></div><a id=away href="data:text/html,<input type=checkbox id=away>Gone">Leave</a>
<ul id=rows><li><label><input type=checkbox class=row
  onclick="this.closest('li').remove()"> One</label>
<li><label><input type=checkbox class=row> One</label></ul>
<label><input type=checkbox id=reused
  onclick="this.nextSibling.data = 'Next'; return false">First</label>
<input id=card name=cardnumber value=4111111111111>
<button id=late role=switch aria-checked=false
  onclick="setTimeout(() => this.setAttribute('aria-checked', 'true'), 500)">Wifi</button>
<div id=soon></div>
<ul id=todo><li>Milk <input type=checkbox aria-label=Done onclick="this.closest('li').remove()">
<li>Eggs <input type=checkbox aria-label=Done></ul>
<button id=follow aria-pressed=false
  onclick="this.innerText = 'Follow Bob'; this.ariaPressed = 'true'">Follow Ann</button>
<div id=combo role=combobox aria-expanded=false onclick="this.ariaExpanded = 'true'">
  <span contenteditable>5555CARD</span></div>
<script>
  const draw = (on) => {
    app.innerHTML = `<label><input type=checkbox id=again ${on ? 'checked' : ''}> Weekly</label>`;
    again.onchange = () => draw(again.checked);
  };
  draw(false);
  setTimeout(() => {
    soon.innerHTML = `<p><input type=checkbox aria-label=A onclick="this.closest('p').remove()"></p>
      <p><input type=checkbox aria-label=B checked></p>`;
  }, 100);
  document.body.append(Object.assign(document.createElement('x-box'), {}));
  const root = document.querySelector('x-box').attachShadow({ mode: 'open' });
  root.innerHTML = '<label><input type=checkbox id=deep> In a shadow</label>';
</script>
"""


def test_replies_say_what_became_of_the_control():
    from playwright.async_api import async_playwright

    async def scenario():
        async with async_playwright() as playwright:
            browser = await _launch(playwright)
            page = await browser.new_page()
            await page.set_content(FORM)
            state = BrowserState()
            state.open()
            session, tools = state.session, state.toolset

            async def ensure_page():
                return page

            session.ensure_page, session.page, session.pages = ensure_page, page, [page]
            box = await page.locator("#keep").bounding_box()
            spot = f"{int(box['x'] + 5)},{int(box['y'] + 5)}"

            for reply, said in [
                (tools.click("#keep"), '[The checkbox "Remember me" is now checked.]'),
                (tools.click("text=Remember me"), '"Remember me" is now not checked.]'),
                (tools.click(spot), '"Remember me" is now checked.]'),
                (tools.click("#stuck"), '[The checkbox "Terms" is not checked, as before'),
                (tools.type_text("#mail", "ann@example.com"), '"Email" holds what you typed.]'),
                (tools.press_key("x", "#mail"), '"Email" has changed'),
                (tools.type_text("#mail", "ann"), "the browser calls it invalid"),
                (tools.type_text("#mail", ""), '[The field "Email" is empty.]'),
                (
                    tools.type_text("#pass", "hunter22"),
                    '[The field "Password" holds what you typed.]',
                ),
                (tools.select_option("#land", ["Chad"]), '"Country" is now "Chad".]'),
                (tools.click("#menu"), '[The button "More" is now expanded.]'),
                (tools.click("#again"), '[The checkbox "Weekly" is now checked.]'),  # Drawn anew.
                (tools.click("#late"), '[The switch "Wifi" is now checked.]'),
                (tools.press_key("1", "#card"), '[The field "cardnumber" has changed.]'),
                (tools.click("#deep"), '[The checkbox "In a shadow" is now checked.]'),
            ]:
                text = await reply
                assert said in text, text
                assert "hunter22" not in text and "4111" not in text
            # Another row takes this one's place, or its element: nothing is claimed about it.
            for row in (".row", "#reused", "#soon input", "#todo li:first-child input", "#follow"):
                text = await tools.click(row)
                assert "[The checkbox" not in text and "[The button" not in text, (row, text)
            assert "[The combobox is now expanded.]" in await tools.click("#combo")
            assert "[The checkbox" not in await tools.click("#away")
            await browser.close()

    asyncio.run(scenario())


@pytest.mark.parametrize("action", ["click", "press_key"])
def test_an_untouched_field_is_not_mentioned(action):
    field = {"kind": "field", "name": "City", "states": {}, "value": "Lima", "invalid": False}
    assert describe(action, field, field, typed=None) == ""
