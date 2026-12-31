"""Sends mail through the mail provider."""

import os

import httpx


def send(customer_id: int, template: str) -> None:
    httpx.post(os.environ["MAIL_URL"] + "/send", json={"to": customer_id, "template": template})
