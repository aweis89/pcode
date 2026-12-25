"""The time a running turn's clock counts from."""

from pcode.ui import Activity


def test_steering_keeps_the_turns_clock_and_a_new_prompt_restarts_it(monkeypatch):
    now = 1000.0
    monkeypatch.setattr("pcode.activity.time", lambda: now)
    activity = Activity()
    activity.start_prompt("fix it")
    now = 1720.0
    activity.start_prompt("and the tests", steering=True)
    assert (activity.prompt, activity.prompt_started) == ("and the tests", 1000.0)
    activity.finish_prompt("done")
    activity.start_prompt("next")
    assert activity.prompt_started == 1720.0
