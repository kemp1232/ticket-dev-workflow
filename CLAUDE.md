# ticket-dev-workflow

Reusable Claude Code workflow (`/ticket-dev`). Developer tooling, not an application.

- Source of truth: `.claude/skills/ticket-dev/` and `.claude/agents/ticket-dev-*.md`; `scripts/install.sh` copies them into `~/.claude` or a project.
- Test: `bash tests/run.sh` (offline, temp dirs only; stubs stand in for claude, codex and playwright-cli). Live: `TICKET_DEV_LIVE=1 bash tests/smoke.sh` uses Claude usage; ask first. `tests/live.sh` holds opt-in real Codex, browser and worktree checks (each behind its own `TICKET_DEV_LIVE_*` variable); it is not part of run.sh. CI (`.github/workflows/ci.yml`) runs `tests/run.sh`, `bash -n` and actionlint only: never add secrets, model calls, live tests or write permissions to it.
- Shell scripts must stay bash 3.2 and BSD compatible (macOS): no associative arrays, `mapfile`, `${x,,}`, `grep -P`, `readlink -f`, or bare `sed -i`. `preflight.sh` must always exit 0.
- Model names live only in `routing.conf` (agent `model:` lines are fallbacks kept equal by tests). Never pin model IDs.
- Keep `SKILL.md` short; put detail in `references/`. Do not add agents or scripts without a clear, distinct responsibility.
- When changing guard rules, add allow and deny cases to `tests/test_guard.sh`.
- Runtime compatibility lives in `isolation-check.sh --runtime` (offline; `--help` capability probes, agent and hook validation). Raise its `TESTED_*` versions only after the matching live test passed, and keep the README's Runtime compatibility table in step.
- Optional stages (worktrees, browser, Codex) stay off by default; plain `/ticket-dev` must behave as before. Anything that sends code to another provider needs per-project or per-ticket opt-in.
- Exception, decided by the owner: draft-PR publication is on by default in GitHub repositories. All commits, pushes and `gh` calls go through `pr-handoff.sh publish` only; never relax `guard.sh` or SKILL.md rule 1 for them. Tests use the `gh` stub and local bare repositories (`tests/test_pr.sh`), never real GitHub; tests must `cd` into their temp dir so an empty path can never reach a real checkout.
