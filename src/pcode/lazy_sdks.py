"""Make the provider SDKs' own imports lazy in session hosts (Python 3.15+).

`import anthropic` loads ~3,150 modules (~47 MB, ~0.85s), most of them beta
and organization types a session never touches; openai is ~22 MB. With PEP 810
lazy imports scoped to the modules *inside* those packages, a submodule loads
only when something first uses a name from it: ~37 MB and ~0.7s less per Claude
session, ~18 MB per Codex one.

Scoped on purpose. Global `-X lazy_imports=all`, or a filter that also covers
`pydantic_ai` or `pcode`, breaks host startup (Pydantic AI Harness resolves
names at import time in ways lazy imports defeat), so keep this list to SDKs.

The trade: SDK submodules now load on first use, possibly mid-turn, so a broken
or upgraded SDK install shows up there rather than at host start, and
optional-dependency fallbacks inside an SDK (its `aiohttp` client) raise
`ModuleNotFoundError` instead of their friendly message.

`install` must run before anything imports an SDK: imports already executed
stay eager.
"""

import sys

# Packages whose internal imports become lazy. The importing module is matched,
# not the imported one: `import anthropic` from Pydantic AI still runs eagerly,
# while everything `anthropic/__init__.py` and its submodules import (including
# third-party packages such as `pydantic` or `httpx2`) waits until first use.
LAZY_PACKAGES = ("anthropic", "openai", "google.genai")
# Subpackages that touch their own imported names at import time (setting
# `__module__` on each), which a lazy placeholder can't take.
EAGER_PACKAGES = ("google.genai._interactions",)


def _within(module: str, packages: tuple[str, ...]) -> bool:
    return any(module == package or module.startswith(package + ".") for package in packages)


def _in_sdk(importer: str | None, name: str, fromlist=None) -> bool:
    importer = importer or ""
    return _within(importer, LAZY_PACKAGES) and not _within(importer, EAGER_PACKAGES)


def install() -> bool:
    """Turn lazy imports on for the SDK packages; False where Python lacks them."""
    if not hasattr(sys, "set_lazy_imports_filter"):
        return False
    sys.set_lazy_imports_filter(_in_sdk)
    sys.set_lazy_imports("all")
    return True
