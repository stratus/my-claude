---
description: Design-First principle — Elephant-Goldfish Model for AI-assisted development
---

# Design First

A design doc is good when a blank-slate fresh session (the "Goldfish") can read it and
produce the same implementation the context-rich session that wrote it (the "Elephant")
would. Write the design doc before code; run `/egm` to verify it before `/implement`.
The full done-criteria (files listed, rejected alternatives, acceptance criteria,
Session Recovery block) live in the `/plan` and `/egm` skills. If a session crashes
mid-implementation, feed the plan's Session Recovery block — not conversation history —
to a new session.
