#!/usr/bin/env python3
"""Write `app/resources/prism-bundle.js`, which colors code in both apps, from Prism's npm package.

    python3 app/scripts/bundle_prism.py [prismjs-VERSION.tgz]

Without a file it downloads the package. The common languages load with the bundle. The rest
only once one is asked for: all at once they take ten times as long to load.
"""

import base64
import hashlib
import io
import json
import sys
import tarfile
import urllib.request
from pathlib import Path

VERSION = "1.29.0"
# As npm publishes it, `dist.integrity`.
SHA512 = "Kx/1w86q/epKcmte75LNrEoT+lX8pBpavuAbvJWRXar7Hz8jrtF+e3vY751p0R8H9HdArwaCTNDDzHg/ScJK1Q=="
URL = f"https://registry.npmjs.org/prismjs/-/prismjs-{VERSION}.tgz"

# In this order, each after what it needs. `clike` comes again, as `javascript` changes the
# first one, which others begin with.
COMMON = """
    markup css clike javascript markup-templating scss sass less typescript jsx tsx
    clike c cpp rust go zig swift objectivec java kotlin scala groovy clojure csharp fsharp
    python ruby php perl lua elixir erlang haskell ocaml reason lisp scheme dart crystal
    bash powershell json yaml toml sql markdown latex wasm wgsl graphql diff git http regex
    docker nginx
""".split()
# These change a common language for good, for the sake of a dialect or its comments. Not all of
# them say so in `components.json`.
ADD_ONS = {
    "cilkc", "cilkcpp", "css-extras", "javadoc", "javadoclike", "jsdoc", "js-extras",
    "js-templates", "opencl", "phpdoc", "php-extras", "xml-doc",
}  # fmt: skip

SCRIPTS = Path(__file__).resolve().parent
BUNDLE = SCRIPTS.parent / "resources" / "prism-bundle.js"


def listed(value: str | list[str] | None) -> list[str]:
    return [value] if isinstance(value, str) else list(value or [])


def bundle(package: tarfile.TarFile) -> str:
    def read(name: str) -> str:
        return package.extractfile(f"package/{name}").read().decode().strip()

    known = json.loads(read("components.json"))["languages"]
    del known["meta"]
    aliases = {alias: name for name, each in known.items() for alias in listed(each.get("alias"))}

    def needs(name: str) -> list[str]:
        """What has to be there first. Without the optional ones, parts would stay plain."""
        each = known[name]
        found = [
            need for key in ("require", "modify", "optional") for need in listed(each.get(key))
        ]
        found = [aliases.get(need, need) for need in found]
        return [need for need in dict.fromkeys(found) if need not in ADD_ONS]

    later = sorted(known.keys() - set(COMMON) - ADD_ONS)
    templates = [name for name in later if "markup-templating" in needs(name)]
    license_lines = read("LICENSE").splitlines()
    lines = [
        f"// Prism.js v{VERSION}, bundled by app/scripts/bundle_prism.py - DO NOT EDIT",
        "//",
        *(f"// {line}".rstrip() for line in license_lines),
        "",
        read("components/prism-core.min.js"),
        *(read(f"components/prism-{name}.min.js") for name in COMMON),
        "var laterLanguages = {",
        *(
            f"{json.dumps(name)}: [{json.dumps([n for n in needs(name) if n in later])}, "
            f"function () {{{read(f'components/prism-{name}.min.js')}\n}}],"
            for name in later
        ),
        "};",
        f"var languageAliases = {json.dumps({a: n for a, n in aliases.items() if n in later})};",
        f"var templateLanguages = {json.dumps(dict.fromkeys(templates, True))};",
        (SCRIPTS / "prism_tokens.js").read_text().strip(),
    ]
    print(f"{len(set(COMMON))} languages to begin with, {len(later)} later")
    return "\n".join(lines) + "\n"


def main() -> None:
    if len(sys.argv) > 1:
        data = Path(sys.argv[1]).read_bytes()
    else:
        with urllib.request.urlopen(URL, timeout=60) as response:
            data = response.read()
    if base64.b64encode(hashlib.sha512(data).digest()).decode() != SHA512:
        sys.exit(f"This is not prismjs {VERSION} as it was published.")
    with tarfile.open(fileobj=io.BytesIO(data)) as package:
        BUNDLE.write_text(bundle(package))


if __name__ == "__main__":
    main()
