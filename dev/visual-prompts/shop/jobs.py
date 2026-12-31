"""A queue in Redis, shared by the API and the worker."""

import json
import os
import time

import redis

queue = redis.Redis.from_url(os.environ.get("REDIS_URL", "redis://localhost"))
HANDLERS = {}


def enqueue(name: str, delay: int = 0, **arguments) -> None:
    queue.zadd("jobs", {json.dumps({"name": name, **arguments}): time.time() + delay})


def handler(name: str):
    def register(function):
        HANDLERS[name] = function
        return function

    return register
