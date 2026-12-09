"""The fictional projects the app screenshots show, and where they live.

`ROOT` is the throwaway home directory: the app and every pcode process it
starts run with HOME, CFFIXED_USER_HOME and the XDG directories pointed there,
so the UI shows `~/acme-api` and nothing of the real machine.
"""

import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from run import DEMO_FILES  # noqa: E402 - the terminal screenshots' demo repo

ROOT = Path("/tmp/pcode-appshots")

ORDERS = '''\
"""Orders: line items, discounts and totals."""

from dataclasses import dataclass, field


@dataclass
class LineItem:
    sku: str
    price: float
    quantity: int = 1

    @property
    def amount(self) -> float:
        return self.price * self.quantity


@dataclass
class Order:
    id: int
    items: list[LineItem] = field(default_factory=list)
    discount: float = 0.0  # percent off the subtotal, 0-100
    currency: str = "USD"

    def add(self, sku: str, price: float, quantity: int = 1) -> "Order":
        self.items.append(LineItem(sku, price, quantity))
        return self


def subtotal(order: Order) -> float:
    return sum(item.amount for item in order.items)


def total(order: Order) -> float:
    """What the customer pays, after the order's discount."""
    return subtotal(order) - order.discount
'''

TEST_ORDERS = """\
import unittest

from acme.orders import Order, subtotal, total


class TotalTests(unittest.TestCase):
    def test_subtotal_sums_line_items(self):
        order = Order(1).add("mug", 10.0).add("tee", 15.0, quantity=2)
        self.assertEqual(subtotal(order), 40.0)

    def test_total_without_discount(self):
        order = Order(2).add("mug", 10.0)
        self.assertEqual(total(order), 10.0)
"""

CATALOG = '''\
"""The product catalog: what can be ordered, and for how much."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Product:
    sku: str
    name: str
    price: float


CATALOG = {
    product.sku: product
    for product in (
        Product("mug", "Enamel mug", 10.0),
        Product("tee", "Logo tee", 15.0),
        Product("cap", "Dad cap", 18.0),
        Product("tote", "Canvas tote", 12.5),
    )
}


def find(sku: str) -> Product:
    try:
        return CATALOG[sku]
    except KeyError:
        raise LookupError(f"unknown SKU {sku!r}") from None
'''

API = '''\
"""A tiny JSON API over the orders module."""

import json
from http.server import BaseHTTPRequestHandler

from acme.catalog import find
from acme.orders import Order, total

ORDERS: dict[int, Order] = {}


def create_order(payload: dict) -> Order:
    order = Order(id=len(ORDERS) + 1, discount=payload.get("discount", 0.0))
    for line in payload["items"]:
        product = find(line["sku"])
        order.add(product.sku, product.price, line.get("quantity", 1))
    ORDERS[order.id] = order
    return order


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        order = create_order(json.loads(self.rfile.read(length)))
        body = json.dumps({"id": order.id, "total": total(order)}).encode()
        self.send_response(201)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
'''

TEST_CATALOG = """\
import unittest

from acme.catalog import find


class CatalogTests(unittest.TestCase):
    def test_find_known_sku(self):
        self.assertEqual(find("mug").price, 10.0)

    def test_find_unknown_sku(self):
        with self.assertRaises(LookupError):
            find("sock")
"""

PRICING_DOC = """\
# Pricing

An order's total is its subtotal less the order's discount.

- **Subtotal**: the sum of `price * quantity` over the line items.
- **Discount**: a percentage of the subtotal, from 0 to 100.
- **Rounding**: totals are rounded to cents.
"""

README_API = """\
# acme-api

A small orders service: a product catalog, orders with line items and
discounts, and a JSON API over them.

```sh
make test     # run the test suite
make serve    # start the API on :8000
```
"""

API_FILES = {
    **DEMO_FILES,
    "README.md": README_API,
    "pyproject.toml": (
        '[project]\nname = "acme-api"\nversion = "0.3.0"\nrequires-python = ">=3.12"\n'
    ),
    "Makefile": (
        ".PHONY: test serve\n\ntest:\n\tpython3 -m unittest -v\n\n"
        "serve:\n\tpython3 -m http.server 8000\n"
    ),
    ".gitignore": "__pycache__/\n*.pyc\n.venv/\n",
    "acme/orders.py": ORDERS,
    "acme/catalog.py": CATALOG,
    "acme/api.py": API,
    "tests/__init__.py": "",
    "tests/test_orders.py": TEST_ORDERS,
    "tests/test_catalog.py": TEST_CATALOG,
    "docs/pricing.md": PRICING_DOC,
}

CART_TSX = """\
import { useCart } from "../hooks/useCart";

export function CartBadge() {
  const { items } = useCart();
  const count = items.length;
  if (count === 0) return null;
  return <span className="cart-badge">{count}</span>;
}
"""

USE_CART = """\
import { useSyncExternalStore } from "react";
import { cartStore } from "../store/cart";

export function useCart() {
  const items = useSyncExternalStore(cartStore.subscribe, cartStore.snapshot);
  return { items, add: cartStore.add, remove: cartStore.remove };
}
"""

CART_STORE = """\
export type CartLine = { sku: string; quantity: number };

let lines: CartLine[] = [];
const listeners = new Set<() => void>();

export const cartStore = {
  subscribe(listener: () => void) {
    listeners.add(listener);
    return () => listeners.delete(listener);
  },
  snapshot: () => lines,
  add(sku: string) {
    const line = lines.find((line) => line.sku === sku);
    lines = line
      ? lines.map((l) => (l === line ? { ...l, quantity: l.quantity + 1 } : l))
      : [...lines, { sku, quantity: 1 }];
    listeners.forEach((notify) => notify());
  },
  remove(sku: string) {
    lines = lines.filter((line) => line.sku !== sku);
    listeners.forEach((notify) => notify());
  },
};
"""

WEB_FILES = {
    "README.md": "# acme-web\n\nThe Acme storefront: a small React app over acme-api.\n",
    "package.json": (
        '{\n  "name": "acme-web",\n  "version": "0.8.2",\n  "private": true,\n'
        '  "scripts": {\n    "dev": "vite",\n    "build": "vite build",\n    "test": "vitest run"\n'
        "  }\n}\n"
    ),
    "src/App.tsx": (
        'import { CartBadge } from "./components/CartBadge";\n'
        'import { ProductGrid } from "./components/ProductGrid";\n\n'
        "export function App() {\n  return (\n    <main>\n      <header>\n"
        "        <h1>Acme Supply</h1>\n        <CartBadge />\n      </header>\n"
        "      <ProductGrid />\n    </main>\n  );\n}\n"
    ),
    "src/components/CartBadge.tsx": CART_TSX,
    "src/components/ProductGrid.tsx": (
        'import { useCart } from "../hooks/useCart";\n'
        'import { products } from "../data/products";\n\n'
        "export function ProductGrid() {\n  const { add } = useCart();\n  return (\n"
        '    <ul className="grid">\n      {products.map((product) => (\n'
        "        <li key={product.sku}>\n          <h2>{product.name}</h2>\n"
        "          <button onClick={() => add(product.sku)}>Add to cart</button>\n"
        "        </li>\n      ))}\n    </ul>\n  );\n}\n"
    ),
    "src/hooks/useCart.ts": USE_CART,
    "src/store/cart.ts": CART_STORE,
    "src/data/products.ts": (
        "export const products = [\n"
        '  { sku: "mug", name: "Enamel mug", price: 10 },\n'
        '  { sku: "tee", name: "Logo tee", price: 15 },\n'
        '  { sku: "cap", name: "Dad cap", price: 18 },\n];\n'
    ),
    "src/styles.css": (
        ":root { color-scheme: light; --accent: #2f6fed; }\n"
        ".cart-badge { background: var(--accent); color: white; border-radius: 999px; }\n"
    ),
}

INFRA_FILES = {
    "README.md": "# acme-infra\n\nCI, containers and deploy scripts for the Acme services.\n",
    "ci/pipeline.yml": (
        "stages: [lint, test, build]\n\nlint:\n  stage: lint\n  script: make lint\n\n"
        "test:\n  stage: test\n  script: make test\n\n"
        "build:\n  stage: build\n  script: docker build -t acme-api .\n"
    ),
    "docker/Dockerfile": (
        "FROM python:3.12-slim\nWORKDIR /app\nCOPY . .\n"
        'CMD ["python3", "-m", "http.server", "8000"]\n'
    ),
    "scripts/deploy.sh": '#!/bin/sh\nset -eu\necho "Deploying $1 to staging"\n',
    "Makefile": ".PHONY: lint test\n\nlint:\n\t@echo lint ok\n\ntest:\n\t@echo tests ok\n",
}

PROJECTS = {"acme-api": API_FILES, "acme-web": WEB_FILES, "acme-infra": INFRA_FILES}

# The page the inspector's Browser tab shows, served from ROOT/site.
SITE_INDEX = """\
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Acme Supply · Orders</title>
<style>
  body { margin: 0; font: 15px/1.5 -apple-system, system-ui, sans-serif; color: #1c2430;
         background: #f5f7fb; }
  header { background: #16213a; color: white; padding: 18px 32px; display: flex;
           justify-content: space-between; align-items: center; }
  header b { font-size: 18px; letter-spacing: .2px; }
  header span { opacity: .7; font-size: 13px; }
  main { max-width: 760px; margin: 28px auto; padding: 0 24px; }
  h1 { font-size: 24px; margin: 0 0 4px; }
  p.lead { color: #5b6677; margin: 0 0 20px; }
  .cards { display: grid; grid-template-columns: repeat(3, 1fr); gap: 14px; margin-bottom: 22px; }
  .card { background: white; border-radius: 12px; padding: 14px 16px;
          box-shadow: 0 1px 2px rgba(20, 30, 50, .08); }
  .card small { color: #7a8596; display: block; }
  .card strong { font-size: 22px; }
  table { width: 100%; border-collapse: collapse; background: white; border-radius: 12px;
          overflow: hidden; box-shadow: 0 1px 2px rgba(20, 30, 50, .08); }
  th, td { text-align: left; padding: 10px 16px; border-bottom: 1px solid #eef1f6; }
  th { font-size: 12px; text-transform: uppercase; letter-spacing: .6px; color: #7a8596; }
  td.num { text-align: right; font-variant-numeric: tabular-nums; }
  .pill { background: #e6f4ea; color: #1e7b3c; border-radius: 999px; padding: 2px 10px;
          font-size: 12px; }
  .pill.off { background: #fdf0d9; color: #9a6400; }
  button { background: #2f6fed; color: white; border: 0; border-radius: 8px; padding: 9px 16px;
           font: inherit; margin-top: 18px; }
</style>
</head>
<body>
<header><b>Acme Supply</b><span>Orders dashboard · staging</span></header>
<main>
  <h1>Orders</h1>
  <p class="lead">Totals are computed by <code>acme.orders.total()</code>.</p>
  <div class="cards">
    <div class="card"><small>Orders today</small><strong>128</strong></div>
    <div class="card"><small>Revenue</small><strong>$4,312.50</strong></div>
    <div class="card"><small>With a discount</small><strong>37</strong></div>
  </div>
  <table>
    <tr><th>Order</th><th>Items</th><th>Discount</th><th class="num">Total</th><th>Status</th></tr>
    <tr><td>#1042</td><td>Enamel mug, Logo tee × 2</td><td>25%</td><td class="num">$30.00</td>
        <td><span class="pill">Paid</span></td></tr>
    <tr><td>#1041</td><td>Dad cap</td><td>—</td><td class="num">$18.00</td>
        <td><span class="pill">Paid</span></td></tr>
    <tr><td>#1040</td><td>Canvas tote × 4</td><td>10%</td><td class="num">$45.00</td>
        <td><span class="pill off">Pending</span></td></tr>
    <tr><td>#1039</td><td>Logo tee</td><td>—</td><td class="num">$15.00</td>
        <td><span class="pill">Paid</span></td></tr>
  </table>
  <button>New order</button>
</main>
</body>
</html>
"""


def git(path: Path, *args: str) -> None:
    identity = ["-c", "user.name=Demo", "-c", "user.email=demo@example.com"]
    subprocess.run(["git", "-C", str(path), *identity, *args], check=True, capture_output=True)


def write_project(path: Path, files: dict[str, str]) -> None:
    for name, content in files.items():
        file = path / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)
    git(path, "init", "-q", "-b", "main")
    git(path, "add", ".")
    git(path, "commit", "-q", "-m", "Initial commit")


def reset_project(path: Path) -> None:
    """Drop whatever a scripted turn changed, so the next one starts clean."""
    git(path, "reset", "-q", "--hard")
    git(path, "clean", "-qfd")


def build() -> None:
    """Create ROOT's projects and the demo web page. ROOT must not exist yet."""
    for name, files in PROJECTS.items():
        write_project(ROOT / name, files)
    site = ROOT / "site"
    site.mkdir(parents=True)
    (site / "index.html").write_text(SITE_INDEX)
