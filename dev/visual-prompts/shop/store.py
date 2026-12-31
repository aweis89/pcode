"""Orders in Postgres."""

import os

import psycopg

db = psycopg.connect(os.environ["DATABASE_URL"], row_factory=psycopg.rows.dict_row)


def create_order(customer_id: int, lines: list[dict]) -> dict:
    total = sum(line["price"] * line["quantity"] for line in lines)
    return db.execute(
        "insert into orders (customer_id, total, status) values (%s, %s, 'placed') returning *",
        (customer_id, total),
    ).fetchone()


def get_order(order_id: int) -> dict:
    return db.execute("select * from orders where id = %s", (order_id,)).fetchone()


def orders() -> list[dict]:
    return db.execute("select * from orders order by id desc").fetchall()


def set_status(order_id: int, status: str) -> None:
    db.execute("update orders set status = %s where id = %s", (status, order_id))
