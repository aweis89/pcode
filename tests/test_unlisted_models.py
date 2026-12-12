"""Released OpenAI models the locked Pydantic AI doesn't know yet run like their twin."""

import json
from typing import get_args

import pytest
from pydantic_ai.models import KnownModelName, infer_model

from pcode.agent import codex_model, openai_model, profile_model
from pcode.models import UNLISTED_OPENAI_MODELS, model_catalog, unlisted_openai_model
from pcode.preferences import openai_profile
from pcode.usage_ledger import estimate_api_cost_usd

UNLISTED = sorted(UNLISTED_OPENAI_MODELS)


@pytest.fixture
def placeholder_credentials(monkeypatch, tmp_path):
    monkeypatch.setenv("OPENAI_API_KEY", "placeholder")
    monkeypatch.delenv("PCODE_LLM_PROXY", raising=False)
    # codex_model loads the CLI's auth.json without a pcode store; never a real one.
    codex_home = tmp_path / "codex"
    codex_home.mkdir()
    tokens = {"access_token": "a", "refresh_token": "r", "account_id": "x"}
    (codex_home / "auth.json").write_text(json.dumps({"tokens": tokens}))
    monkeypatch.setenv("CODEX_HOME", str(codex_home))


def differences(model, twin) -> dict:
    ours, theirs = model.profile, twin.profile
    # Context windows come from the provider or models.dev at runtime.
    keys = (set(ours) | set(theirs)) - {"context_window"}
    return {key: ours.get(key) for key in keys if ours.get(key) != theirs.get(key)}


@pytest.mark.parametrize("name", UNLISTED)
def test_entries_are_dropped_once_the_locked_release_lists_them(name):
    known = get_args(KnownModelName.__value__)
    assert f"openai:{name}" not in known, f"Pydantic AI lists {name} now; drop its entry"


@pytest.mark.parametrize("name", UNLISTED)
def test_the_price_alias_is_dropped_once_genai_prices_lists_them(name):
    from genai_prices import Usage, calc_price

    with pytest.raises(LookupError):
        calc_price(Usage(input_tokens=1), name, provider_id="openai")


@pytest.mark.parametrize("name", UNLISTED)
def test_the_picker_offers_it_under_openai_and_codex(name, monkeypatch):
    monkeypatch.setattr("pcode.preferences.recent_providers", lambda: [])
    catalog = model_catalog({"openai", "openai-codex"})
    assert {f"openai:{name}", f"openai-codex:{name}"} <= set(catalog)


@pytest.mark.parametrize("name", UNLISTED)
def test_it_resolves_with_its_twins_profile_plus_overrides(name, placeholder_credentials):
    twin, overrides = UNLISTED_OPENAI_MODELS[name]
    assert overrides
    codex = codex_model(f"openai-codex:{name}")
    assert differences(codex, codex_model(f"openai-codex:{twin}")) == overrides
    # The Codex backend still rejects explicit cache markers.
    assert codex.profile["openai_supports_prompt_cache_breakpoints"] is False

    api = openai_model(f"openai:{name}")
    assert differences(api, infer_model(f"openai:{twin}")) == overrides
    assert openai_profile(f"openai:{name}")["openai_supports_reasoning"] is True
    assert differences(profile_model(f"openai@default:{name}"), api) == {}


@pytest.mark.parametrize("name", UNLISTED)
def test_a_named_key_profile_gets_the_profile_and_its_own_key(
    name, monkeypatch, placeholder_credentials
):
    monkeypatch.setattr("pcode.accounts.read_api_key_profile", lambda provider, profile: "k-work")
    twin, overrides = UNLISTED_OPENAI_MODELS[name]
    model = profile_model(f"openai@work:{name}")
    assert differences(model, infer_model(f"openai:{twin}")) == overrides
    assert model.client.api_key == "k-work"


@pytest.mark.parametrize("name", UNLISTED)
def test_dated_snapshots_match_but_siblings_do_not(name):
    assert unlisted_openai_model(f"{name}-2026-12-11") == UNLISTED_OPENAI_MODELS[name]
    assert unlisted_openai_model(f"{name}-mini") is None


def test_listed_models_stay_strings_for_pydantic_ai():
    assert openai_model("openai:gpt-6.2-astra") == "openai:gpt-6.2-astra"


@pytest.mark.parametrize("name", UNLISTED)
def test_it_is_priced_like_its_twin(name):
    twin, _ = UNLISTED_OPENAI_MODELS[name]
    usage = {"input_tokens": 1000, "output_tokens": 1000}
    cost = estimate_api_cost_usd(provider="openai-codex", model=name, **usage)
    assert cost is not None
    assert cost == estimate_api_cost_usd(provider="openai", model=twin, **usage)
