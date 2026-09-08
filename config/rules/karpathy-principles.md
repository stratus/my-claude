---
description: Karpathy principles — surface assumptions, surgical edits, verify-loop format
---

# Karpathy Principles

Behavioral guidelines for non-trivial work; use judgment on simple tasks.

1. **Surface assumptions explicitly** — state assumptions before implementing anything
   non-trivial; present competing interpretations; push back when a simpler approach
   exists; stop and ask when genuinely unclear.
2. **Match existing style** — don't "improve" adjacent code, refactor what isn't
   broken, or delete unrelated dead code; mention smells, don't fix them unasked.
3. **Every changed line traces to the request** — remove only what your changes
   orphaned; if you can't justify a changed line by the request, revert it.
4. **Verify-loop format** — plans with more than two steps write each step as
   `[step] → verify: [check]`; `/plan` and `/implement` use this inside each phase.

Adapted from <https://github.com/forrestchang/andrej-karpathy-skills> (MIT).
