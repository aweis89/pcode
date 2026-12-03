"""Provider SDKs load lazily in session hosts (`pcode.lazy_sdks`)."""

import subprocess
import sys

import pytest

from pcode import lazy_sdks


def test_filter_covers_only_sdk_internals():
    assert lazy_sdks._in_sdk("anthropic", "anthropic.types")
    assert lazy_sdks._in_sdk("anthropic.types.beta", "anthropic.types.beta.x")
    assert lazy_sdks._in_sdk("google.genai.types", "pydantic")
    # Importing an SDK from outside it stays eager, and look-alike names don't match.
    assert not lazy_sdks._in_sdk("pydantic_ai.models.anthropic", "anthropic")
    assert not lazy_sdks._in_sdk("anthropicx", "anthropic")
    assert not lazy_sdks._in_sdk("google.auth", "google.auth.x")
    assert not lazy_sdks._in_sdk(None, "anthropic")


@pytest.mark.skipif(not hasattr(sys, "set_lazy_imports_filter"), reason="needs PEP 810")
def test_host_import_makes_anthropic_lazy():
    # A fresh interpreter, as a host is: `pcode.host` installs the filter on import.
    code = (
        "import sys, pcode.host\n"
        "from pydantic_ai.models.anthropic import AnthropicModel\n"
        "print(sum(1 for name in sys.modules if name.startswith('anthropic')))\n"
    )
    result = subprocess.run(
        [sys.executable, "-c", code], capture_output=True, text=True, check=True, timeout=120
    )
    # Eagerly, anthropic alone is ~3,150 modules.
    assert int(result.stdout.strip()) < 1500
