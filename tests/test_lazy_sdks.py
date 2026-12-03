"""Provider SDKs load lazily in session hosts (`pcode.lazy_sdks`)."""

import subprocess
import sys

import pytest

from pcode import lazy_sdks

needs_pep810 = pytest.mark.skipif(
    not hasattr(sys, "set_lazy_imports_filter"), reason="needs PEP 810"
)


def test_filter_matches_the_importing_module_only():
    # The imported name is irrelevant: only who imports decides.
    in_sdk = lambda importer: lazy_sdks._in_sdk(importer, "any")  # noqa: E731
    assert in_sdk("anthropic")
    assert in_sdk("anthropic.types.beta")
    assert in_sdk("google.genai.types")
    # Importing an SDK from outside it stays eager, and look-alike names don't match.
    assert not in_sdk("pydantic_ai.models.anthropic")
    assert not in_sdk("anthropicx")
    assert not in_sdk("google.auth")
    assert not in_sdk(None)
    assert not in_sdk("google.genai._interactions.core")


def _run(code: str) -> str:
    result = subprocess.run(
        [sys.executable, "-c", code], capture_output=True, text=True, timeout=180
    )
    assert result.returncode == 0, result.stderr
    return result.stdout


@needs_pep810
def test_host_import_makes_anthropic_lazy():
    # A fresh interpreter, as a host is: `pcode.host` installs the filter on import.
    out = _run(
        "import sys, pcode.host\n"
        "from pydantic_ai.models.anthropic import AnthropicModel\n"
        "print(sum(1 for name in sys.modules if name.startswith('anthropic')))\n"
    )
    # Eagerly, anthropic alone is ~3,150 modules.
    assert int(out.strip()) < 1500


@needs_pep810
def test_every_sdk_name_and_prewarm_module_resolves_lazily():
    _run(
        "import importlib\n"
        "from pcode import lazy_sdks\n"
        "assert lazy_sdks.install()\n"
        "from pcode import spare_host\n"
        "for name in spare_host.PREWARM + sum(spare_host.PROVIDER_PREWARM.values(), ()):\n"
        "    importlib.import_module(name)\n"
        "for package in ('anthropic', 'openai', 'google.genai', 'google.genai._interactions'):\n"
        "    module = importlib.import_module(package)\n"
        "    for name in getattr(module, '__all__', ()):\n"
        "        if (package, name) != ('google.genai', 'voices'):  # Missing upstream.\n"
        "            getattr(module, name)\n"
    )
