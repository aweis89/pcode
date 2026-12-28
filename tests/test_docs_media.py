"""scripts/docs_media.py: local media in the built docs site must exist."""

import importlib.util
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "docs_media.py"
spec = importlib.util.spec_from_file_location("docs_media", SCRIPT)
assert spec and spec.loader
docs_media = importlib.util.module_from_spec(spec)
spec.loader.exec_module(docs_media)


@pytest.fixture
def check(tmp_path, capsys):
    """Runs the check on a site whose `app/page/` holds `html`; returns its status and errors."""
    config = tmp_path / "zensical.toml"
    config.write_text('[project]\nsite_dir = "site"\nsite_url = "https://x.example/pcode/"\n')
    page = tmp_path / "site" / "app" / "page" / "index.html"
    page.parent.mkdir(parents=True)
    (tmp_path / "site" / "index.html").write_text("")
    (tmp_path / "site" / "a b.mp4").write_text("")
    (tmp_path / "outside.mp4").write_text("")

    def run(html):
        page.write_text(html)
        status = docs_media.main(["--config", str(config)])
        return status, capsys.readouterr().err

    return run


@pytest.mark.parametrize(
    "path",
    [
        "../../a%20b.mp4",
        "../../a b.mp4#t=1",
        "/pcode/a%20b.mp4",
        "https://elsewhere.example/x.mp4",
        "//elsewhere.example/x.mp4",
        "data:image/png;base64,AAAA",
    ],
)
def test_paths_that_resolve_pass(check, path):
    assert check(f'<video poster="{path}"><source src="{path}"></video>') == (0, "")


@pytest.mark.parametrize("html", ['<video poster="{}">', '<source src="{}">'])
@pytest.mark.parametrize("path", ["../a%20b.mp4", "/a%20b.mp4", "../../../outside.mp4", "../"])
def test_a_missing_file_names_the_page_and_path(check, html, path):
    status, err = check(html.format(path))
    assert status == 1
    assert f"{Path('app/page/index.html')}: {path}" in err


def test_an_embedded_page_is_not_media(check):
    assert check('<iframe src="../"></iframe>') == (0, "")


def test_no_built_site_fails(tmp_path, capsys):
    config = tmp_path / "zensical.toml"
    config.write_text('[project]\nsite_dir = "site"\nsite_url = "https://x.example/"\n')
    assert docs_media.main(["--config", str(config)]) == 1
    assert "no built site" in capsys.readouterr().err
