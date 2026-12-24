"""Defaults commands, shared by the CLI and interactive terminal.

Editing defaults deliberately does not mutate a running conversation. In-session
shortcuts change both the active setting and its saved default; the terminal also
applies layout-only settings (`attach_tasks`, `attach_activity`, `tasks_max_height`,
`task_style`, `frame_style`,
`tool_glyphs`, `tool_max_lines`, `tool_linger_seconds` and `show_hints`) immediately.

`config project ...` edits the workspace's `.pcode/preferences.json`, which is
layered over the user file at launch (except for `USER_ONLY` keys).
"""

import json
from collections.abc import Sequence
from pathlib import Path

from pcode.preferences import (
    MODEL_EFFORTS_KEY,
    PROFILE_SCOPED_SETTINGS,
    SETTINGS,
    USER_ONLY,
    Setting,
    _effective_profile_id,
    blocked_project_keys,
    canonical,
    load_preferences,
    preferences_path,
    profile_preferences_path,
    project_preferences_path,
    read_preferences,
    update_preferences,
    valid_preferences,
    valid_profile_preferences,
)

USAGE = "config [list | diff | path | get KEY | set KEY VALUE | unset KEY | reset | project ...]"
PROJECT_USAGE = "config project [list | path | set KEY VALUE | unset KEY | reset]"

# The terminal reapplies these after a config edit. Shared with the browser so
# its timing hints cannot drift from the command's immediate-update behavior.
IMMEDIATE_SETTINGS = frozenset(
    {
        "attach_tasks",
        "attach_activity",
        "tasks_max_height",
        "tasks_min_rows",
        "tasks_min_columns",
        "task_style",
        "frame_style",
        "tool_glyphs",
        "tool_max_lines",
        "tool_linger_seconds",
        "show_hints",
        "live_edits",
    }
)

# Resetting clears every per-repository extension grant, so say so rather than
# leaving the next launch to re-prompt unexplained.
_RESET_NOTICE = {
    "trusted_projects": "repositories must be trusted again",
}


def listed_settings() -> list[str]:
    """The settings `list` and completion show."""
    return list(SETTINGS)


def _setting(key: str) -> Setting:
    if key not in SETTINGS:
        raise ValueError(f"Unknown setting '{key}'. Available: {', '.join(listed_settings())}")
    return SETTINGS[key]


def _effective(data: dict, key: str) -> str | None:
    setting = SETTINGS[key]
    value = canonical(key, data.get(key))
    if isinstance(value, str):
        try:
            setting.validate(key, value)
        except ValueError:
            pass
        else:
            return value
    return setting.default


def _profile_label() -> str:
    from pcode.profiles import active_profile_name, load_profiles

    if name := active_profile_name():
        return name
    profile = load_profiles().profile(_effective_profile_id())
    return profile.name if profile is not None and not profile.is_default else "profile"


def _valid_profile_data(path: Path | None) -> dict[str, str | None]:
    if path is None:
        return {}
    return valid_profile_preferences(read_preferences(path))


def _effective_data() -> dict:
    """User, profile, and project files read strictly, so a broken one is reported."""
    data = valid_preferences(read_preferences())
    for key, value in _valid_profile_data(profile_preferences_path()).items():
        if value is None:
            data.pop(key, None)
        else:
            data[key] = value
    project = project_preferences_path()
    if project is not None:
        valid_project = valid_preferences(read_preferences(project))
        blocked = blocked_project_keys(valid_project)
        data.update({k: v for k, v in valid_project.items() if k not in blocked})
    return data


def _reset(path: Path | None, label: str, *, include_profile: bool = False) -> str:
    """Drop every known setting, leaving unrecognized keys the file may carry."""
    # Per-model efforts are a setting in every sense a user cares about, so a
    # reset must clear them too even though they live outside SETTINGS.
    target = path or preferences_path()
    known = set(SETTINGS) | {MODEL_EFFORTS_KEY}
    global_removed = set(read_preferences(target)) & known
    if global_removed:
        update_preferences({}, remove=tuple(sorted(global_removed)), path=target)
    profile_removed: set[str] = set()
    if include_profile:
        profile_path = profile_preferences_path()
        if profile_path is not None and profile_path.exists():
            profile_removed = set(read_preferences(profile_path)) & PROFILE_SCOPED_SETTINGS
            if profile_removed:
                update_preferences({}, remove=tuple(sorted(profile_removed)), path=profile_path)
    ordered = sorted(global_removed | profile_removed)
    if not ordered:
        return f"No {label} defaults to reset."
    if profile_removed and global_removed:
        scope = f"{label} and profile ({_profile_label()})"
    elif profile_removed:
        scope = f"profile ({_profile_label()})"
    else:
        scope = label
    notice = "".join(f" {_RESET_NOTICE[key]}." for key in ordered if key in _RESET_NOTICE)
    return f"Reset {scope} defaults: {', '.join(ordered)}. Applies on next launch.{notice}"


def _diff() -> str:
    """Only the settings actually changed, and which file changed them.

    A stored value equal to the default is not a difference, and neither is an
    invalid one: both leave the effective value where `list` shows it.
    """
    user = read_preferences()
    profile = _valid_profile_data(profile_preferences_path())
    project_path = project_preferences_path()
    project = valid_preferences(read_preferences(project_path)) if project_path is not None else {}
    blocked = blocked_project_keys(project)
    data = _effective_data()
    lines = []
    for key, setting in SETTINGS.items():
        value = _effective(data, key)
        if value == setting.default:
            continue
        if key in project and key not in blocked:
            source = "project"
        elif key in profile:
            source = "profile"
        else:
            source = "user"
        default = "unset" if setting.default is None else setting.default
        lines.append(f"{key} = {value} (default {default}, from {source})")
    efforts = user.get(MODEL_EFFORTS_KEY)
    if isinstance(efforts, dict) and efforts:
        chosen = ", ".join(f"{model}={effort}" for model, effort in sorted(efforts.items()))
        lines.append(f"{MODEL_EFFORTS_KEY} = {chosen} (default none, from user)")
    if not lines:
        return "Every setting is at its default."
    return "\n".join(lines)


def _project_path() -> Path:
    path = project_preferences_path()
    if path is None:
        raise ValueError("No workspace is selected, so there is no project config to edit.")
    return path


def _configure_project(args: list[str]) -> str:
    action = args[0] if args else "list"
    if action == "path" and len(args) == 1:
        return str(_project_path())
    if action == "list" and len(args) == 1:
        return json.dumps(read_preferences(_project_path()), indent=2)
    if action == "set" and len(args) == 3:
        key, value = args[1:]
        value = canonical(key, value)
        if key in USER_ONLY:
            raise ValueError(f"{key} is user-only; a repository cannot set it. Use config set.")
        _setting(key).validate(key, value)
        update_preferences({key: value}, path=_project_path())
        return f"Saved project default: {key} = {value}. Applies on next launch."
    if action == "unset" and len(args) == 2:
        key = args[1]
        _setting(key)
        update_preferences({}, remove=(key,), path=_project_path())
        return f"Removed project default: {key}. Applies on next launch."
    if action == "reset" and len(args) == 1:
        return _reset(_project_path(), "project")
    raise ValueError(f"Usage: {PROJECT_USAGE}")


def configure(arguments: Sequence[str]) -> str:
    """Inspect or edit saved defaults without starting a model or session.

    `list`, `diff`, and `get` report the effective value, with the project
    overlay applied; `set`, `unset`, and `reset` edit the user file.
    """
    args = list(arguments) or ["list"]
    action = args[0]
    if action == "project":
        return _configure_project(args[1:])
    if action == "path" and len(args) == 1:
        return str(preferences_path())
    if action == "list" and len(args) == 1:
        data = _effective_data()
        return json.dumps({key: _effective(data, key) for key in listed_settings()}, indent=2)
    if action == "diff" and len(args) == 1:
        return _diff()
    if action == "get" and len(args) == 2:
        key = args[1]
        _setting(key)
        value = _effective(_effective_data(), key)
        return "null" if value is None else value
    if action == "set" and len(args) == 3:
        key, value = args[1:]
        value = canonical(key, value)
        _setting(key).validate(key, value)
        updates = {key: value}
        if key in ("model", "team") and load_preferences().get("auto_model") == "on":
            # Auto would go on choosing for new sessions, so what is set would do nothing.
            updates["auto_model"] = "off"
        update_preferences(updates)
        if key in PROFILE_SCOPED_SETTINGS and profile_preferences_path() is not None:
            return (
                f"Saved profile default ({_profile_label()}): {key} = {value}. "
                "Applies on next launch."
            )
        return f"Saved global default: {key} = {value}. Applies on next launch."
    if action == "unset" and len(args) == 2:
        key = args[1]
        setting = _setting(key)
        profile_path = profile_preferences_path()
        if key in PROFILE_SCOPED_SETTINGS and profile_path is not None:
            had_override = profile_path.exists() and key in read_preferences(profile_path)
            if had_override:
                update_preferences({}, remove=(key,))
            fallback = _effective(_effective_data(), key)
            shown = fallback if fallback is not None else "null (offline preview)"
            if not had_override:
                return f"No profile default ({_profile_label()}) for {key}; inheriting {shown}."
            return (
                f"Removed profile default ({_profile_label()}): {key} = {shown}. "
                "Applies on next launch."
            )
        update_preferences({}, remove=(key,))
        value = setting.default if setting.default is not None else "null (offline preview)"
        return f"Reset global default: {key} = {value}. Applies on next launch."
    if action == "reset" and len(args) == 1:
        return _reset(None, "global", include_profile=True)
    raise ValueError(f"Usage: {USAGE}")


def config_argument_descriptions() -> dict[str, str]:
    """Completion-menu text: the setting's purpose beside each key, its default beside values."""
    described: dict[str, str] = {
        "list": "Show every effective setting",
        "diff": "Show only settings that differ from their defaults",
        "path": "Print the user preferences file",
        "get": "Show one effective setting",
        "set": "Save a user default (applies on next launch)",
        "unset": "Remove a user default",
        "reset": "Remove every user default",
        "project": "Edit the workspace's .pcode/preferences.json",
        "project list": "Show the project file",
        "project path": "Print the project preferences file",
        "project reset": "Remove every project default",
    }
    for key, setting in SETTINGS.items():
        default = "unset" if setting.default is None else setting.default
        text = f"{setting.description} (default {default})" if setting.description else ""
        for action in ("get", "unset", "set", "project set", "project unset"):
            described[f"{action} {key}"] = text
        for value in setting.choices:
            marker = " (default)" if value == setting.default else ""
            described[f"set {key} {value}"] = f"{setting.description}{marker}"
            described[f"project set {key} {value}"] = described[f"set {key} {value}"]
    return described


def config_arguments() -> tuple[str, ...]:
    """Complete subcommands, keys, and enum values with the existing completer."""
    keys = listed_settings()
    project_keys = [key for key in keys if key not in USER_ONLY]
    return (
        "list",
        "diff",
        "path",
        "get",
        "set",
        "unset",
        "reset",
        "project",
        *(f"get {key}" for key in keys),
        *(f"unset {key}" for key in keys),
        *(f"set {key}" for key in keys),
        *(f"set {key} {value}" for key in keys for value in SETTINGS[key].choices),
        "project list",
        "project path",
        "project reset",
        *(f"project set {key}" for key in project_keys),
        *(f"project unset {key}" for key in project_keys),
        *(f"project set {key} {value}" for key in project_keys for value in SETTINGS[key].choices),
    )
