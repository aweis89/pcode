"""`app/resources/prism-bundle.js`, which colors code in both apps, is what its script writes."""

import re
import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "app" / "scripts"
sys.path.insert(0, str(SCRIPTS))

import bundle_prism  # noqa: E402

BUNDLE = bundle_prism.BUNDLE.read_text()


def test_the_bundle_has_the_current_version_and_helpers():
    assert BUNDLE.startswith(f"// Prism.js v{bundle_prism.VERSION}, ")
    assert BUNDLE.endswith((SCRIPTS / "prism_tokens.js").read_text().strip() + "\n")


def test_no_other_language_changes_c():
    later = BUNDLE[BUNDLE.index("var laterLanguages") :]
    for name in ("c", "cpp", "java", "javascript", "css", "python"):
        assert not re.search(rf"""insertBefore\(["']{name}["']""", later)


def test_less_common_languages_wait_until_they_are_used():
    later = set(re.findall(r'^"([^"]+)": \[\[', BUNDLE, re.M))
    assert {"hcl", "ini", "makefile"} <= later
    assert not later & set(bundle_prism.COMMON)
    assert not later & bundle_prism.ADD_ONS
