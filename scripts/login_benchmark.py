"""Run the opt-in WebKit classifier benchmark. See dev/login-benchmark.md."""

import hashlib
import json
import os
import subprocess
import sys
import tarfile
import tempfile
from collections import Counter
from html import escape
from html.parser import HTMLParser
from pathlib import Path

SHA256 = "e2e3aa7aa04b9d71cc5fffe278dfc32bd46a4947e750e0d9594c0861d03805b6"
ROLES = {"username": {"username", "emailAddress"}, "password": {"password", "password.current"}}


class Structure(HTMLParser):
    """Rebuild inert HTML. Never pass through text, raw tags, values, CSS, URLs or handlers."""

    containers = {"form", "fieldset", "div", "span", "label", "template"}
    attributes = {
        "type",
        "name",
        "id",
        "form",
        "role",
        "autocomplete",
        "placeholder",
        "aria-label",
        "hidden",
        "disabled",
        "readonly",
        "maxlength",
        "data-manual-scoring",
    }

    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag == "input" or tag in self.containers:
            self.parts.append(f"<{tag}")
            for key, value in attrs:
                if key in self.attributes:
                    self.parts.append(f' {key}="{escape(value or "")}"')
            self.parts.append(">")

    def handle_endtag(self, tag):
        if tag in self.containers:
            self.parts.append(f"</{tag}>")


def fixtures(path):
    if hashlib.sha256(path.read_bytes()).hexdigest() != SHA256:
        sys.exit("Unexpected archive digest; see dev/login-benchmark.md")
    forms = {}
    with tarfile.open(path) as archive:
        for entry in archive:
            name = Path(entry.name)
            if name.parent.name == "test-forms" and name.name.endswith(
                ("_login.html", "_signup.html", "_checkout.html")
            ):
                parser = Structure()
                parser.feed(archive.extractfile(entry).read().decode())
                parser.close()
                forms[name.name] = "".join(parser.parts)
    return forms


def report(rows):
    logins = [r for name, r in rows.items() if name.endswith("_login.html")]
    pairs = correct_pairs = 0
    scores = {role: Counter() for role in ROLES}
    wrong_labels = Counter()
    for row in logins:
        expected = correct = 0
        for role, accepted in ROLES.items():
            gold = {
                i
                for i, label in enumerate(row["labels"])
                if accepted.intersection(label.split(" OR "))
            }
            pick = row[role]
            if not gold:
                scores[role]["unscored picks"] += pick >= 0
                continue
            expected += 1
            correct += pick in gold
            scores[role]["expected"] += 1
            if pick in gold:
                scores[role]["correct"] += 1
            elif pick < 0:
                scores[role]["missed"] += 1
                scores[role]["missed with multiple password inputs"] += row["passwordCount"] > 1
            else:
                scores[role]["wrong"] += 1
                wrong_labels[role, row["labels"][pick]] += 1
        pairs += expected == 2
        correct_pairs += correct == 2
    print(f"login ({len(logins)}): both correct {correct_pairs}/{pairs}")
    for role, score in scores.items():
        print(f"  {role}: {dict(score)}")

    print(f"  wrong targets (role, label): {dict(wrong_labels)}")

    for group in ("signup", "checkout"):
        forms = [r for name, r in rows.items() if name.endswith(f"_{group}.html")]
        any_pick = sum(any(row[role] >= 0 for role in ROLES) for row in forms)
        both = sum(all(row[role] >= 0 for role in ROLES) for row in forms)
        print(f"{group}: any login target {any_pick}/{len(forms)}, both {both}")
        for role in ROLES:
            labels = Counter(row["labels"][row[role]] for row in forms if row[role] >= 0)
            print(f"  {role}: {labels.total()} {dict(labels)}")


def main():
    if len(sys.argv) != 2:
        sys.exit("Usage: uv run scripts/login_benchmark.py ARCHIVE.tar.gz")
    forms = fixtures(Path(sys.argv[1]))
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "forms.json").write_text(json.dumps(list(forms.values())))
        subprocess.run(
            ["make", "app-test", "ONLY=PCodeLoginBenchmark"],
            env={**os.environ, "TEST_RUNNER_PCODE_LOGIN_BENCHMARK": tmp},
            check=True,
        )
        scores = json.loads((root / "scores.json").read_text())
        report(dict(zip(forms, scores, strict=True)))


if __name__ == "__main__":
    main()
