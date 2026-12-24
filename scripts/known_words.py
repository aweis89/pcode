"""Rebuild the words dictation leaves as heard (app/macos/PCode/PCodeSpeechKnownWords.swift).

Run on a Mac after changing the built-in names (`builtInTerms`, `popular`) or the matching rules:

    uv run python scripts/known_words.py

Candidates are popular tools, common US names and the words added by hand below. Only those the
Mac dictionary doesn't have and matching would otherwise swap for a built-in name are kept, so the
result is short. Read the diff: a word that is really a mishearing of a listed name doesn't belong.
"""

import json
import re
import subprocess
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "app/macos/PCode"
OUTPUT = APP / "PCodeSpeechKnownWords.swift"

BREW = "https://formulae.brew.sh/api/analytics/install-on-request/365d.json"
PYPI = "https://hugovk.github.io/top-pypi-packages/top-pypi-packages.min.json"
CENSUS = "https://www2.census.gov/topics/genealogy/1990surnames/dist."

# Common words the rankings miss: npm and web names, protocols, commands and non-US names.
# Ones that don't need protecting are filtered out like the rest.
ADDED = """
    npx npmrc nvm tsx jsx tsc esbuild nestjs nuxt vuex vitest webhook websockets webrtc webapi
    webgl webgpu wasm xaml html xhtml css scss gson geojson jsonl jsonb toml yml ini env dotenv
    grpc protobuf openid openapi opengl opencl openmp openxml openssl oidc saml jwt cors csrf
    ssr sso ssh sshd ssl tls kubelet kubeadm kubeconfig kustomize kubectx minikube configmap
    daemonset statefulset etcd istio podman buildah dockerfile dockerignore containerd
    cloudfront cloudwatch lambda dynamodb postgis mongoose mongosh sqlx sqlc psql redux zustand
    prisma drizzle svelte remix astro bun deno pip pipx conda venv mypy ruff pylint pyright
    jupyter ipython matplotlib scipy keras cuda ollama llama qwen mistral grok langchain
    huggingface rustc rustup clippy tokio golangci gofmt clang cmake gcc gdb lldb sudo chmod
    chown grep ripgrep awk sed fzf curl wget rsync cron crontab systemd launchd stdin stdout
    stderr readme changelog gitignore gitops github gists linter linting formatter refactor
    async await struct enum mutex regex regexes stdlib middleware backend frontend devops config
    configs auth admin monorepo submodule worktree worktrees subagent subagents codebase
    hostname namespace tokenizer jiri jose jorge juan priya pandya rahul anjali deepak sanjay
    vikram ankit nikhil rohit arjun amit wei jing ming xiao yuki kenji hiroshi satoshi olga
    sergei dmitri natasha ivan igor pavel tomas marek agnieszka katarzyna piotr lukasz lars sven
    bjorn soren ingrid astrid niamh siobhan aoife ciaran mohammed ahmed fatima aisha omar yusuf
    mehmet emre noam avi shira moshe yael adguard aks antlr apns appdata auths avs bson busybox
    chatbots chmods classdef clojure cloudera cloudinary cloudtrail coursera cpython csi
    dataproc dataflow directus dirent docgen elasticache fastai fastcsv fastify filebased
    flatpak fstab gemfile gitea githooks gitlens gitrebase goland graphiql gravatar homebridge
    interop iops iot iter jslint junit kubens kubespec kubuntu xubuntu lubuntu mailto matomo
    mongod mongodump mongoid mssql napi nvim nodemon noindex npmjs pnpx nodered openbase openbsd
    opencli openfga opensolaris openvz pacman patreon postback postcss postgre postgrejs
    postmarketos postprocess preact punycode readmes readdir redhat redmine redoc reindex
    repatch rmdir setitem ssd sse ssm swiftype tslint tseslint webapp webapps webhooks
    webtorrent webworker webworkers
""".split()

FILTER = """
import AppKit
let names = PCodeSpeechCleanup.builtInTerms + PCodeSpeechNames.popular
func isWord(_ word: String) -> Bool {
    [word, word.capitalized].contains {
        NSSpellChecker.shared.checkSpelling(
            of: $0, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0,
            wordCount: nil
        ).location == NSNotFound
    }
}
while let word = readLine() {
    guard !isWord(word) else { continue }
    // The matcher looks up a plural by its singular.
    let needed = (word.hasSuffix("s") ? [word] : [word, word + "s"]).contains { form in
        PCodeSpeechNames.apply(form, names: names, unknown: [form], known: []).text != form
    }
    if needed { print(word) }
}
"""


def fetch(url: str) -> str:
    request = urllib.request.Request(url, headers={"User-Agent": "pcode-known-words"})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read().decode()


def candidates() -> set[str]:
    formulas = [item["formula"] for item in json.loads(fetch(BREW))["items"][:1500]]
    brew = [formula.split("/")[-1].split("@")[0] for formula in formulas]
    pypi = [row["project"] for row in json.loads(fetch(PYPI))["rows"][:1500]]
    people = [
        line.split()[0]
        for file, count in (("all.last", 5000), ("male.first", 1000), ("female.first", 1500))
        for line in fetch(CENSUS + file).splitlines()[:count]
    ]
    words = {word.lower() for word in [*brew, *pypi, *people, *ADDED]}
    return {word for word in words if re.fullmatch("[a-z]{3,}", word)}


def needed(words: set[str]) -> list[str]:
    """The words matching would wrongly swap, found by running the app's own matcher."""
    with tempfile.TemporaryDirectory() as folder:
        main, binary = Path(folder, "main.swift"), Path(folder, "filter")
        main.write_text(FILTER)
        sources = [APP / f"PCodeSpeech{name}.swift" for name in ("Names", "Cleanup", "KnownWords")]
        subprocess.run(["xcrun", "swiftc", "-O", "-o", binary, main, *sources], check=True)
        return subprocess.check_output([binary], input="\n".join(sorted(words)), text=True).split()


def render(words: list[str]) -> str:
    lines, line = [], "       "
    for word in words:
        if len(line) + len(word) + 1 > 108:
            lines.append(line)
            line = "       "
        line += f" {word}"
    body = "\n".join([*lines, line])
    return f'''// Written by scripts/known_words.py. Edit that and run it again.

extension PCodeSpeechNames {{
    /// Tools and people's names that aren't in the Mac dictionary and are spelled close to a
    /// built-in name ("podman", "Postman"), but are right as heard.
    static let known = Set("""
{body}
        """.split(whereSeparator: \\.isWhitespace).map(String.init))
}}
'''


if __name__ == "__main__":
    words = needed(candidates())
    OUTPUT.write_text(render(words))
    print(f"{len(words)} words written to {OUTPUT.relative_to(ROOT)}")
