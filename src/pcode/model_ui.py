"""The `/model` pick list: rows for the models on offer, and the custom IDs it takes."""

import re
from collections.abc import Iterable

from pcode.models import PROVIDERS
from pcode.pick_ui import PickItem

TITLE = "Choose model"
HEADER = "Type provider:model-id for a custom model."
EMPTY = "No matches. Try another filter or provider:model-id."


def model_items(
    models: Iterable[str], current: str | None = None, auto: dict[str, str] | None = None
) -> list[PickItem]:
    """One row per model, matched by its id or by the provider's name and the model's.

    So `anth opus` and `anthopus` both find anthropic:claude-opus-5. `auto` is
    what Auto would choose now (`auto_model.preview`), for its row.
    """
    from pcode.accounts import parse_model_spec
    from pcode.auto_model import is_auto
    from pcode.fallback_chains import is_chain_spec
    from pcode.teams import is_team_spec, list_teams, parse_team_name

    teams = None
    items = []
    for model in models:
        if is_auto(model):
            now = f"Now {auto['model']}. {auto['reason']}" if auto else ""
            items.append(
                PickItem(
                    model,
                    "Auto · picks by remaining budget",
                    detail=now,
                    marker="current" if model == current else "",
                    search=f"{model}\nauto best available budget",
                )
            )
            continue
        if is_team_spec(model):
            if teams is None:
                teams = list_teams()
            name = parse_team_name(model) or ""
            team = teams.get(name)
            detail = f"{team.lead} → {team.worker}" if team is not None else ""
            extra = f"\n{team.lead} {team.worker}" if team is not None else ""
            items.append(
                PickItem(
                    model,
                    f"Team · {name}",
                    detail=detail,
                    marker="current" if model == current else "",
                    search=f"{model}\nteam {name}{extra}",
                )
            )
            continue
        if is_chain_spec(model):
            name = model.removeprefix("chain:")
            items.append(
                PickItem(
                    model,
                    f"Chain · {name}",
                    marker="current" if model == current else "",
                    search=f"{model}\nchain {name}",
                )
            )
            continue
        parsed = parse_model_spec(model)
        if parsed.profile is not None:
            shown = PROVIDERS.get(parsed.provider, parsed.provider)
            label = f"{shown} ({parsed.profile}) · {parsed.model_id}"
            items.append(
                PickItem(
                    model,
                    label,
                    marker="current" if model == current else "",
                    search=f"{model}\n{shown} {parsed.profile} {parsed.model_id}",
                )
            )
            continue
        provider, _, name = model.partition(":")
        shown = PROVIDERS.get(provider, provider)
        items.append(
            PickItem(
                model,
                f"{shown} · {name}",
                marker="current" if model == current else "",
                search=f"{model}\n{shown} {name}",
            )
        )
    return items


def custom_pattern() -> str:
    """A typed `provider:model-id`, `provider@profile:model-id`, `chain:name`, or `team:name` row.

    Any supported provider, not only configured ones: the key may be exported
    after launch, and infer_model reports a missing key clearly.
    """
    providers = "|".join(re.escape(provider) for provider in sorted(PROVIDERS))
    return (
        rf"(?:(?:{providers})(?:@(?:[A-Za-z0-9_-]+|\*))?:[A-Za-z0-9_.:/-]+"
        r"|(?:chain|team):[A-Za-z0-9_-]+|auto)"
    )
