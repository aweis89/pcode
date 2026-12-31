"""Turn discovered SKILL.md assets into slash commands the user can invoke.

The repo-context inventory already locates skills without reading them; this
module reads only each file's frontmatter, so completion can show a description
while the body still reaches the model through a normal tool read.
"""

import os
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

from pcode.commands import Command
from pcode.preferences import SETTINGS, load_preferences, load_user_preferences

PREFIX = "/skill:"

# Under the spec's free-form `metadata` map, so other assistants ignore it.
MCP_SERVERS_KEY = "metadata.pcode-mcp-servers"

# Mirrors Harness's RepoContext.asset_roots and its skills/**/SKILL.md glob.
# Importing Harness here would cost ~0.8s on the terminal's startup path, which
# the app otherwise keeps off the event loop; test_skills guards the drift.
ASSET_ROOTS = (".claude", ".agents", ".codex", ".grok")

# Ours, wherever pcode runs. Looked in last, so anyone's own skill of the same name wins.
BUNDLED = Path(__file__).parent / "bundled_skills"


@dataclass(frozen=True)
class Skill:
    """One discovered SKILL.md, named after its containing directory."""

    name: str
    path: str
    description: str = ""
    # MCP servers `/skill:NAME` enables before sending the skill's prompt.
    mcp_servers: tuple[str, ...] = ()


def _frontmatter(path: Path) -> dict[str, str]:
    """Read the leading `---` block as flat `key: value` pairs.

    Indented pairs under a top-level `metadata:` are kept as `metadata.<key>`;
    other nesting is ignored. Skills are authored for other assistants, so treat
    anything unparsable as absent rather than failing the launch.
    """
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return {}
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return {}
    fields = {}
    section = ""
    for line in lines[1:]:
        if line.strip() == "---":
            break
        key, separator, value = line.partition(":")
        if not separator or not key.strip():
            continue
        value = value.strip().strip("\"'")
        if not key[0].isspace():
            section = key.strip().lower()
            fields[section] = value
        elif section == "metadata":
            fields[f"metadata.{key.strip().lower()}"] = value
    return fields


def _names(value: str) -> tuple[str, ...]:
    """Split a comma- or space-separated list, dropping duplicates in order."""
    return tuple(dict.fromkeys(value.replace(",", " ").split()))


def skill_dirs(workspace: Path, *, trusted: bool | None = None) -> list[Path]:
    """Resolve the configured skill directories against `workspace`.

    In an untrusted folder, reads `skill_dirs` from user preferences only so an
    untrusted repository's `.pcode/preferences.json` cannot inject external
    skill directories or shadow the user's own `skill_dirs`.
    """
    if trusted is None:
        from pcode.trust import is_folder_trusted

        trusted = is_folder_trusted(workspace)
    prefs = load_preferences() if trusted else load_user_preferences()
    configured = prefs.get("skill_dirs", SETTINGS["skill_dirs"].default) or ""
    directories = []
    for entry in configured.split(os.pathsep):
        entry = entry.strip()
        if not entry:
            continue
        path = Path(entry).expanduser()
        directories.append(path if path.is_absolute() else workspace / path)
    return directories


def _reference(path: Path, workspace: Path) -> str:
    """Name the file for the model: workspace-relative inside, absolute outside."""
    if path.is_relative_to(workspace):
        return path.relative_to(workspace).as_posix()
    return path.as_posix()


def discover_skills(workspace: Path, *, trusted: bool | None = None) -> list[Skill]:
    """Locate skills, keeping the first of any duplicated name.

    Workspace asset roots come first, so a project skill shadows a user-level one
    of the same name. In an untrusted folder, workspace-local skill roots are
    skipped so unreviewed repository skills do not register as slash commands
    or shadow user-level skills.
    """
    workspace = workspace.resolve()
    if trusted is None:
        from pcode.trust import is_folder_trusted

        trusted = is_folder_trusted(workspace)
    roots = [workspace / root / "skills" for root in ASSET_ROOTS] if trusted else []
    configured = skill_dirs(workspace, trusted=trusted)
    if not trusted:
        external = []
        for directory in configured:
            try:
                if not directory.resolve().is_relative_to(workspace):
                    external.append(directory)
            except OSError:
                continue
        configured = external
    skills: dict[str, Skill] = {}
    for directory in [*roots, *configured, BUNDLED]:
        for path in sorted(directory.glob("**/SKILL.md")):
            if not path.is_file():
                continue
            name = path.parent.name.strip().replace(" ", "-")
            if not name or name in skills:
                continue
            fields = _frontmatter(path)
            skills[name] = Skill(
                name,
                _reference(path, workspace),
                fields.get("description", ""),
                _names(fields.get(MCP_SERVERS_KEY, "")),
            )
    return list(skills.values())


def load_skill(prompt: str, workspace: Path) -> tuple[Skill, str] | None:
    """The skill `prompt` invokes and its SKILL.md text, or None for any other prompt.

    Raises OSError when the file cannot be read.
    """
    if not prompt.startswith(PREFIX):
        return None
    name = prompt.removeprefix(PREFIX).split(maxsplit=1)[:1]
    skill = next((s for s in discover_skills(workspace) if [s.name] == name), None)
    if skill is None:
        return None
    return skill, (workspace / skill.path).read_text(errors="replace")


def skill_prompt(skill: Skill, text: str, prompt: str, workspace: Path) -> str:
    """What the model is sent for `prompt`: the instructions, then the user's request.

    The path comes first and the request last, so both survive a compaction
    clipping the middle, and the model can reach the skill's other files.
    """
    path = workspace / skill.path
    parts = [
        f'Use the "{skill.name}" skill. Follow its instructions below, from {path}. '
        f"Relative paths to the skill's own files start at {path.parent}.",
        f"<skill>\n{text.strip()}\n</skill>",
    ]
    if argument := prompt.removeprefix(PREFIX + skill.name).strip():
        parts.append(f"The user's request for this skill:\n\n{argument}")
    return "\n\n".join(parts)


def skill_style() -> str:
    return load_preferences().get("skill_commands", SETTINGS["skill_commands"].default)


def skill_commands(
    skills: Sequence[Skill],
    handler: Callable[[Skill, str], None],
    style: str | None = None,
) -> list[Command]:
    """Build the commands for `skills`, in the configured naming style."""
    style = style or skill_style()
    if style == "off":
        return []
    commands = []
    for skill in skills:
        names = [PREFIX + skill.name] if style != "bare" else []
        if style in ("bare", "both"):
            names.append("/" + skill.name)
        if style == "bare":
            # The form a prompt is kept in, so a recalled one can be sent again.
            names.append(PREFIX + skill.name)
        description = skill.description or f"Run the {skill.name} skill ({skill.path})"
        # Skill descriptions are written for a model, not for a completion menu.
        if len(description) > 96:
            description = description[:95].rstrip() + "…"
        commands.append(
            Command(
                names[0],
                description,
                lambda argument, skill=skill: handler(skill, argument),
                aliases=tuple(names[1:]),
                free_arguments=True,
                group="Skills",
            )
        )
    return commands
