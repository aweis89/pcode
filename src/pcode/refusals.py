"""Shared guidance for rejected prompts and filtered replies."""

import json

from pydantic_ai.exceptions import ContentFilterError, ModelAPIError, ModelHTTPError

from pcode.diagnostics import error_details, strip_controls


def policy_rejection(error: ModelAPIError) -> bool:
    # Some providers reject the prompt before there's a response to filter.
    # Match specific signals, not a generic invalid prompt or a policy mention.
    code = error.provider_error_code
    message = error.message
    if isinstance(error, ModelHTTPError):
        detail = error_details(error)
        code = code or detail.get("provider_code")
        message = detail.get("provider_message", "")
    if code and code.lower() in {"content_filter", "content_policy_violation"}:
        return True
    return any(
        marker in message.lower()
        for marker in (
            "prompt was flagged as potentially violating our usage policy",
            "request was blocked by our content filtering policy",
        )
    )


def content_filter_message(error: ContentFilterError | None = None) -> str:
    """Name the refusal and its category from the response in `error.body`.

    Only `provider_details`' refusal fields are read; the rest of the body
    (the serialized response) stays in the diagnostics log.
    """
    details = None
    if error is not None:
        try:
            responses = json.loads(error.body or "")
            details = responses[0].get("provider_details")
        except Exception:  # noqa: BLE001 - describing an error must not raise (RecursionError too).
            pass
    return refusal_text(
        "The provider's content filter refused this request. Not a login or connection "
        "problem: it judged the conversation's content.",
        details if isinstance(details, dict) else None,
    )


def refusal_text(opening: str, details: dict | None) -> str:
    """`opening`, the provider's stated reason and category, and what to do next."""
    details = details or {}
    text = opening
    # The provider's own words, which pcode prints: no terminal controls.
    # Strings only, capped: anything else could be a whole provider body.
    reason, category = (
        strip_controls(value).strip()[:500] if isinstance(value, str) else ""
        for value in (details.get("refusal"), details.get("refusal_category"))
    )
    if reason or category:
        text += "\n" + (f"{category}: " if category else "") + (reason or "no reason given")
    # The classifier judges the conversation, so the same prompt again usually
    # meets the same refusal.
    return (
        text + "\nRephrase rather than resend, branch from before this turn with /tree,"
        " or switch model."
    )
