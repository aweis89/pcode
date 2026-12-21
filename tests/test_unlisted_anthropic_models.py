"""Released Claude models the locked Pydantic AI doesn't know yet run like their twin."""

from typing import get_args

import pytest
from pydantic_ai.models import KnownModelName

from pcode.agent import resolve_model
from pcode.models import UNLISTED_ANTHROPIC_MODELS, model_catalog, unlisted_anthropic_model
from pcode.preferences import ANTHROPIC_PROGRESS_UPDATES, anthropic_profile
from pcode.usage_ledger import estimate_api_cost_usd

UNLISTED = sorted(UNLISTED_ANTHROPIC_MODELS)


def differences(model, twin) -> dict:
    ours, theirs = model.profile, twin.profile
    # The entry sets the window; genai-prices supplies the twin's, or nothing.
    keys = (set(ours) | set(theirs)) - {"context_window"}
    return {key: ours.get(key) for key in keys if ours.get(key) != theirs.get(key)}


@pytest.mark.parametrize("name", UNLISTED)
def test_entries_are_dropped_once_the_locked_release_lists_them(name):
    known = get_args(KnownModelName.__value__)
    assert f"anthropic:{name}" not in known, f"Pydantic AI lists {name} now; drop its entry"


@pytest.mark.parametrize("name", UNLISTED)
def test_the_price_alias_is_dropped_once_genai_prices_lists_them(name):
    from genai_prices import Usage, calc_price

    with pytest.raises(LookupError):
        calc_price(Usage(input_tokens=1), name, provider_id="anthropic")


@pytest.mark.parametrize("name", UNLISTED)
def test_the_picker_offers_it_under_anthropic_and_claude(name, monkeypatch):
    monkeypatch.setattr("pcode.preferences.recent_providers", lambda: [])
    catalog = model_catalog({"anthropic", "claude"})
    assert {f"anthropic:{name}", f"claude:{name}"} <= set(catalog)


@pytest.mark.parametrize("provider", ["anthropic", "claude"])
@pytest.mark.parametrize("name", UNLISTED)
def test_it_resolves_with_its_twins_profile(name, provider, monkeypatch):
    pytest.importorskip("claude_agent_sdk")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "placeholder")
    twin, overrides = UNLISTED_ANTHROPIC_MODELS[name]
    model = resolve_model(f"{provider}:{name}")
    assert differences(model, resolve_model(f"{provider}:{twin}")) == {}
    assert model.profile["context_window"] == overrides["context_window"]
    assert model.profile["anthropic_binds_thinking_blocks"]


@pytest.mark.parametrize("name", UNLISTED)
def test_the_name_lookup_matches_the_resolved_profile(name):
    twin, _ = UNLISTED_ANTHROPIC_MODELS[name]
    ours, theirs = anthropic_profile(f"anthropic:{name}"), anthropic_profile(f"anthropic:{twin}")
    # The name lookup is the model-family layer; the twin layer may add API keys.
    assert {key for key, value in theirs.items() if ours.get(key) != value} == set()


@pytest.mark.parametrize("name", UNLISTED)
def test_dated_snapshots_match_but_siblings_do_not(name):
    assert unlisted_anthropic_model(f"{name}-20261221") == UNLISTED_ANTHROPIC_MODELS[name]
    assert unlisted_anthropic_model(f"{name}0") is None


@pytest.mark.parametrize("provider", ["anthropic", "claude"])
@pytest.mark.parametrize("name", UNLISTED)
def test_it_is_priced_like_its_twin(name, provider):
    twin, _ = UNLISTED_ANTHROPIC_MODELS[name]
    usage = {"input_tokens": 1000, "output_tokens": 1000}
    cost = estimate_api_cost_usd(provider=provider, model=name, **usage)
    assert cost is not None
    assert cost == estimate_api_cost_usd(provider=provider, model=twin, **usage)


@pytest.mark.parametrize("name", UNLISTED)
def test_it_writes_progress_updates(name):
    assert ANTHROPIC_PROGRESS_UPDATES.match(name)
    assert not ANTHROPIC_PROGRESS_UPDATES.match(f"{name}0")
