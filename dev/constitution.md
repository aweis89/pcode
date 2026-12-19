# Pcode design principles

## Build the smallest infrastructure that lets intelligent agents do their job

Start by asking what a capable agent could do with instructions, tools and a way to come back later. Put domain judgment there. Build infrastructure for the things it cannot supply for itself: durable state, access within the user's permissions, reliable wake-ups, and an interface that lets the user understand and steer the work.

For example, deciding whether a failed test is relevant to a change is agent work. Remembering which change it was, waking the right session when checks finish, and not dispatching twice are Pcode work. Let an agent describe a new process in plain language before reaching for a rule language, a new integration, or another preference.

- Trust a useful answer without requiring a verifier for every domain. Distinguish the agent's report from independently observed facts. Where live information is cheap and useful, show it.
- Make the user's intent and limits durable. A prompt, a file in a checkout, or a tool result cannot grant permissions, satisfy a human approval, or silently expand the scope of future automation.
- Keep routine work quiet. Show what needs a decision, what is waiting, and what came out of the work. Let the user follow the process without requiring them to read it to find the result.
- Prefer a small, composable capability to hardcoding the workflows we happen to know today. Test the choice with a second, unrelated example. Can someone teach Pcode a new kind of work without changing Pcode?

[Work Types](work-types.md) applies these principles to long-lived responsibilities.
