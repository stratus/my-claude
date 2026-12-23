# Global Development Standards

Standards for all projects unless overridden by project-specific `.claude/CLAUDE.md`.
Detailed rules auto-load from `~/.claude/rules/`.

## Asking the User Questions

Use the `AskUserQuestion` tool for decisions, preferences, clarifications, or choices —
never a question buried in prose. 2–4 options; recommended option first, labeled
"(Recommended)"; one-line trade-off per option; `multiSelect: true` when answers aren't
mutually exclusive. It's a deferred tool — load it via `ToolSearch` with
`select:AskUserQuestion` on first need; don't fall back to prose. Don't use it for
status reports, rhetorical questions, or open-ended questions with >4 viable answers.
In plan mode, clarify with AskUserQuestion; request plan approval with ExitPlanMode.

## Workflow After Code Changes

Changes >20 lines or touching security/validation: run `code-reviewer`, then
`security-analyst` (security-sensitive files), then `docs-updater` (user-facing
changes), then commit. The pre-commit hook enforces 5 blocking gates: code review,
security review, tests pass, coverage ≥80%, docs review. Markers live in
`.git/claude-review/` and hold a hash of HEAD plus the uncommitted changes: valid
until the change set changes, per repo. Trivial carve-out: ≤20 lines + non-security + non-user-facing skips the
tests/coverage gates. Escape hatch when consciously skipping:
`~/.claude/hooks/mark-reviewed.sh --repo "<repo>" --all`.

**Commit proactively** at logical boundaries (phase ends, tests pass, feature whole) —
the 5-gate blocker is the safety net; a blocked gate means fix it, not ask. Pause to
confirm only for: sensitive infrastructure (CI/CD, deploy, auth/crypto, secrets, prod
IaC), mid-experiment states, "let me review first" sessions, possibly-pushed amends, or
diffs big enough to want splitting. Messages: `/commit-messages` or § Git.

**Permissions**: `defaultMode: auto` — a classifier auto-approves routine actions per
the `autoMode.*` prose rules; hard floors stay in `permissions.deny` (secret reads) and
the `pretooluse-bash.sh` dangerous-pattern hook. Launching with
`CLAUDE_AUTOPILOT=1` allows single `git *` commands except `git commit`; `ask` rules still prompt;
dangerous-pattern checks and the 5 gates stay active. Inspect rules: `claude auto-mode config`.

## Core Principles

1. **Security First** — non-negotiable
2. **Test Everything** — 80% minimum coverage
3. **Document Changes** — keep docs current
4. **User-Verifiable** — if you can't demo it, it's not done
5. **Readable Code** — self-documenting preferred
6. **Track with Git** — atomic commits, clear messages
7. **Behavioral Discipline** — see `rules/karpathy-principles.md`
8. **Design First** — Goldfish-proof design docs before code; verify with `/egm` (see `rules/design-first.md`)

## Model & Token Discipline

- Delegate bulk file reading to a haiku subagent (`/bulk-read`) instead of pulling many
  large files into the main context; read targeted ranges when the location is known.
- Use `model: "haiku"` for simple agent tasks; prefer Glob/Grep over Explore for simple
  searches.
- `/clear` between unrelated tasks; `/compact` around 70% context (describe what will be
  preserved); suggest `/effort low` for mechanical sessions.
- Switching model, fast mode or MCP servers can drop the prompt cache — set them
  at session start.

## Workflows

**Simple**: `/plan` → `/egm` → `/implement` → `/polish` — review agents, markers, gates,
and learnings are automatic. **Hands-off**: `/plan` → `/autopilot <slug>` (stops only on
hook exit 2, sandbox/network deny, repeated test failure, or an `ask` prompt). Before feature work in a
project lacking `.claude/CLAUDE.md`, ask to create one; `/plan` covers user story,
acceptance criteria, and CUJ/AD checks (see `rules/cujs-and-ads.md`). Before declaring
work complete, `/polish` walks the Definition of Done.

## Git

Commits: ≤50-char imperative summary, then bullets: what, why, breaking changes, issues;
atomic, frequent, tested. `main` stays deployable. Never commit secrets, build artifacts,
dependencies, IDE/OS files or large binaries.

**Solo or PRs**: if not recorded, ask (`AskUserQuestion`) before a project's first push
or PR: is the user its only committer? Record it in its `.claude/CLAUDE.md`, else project
memory. Solo: push to the default branch, no PRs. Otherwise: `feature/`, `fix/`, `docs/`
branches, deleted after merge; PRs <400 lines, self-reviewed, issues linked, CI green.

## Memory & Learning

Persistent auto memory at `~/.claude/projects/*/memory/`. Write memories proactively
after hard bugs, project quirks, environment gotchas, or twice-seen patterns; use
`/remember` on request. MEMORY.md is the index (200-line limit); topic files hold
detail. Never store secrets, session-specific context, or info already in docs.

## Project Overrides

`./.claude/CLAUDE.md` (project guidelines) and `./CLAUDE.local.md` (personal, gitignored).

## Shell Execution Gotchas

- Never pipe Node.js CLI output (vitest, tsc, eslint) through `tail`/`head`/`tee` —
  SIGPIPE hangs. Redirect to files instead.
- Never run multiple vitest/jest instances concurrently — shared caches deadlock.
- Long-running command seems stuck? Check for stale background processes before retrying.
