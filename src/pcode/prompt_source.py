"""Prompt provenance shared by live UI events and journal records."""

import re
from typing import Literal


def linked_source(kind: Literal["side", "conductor"], identity: str | None) -> str:
    """Keep the legacy label alone when there is no safe thread or session ID."""
    if not identity or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", identity):
        return kind
    return f"{kind}:{identity}"


def normalize_source(source: str) -> str:
    """Validate incoming host RPC sources before queueing or persisting them."""
    kind, separator, identity = source.partition(":")
    if separator and kind in ("side", "conductor"):
        return linked_source(kind, identity)
    return source


def source_kind(source: str) -> str:
    """Only side and cross-session prompts support a backlink suffix."""
    kind, _, _ = source.partition(":")
    return kind if kind in ("side", "conductor") else source
