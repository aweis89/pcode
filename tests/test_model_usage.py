"""The models used most of late lead the pickers."""

from pcode import model_usage
from pcode.model_ui import model_items
from pcode.model_usage import frequent, frequent_first, record
from pcode.pick_ui import visible

DAY = 24 * 3600.0
NOW = 1_800_000_000.0


def test_frequent_models_lead_by_use_and_recency():
    models = ["a:one", "a:two", "b:three"]
    assert frequent_first(models) == models
    for _ in range(3):
        record("b:three")
    record("a:two")
    assert frequent_first(models) == ["b:three", "a:two", "a:one"]


def test_old_uses_fade_below_new_ones_and_are_forgotten():
    models = ["old", "new"]
    for _ in range(3):
        record("old", now=NOW)
    record("new", now=NOW + DAY)
    assert frequent(models, now=NOW + DAY) == ["old", "new"]
    record("new", now=NOW + 9 * DAY)
    assert frequent(models, now=NOW + 9 * DAY) == ["new", "old"]
    assert frequent(models, now=NOW + 40 * DAY) == []


def test_the_model_just_switched_to_is_listed_however_much_others_are_used():
    heavy = [f"m:{n}" for n in range(6)]
    for spec in heavy:
        for _ in range(20):
            record(spec, now=NOW)
    record("m:new", now=NOW + 60)
    shown = frequent([*heavy, "m:new"], now=NOW + 60)
    assert len(shown) == model_usage.LIMIT
    assert shown[-1] == "m:new"


def test_only_what_is_on_offer_is_listed_with_typed_ids_of_active_providers():
    for spec in ("gone:model", "team:removed", "openrouter:some/model", "a:one"):
        record(spec)
    assert set(frequent(["a:one"], {"openrouter"})) == {"openrouter:some/model", "a:one"}


def test_a_damaged_file_only_loses_the_order():
    model_usage._path().parent.mkdir(parents=True, exist_ok=True)
    for text in ("not json", "[]", '{"a:one": 3, "a:two": {"score": "x", "last": 1}}'):
        model_usage._path().write_text(text)
        assert frequent_first(["a:one", "a:two"]) == ["a:one", "a:two"]
    record("a:two")
    assert frequent_first(["a:one", "a:two"]) == ["a:two", "a:one"]


def test_searching_keeps_frequent_matches_first():
    models = ["claude:claude-opus-5", "claude:claude-sonnet-5", "openai:gpt-6"]
    record("claude:claude-sonnet-5")
    items = model_items(frequent_first(models))
    assert [item.id for item in visible(items, "claude")] == [
        "claude:claude-sonnet-5",
        "claude:claude-opus-5",
    ]
