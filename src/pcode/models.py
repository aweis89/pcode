"""Local model suggestions for configured providers; no credential or network reads."""

import importlib.util
import os
import re
import shutil
from collections.abc import Iterable
from pathlib import Path
from typing import get_args

# Every prefix the picker accepts, with a display label. Each provider's SDK
# extra must be installed (see pyproject.toml) or infer_model raises on switch.
PROVIDERS = {
    "alibaba": "Alibaba",
    "anthropic": "Anthropic",
    "antigravity": "Antigravity",
    "azure": "Azure OpenAI",
    "bedrock": "Bedrock",
    "bedrock-mantle": "Bedrock Mantle",
    "cerebras": "Cerebras",
    "claude": "Claude Code",
    "crusoe": "Crusoe",
    "deepseek": "DeepSeek",
    "fireworks": "Fireworks",
    "github-copilot": "GitHub Copilot",
    "google": "Google",
    "google-cloud": "Google Cloud",
    "grok": "Grok Build",
    "groq": "Groq",
    "heroku": "Heroku",
    "moonshotai": "Moonshot",
    "nebius": "Nebius",
    "ollama": "Ollama",
    "openai": "OpenAI",
    "openai-chat": "OpenAI (chat)",
    "openai-codex": "ChatGPT plan",
    "openai-responses": "OpenAI (responses)",
    "openrouter": "OpenRouter",
    "ovhcloud": "OVHcloud",
    "sambanova": "SambaNova",
    "snowflake": "Snowflake",
    "together": "Together",
    "vercel": "Vercel",
    "vllm": "vLLM",
    "xai": "xAI",
    "zai": "Z.ai",
}

# Providers activated by environment. Each inner tuple is one requirement
# satisfied by any listed variable; every requirement must hold. Only names
# are inspected, never values. Providers needing an endpoint as well as a key
# (azure, github-copilot) list both so a lone key is not a false positive.
ENV_PROVIDERS: dict[str, tuple[tuple[str, ...], ...]] = {
    "alibaba": (("ALIBABA_API_KEY", "DASHSCOPE_API_KEY"),),
    "azure": (("AZURE_OPENAI_API_KEY",), ("AZURE_OPENAI_ENDPOINT",)),
    "bedrock": (("AWS_BEARER_TOKEN_BEDROCK", "AWS_ACCESS_KEY_ID", "AWS_PROFILE"),),
    "bedrock-mantle": (("AWS_BEARER_TOKEN_BEDROCK",),),
    "cerebras": (("CEREBRAS_API_KEY",),),
    "crusoe": (("CRUSOE_API_KEY",),),
    "deepseek": (("DEEPSEEK_API_KEY",),),
    "fireworks": (("FIREWORKS_API_KEY",),),
    "github-copilot": (
        ("GITHUB_COPILOT_API_KEY", "GITHUB_COPILOT_API_TOKEN", "COPILOT_GITHUB_TOKEN"),
        ("GITHUB_COPILOT_BASE_URL", "GITHUB_COPILOT_API_BASE", "COPILOT_API_URL"),
    ),
    "google": (("GOOGLE_API_KEY", "GEMINI_API_KEY"),),
    "google-cloud": (("GOOGLE_CLOUD_PROJECT", "GOOGLE_APPLICATION_CREDENTIALS"),),
    "groq": (("GROQ_API_KEY",),),
    "heroku": (("HEROKU_INFERENCE_KEY",),),
    "moonshotai": (("MOONSHOTAI_API_KEY",),),
    "nebius": (("NEBIUS_API_KEY",),),
    "ollama": (("OLLAMA_BASE_URL",),),
    "openai": (("OPENAI_API_KEY",),),
    "openrouter": (("OPENROUTER_API_KEY",),),
    "ovhcloud": (("OVHCLOUD_API_KEY",),),
    "sambanova": (("SAMBANOVA_API_KEY",),),
    "snowflake": (("SNOWFLAKE_TOKEN",), ("SNOWFLAKE_ACCOUNT",)),
    "together": (("TOGETHER_API_KEY",),),
    "vercel": (("VERCEL_AI_GATEWAY_API_KEY", "VERCEL_OIDC_TOKEN"),),
    "vllm": (("VLLM_BASE_URL",),),
    "xai": (("XAI_API_KEY",),),
    "zai": (("ZAI_API_KEY",),),
}


# Providers whose own CLI runs the agent loop, over ACP (see `pcode.acp_backend`).
OWN_LOOP_PROVIDERS = frozenset({"antigravity", "grok"})


def runs_own_loop(model) -> bool:
    """Whether `model`'s own CLI runs the agent loop, with its tools, context and titles.

    True for `antigravity:` and `grok:`: pcode's tools, plan
    reminders and summaries don't apply to it. `model` is a model object or a
    `provider:name` string.
    """
    if isinstance(model, str):
        provider, separator, _ = model.strip().lower().partition(":")
        return bool(separator) and provider in OWN_LOOP_PROVIDERS
    return getattr(model, "system", None) in OWN_LOOP_PROVIDERS


def login_sources() -> tuple[str, ...]:
    """What `/login` accepts; bare `/login` prefers the current model's provider, else the first."""
    return ("claude", "openai-codex", "antigravity", "grok", "google-cloud")


def logout_sources() -> tuple[str, ...]:
    """What `/logout` offers; the first is what a bare `/logout` removes."""
    return ("openai-codex",)


def anthropic_credential_hint() -> str:
    """How to give an `anthropic:` model that has no credential one."""
    return "Set ANTHROPIC_API_KEY, or switch to a claude: model."


# Catalog prefix -> KnownModelName prefixes whose IDs it accepts. Codex has no
# separate SDK catalog, so expose every OpenAI model ID and let the provider
# enforce account access; Claude Code fronts Anthropic models.
CATALOG_SOURCES = {"openai-codex": "openai", "claude": "anthropic"}
# Released Claude models the locked Pydantic AI and genai-prices don't know yet,
# served by both `anthropic:` and `claude:`: model ID -> (the known model it
# behaves and prices like, profile keys that differ from it). Without this an
# unknown ID gets Pydantic AI's generic Claude profile: thinking not always on
# and thinking blocks not bound to their prompt, both wrong for 5.6.
# genai-prices supplies `context_window` for listed models, so it is set here.
# Drop an entry once the locked releases list the model.
UNLISTED_ANTHROPIC_MODELS: dict[str, tuple[str, dict[str, object]]] = {
    "claude-opus-5-6": ("claude-opus-5-5", {"context_window": 1_000_000}),
    "claude-sonnet-5-6": ("claude-sonnet-5-5", {"context_window": 1_000_000}),
}


def unlisted_anthropic_model(model_id: str) -> tuple[str, dict[str, object]] | None:
    """The `UNLISTED_ANTHROPIC_MODELS` entry for `model_id` (or a dated snapshot of it)."""
    return UNLISTED_ANTHROPIC_MODELS.get(re.sub(r"-\d{8}$", "", model_id))


def unlisted_anthropic_profile(model_id: str) -> dict | None:
    """The partial profile that makes an unlisted Claude model behave like its twin.

    Only the keys where the twin's profile differs from the one Pydantic AI
    guesses for `model_id`, plus the overrides: `AnthropicModel` merges a
    `profile=` over its per-client narrowing, so a whole profile would undo it.
    None for every model the locked Pydantic AI already knows.
    """
    entry = unlisted_anthropic_model(model_id)
    if entry is None:
        return None
    from pydantic_ai.providers.anthropic import AnthropicProvider

    twin, overrides = entry
    known = AnthropicProvider.model_profile(twin) or {}
    guessed = AnthropicProvider.model_profile(model_id) or {}
    differs = {key: value for key, value in known.items() if guessed.get(key) != value}
    return {**differs, **overrides}


def claude_cli_auth() -> bool:
    """Only explicit opt-in lets an inherited key or cloud route bill `claude:` calls."""
    return os.environ.get("PCODE_CLAUDE_AUTH", "").strip() == "cli"


def claude_code_configured() -> bool:
    """Whether this machine has used Claude Code, whose login `claude:` models share.

    The Agent SDK bundles the CLI, so an install is not required; its config
    is the signal, checked for existence only. Explicit CLI auth can work
    entirely from the environment, without a local login.
    """
    if claude_cli_auth():
        return True
    config = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    try:
        return bool(
            (Path(config).expanduser() if config else Path.home() / ".claude").is_dir()
            or (Path.home() / ".claude.json").is_file()
            or shutil.which("claude")
        )
    except OSError:
        return False


def claude_sdk_installed() -> bool:
    """Whether pcode was installed with its `claude` extra (claude-agent-sdk)."""
    return importlib.util.find_spec("claude_agent_sdk") is not None


def _configured(requirements: tuple[tuple[str, ...], ...]) -> bool:
    return all(any(os.environ.get(name, "").strip() for name in group) for group in requirements)


def active_providers(current: str | None) -> set[str]:
    from pcode.accounts import base_provider, stored_profiles

    active = set()
    if current:
        current_provider = base_provider(current)
        if current_provider in PROVIDERS:
            active.add(current_provider)
    if claude_sdk_installed() and claude_code_configured():
        active.add("claude")
    if shutil.which("agy"):
        active.add("antigravity")
    if shutil.which("grok"):
        active.add("grok")
    active.update(name for name, needs in ENV_PROVIDERS.items() if _configured(needs))
    if os.environ.get("ANTHROPIC_API_KEY", "").strip():
        active.add("anthropic")
    from pcode.codex_login import have_credentials

    # Only check existence, never read a credential to populate the picker.
    try:
        if have_credentials() or stored_profiles("openai-codex"):
            active.add("openai-codex")
    except OSError:
        pass
    # Any provider with stored named account profiles is active too.
    try:
        from pcode.accounts import accounts_dir, supports_named_profiles

        root = accounts_dir()
        if root.is_dir():
            for entry in root.iterdir():
                if (
                    entry.is_dir()
                    and entry.name in PROVIDERS
                    and supports_named_profiles(entry.name)
                    and stored_profiles(entry.name)
                ):
                    active.add(entry.name)
    except OSError:
        pass
    from pcode.preferences import load_preferences

    allowed = load_preferences().get("model_providers", "")
    if allowed:
        active.intersection_update(name.strip() for name in allowed.split(","))
    return active


def model_catalog(providers: set[str], current: str | None = None) -> list[str]:
    # Imported here so the terminal can read this module's settings without
    # loading the agent stack. KnownModelName is a TypeAliasType on supported
    # Pydantic versions.
    from pydantic_ai.models import KnownModelName

    known = get_args(getattr(KnownModelName, "__value__", KnownModelName))
    by_source: dict[str, set[str]] = {}
    for name in known:
        if isinstance(name, str):
            source, _, model = name.partition(":")
            by_source.setdefault(source, set()).add(model)
    by_source.setdefault("anthropic", set()).update(UNLISTED_ANTHROPIC_MODELS)
    models = set()
    for provider, default in (("antigravity", "gemini-4-neon"), ("grok", "grok-4.7")):
        if provider in providers:
            from pcode.antigravity import cached_models

            # What the account offered last time; the default until a session has run.
            offered = cached_models(provider) or (default,)
            models.update(f"{provider}:{name}" for name in offered)
    for provider in providers:
        if provider == "openai-codex":
            from pcode.account_models import plan_models

            if offered := plan_models():
                models.update(f"{provider}:{name}" for name in offered)
                continue
        source = CATALOG_SOURCES.get(provider, provider)
        # Providers without a catalog (openrouter, ollama, vllm...) take any
        # model ID typed into the picker instead.
        models.update(f"{provider}:{model}" for model in by_source.get(source, ()))
    if current and current.partition(":")[0] in providers:
        models.add(current)
    from pcode.preferences import recent_providers

    recent = {name: rank for rank, name in enumerate(recent_providers())}
    unused = len(recent)
    # Recently used providers first, the rest alphabetically. The picker filters
    # without re-ranking, so this also decides which provider's copy of a model
    # a typed filter offers first.
    return sorted(
        models, key=lambda name: (recent.get(name.partition(":")[0], unused), model_sort_key(name))
    )


def session_provider(model) -> str:
    """The pcode provider of a session's model: a `provider:name` string or a model object.

    A model object's `system` is its provider's name, which matches the prefix
    it was chosen under for every provider bare names can resolve against.
    "" when there is no model or its provider is not one pcode knows.
    """
    if model is None:
        return ""
    if isinstance(model, str):
        from pcode.accounts import base_provider

        provider = base_provider(model)
    else:
        provider = str(getattr(model, "system", "") or "")
    return provider if provider in PROVIDERS else ""


def has_provider(name: str) -> bool:
    """Whether `name` names its provider, as in `claude:claude-opus-5-5`,
    `openai-codex@work:gpt-5.6-luna`, `openai@*:gpt-5`, or `chain:work`.

    Model ids can hold `:` themselves (`llama3:8b`), so only a known provider
    (or `chain:`) before the first one counts. A `team:NAME` counts too, so a
    `$team:NAME` word reaches `side_model` and is refused there by name rather
    than sent to the model as text.
    """
    from pcode.accounts import base_provider
    from pcode.fallback_chains import is_chain_spec
    from pcode.teams import is_team_spec

    if is_chain_spec(name) or is_team_spec(name):
        return True
    return base_provider(name) in PROVIDERS


def provider_models(provider: str) -> list[str]:
    """The catalog's names under `provider`, without the prefix; [] when it has no catalog."""
    prefix = f"{provider}:"
    return [
        name.removeprefix(prefix) for name in model_catalog({provider}) if name.startswith(prefix)
    ]


# Catalog-less providers whose ids are whatever the server hosts (`llama3:8b`).
LOCAL_PROVIDERS = frozenset({"ollama", "vllm"})


def qualify_model(name: str, session=None) -> str:
    """`name` with the session's provider when it was given bare, else as given.

    A name that names its provider is never rewritten. A bare one becomes
    `<session provider>:<name>` when the catalog lists it there or it is the
    session's own model. A provider without a catalog takes it when the id
    could only be its own: any id on a local server (ollama, vllm), or a
    gateway's `vendor/model` id (openrouter, together...), which inference
    could not route anyway. Anything else, such as `claude-sonnet-4-5` on an
    openrouter session, comes back unchanged for the usual inference. Reads no
    credentials, so it is safe before a model is resolved. `session` is the
    session's model, as for `session_provider`.
    """
    name = name.strip()
    if not name or has_provider(name):
        return name
    provider = session_provider(session)
    if not provider:
        return name
    qualified = f"{provider}:{name}"
    if qualified in (session, getattr(session, "model_id", None)):
        return qualified
    known = provider_models(provider)
    if known:
        return qualified if name in known else name
    return qualified if provider in LOCAL_PROVIDERS or "/" in name else name


def model_sort_key(name: str):
    """Group providers/families alphabetically, then numeric versions newest first.

    Compare numeric components as integers so 4.10 precedes 4.9. Undated aliases
    sort before dated snapshots of the same version. Do not pin the current model
    above newer suggestions; the picker marks it separately.
    """
    provider, _, model = name.partition(":")
    parts = tuple(
        (1, -int(part)) if part.isdigit() else (0, part.casefold())
        for part in re.split(r"(\d+)", model)
    )
    return provider, parts


# A `-2024-08-06` date; other snapshot suffixes are caught per segment below.
_ISO_DATE = re.compile(r"[-_.]\d{4}-\d{2}-\d{2}(?=$|[-_./])")
# Numbers after these are preview dates (`preview-09-2025`), not versions.
_DATED_TAGS = {"preview", "exp"}


def _family_and_version(name: str) -> tuple[tuple, tuple[int, ...], bool]:
    """`claude-opus-4-5` -> family (provider, claude, opus), version (4, 5), not a snapshot.

    Only standalone numbers are versions: `ministral-14b` and `gpt-4o` keep their
    digits as part of the name, since those are sizes or variants, not releases.
    Snapshot dates (`-20250514`, `-2411`, `-2024-08-06`, `preview-05-20`) are
    neither, so a snapshot ties with its alias on version.
    """
    provider, _, model = name.casefold().partition(":")
    undated = _ISO_DATE.sub("", model)
    snapshot = undated != model
    family, version, dated = [], [], False
    for part in re.split(r"[-_./]", undated):
        if part.isdigit():
            # No release number runs to four digits; a snapshot date does.
            if not dated and len(part) < 4:
                version.append(int(part))
            else:
                snapshot = True
        elif part and part != "latest":
            family.append(part)
            dated = dated or part in _DATED_TAGS
    return (provider, *family), tuple(version), snapshot


def latest_models(names: list[str], keep: str | None = None) -> list[str]:
    """The newest version of each model family in `names`, in their original order.

    `claude-opus-5-5` drops `claude-opus-4-8` and dated snapshots of either; an
    undated alias beats a snapshot of the same version. `keep` (such as the
    session's own model) stays even when it is not the newest.
    """
    best: dict[tuple, tuple] = {}
    for name in names:
        family, version, snapshot = _family_and_version(name)
        candidate = (version, not snapshot, -len(name), name)
        if family not in best or candidate[:3] > best[family][:3]:
            best[family] = candidate
    chosen = {entry[-1] for entry in best.values()} | {keep}
    return [name for name in names if name in chosen]


def resolve_latest(spec: str) -> str:
    """`claude:claude-opus-latest` as the newest Opus in the catalog.

    A provider's own `-latest` ID, or a family the catalog doesn't have, comes
    back unchanged.
    """
    head, _, model = spec.partition(":")
    if not model.endswith("-latest"):
        return spec
    provider = head.partition("@")[0]
    catalog = model_catalog({provider})
    alias = f"{provider}:{model}"
    if alias in catalog:
        return spec
    family = _family_and_version(alias)[0]
    for name in latest_models(catalog):
        if _family_and_version(name)[0] == family:
            return f"{head}:{name.partition(':')[2]}"
    return spec


# Providers that name the exact model that answered. Others report an alias's
# target or a build of their own, which says nothing about a swap.
_NAMES_SERVED_MODEL = frozenset({"anthropic", "claude", "openai", "openai-codex"})


def _undated(model: str) -> str:
    """`model` without its context size (`[1m]`), snapshot date or `-0` minor version."""
    model = model.partition("[")[0]
    return re.sub(r"[-@](\d{8}|\d{4}-\d{2}-\d{2})$", "", model).removesuffix("-0")


def is_swapped(provider: str, requested: str, served: str) -> bool:
    """Whether `served` is another model than the `requested` ID, not just its full name.

    Providers answer with a different model when an organization restricts the
    one asked for, or a safeguard redirects the request.
    """
    if provider not in _NAMES_SERVED_MODEL or not served or requested.endswith("-latest"):
        return False
    asked, answered = _undated(requested), _undated(served)
    if asked == answered:
        return False
    # Only the vendor's own IDs compare: not Claude Code's `opus`, a gateway's
    # `anthropic/claude-...`, or a proxy's alias.
    own = "claude-" if provider in ("anthropic", "claude") else "gpt-"
    if not (asked.startswith(own) and answered.startswith(own)):
        return False
    if own == "gpt-" and answered.startswith(f"{asked}-"):
        # OpenAI's short names stand for a variant (`gpt-5.6` is `gpt-5.6-sol`),
        # but never for a smaller model.
        return answered.removeprefix(f"{asked}-") in ("mini", "nano")
    return True


def with_latest(specs: Iterable[str]) -> set[str]:
    """`specs`, plus the model each `-latest` one means now."""
    specs = set(specs)
    return specs | {resolve_latest(spec) for spec in specs}


def offered_models() -> list[str]:
    """One stable example per provider for the delegation schema, not an allowlist."""
    # Not the picker's recency order: that follows every session's /model, and
    # a reordered tool description would break the prompt cache.
    catalog = sorted(model_catalog(active_providers(None), None), key=model_sort_key)
    examples: dict[str, str] = {}
    for name in latest_models(catalog):
        examples.setdefault(name.partition(":")[0], name)
    return list(examples.values())
