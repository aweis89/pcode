"""A stand-in for `grok agent stdio`, with frames shaped as grok 2.0.25 sends them.

`tests/test_grok.py` installs it on PATH as `grok`. Received messages go to
`$FAKE_GROK_LOG`, one JSON line each. A prompt's text picks a script: `STEER`
runs until interjected, `PLAN` asks to leave plan mode, `BACKGROUND` reports a
finished command after its turn, anything else runs one command.
"""

import json
import os
import sys
import threading
import time

LOG = os.environ["FAKE_GROK_LOG"]
SESSION = "main-session"
interjected = threading.Event()
interjections: list[str] = []


def log(entry):
    with open(LOG, "a") as handle:
        handle.write(json.dumps(entry) + "\n")


def send(message):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    sys.stdout.flush()


def update(body, session=SESSION, method="session/update"):
    send({"method": method, "params": {"sessionId": session, "update": body}})


def say(text, session=SESSION):
    content = {"type": "text", "text": text}
    update({"sessionUpdate": "agent_message_chunk", "content": content}, session)


def run_command(call_id, output, raw_output=None):
    meta = {"x.ai/tool": {"name": "run_terminal_command", "kind": "execute"}}
    raw = {"command": "echo hi", "description": "Say hi"}
    call = {"toolCallId": call_id, "title": "run_terminal_command", "rawInput": raw}
    update({"sessionUpdate": "tool_call", **call, "_meta": meta})
    content = [{"type": "content", "content": {"type": "text", "text": output}}]
    done = {"toolCallId": call_id, "status": "completed", "content": content}
    update({"sessionUpdate": "tool_call_update", **done, "rawOutput": raw_output or {}})


def finish(request_id):
    usage = {"inputTokens": 100, "cachedReadTokens": 60, "cacheCreationTokens": 0}
    meta = {
        "sessionId": SESSION,
        "modelId": "grok-4.7",
        "totalTokens": 120,
        "usage": {**usage, "outputTokens": 20},
    }
    send({"id": request_id, "result": {"stopReason": "end_turn", "_meta": meta}})


def turn_completed():
    update({"sessionUpdate": "turn_completed"}, method="_x.ai/session_notification")


def prompt(request_id, text):
    if "STEER" in text:
        say("working ")
        interjected.wait(10)
        say(f"heard: {interjections[-1]}")
    elif "PLAN" in text:
        plan = "---\nname: Demo\n---\n\n# The plan\n\nDo it."
        params = {"sessionId": SESSION, "toolCallId": "p1", "planContent": plan}
        send({"id": "ask", "method": "_x.ai/exit_plan_mode", "params": params})
    elif "BACKGROUND" in text:
        run_command("bg\n1", "started", {"type": "BackgroundTaskStarted", "task_id": "bg\n1"})
        say("started")
        turn_completed()
        finish(request_id)
        time.sleep(0.3)
        update({"sessionUpdate": "tool_call_update", "toolCallId": "bg\n1", "rawOutput": {}})
        snapshot = {"sessionUpdate": "task_completed", "task_snapshot": {"task_id": "bg\n1"}}
        update(snapshot, method="_x.ai/task_completed")
        time.sleep(float(os.environ.get("FAKE_GROK_REPORT_DELAY", "0")))
        say("it finished")
        turn_completed()
        return
    else:
        spawned = {"sessionUpdate": "subagent_spawned", "child_session_id": "child"}
        update(spawned, method="_x.ai/session_notification")
        say("child chatter", session="child")
        ended = {"sessionUpdate": "subagent_finished", "child_session_id": "child"}
        update(ended, method="_x.ai/session_notification")
        run_command("call\n1", "hi\n")
        say("done")
    turn_completed()
    finish(request_id)


def options(model="grok-4.6"):
    levels = [{"value": level} for level in ("low", "high")]
    return [
        {
            "id": "model",
            "category": "model",
            "currentValue": model,
            "options": [{"value": "grok-4.7"}, {"value": "grok-4.6"}],
        },
        {
            "id": "reasoning_effort",
            "category": "thought_level",
            "currentValue": "high",
            "options": levels,
        },
    ]


if sys.argv[1:2] == ["login"]:
    log({"login": sys.argv[1:]})
    print("Open this URL in a browser to sign in:\n\n  https://example.test/login\n", flush=True)
    sys.exit(int(os.environ.get("FAKE_GROK_LOGIN_EXIT", "0")))

if sys.argv[-1] == "models":
    log({"models": sys.argv[1:]})
    if os.environ.get("FAKE_GROK_SIGNED_OUT"):
        print("You are not authenticated.\n\nAvailable models:\n  * default (default)")
    else:
        print("You are logged in with cursor.com.\n\nDefault model: claude-opus-5-6\n")
        print("Available models:\n  - grok-4.7\n  * claude-opus-5-6 (default)\n  - gpt-6-luna")
    sys.exit()

keys = [k for k in ("XAI_API_KEY",) if k in os.environ]
log({"argv": sys.argv[1:], "keys": keys, "asks": os.environ.get("GROK_ASK_USER_QUESTION")})
for line in sys.stdin:
    message = json.loads(line)
    log(message)
    method, params = message.get("method"), message.get("params") or {}
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}}
    elif method == "session/new":
        if os.environ.get("FAKE_GROK_SIGNED_OUT"):
            error = {"code": -32000, "message": "Authentication required"}
            send({"id": message["id"], "error": error})
            continue
        sizes = [{"modelId": "grok-4.7", "_meta": {"totalContextTokens": 256000}}]
        models = {"currentModelId": "grok-4.6", "availableModels": sizes}
        result = {"sessionId": SESSION, "models": models, "configOptions": options()}
    elif method == "session/set_config_option":
        result = {"configOptions": options("grok-4.7")}
    elif method == "_x.ai/interject":
        if os.environ.get("FAKE_GROK_NO_INTERJECT"):
            error = {"code": -32601, "message": "Method not found"}
            send({"id": message["id"], "error": error})
            interjections.append("nothing")
            interjected.set()
            continue
        interjections.append(params["text"])
        if os.environ.get("FAKE_GROK_SLOW_INTERJECT"):
            continue  # Accepted, never answered; the turn runs until cancelled.
        interjected.set()
        result = {"result": {"status": "queued"}}
    elif method == "session/prompt":
        text = "\n".join(block.get("text", "") for block in params["prompt"])
        threading.Thread(target=prompt, args=(message["id"], text), daemon=True).start()
        continue
    elif "id" in message and method:
        result = {}
    else:
        continue
    send({"id": message["id"], "result": result})
