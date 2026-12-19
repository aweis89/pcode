"""Model logins for a remote host: which ones go there, and how.

Where a session runs and which model it uses are independent, so each model
provider says how its login reaches an environment, never the environment:

- API-key providers (`anthropic`, `openai`, `google`, `openrouter`, ... every
  `pcode.models.ENV_PROVIDERS` entry): their variables, from this terminal's
  environment.
- `openai-codex`: pcode's stored ChatGPT login (or the Codex CLI's
  `auth.json`), copied as a file. Both copies then refresh on their own; if
  the provider rotates refresh tokens one of them can be signed out, and
  `pcode env login NAME openai-codex` gives the environment its own login.
- `google-cloud`: the Application Default Credentials file and project.
- `claude`, `antigravity`: their CLIs keep logins in this machine's keychain,
  so nothing is copied; the official login runs in the environment instead
  (`pcode env login NAME claude`), printing a URL to open here.

Only the providers asked for are sent: the session model's provider by
default, plus the environment's `auth` setting. In the environment they are
readable by that user alone, but tools the model runs there can read them,
as they can here.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

# Variables beyond `ENV_PROVIDERS`, by provider.
_EXTRA_ENV = {
    "anthropic": ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL"),
    "openai": ("OPENAI_BASE_URL",),
    "azure": ("OPENAI_API_VERSION",),
    "bedrock": ("AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_REGION", "AWS_DEFAULT_REGION"),
}
# Providers whose login only their own CLI can make, in the environment.
LOGIN_THERE = ("claude", "antigravity", "openai-codex")
# Where pcode looks in the environment: its default config dir, with XDG unset.
REMOTE_CONFIG = ".config/pcode"


@dataclass
class AuthBundle:
    """What goes to the environment: variables, files (by path under its home), and notes."""

    env: dict[str, str] = field(default_factory=dict)
    files: dict[str, bytes] = field(default_factory=dict)
    notes: list[str] = field(default_factory=list)
    sent: list[str] = field(default_factory=list)

    def payload(self) -> dict:
        import base64

        return {
            "env": self.env,
            "files": {path: base64.b64encode(data).decode() for path, data in self.files.items()},
        }


def provider_of(model: str | None) -> str | None:
    if not model or ":" not in model:
        return None
    return model.split(":", 1)[0]


def wanted(model: str | None, configured: list[str] | None) -> list[str]:
    """The model's provider first, then the environment's `auth` list, without repeats."""
    names = [name for name in (provider_of(model), *(configured or ())) if name]
    return list(dict.fromkeys(names))


def collect(providers: list[str], environ: dict[str, str] | None = None) -> AuthBundle:
    from pcode.models import ENV_PROVIDERS

    environ = dict(os.environ if environ is None else environ)
    bundle = AuthBundle()
    for provider in providers:
        if provider == "openai-codex":
            _codex(bundle)
        elif provider == "google-cloud":
            _google_cloud(bundle, environ)
        elif provider in ("claude", "antigravity"):
            bundle.notes.append(
                f"{provider}: its login stays on this machine; run "
                f"`pcode env login ENV {provider}` once to log in there."
            )
            continue
        elif provider in ENV_PROVIDERS or provider in _EXTRA_ENV:
            names = [name for group in ENV_PROVIDERS.get(provider, ()) for name in group]
            names += _EXTRA_ENV.get(provider, ())
            found = {name: environ[name] for name in names if environ.get(name)}
            if not found:
                bundle.notes.append(f"{provider}: none of {', '.join(names)} is set here.")
                continue
            bundle.env.update(found)
        else:
            bundle.notes.append(f"{provider}: no known way to send its login.")
            continue
        bundle.sent.append(provider)
    return bundle


def _codex(bundle: AuthBundle) -> None:
    from pcode.codex_login import credentials_path

    stored = credentials_path()
    if stored.is_file():
        bundle.files[f"{REMOTE_CONFIG}/codex-credentials.json"] = stored.read_bytes()
        return
    codex_home = os.environ.get("CODEX_HOME", "").strip()
    cli = (Path(codex_home).expanduser() if codex_home else Path.home() / ".codex") / "auth.json"
    if cli.is_file():
        bundle.files[".codex/auth.json"] = cli.read_bytes()
        return
    bundle.notes.append("openai-codex: no ChatGPT login here; `pcode env login ENV openai-codex`.")


def _google_cloud(bundle: AuthBundle, environ: dict[str, str]) -> None:
    from pcode.google_cloud_login import adc_credentials_path

    path = adc_credentials_path()
    if path.is_file():
        remote = ".config/gcloud/application_default_credentials.json"
        bundle.files[remote] = path.read_bytes()
    else:
        bundle.notes.append("google-cloud: no Application Default Credentials here.")
    if project := environ.get("GOOGLE_CLOUD_PROJECT"):
        bundle.env["GOOGLE_CLOUD_PROJECT"] = project
