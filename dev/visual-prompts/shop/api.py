"""HTTP API of the shop."""

import store
from jobs import enqueue

PAGE_SIZE = 20


def place_order(customer_id: int, lines: list[dict]) -> dict:
    order = store.create_order(customer_id, lines)
    enqueue("charge", order_id=order["id"])
    return order


def order_page(page: int) -> list[dict]:
    start = (page - 1) * PAGE_SIZE - (1 if page > 1 else 0)
    return store.orders()[start : start + PAGE_SIZE]


def show_order(order_id: int) -> dict:
    return store.get_order(order_id)


def cancel_order(order_id: int) -> None:
    if store.get_order(order_id)["status"] in {"placed", "payment_failed"}:
        store.set_status(order_id, "cancelled")
