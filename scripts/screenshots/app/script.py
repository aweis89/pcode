"""What the scripted model says in the app screenshots.

`TURNS` maps a distinctive substring of a prompt to the model's responses for
that turn (the format `scripts/screenshots/scene.py` documents), `TITLES` maps
the same kind of substring to the session's sidebar title. A delegated worker's
prompt is its `task`, so a worker's key must not occur in its parent's prompt.
"""

import asyncio
import json
import os

from pydantic_ai.models.function import DeltaThinkingPart, DeltaToolCall
from scene import Call, ScriptedModel, Think, _latest_prompt

# Holds a command (and so its turn) open while shots are taken.
HOLD = "; sleep 900"
TITLE_REQUEST = "First message from the user:"


def plan(steps: list[tuple[str, str]], done: int) -> Call:
    """The whole plan with `done` steps completed and the next one in progress."""

    def status(index: int) -> str:
        return "completed" if index < done else "in_progress" if index == done else "pending"

    items = [
        {"id": f"s{index}", "content": text, "active_form": active, "status": status(index)}
        for index, (text, active) in enumerate(steps)
    ]
    return Call("write_plan", items=items)


# --- acme-api: the hero session -------------------------------------------

FIX_PROMPT = (
    "Orders with a 25% discount come out wrong: a $40 order totals $15 instead of $30. "
    "Fix it and add tests."
)
FIX_STEPS = [
    ("Reproduce the wrong total", "Reproducing the wrong total"),
    ("Apply the discount as a percentage", "Applying the discount as a percentage"),
    ("Add tests for 0%, 25% and 100%", "Adding discount tests"),
    ("Run the test suite", "Running the test suite"),
]
REPRO = (
    "python3 -c 'from acme.orders import Order, total; "
    'print(total(Order(1, discount=25).add("mug", 10.0).add("tee", 15.0, 2)))\''
)
FIX_OLD = "    return subtotal(order) - order.discount\n"
FIX_NEW = (
    "    discounted = subtotal(order) * (1 - order.discount / 100)\n"
    "    return round(discounted, 2)\n"
)
TEST_OLD = (
    '        order = Order(2).add("mug", 10.0)\n        self.assertEqual(total(order), 10.0)\n'
)
TEST_NEW = (
    TEST_OLD
    + "\n"
    + "    def test_total_applies_percentage_discount(self):\n"
    + '        order = Order(3, discount=25).add("mug", 10.0).add("tee", 15.0, quantity=2)\n'
    + "        self.assertEqual(total(order), 30.0)\n"
    + "\n"
    + "    def test_full_discount_is_free(self):\n"
    + '        order = Order(4, discount=100).add("cap", 18.0)\n'
    + "        self.assertEqual(total(order), 0.0)\n"
)
FIX_ANSWER = """\
Fixed. `total()` treated `discount` as a flat amount, so 25 meant "$25 off" \
instead of "25% off".

**What changed**

- `acme/orders.py`: the discount is now a percentage of the subtotal, and the \
result is rounded to cents.
- `tests/test_orders.py`: two new cases, a 25% discount and a 100% discount.

```python
def total(order: Order) -> float:
    discounted = subtotal(order) * (1 - order.discount / 100)
    return round(discounted, 2)
```

The $40 order now totals **$30.00**, and all 6 tests pass. `docs/pricing.md` \
already describes the discount as a percentage, so it needed no change.
"""

README_PROMPT = "Note the rounding rule in the README too, then run the whole suite once more."
README_STEPS = [
    ("Document rounding in the README", "Documenting rounding in the README"),
    ("Run the whole suite", "Running the whole suite"),
    ("Summarize the change", "Summarizing the change"),
]
README_OLD = "discounts, and a JSON API over them.\n"
README_NEW = (
    "discounts, and a JSON API over them. A discount is a percentage of the\n"
    "subtotal, and totals are rounded to cents.\n"
)

# --- acme-api: a running session with sub-agents ---------------------------

CSV_PROMPT = "Add a CSV export for orders, with tests, and have it reviewed before we merge."
CSV_STEPS = [
    ("Design the export columns", "Designing the export columns"),
    ("Write acme/export.py", "Writing acme/export.py"),
    ("Add export tests", "Adding export tests"),
    ("Review with two sub-agents", "Reviewing with two sub-agents"),
    ("Address review findings", "Addressing review findings"),
]
EXPORT_PY = '''\
"""Export orders as CSV, one row per line item."""

import csv
import io

from acme.orders import Order, total

COLUMNS = ("order_id", "sku", "quantity", "price", "order_total", "currency")


def to_csv(orders: list[Order]) -> str:
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow(COLUMNS)
    for order in orders:
        for item in order.items:
            writer.writerow(
                (order.id, item.sku, item.quantity, item.price, total(order), order.currency)
            )
    return out.getvalue()
'''
TEST_EXPORT = """\
import unittest

from acme.export import COLUMNS, to_csv
from acme.orders import Order


class ExportTests(unittest.TestCase):
    def test_header_row(self):
        self.assertEqual(to_csv([]).strip(), ",".join(COLUMNS))

    def test_one_row_per_line_item(self):
        order = Order(7).add("mug", 10.0).add("tee", 15.0, quantity=2)
        self.assertEqual(len(to_csv([order]).splitlines()), 3)
"""
QUOTING_TASK = (
    "Check acme/export.py for CSV quoting problems: commas, quotes and newlines in a SKU. "
    "Report what breaks; do not edit files."
)
COVERAGE_TASK = (
    "Look at tests/test_export.py and list the export cases that have no test yet. "
    "Do not edit files."
)
QUOTING_STEPS = [
    ("Read acme/export.py", "Reading acme/export.py"),
    ("Try SKUs with commas and quotes", "Trying SKUs with commas and quotes"),
    ("Report findings", "Reporting findings"),
]
COVERAGE_STEPS = [
    ("Read tests/test_export.py", "Reading tests/test_export.py"),
    ("Run the export tests", "Running the export tests"),
    ("List missing cases", "Listing missing cases"),
]
QUOTING_CMD = (
    "python3 -u -c 'import time; from acme.export import to_csv; from acme.orders import Order; "
    'print(to_csv([Order(1).add("mug, large", 10.0)]), flush=True); time.sleep(900)\''
)
WATCH_CMD = (
    "python3 -u -c 'import time; "
    'print("Watching acme/export.py and tests/test_export.py..."); '
    'print("test_header_row (tests.test_export.ExportTests) ... ok"); '
    'print("test_one_row_per_line_item (tests.test_export.ExportTests) ... ok"); '
    'print("Ran 2 tests in 0.002s — waiting for changes...", flush=True); '
    "time.sleep(900)'"
)
COVERAGE_ANSWER = """\
Three cases in `acme/export.py` have no test yet:

- **Quoted SKUs**: commas, quotes or newlines inside `item.sku`
- **Discounted orders**: verifying `order_total` reflects the percentage discount
- **Empty order**: an `Order` with zero line items emits no rows
"""

# --- acme-api: older sessions ----------------------------------------------

TOTALS_PROMPT = "How does total() work out what an order costs? Walk me through it."
TOTALS_ANSWER = """\
An order's total is computed in two small steps in `acme/orders.py`:

1. **Subtotal.** `subtotal()` sums `price * quantity` over the order's line \
items (`LineItem.amount`).
2. **Discount.** `total()` takes that subtotal and applies the order's \
`discount`.

```python
def subtotal(order: Order) -> float:
    return sum(item.amount for item in order.items)
```

| Order | Subtotal | Discount | Total |
| --- | --- | --- | --- |
| mug + 2 tees | $40.00 | 0% | $40.00 |
| mug + 2 tees | $40.00 | 25% | $30.00 |

The API layer (`acme/api.py`) never does its own arithmetic: `create_order()` \
builds an `Order` from the catalog prices and reports `total(order)`.
"""

FLAKY_PROMPT = "test_total_rounding fails about one run in ten on CI. Find out why."
FLAKY_ANSWER = """\
Found it. The test isn't flaky in the usual sense: it depends on **float \
rounding**, and the CI matrix runs it with randomized order amounts.

- `0.1 + 0.2` style sums give totals like `30.000000000000004`.
- The assertion compares with `==`, so about one seed in ten lands on a value \
that doesn't round-trip.

Two ways out:

1. Round in `total()` (one line, keeps `float`).
2. Compare with `assertAlmostEqual(..., places=2)` in the test.

I'd take the first: callers get clean cents everywhere, not only in tests. \
Want me to make the change?
"""

PY314_PROMPT = "Upgrade the project to Python 3.14 and check nothing breaks."
PY314_STEPS = [
    ("Bump requires-python", "Bumping requires-python"),
    ("Run the tests on 3.14", "Running the tests on 3.14"),
]
PY314_ANSWER = """\
`pyproject.toml` now requires Python 3.14, and the suite passes unchanged.

Nothing in `acme/` used a removed API. One thing to do by hand: bump the base \
image in `acme-infra/docker/Dockerfile` from `python:3.12-slim` when you deploy.
"""

# --- acme-web ----------------------------------------------------------------

BADGE_PROMPT = "The cart badge shows the wrong count when I add the same product twice."
BADGE_OLD = "  const count = items.length;\n"
BADGE_NEW = "  const count = items.reduce((sum, line) => sum + line.quantity, 0);\n"
BADGE_ANSWER = """\
The badge counted cart *lines*, not items. Adding the same product twice bumps \
one line's `quantity`, so `items.length` stayed at 1.

`CartBadge.tsx` now sums the quantities instead.
"""

HISTORY_PROMPT = "Plan an order history page: what components and API calls do we need?"
HISTORY_ANSWER = """\
Here's a plan for an order history page that fits the app as it is.

**Components**

- `OrderHistory`: the page; fetches and lists orders, newest first.
- `OrderRow`: one order (number, date, item summary, total, status pill).
- `EmptyState`: shown before the first order.

**API**

- `GET /orders?cursor=`: paginated list. acme-api has `POST /orders` only, so \
this endpoint is new.

**State**

Keep it out of `cartStore`; a `useOrders()` hook with its own cache is enough.
"""

DARK_PROMPT = "Add a dark mode toggle to the header."
DARK_ANSWER = """\
Added a toggle that flips `color-scheme` on `:root` and remembers the choice \
in `localStorage`. `styles.css` now defines the palette as variables for both \
schemes.
"""

# --- acme-infra --------------------------------------------------------------

CI_PROMPT = "CI takes 14 minutes. Where does the time go and what can we cut?"
CI_ANSWER = """\
Most of the 14 minutes is the `build` stage rebuilding the image from scratch.

| Stage | Time | Fix |
| --- | --- | --- |
| lint | 0:40 | fine as is |
| test | 2:10 | run in parallel with lint |
| build | 11:05 | cache the pip layer, copy sources last |

Reordering the `Dockerfile` so dependencies install before `COPY . .` should \
bring a typical run to about **4 minutes**.
"""

DEPLOY_PROMPT = "Make deploy.sh refuse to run without a target environment."
DEPLOY_OLD = 'echo "Deploying $1 to staging"\n'
DEPLOY_NEW = 'target="${1:?usage: deploy.sh <staging|production>}"\necho "Deploying to $target"\n'
DEPLOY_ANSWER = "`deploy.sh` now exits with a usage message when called with no target."

RENAME_PROMPT = "Rename the package from acme to acme_api everywhere."
RENAME_ANSWER = "Listed the 9 imports that would change. Say the word and I'll apply the rename."

BTW_PROMPT = "Why round to cents instead of using Decimal?"
BTW_ANSWER = """\
`round(..., 2)` keeps `Order` and its callers on plain `float`, so the JSON \
API and the tests don't change.

Move to `Decimal` (or integer cents) when you add:

- **Tax or multi-currency totals**, where float drift compounds
- **Invoices or ledger exports** that must be exact

For one subtotal and one percentage, rounding at the boundary is enough.
"""

# --- Conductor ---------------------------------------------------------------
# The Conductor's quick actions send fixed prompts (Conductor.swift):
# "Summarize my Inbox across my projects ..." and "... for <project> ...".

INBOX_ALL = """\
Four sessions have something for you. Here's where each one stands.

**Needs you**

- **Debug flaky total test** (acme-api): found the cause, float rounding in \
`total()`. It's waiting on your pick between rounding in the function and \
`assertAlmostEqual` in the test.
- **Fix cart badge count** (acme-web): the fix is in `CartBadge.tsx` but \
nothing is committed yet.

**Not actually done**

- **Add CSV export** (acme-api): code and tests are written, and two sub-agents \
are still wrapping up review checks before merge.

**Ready to mark read/done**

- **Fix percentage discounts** (acme-api): fix and tests landed, 6 tests pass.

Want me to mark the last one done and open the flaky-test session for you?
"""

INBOX_API = """\
acme-api has three sessions worth a look.

**Needs you**

- **Debug flaky total test**: the cause is float rounding in `total()`. It \
asks whether to round in the function or loosen the assertion.

**Not actually done**

- **Add CSV export**: code and tests are in; two sub-agents are wrapping up \
review checks on CSV quoting and missing test cases.

**Ready to mark read/done**

- **Fix percentage discounts**: the discount is now a percentage, with tests \
for 25% and 100%. All 6 tests pass.

The Backlog has 3 unstarted tasks; the next one up is *Add pagination to \
GET /orders*. Shall I mark the discount fix done?
"""

# --- usage meters -------------------------------------------------------------

HOUR, DAY = 3600, 86400
# What `pcode --usage-json PROVIDER` answers (launcher.py), in the shape
# `pcode.usage.usage_summary` returns. `reset_in` is seconds from now. Every
# number here is made up.
USAGE = {
    "claude": {
        "provider": "claude",
        "email": "dev@acme.example",
        "windows": [
            {
                "key": "5h",
                "label": "5h",
                "used_percent": 34,
                "reset_in": 2 * HOUR + 14 * 60,
            },
            {
                "key": "weekly",
                "label": "wk",
                "used_percent": 21,
                "reset_in": 4 * DAY + 6 * HOUR,
            },
        ],
    },
    "openai-codex": {
        "provider": "openai-codex",
        "email": "dev@acme.example",
        "windows": [
            {
                "key": "5h",
                "label": "5h",
                "used_percent": 9,
                "reset_in": 3 * HOUR + 40 * 60,
            },
            {
                "key": "weekly",
                "label": "wk",
                "used_percent": 16,
                "reset_in": 5 * DAY + 2 * HOUR,
            },
        ],
    },
    "antigravity": {
        "provider": "antigravity",
        "email": "dev@acme.example",
        "windows": [
            {"key": "5h", "label": "5h", "used_percent": 12, "reset_in": 4 * HOUR + 5 * 60},
            {"key": "weekly", "label": "wk", "used_percent": 7, "reset_in": 6 * DAY + 3 * HOUR},
        ],
        "groups": [
            {
                "name": "Gemini models",
                "windows": [
                    {"key": "5h", "label": "5h", "used_percent": 12, "reset_in": 4 * HOUR + 5 * 60},
                    {
                        "key": "weekly",
                        "label": "wk",
                        "used_percent": 7,
                        "reset_in": 6 * DAY + 3 * HOUR,
                    },
                ],
            },
            {
                "name": "Claude and GPT models",
                "windows": [
                    {"key": "5h", "label": "5h", "used_percent": 3, "reset_in": 4 * HOUR + 5 * 60},
                ],
            },
        ],
    },
}

# --- acme-shop: a Mac app tested on the GUI Sandbox (sandbox_demo.py) ------

SANDBOX_PROMPT = "SAVE25 takes too much off at checkout. Fix it and show me before and after."
SANDBOX_MEDIA = "~/.local/state/pcode/recordings"
SANDBOX_FIX = (
    "    var saved: Double { discount }\n",
    "    var saved: Double { subtotal * discount / 100 }\n",
)
_SHOP = "build/Acme Checkout.app"
_USE_CODE = [
    Call("gui_click", x=130, y=203),
    Call("gui_type", text="SAVE25"),
    Call("gui_click", x=274, y=203),
]


def sandbox_answer(media: str) -> str:
    return f"""\
Fixed. **SAVE25** now takes 25% off, so the $40.00 order comes to **$30.00**. It was taking \
off 25 dollars, which left $15.00.

```compare
Before: {media}/before.png
After: {media}/after.png
```

Here is the fixed checkout, used the way a customer would:

![Entering SAVE25 at checkout, and the total going from $40 to $30]({media}/checkout.mp4)

The change is one line in `Checkout.swift`. I tested both versions on the virtual display, so \
nothing opened on your screen.
"""


def sandbox_turn(media: str) -> list[list]:
    return [
        [
            Think("Read how the discount is worked out, then see it happen in the app."),
            Call("load_capability", id="ext.gui_sandbox"),
            Call("read_file", path="Checkout.swift", limit=24),
        ],
        [Call("shell", command="make build")],
        [Call("gui_launch", app_path_or_bundle=_SHOP)],
        _USE_CODE,
        [Call("gui_screenshot", close_up=True)],
        [
            Think("$15.00: 25 came off as dollars, not as a percentage of the subtotal."),
            Call(
                "edit_file", path="Checkout.swift", old_text=SANDBOX_FIX[0], new_text=SANDBOX_FIX[1]
            ),
        ],
        [Call("gui_close"), Call("shell", command="make build")],
        [Call("gui_launch", app_path_or_bundle=_SHOP), Call("gui_record", action="start")],
        _USE_CODE,
        [Call("gui_record", action="stop"), Call("gui_close")],
        [sandbox_answer(media)],
    ]


TURNS: dict[str, list[list]] = {
    SANDBOX_PROMPT: sandbox_turn(os.path.expanduser(SANDBOX_MEDIA)),
    "25% discount come out wrong": [
        [
            Think(
                "A $40 order at 25% off should be $30. Getting $15 means 25 was "
                "subtracted as dollars. Reproduce first, then look at total()."
            ),
            plan(FIX_STEPS, 0),
        ],
        [
            Call("shell", command=REPRO, purpose="reproducing the wrong total"),
            Call("read_file", path="acme/orders.py"),
            Call("grep", pattern="discount", path="acme"),
            Call("read_file", path="tests/test_orders.py"),
        ],
        [
            "Reproduced: the order totals `15.0`. `total()` subtracts `order.discount` "
            "as a flat amount, but the field is documented as a percentage.",
            plan(FIX_STEPS, 1),
            Call("edit_file", path="acme/orders.py", old_text=FIX_OLD, new_text=FIX_NEW),
        ],
        [
            plan(FIX_STEPS, 2),
            Call("edit_file", path="tests/test_orders.py", old_text=TEST_OLD, new_text=TEST_NEW),
        ],
        [
            plan(FIX_STEPS, 3),
            Call("shell", command="python3 -m unittest -v", purpose="running the test suite"),
        ],
        [plan(FIX_STEPS, 4)],
        [FIX_ANSWER],
    ],
    "rounding rule in the README": [
        [plan(README_STEPS, 0)],
        [Call("read_file", path="README.md")],
        [
            Call("edit_file", path="README.md", old_text=README_OLD, new_text=README_NEW),
            plan(README_STEPS, 1),
        ],
        [
            Call(
                "shell",
                command="python3 -m unittest -v" + HOLD,
                purpose="running the whole suite",
            )
        ],
    ],
    "Add a CSV export": [
        [plan(CSV_STEPS, 0)],
        [Call("read_file", path="acme/orders.py")],
        [
            "One row per line item, with the order's total repeated on each row, so a "
            "spreadsheet can filter by SKU without a join.",
            plan(CSV_STEPS, 1),
            Call("write_file", path="acme/export.py", content=EXPORT_PY),
        ],
        [plan(CSV_STEPS, 2), Call("write_file", path="tests/test_export.py", content=TEST_EXPORT)],
        [
            Call("shell", command="python3 -m unittest -v", purpose="running the test suite"),
            Call("shell", command=WATCH_CMD, background=True, purpose="watching export tests"),
        ],
        [
            "The export works and its tests pass. Two sub-agents are reviewing it in "
            "parallel before I call it done.",
            plan(CSV_STEPS, 3),
            Call(
                "delegate_task",
                agent_name="worker",
                task=QUOTING_TASK,
                purpose="checking CSV quoting",
                model="antigravity:gemini-4-neon",
            ),
            Call(
                "delegate_task",
                agent_name="worker",
                task=COVERAGE_TASK,
                purpose="finding untested cases",
                model="openai-codex:gpt-6.2-sol",
            ),
        ],
    ],
    "CSV quoting problems": [
        [plan(QUOTING_STEPS, 0)],
        [Call("read_file", path="acme/export.py")],
        [plan(QUOTING_STEPS, 1)],
        [Call("shell", command=QUOTING_CMD, purpose="trying a SKU with a comma")],
    ],
    "export cases that have no test": [
        [plan(COVERAGE_STEPS, 0)],
        [Call("read_file", path="tests/test_export.py")],
        [plan(COVERAGE_STEPS, 1)],
        [
            Call(
                "shell",
                command="python3 -m unittest tests.test_export -v",
                purpose="running the export tests",
            )
        ],
        [plan(COVERAGE_STEPS, 2)],
        [COVERAGE_ANSWER],
    ],
    "How does total() work out": [
        [Call("read_file", path="acme/orders.py"), Call("grep", pattern="total\\(", path="acme")],
        [TOTALS_ANSWER],
    ],
    "test_total_rounding fails": [
        [
            Call("read_file", path="tests/test_orders.py"),
            Call("shell", command='python3 -c "print(0.1 + 0.2, 10.0 * 3 * 0.75)"'),
            Call("grep", pattern="round", path="."),
        ],
        [FLAKY_ANSWER],
    ],
    "Upgrade the project to Python 3.14": [
        [plan(PY314_STEPS, 0), Call("read_file", path="pyproject.toml")],
        [
            Call(
                "edit_file",
                path="pyproject.toml",
                old_text='requires-python = ">=3.12"',
                new_text='requires-python = ">=3.14"',
            ),
            plan(PY314_STEPS, 1),
        ],
        [Call("shell", command="python3 -m unittest", purpose="running the tests")],
        [plan(PY314_STEPS, 2)],
        [PY314_ANSWER],
    ],
    "Rename the package from acme": [
        [Call("grep", pattern="from acme|import acme", path=".")],
        [RENAME_ANSWER],
    ],
    "cart badge shows the wrong count": [
        [
            Call("read_file", path="src/components/CartBadge.tsx"),
            Call("read_file", path="src/store/cart.ts"),
        ],
        [
            Call(
                "edit_file",
                path="src/components/CartBadge.tsx",
                old_text=BADGE_OLD,
                new_text=BADGE_NEW,
            )
        ],
        [BADGE_ANSWER],
    ],
    "Plan an order history page": [
        [Call("list_files", path="src"), Call("read_file", path="src/App.tsx")],
        [HISTORY_ANSWER],
    ],
    "Add a dark mode toggle": [
        [Call("read_file", path="src/styles.css"), Call("read_file", path="src/App.tsx")],
        [DARK_ANSWER],
    ],
    "CI takes 14 minutes": [
        [
            Call("read_file", path="ci/pipeline.yml"),
            Call("read_file", path="docker/Dockerfile"),
        ],
        [CI_ANSWER],
    ],
    "deploy.sh refuse to run": [
        [Call("read_file", path="scripts/deploy.sh")],
        [
            Call(
                "edit_file",
                path="scripts/deploy.sh",
                old_text=DEPLOY_OLD,
                new_text=DEPLOY_NEW,
            )
        ],
        [DEPLOY_ANSWER],
    ],
    "Why round to cents": [[BTW_ANSWER]],
    "Inbox across my projects": [[Call("list_workspace_sessions")], [INBOX_ALL]],
    "Inbox for acme-api": [
        [Call("list_workspace_sessions", project="acme-api"), Call("list_tasks")],
        [INBOX_API],
    ],
}

TITLES = {
    SANDBOX_PROMPT: "Fix the SAVE25 discount",
    "25% discount come out wrong": "Fix percentage discounts",
    "Add a CSV export": "Add CSV export",
    "How does total() work out": "How order totals work",
    "test_total_rounding fails": "Debug flaky total test",
    "Upgrade the project to Python 3.14": "Upgrade to Python 3.14",
    "Rename the package from acme": "Rename package to acme_api",
    "cart badge shows the wrong count": "Fix cart badge count",
    "Plan an order history page": "Plan order history page",
    "Add a dark mode toggle": "Add dark mode toggle",
    "CI takes 14 minutes": "Speed up CI pipeline",
    "deploy.sh refuse to run": "Require a deploy target",
    "Summarize my Inbox": "Inbox summary",
}


def demo_model(turns: dict[str, list[list]], titles: dict[str, str], *, profile=None):
    """`scene.scripted_model`, which also names sessions: pcode asks the session's
    model for a title beside the first turn, and "Done." would be every title.
    """
    delay = float(os.environ.get("PCODE_DEMO_DELAY", "0.08"))
    call_ids = iter(range(1, 1_000_000))

    async def stream(messages, info):
        prompt, index = _latest_prompt(messages)
        if prompt.startswith(TITLE_REQUEST):
            yield next((title for key, title in titles.items() if key in prompt), "Demo session")
            return
        responses = next((r for key, r in turns.items() if key in prompt), [])
        parts = responses[index] if index < len(responses) else ["Done."]
        for position, part in enumerate(parts):
            await asyncio.sleep(delay)
            if isinstance(part, Think):
                yield {position: DeltaThinkingPart(content=part.text)}
            elif isinstance(part, Call):
                yield {
                    position: DeltaToolCall(
                        name=part.tool,
                        json_args=json.dumps(part.args),
                        tool_call_id=f"call_{os.getpid()}_{next(call_ids)}",
                    )
                }
            else:
                for start in range(0, len(part), 24):
                    await asyncio.sleep(delay / 4)
                    yield part[start : start + 24]

    return ScriptedModel(stream_function=stream, model_name="scripted", profile=profile)
