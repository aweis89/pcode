"""Follow OpenAI's redirect to a project's regional API host.

A project with data residency only accepts requests at its regional host, and
its key looks like any other, so nothing tells pcode in advance. The default
host rejects every request with a 401 naming the right one:

    code: incorrect_hostname
    message: ... Please make your request to us.api.openai.com

Retrying unchanged fails forever, so the runtime repoints OpenAI at the named
host and resends once. Only a host under `api.openai.com` is followed: the
error body is untrusted, and following it anywhere else would hand the API key
to whatever host it named. A user's own `OPENAI_BASE_URL` (a proxy or gateway)
or a client built for another URL is never touched.

The regional URL is kept here rather than exported as `OPENAI_BASE_URL`: the
variable would leak into every shell command the agent runs and could not
tell pcode's choice from the user's. Instead pcode passes each OpenAI model it
builds through `track`, which repoints it now if the host is already known, or
later when it is learned. That covers models built before the 401 too, such as
the sub-agent menu resolved at startup.

The host is learned per API key and saved under the state dir (keyed by a
truncated hash, never the key), so a new process, such as a session woken from
hibernation, starts on the right host instead of paying the 401 again. A saved
host can go stale (the key moved project or region): when the regional host
refuses the key, `follow` moves to another region it names or else drops the
entry and goes back to the default host.
"""

import hashlib
import json
import os
import re
import threading
import weakref
from pathlib import Path
from urllib.parse import urlsplit

from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.models import Model
from pydantic_ai.models.wrapper import WrapperModel

DEFAULT_HOST = "api.openai.com"
DEFAULT_URL = f"https://{DEFAULT_HOST}/v1"
_REGIONAL = re.compile(r"\b((?:[a-z0-9-]+\.)+api\.openai\.com)\b")
STORE = "openai-regions.json"

# Regional URL by key id, learned or loaded in this process; key ids already
# looked up on disk (found or not); and every OpenAI client pcode tracks, so
# learning a host repoints all of that key's clients at once.
_regional: dict[str, str] = {}
_checked: set[str] = set()
_clients: weakref.WeakSet = weakref.WeakSet()
# Isolated workers resolve models on another thread.
_lock = threading.Lock()


def regional_host(error: BaseException, exclude: set[str] = frozenset()) -> str | None:
    """The regional host an `incorrect_hostname` rejection names, if it is one to trust.

    Hosts in `exclude` (the ones that just refused) are skipped: a message may
    name the rejecting host before the one to use.
    """
    message = _rejection(error)
    if message is None:
        return None
    for match in _REGIONAL.finditer(message):
        if match.group(1) not in exclude:
            return match.group(1)
    return None


def wrong_host(error: BaseException) -> bool:
    """Whether `error` may mean pcode sent an OpenAI request to the wrong host.

    An `incorrect_hostname` rejection, or any 401/403, which is what a saved
    regional host that went stale may answer instead.
    """
    return isinstance(error, ModelHTTPError) and (
        _rejection(error) is not None or error.status_code in (401, 403)
    )


def is_regional_url(url: object) -> bool:
    """Whether `url` is an OpenAI regional API endpoint, as `use_regional_host` builds."""
    try:
        parts = urlsplit(str(url))
        return (
            parts.scheme == "https"
            and parts.port is None
            and _REGIONAL.fullmatch(parts.hostname or "") is not None
            and parts.path.rstrip("/") == "/v1"
            and not parts.query
            and not parts.fragment
        )
    except ValueError:
        return False


def track[M: Model | str](model: M) -> M:
    """Remember an OpenAI model's client, repointed already if its key's region is known."""
    client = _our_client(model)
    # A user's `OPENAI_BASE_URL`, even the default one, pins the host.
    if client is not None and not os.environ.get("OPENAI_BASE_URL", "").strip():
        with _lock:
            _clients.add(client)
            if url := _known_url(_key_id(client)):
                client.base_url = url
    return model


def follow(error: BaseException, models: list[Model | str | None]) -> str | None:
    """Repoint `models`' OpenAI key at the host `error` names; that host, if any moved.

    Usually the default host naming a regional one. A regional host pcode chose
    that refuses the key (it went stale) either names another region, which is
    followed, or anything else at all, which sends the key back to the default
    host: a stale saved entry must never strand a key across restarts. The
    runtime follows at most once per turn, so this cannot loop.
    """
    if not wrong_host(error):
        return None
    clients = [client for model in models if (client := _our_client(model)) is not None]
    current = {urlsplit(str(client.base_url)).hostname or "" for client in clients}
    if (host := regional_host(error, exclude=current)) is not None:
        return host if use_regional_host(host, models) else None
    if any(is_regional_url(client.base_url) for client in clients):
        return DEFAULT_HOST if _forget(models) else None
    return None


def use_regional_host(host: str, models: list[Model | str | None]) -> bool:
    """Send this key's OpenAI requests to `host` from now on; whether any client moved.

    `models` are the failed turn's, tracked here in case nothing built them
    through `track`. Nothing changes when the user chose a base URL or none of
    those models is pcode's OpenAI client, since then the retry would only fail
    the same way.
    """
    url = f"https://{host}/v1"
    ids = _key_ids(models)
    if not ids:
        return False
    for model in models:
        track(model)
    with _lock:
        for key_id in ids:
            _regional[key_id] = url
            _checked.add(key_id)
            _save(key_id, host)
        _repoint(ids, url)
    return True


def _forget(models: list[Model | str | None]) -> bool:
    """Send a key back to the default host after its regional host refused it."""
    ids = {
        key_id
        for model in models
        if (client := _our_client(model)) is not None
        and is_regional_url(client.base_url)
        and (key_id := _key_id(client))
    }
    if not ids or os.environ.get("OPENAI_BASE_URL", "").strip():
        return False
    with _lock:
        for key_id in ids:
            _regional.pop(key_id, None)
            _checked.add(key_id)
            _save(key_id, None)
        _repoint(ids, DEFAULT_URL)
    return True


def _repoint(ids: set[str], url: str) -> None:
    for client in list(_clients):
        if _key_id(client) in ids:
            client.base_url = url


def _key_ids(models: list[Model | str | None]) -> set[str]:
    if os.environ.get("OPENAI_BASE_URL", "").strip():
        return set()
    # A keyless client cannot authenticate anyway, and sharing "" would tie
    # every keyless client to one host.
    return {
        key_id
        for model in models
        if (client := _our_client(model)) is not None and (key_id := _key_id(client))
    }


def _rejection(error: BaseException) -> str | None:
    """The lowercased message of an `incorrect_hostname` rejection."""
    if not isinstance(error, ModelHTTPError) or not isinstance(error.body, dict):
        return None
    if error.body.get("code") != "incorrect_hostname":
        return None
    return str(error.body.get("message", "")).lower()


def _key_id(client) -> str:
    """A stable, non-reversible id for the client's API key ("" when it has none)."""
    key = getattr(client, "api_key", None)
    if not isinstance(key, str) or not key:
        return ""
    return hashlib.sha256(key.encode()).hexdigest()[:16]


def _known_url(key_id: str) -> str | None:
    """The key's regional URL, read from disk the first time it is asked for."""
    if key_id and key_id not in _checked:
        _checked.add(key_id)
        if host := _load().get(key_id):
            _regional[key_id] = f"https://{host}/v1"
    return _regional.get(key_id)


def _store_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / STORE


def _load() -> dict[str, str]:
    try:
        data = json.loads(_store_path().read_text())
    except OSError, ValueError:
        return {}
    if not isinstance(data, dict):
        return {}
    # The file is ours, but only a regional host is ever worth sending a key to.
    return {
        k: v
        for k, v in data.items()
        if isinstance(k, str) and isinstance(v, str) and _REGIONAL.fullmatch(v)
    }


def _save(key_id: str, host: str | None) -> None:
    """Record (or with `host=None`, drop) a key's regional host; best effort."""
    if not key_id:
        return
    from pcode.preferences import write_json

    data = _load()
    if data.get(key_id) == host or (host is None and key_id not in data):
        return
    if host is None:
        del data[key_id]
    else:
        data[key_id] = host
    path = _store_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, data)
    except OSError:
        pass


def _our_client(model: Model | str | None):
    """The model's OpenAI client if pcode chose its host: the default one, or a
    regional one pcode repointed it to."""
    while isinstance(model, WrapperModel):
        model = model.wrapped
    if not isinstance(model, Model):
        return None
    try:
        provider = model.provider
        if provider is None or provider.name != "openai":
            return None
        client = provider.client
        if str(client.base_url).rstrip("/") == DEFAULT_URL:
            return client
        with _lock:
            ours = client in _clients
        return client if ours and is_regional_url(client.base_url) else None
    except Exception:
        return None
