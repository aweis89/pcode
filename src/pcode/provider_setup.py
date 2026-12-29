"""The provider catalogue behind Pcode.app's Providers page and first-run setup.

`pcode --profile-auth providers` lists every provider a profile can connect,
what it needs and whether it has it, so the app draws the page without keeping
its own copy of the provider table. `provider-connect` checks a pasted key with
the provider before saving it in the profile's environment
(`pcode.profile_secrets`). Values arrive on stdin and are never printed.
"""

from __future__ import annotations

import json
import os
import sys
from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass

from pcode.models import ENV_PROVIDERS, PROVIDERS
from pcode.profiles import ResolvedProfile

SUBSCRIPTIONS = ("claude", "openai-codex", "antigravity", "grok")
CLOUD = ("azure", "bedrock", "bedrock-mantle", "google-cloud", "snowflake")
LOCAL = ("ollama", "vllm")
# API-key providers most people arrive with, listed ahead of the alphabet.
POPULAR = ("anthropic", "openai", "google", "openrouter", "xai", "groq", "deepseek")

LABELS = {"claude": "Claude", "openai-codex": "ChatGPT", "bedrock": "Amazon Bedrock"}
SUMMARIES = {
    "claude": "Use your Claude Pro or Max plan",
    "openai-codex": "Use your ChatGPT plan with OpenAI Codex models",
    "antigravity": "Use your Google AI Pro or Ultra plan for Gemini",
    "grok": "Use your Grok Build account",
    "anthropic": "Claude models, billed per use",
    "openai": "GPT models, billed per use",
    "google": "Gemini models with an AI Studio key",
    "openrouter": "One key for models from many providers",
    "bedrock": "Models hosted in your AWS account",
    "google-cloud": "Gemini on Vertex AI in your Google Cloud project",
    "ollama": "Models running on your own machine",
    "vllm": "Models on your own vLLM server",
}
KEY_URLS = {
    "anthropic": "https://console.anthropic.com/settings/keys",
    "openai": "https://platform.openai.com/api-keys",
    "google": "https://aistudio.google.com/apikey",
    "openrouter": "https://openrouter.ai/keys",
    "xai": "https://console.x.ai",
    "groq": "https://console.groq.com/keys",
    "deepseek": "https://platform.deepseek.com/api_keys",
    "cerebras": "https://cloud.cerebras.ai",
    "moonshotai": "https://platform.moonshot.ai/console/api-keys",
    "fireworks": "https://app.fireworks.ai/settings/users/api-keys",
    "together": "https://api.together.ai/settings/api-keys",
    "zai": "https://z.ai/manage-apikey/apikey-list",
    "ollama": "https://ollama.com/download",
}
INSTALL_URLS = {
    "antigravity": "https://antigravity.google/docs/cli/",
    "grok": "https://docs.grok.com/build",
    "google-cloud": "https://cloud.google.com/sdk/docs/install",
}
# Settings a provider accepts beyond the ones `ENV_PROVIDERS` requires.
OPTIONAL_FIELDS = {
    "bedrock": ("AWS_REGION",),
    "bedrock-mantle": ("AWS_REGION",),
    "google-cloud": ("GOOGLE_CLOUD_LOCATION",),
    "ollama": ("OLLAMA_API_KEY",),
    "vllm": ("VLLM_API_KEY",),
}
PLACEHOLDERS = {
    "AWS_REGION": "us-east-1",
    "GOOGLE_CLOUD_LOCATION": "global",
    "OLLAMA_BASE_URL": "http://localhost:11434/v1",
    "VLLM_BASE_URL": "http://localhost:8000/v1",
}
# The model new sessions start on when this provider is the first one connected.
# Others use the first model of their catalogue, or ask when they have none.
STARTER_MODELS = {
    "anthropic": "anthropic:claude-opus-latest",
    "openai": "openai:gpt-astra-latest",
    "google": "google:gemini-4-neon",
    "google-cloud": "google-cloud:gemini-4-neon",
    "xai": "xai:grok-4.7",
}
# A cheap authenticated GET per provider. Only ones seen to refuse a bad key are
# here: SambaNova's model list, for one, answers without a key.
KEY_CHECKS = {
    "anthropic": "https://api.anthropic.com/v1/models",
    "openai": "https://api.openai.com/v1/models",
    "google": "https://generativelanguage.googleapis.com/v1beta/models",
    "openrouter": "https://openrouter.ai/api/v1/key",
    "xai": "https://api.x.ai/v1/models",
    "groq": "https://api.groq.com/openai/v1/models",
    "deepseek": "https://api.deepseek.com/models",
    "cerebras": "https://api.cerebras.ai/v1/models",
    "moonshotai": "https://api.moonshot.ai/v1/models",
    "fireworks": "https://api.fireworks.ai/inference/v1/models",
    "together": "https://api.together.xyz/v1/models",
    "nebius": "https://api.studio.nebius.com/v1/models",
    "zai": "https://api.z.ai/api/paas/v4/models",
}
KEY_CHECK_TIMEOUT = 8.0
# Variables that send a provider's requests elsewhere, when not `<PREFIX>_BASE_URL`.
BASE_URL_VARS = {"google": "GOOGLE_GEMINI_BASE_URL"}
# General AWS settings other tools use too: they can enable Bedrock, but aren't ours to remove.
SHARED_VARS = frozenset({"AWS_ACCESS_KEY_ID", "AWS_PROFILE", "AWS_REGION"})


@dataclass(frozen=True)
class Field:
    """One value a provider needs; any name in `names` satisfies it, the first is saved."""

    names: tuple[str, ...]
    required: bool = True

    @property
    def name(self) -> str:
        return self.names[0]

    @property
    def secret(self) -> bool:
        return self.name.endswith(("_KEY", "_TOKEN", "_BEDROCK"))

    @property
    def label(self) -> str:
        if self.secret:
            return "Token" if self.name == "SNOWFLAKE_TOKEN" else "API key"
        if self.name.endswith(("_URL", "_ENDPOINT")):
            return "Server URL"
        for suffix in ("PROJECT", "REGION", "LOCATION", "ACCOUNT"):
            if self.name.endswith(suffix):
                return suffix.capitalize()
        return self.name


def ordered_providers() -> list[str]:
    first = (*SUBSCRIPTIONS, *POPULAR)
    last = (*CLOUD, *LOCAL)
    # `openai-chat` and `openai-responses` are other routes to the `openai` key.
    rest = sorted(ENV_PROVIDERS.keys() - {*first, *last}, key=lambda name: PROVIDERS[name].lower())
    return [*first, *rest, *last]


def kind(provider: str) -> str:
    for name, members in (("subscription", SUBSCRIPTIONS), ("cloud", CLOUD), ("local", LOCAL)):
        if provider in members:
            return name
    return "api"


def label(provider: str) -> str:
    return LABELS.get(provider, PROVIDERS[provider])


def fields(provider: str) -> list[Field]:
    if provider == "anthropic":
        return [Field(("ANTHROPIC_API_KEY",))]
    required = [Field(names) for names in ENV_PROVIDERS.get(provider, ())]
    optional = [Field((name,), required=False) for name in OPTIONAL_FIELDS.get(provider, ())]
    return [*required, *optional]


def _sources(profile_id: str) -> dict[str, str]:
    """Where each set variable comes from: this `profile`, or the `environment`, which wins."""
    from pcode import profile_secrets

    active = {
        row["name"] for row in profile_secrets.describe(profile_id) if row["state"] == "active"
    }
    return {
        name: "profile" if name in active else "environment"
        for name, value in os.environ.items()
        if value.strip()
    }


def _field_source(field: Field, sources: Mapping[str, str]) -> str | None:
    return next((sources[name] for name in field.names if name in sources), None)


def _named_accounts(provider: str) -> list[str]:
    from pcode.accounts import stored_profiles, supports_named_profiles

    return stored_profiles(provider) if supports_named_profiles(provider) else []


def _key_status(provider: str, sources: Mapping[str, str]) -> dict:
    required = [field for field in fields(provider) if field.required]
    found = [_field_source(field, sources) for field in required]
    if all(found):
        used = {next(name for name in field.names if name in sources) for field in required}
        if used & SHARED_VARS:
            # Often set for other work, so it says nothing about access to any one model.
            return {
                "signed_in": True,
                "detail": "Uses your AWS credentials",
                "can_sign_out": False,
                "starter": None,
            }
        shell = "environment" in found
        return {
            "signed_in": True,
            "detail": "Set in your shell environment" if shell else "Connected",
            "can_sign_out": not shell,
        }
    return _named_status(provider) or {
        "signed_in": False,
        "detail": "Not connected",
        "can_sign_out": False,
    }


def _named_status(provider: str) -> dict | None:
    """The status of a provider that only has `/login PROVIDER@NAME` accounts."""
    accounts = _named_accounts(provider)
    if not accounts:
        return None
    # A bare `provider:model` looks only for the default login, so the model names the account.
    head, _, model = (starter_model(provider) or "").partition(":")
    return {
        "signed_in": True,
        "detail": f"Named accounts: {', '.join(accounts)}",
        "can_sign_out": False,
        "starter": f"{head}@{accounts[0]}:{model}" if model else None,
    }


def _google_cloud_status(sources: Mapping[str, str]) -> dict:
    """A project (or credentials file) plus the Google sign-in that authorizes it."""
    import shutil

    from pcode.google_cloud_login import adc_file_stamp, explicit_adc_override

    status = _key_status("google-cloud", sources)
    if not status["signed_in"]:
        return status
    status["sign_in"] = explicit_adc_override() is None
    if adc_file_stamp() is None:
        status |= {"signed_in": False, "detail": "Sign in to Google Cloud to finish"}
        if status["sign_in"] and shutil.which("gcloud") is None:
            status |= {"detail": "Google Cloud CLI not installed", "missing_cli": True}
    return status


def _grok_status() -> dict:
    import shutil

    from pcode import account_models
    from pcode.grok import COMMAND

    if shutil.which(COMMAND) is None:
        return {
            "signed_in": False,
            "detail": "Grok Build CLI not installed",
            "can_sign_out": False,
            "missing_cli": True,
        }
    signed_in = bool(account_models.fetch("grok"))
    # The CLI keeps one login for the whole machine, so it isn't a profile's to remove.
    detail = "Signed in, shared by every profile" if signed_in else "Not signed in"
    return {"signed_in": signed_in, "detail": detail, "can_sign_out": False}


def _status(provider: str, is_default: bool, sources: Mapping[str, str]) -> dict:
    from pcode import profiles

    match provider:
        case "claude":
            return profiles._claude_status()
        case "openai-codex":
            status = profiles._codex_status(is_default)
            return status if status["signed_in"] else _named_status(provider) or status
        case "antigravity":
            status = profiles._antigravity_status(is_default)
            return status | {"missing_cli": status["detail"].endswith("not installed")}
        case "grok":
            return _grok_status()
        case "google-cloud":
            return _google_cloud_status(sources)
    return _key_status(provider, sources)


def describe(resolved: ResolvedProfile) -> dict:
    """Everything the Providers page shows for `resolved`; names only, never values."""
    from pcode.preferences import default_startup_model

    names = ordered_providers()
    sources = _sources(resolved.profile.id)
    # The subscriptions each ask their own CLI, which can take seconds.
    with ThreadPoolExecutor(len(SUBSCRIPTIONS)) as pool:
        statuses = pool.map(lambda name: _status(name, resolved.profile.is_default, sources), names)
        rows = [_row(name, status, sources) for name, status in zip(names, statuses, strict=True)]
    return {
        "profile_id": resolved.profile.id,
        "default_model": default_startup_model(),
        "providers": rows,
    }


def _row(provider: str, status: dict, sources: Mapping[str, str]) -> dict:
    subscription = provider in SUBSCRIPTIONS
    return {
        "id": provider,
        "label": label(provider),
        "kind": kind(provider),
        "summary": SUMMARIES.get(provider, ""),
        "connected": status["signed_in"],
        "detail": status["detail"][:1].upper() + status["detail"][1:],
        "can_disconnect": status["can_sign_out"],
        "sign_in": status.get("sign_in", subscription) and not status.get("missing_cli", False),
        "install_url": INSTALL_URLS.get(provider) if status.get("missing_cli") else None,
        "key_url": KEY_URLS.get(provider),
        "starter_model": _starter(provider, status),
        "fields": [
            {
                "name": field.name,
                "label": field.label,
                "secret": field.secret,
                "required": field.required,
                "placeholder": PLACEHOLDERS.get(field.name, ""),
                "source": _field_source(field, sources),
            }
            for field in fields(provider)
        ],
    }


def _starter(provider: str, status: Mapping) -> str | None:
    if not status["signed_in"]:
        return None
    return status["starter"] if "starter" in status else starter_model(provider)


# --- Connecting ---


def check_key(provider: str, key: str) -> bool | None:
    """Whether the provider accepts `key`; None when it couldn't be asked.

    Only a clear refusal counts as False. A 403 can be a valid key limited to
    some endpoints, and a custom base URL means the key is for somewhere else.
    """
    import httpx2

    url = KEY_CHECKS.get(provider)
    prefix = fields(provider)[0].name.removesuffix("_API_KEY")
    base_url = BASE_URL_VARS.get(provider, f"{prefix}_BASE_URL")
    if url is None or os.environ.get(base_url, "").strip():
        return None
    match provider:
        case "anthropic":
            headers = {"x-api-key": key, "anthropic-version": "2023-06-01"}
        case "google":
            headers = {"x-goog-api-key": key}
        case _:
            headers = {"Authorization": f"Bearer {key}"}
    try:
        reply = httpx2.get(url, headers=headers, timeout=KEY_CHECK_TIMEOUT)
    except httpx2.HTTPError, httpx2.InvalidURL, UnicodeEncodeError:
        return None
    if reply.status_code == 401:
        # A valid OpenAI key with data residency gets this; see `pcode.openai_region`.
        return None if "incorrect_hostname" in reply.text else False
    # Google and xAI answer 400 and name the key.
    if reply.status_code == 400 and "api key" in reply.text.lower():
        return False
    return True if reply.is_success else None


def connect(resolved: ResolvedProfile, provider: str, values: Mapping[str, str]) -> dict:
    """Check and save `values` for `provider`; raises ValueError with what to fix."""
    from pcode import profile_secrets

    wanted = fields(provider)
    known = {field.name for field in wanted}
    if unknown := values.keys() - known:
        raise ValueError(f"{label(provider)} does not use {', '.join(sorted(unknown))}.")
    given = {name: value.strip() for name, value in values.items() if value.strip()}
    sources = _sources(resolved.profile.id)
    for field in wanted:
        source = _field_source(field, sources)
        if field.name in given and source == "environment":
            name = next(name for name in field.names if name in sources)
            raise ValueError(
                f"{name} is already set in your shell environment, which wins over a "
                "saved value. Remove it there first."
            )
        if field.required and field.name not in given and source is None:
            raise ValueError(f"{field.label} is required.")
        value = given.get(field.name, "")
        if any(character.isspace() for character in value):
            raise ValueError(f"{field.label} can't contain spaces or line breaks.")
        if value and field.label == "Server URL" and not value.startswith(("http://", "https://")):
            raise ValueError("The server URL must start with http:// or https://.")
    if not given:
        raise ValueError("Nothing to save.")

    verified = None
    if key := given.get(wanted[0].name if wanted[0].secret else ""):
        verified = check_key(provider, key)
        if verified is False:
            raise ValueError(f"{label(provider)} rejected this key. Check it and try again.")
    for name, value in given.items():
        profile_secrets.set_variable(resolved.profile.id, name, value)
    profile_secrets.apply(resolved.profile.id)
    return {"verified": verified, "default_model": ensure_default_model(resolved, provider)}


def disconnect(resolved: ResolvedProfile, provider: str) -> None:
    from pcode import profile_secrets

    removed = [
        profile_secrets.unset_variable(resolved.profile.id, name)
        for field in fields(provider)
        for name in field.names
        if name not in SHARED_VARS
    ]
    if not any(removed):
        raise ValueError(f"{label(provider)} has nothing saved in this profile.")


# --- The default model ---


def starter_model(provider: str) -> str | None:
    """The model to start on with only `provider` connected; None when it must be typed."""
    from pcode.auto_model import DEFAULT_MODELS
    from pcode.models import latest_models, model_catalog, resolve_latest

    if chosen := (DEFAULT_MODELS | STARTER_MODELS).get(provider):
        return resolve_latest(chosen)
    return next(iter(latest_models(model_catalog({provider}))), None)


def ensure_default_model(resolved: ResolvedProfile, provider: str) -> str | None:
    """Give new sessions a model if none is saved: without one they run the offline preview.

    Only once `provider` is fully connected: a Google Cloud project still needs its sign-in.
    """
    from pcode.preferences import default_startup_model, save_preferences

    if current := default_startup_model():
        return current
    status = _status(provider, resolved.profile.is_default, _sources(resolved.profile.id))
    if model := _starter(provider, status):
        save_preferences(model=model)
    return model


def set_default_model(model: str) -> None:
    """Start new sessions on `model`, replacing a saved team or Auto as `/model --save` does."""
    from pcode.models import has_provider
    from pcode.preferences import load_preferences, save_preferences
    from pcode.teams import is_team_spec

    model = model.strip()
    if is_team_spec(model):
        raise ValueError("Choose a single model here. Set a team with `/model team:NAME --save`.")
    if not has_provider(model) or not model.partition(":")[2]:
        raise ValueError("Use the form provider:model, such as openrouter:openai/gpt-oss-120b.")
    updates: dict[str, str | None] = {"model": model}
    saved = load_preferences()
    if saved.get("team"):
        updates["team"] = None
    if saved.get("auto_model") == "on":
        updates["auto_model"] = "off"
    save_preferences(**updates)


# --- `pcode --profile-auth` actions ---


def run(resolved: ResolvedProfile, action: str, args: list[str]) -> int | None:
    """Handle `action`, or return None when it isn't one of these. Raises ValueError."""
    match action, args:
        case "providers", []:
            payload = describe(resolved)
        case "provider-connect", [provider] if provider in ordered_providers() and fields(provider):
            payload = connect(resolved, provider, _read_values())
        case "provider-disconnect", [provider] if provider in ordered_providers():
            disconnect(resolved, provider)
            return 0
        case "provider-default", [model]:
            set_default_model(model)
            return 0
        case _:
            return None
    print(json.dumps(payload, separators=(",", ":")))
    return 0


def _read_values() -> dict[str, str]:
    try:
        values = json.loads(sys.stdin.read())
    except ValueError:
        values = None
    if not isinstance(values, dict) or not all(isinstance(value, str) for value in values.values()):
        raise ValueError("Expected a JSON object of values on standard input.")
    return values
