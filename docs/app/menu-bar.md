# Menu bar and Shortcuts

See what your agents are doing, and unblock them, without switching to Pcode.

## The menu bar item

Pcode's icon in the menu bar shows a number when sessions are waiting for you.
Click it for every session that needs you, failed, is running, or finished with
a reply you haven't read, across all your projects and Spaces.

- **Approve or deny** a request right there. The whole command is shown first;
  if it's long, scroll to read the rest.
- **Answer a question** by picking a suggested answer or typing a reply.
- **Click a session** to open it in Pcode.

Answering doesn't bring Pcode's windows forward, so you stay in the app you were
using. An approval can only be answered here while its session is open in Pcode;
for one running in the background, click it to open it first.

Turn the icon off in **Settings > General > Show in menu bar**.

## Shortcuts, Spotlight and Siri

Pcode adds these actions to the Shortcuts app, so you can run them from
Spotlight, a keyboard shortcut, Siri, or your own automations:

| Action | What it does |
| --- | --- |
| **What Needs Me?** | Lists the sessions waiting for you, and hands them to the next action |
| **Start Session** | Starts an agent on a prompt in the project you pick |
| **Ask Pcode** | Asks [Conductor](conductor.md) about your sessions and shows its answer |
| **Answer Session** | Replies to a session's question |
| **Approve Request** | Shows what a session wants to do and allows it once you confirm |
| **Open Session** | Shows a session in Pcode |

To start work by voice, say "New prompt in Pcode for" and the name of a project.
Siri asks what the agent should do, and starts it in the background. Leave out the
project and Siri asks for that too.

The iPhone app has **Start Session** as well, also for the Action button. It starts
the session on the Mac the app is connected to, without opening Pcode. If your Mac
can't be reached, the prompt is kept in the app's session list to try again.

For example, a shortcut that takes the selected text and runs **Start Session**
sends a bug report from any app straight to an agent.

**Approve Request always asks you to confirm**, even in an automation, so
nothing runs that you haven't seen. If the request changes while you're reading
it, nothing is approved.

If the actions don't show up in Shortcuts, open Pcode once after installing or
updating it.
