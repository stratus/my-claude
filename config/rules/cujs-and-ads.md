---
description: Critical User Journeys and Architecture Decisions — ensure projects document CUJs and ADs
---

# CUJs & Architecture Decisions

Every project documents CUJs (`docs/cujs/`) and ADs (`docs/decisions/`, Nygard ADR
format) unless a `.opted-out` sentinel file exists in that directory — **never prompt
about opted-out categories**. On first feature work with a directory missing and no
sentinel: offer to migrate docs found in non-standard locations, else ask once per
session — scaffold via `/cuj` or `/ad`, or opt out (`touch docs/cujs/.opted-out`).
When implementing: a touched CUJ's success criteria become acceptance criteria; a
wholly new user flow → suggest a CUJ; a contradicted AD or significant architectural
choice → flag it / suggest an AD. Formats, scaffolding, and staleness rules live in
the `/cuj` and `/ad` skills.
