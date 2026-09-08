---
name: bulk-read
description: Read or summarize large or many files via a haiku subagent that returns structured bullets with line numbers, keeping file contents out of main context.
model: haiku
argument-hint: "[files/globs] [question]"
---

# Bulk-Read Skill

Delegates bulk file reading to a cheap subagent so large file contents never enter the
main context window (they would otherwise be re-sent with every subsequent request).
Modeled on Spotify's Portal bulk-reader pattern, using native subagents.

## When to Use

- The read-shunt hook redirected a large unranged Read here
- Surveying several files to understand structure, patterns, or where something lives
- Summarizing logs, generated files, or vendored code
- Any read where you need the *facts from* a file, not the file itself, in context

**Do NOT use when** you are about to edit the file (editing needs reliable line
numbers in main context — Read the specific range instead) or when the file is under
~350 lines (delegation overhead exceeds the savings).

## Process

1. Identify the target files (from `$ARGUMENTS`, the blocked read, or Glob).
2. Dispatch ONE `Explore` subagent with `model: haiku` covering all targets — use
   parallel agents only for genuinely independent questions.
3. Use this prompt contract (fill in targets and question):

   > Read <files>. Answer: <question>. Output ONLY structured bullets — exact
   > function/class/symbol names with `file:line` references. No prose, no preamble,
   > no code blocks longer than 3 lines. If a file is irrelevant to the question,
   > say so in one bullet and move on.

4. Act on the returned bullets. Do not re-Read the same files in the main context
   afterward — if a specific section turns out to matter, Read just that range using
   the line numbers the subagent reported.

## Output

The subagent's bullets, relayed or used directly. Main context gains ~10-30 lines of
structure instead of hundreds-to-thousands of raw lines.

## Examples

- `/bulk-read src/auth/*.ts — how is token refresh handled?`
- After a shunt block: dispatch for "what does hooks/pretooluse-bash.sh do phase by
  phase?" then Read only the phase that needs editing.
