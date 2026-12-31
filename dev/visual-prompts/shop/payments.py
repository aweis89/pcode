"""Charges cards through the payment provider."""

import os

import httpx


def charge(customer_id: int, amount: int) -> bool:
    answer = httpx.post(
        os.environ["PAYMENTS_URL"] + "/charges", json={"customer": customer_id, "amount": amount}
    )
    return answer.status_code == 201
