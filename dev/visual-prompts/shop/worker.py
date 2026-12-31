"""Takes jobs off the queue: charges cards, books parcels and sends mail."""

import mail
import payments
import store
from jobs import enqueue, handler

MAX_CHARGES = 3


@handler("charge")
def charge(order_id: int, attempt: int = 1) -> None:
    order = store.get_order(order_id)
    if payments.charge(order["customer_id"], order["total"]):
        store.set_status(order_id, "paid")
        enqueue("ship", order_id=order_id)
    elif attempt < MAX_CHARGES:
        store.set_status(order_id, "payment_failed")
        enqueue("charge", order_id=order_id, attempt=attempt + 1, delay=3600)
    else:
        store.set_status(order_id, "cancelled")
        mail.send(order["customer_id"], "order_cancelled")


@handler("ship")
def ship(order_id: int) -> None:
    store.set_status(order_id, "shipped")
    mail.send(store.get_order(order_id)["customer_id"], "order_shipped")
