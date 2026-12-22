# ticket-dev-workflow

`/ticket-dev` is a Claude Code skill that takes a development ticket from a one-line description to a verified change in an existing repository. You describe the ticket once. The workflow then:

1. explores the relevant code,
2. rates complexity and risk from evidence,
3. writes a short implementation contract,
4. routes implementation to Haiku, Sonnet or Opus,
5. runs the repository's own checks,
6. reports what changed and what is still risky,
7. in a GitHub repository, commits only the ticket's own changes on a new `ticket/` branch, pushes it and opens one **draft** pull request (see [Draft pull requests](#draft-pull-requests)).

Three optional additions, each off unless you ask for it:

- **Parallel tickets:** each ticket runs in its own git worktree and Claude Code session. Run `/ticket-dev` in a new chat while another ticket is running, and it moves itself into a new worktree from the branch you choose. From a terminal, use `ticket-worktree.sh`, built on `claude --worktree`.
- **Browser verification:** a subagent drives your locally running web app to check UI behavior (Playwright CLI or Claude in Chrome).
- **Cross-model review:** OpenAI's Codex CLI reviews exactly the ticket's changes, read-only, using your ChatGPT sign-in.

Two more are on by default because they cost almost nothing, and each can be turned off:

- **Coverage assessment:** the contract states, per acceptance criterion, which existing test covers it, which tests to add (including the negative cases that matter for this change), and how it will be verified. The verifier reports gaps against it, and a script keeps a critical criterion without a passing test from being reported as PASS.
- **Automatic benchmarking:** every run is recorded locally (route, model, attempts, fix rounds, check results, outcome, time) by the scripts the workflow already runs. `benchmark.sh report` summarizes your history per repository.

Its goals are fewer prompts, less context and AI usage, and no hallucinated paths or "tests passed" claims. Correctness comes first.

This is developer tooling, not an application template. It is technology-agnostic: it detects and uses whatever checks a repository already has (TypeScript, ESLint, Jest/Vitest/node:test, Go, Python, Rust, Make, Gradle/Maven) and can be told about others.

```
/ticket-dev Implement pagination on the existing products API
/ticket-dev Add audit logging for profile updates. Start with @src/services/users
/ticket-dev --plan-only Sync Stripe subscription status via webhooks
```

## Contents

- [Quick start](#quick-start)
- [How a ticket runs](#how-a-ticket-runs)
- [Architecture](#architecture)
- [Installation](#installation)
- [Using /ticket-dev](#using-ticket-dev)
- [How models are selected](#how-models-are-selected)
- [Project-specific conventions](#project-specific-conventions)
- [Optional GPT review](#optional-gpt-review)
- [Draft pull requests](#draft-pull-requests)
- [Parallel tickets in worktrees](#parallel-tickets-in-worktrees)
- [Browser verification](#browser-verification)
- [Cross-model review with Codex CLI](#cross-model-review-with-codex-cli)
- [Coverage assessment](#coverage-assessment)
- [Benchmarking your runs](#benchmarking-your-runs)
- [Developer feedback](#developer-feedback)
- [Safety](#safety)
- [Runtime compatibility](#runtime-compatibility)
- [Execution isolation](#execution-isolation)
- [Usage and cost](#usage-and-cost)
- [Testing](#testing)
- [Troubleshooting](#troubleshooting)
- [Limitations](#limitations)
- [Repository layout](#repository-layout)

## Quick start

Requirements: Claude Code (live-tested with v2.1.354; the worktree flags were checked against v2.1.314), bash, git. For draft PRs: the GitHub CLI (`gh`), signed in by you. No OpenAI key, no extra services, no `sudo`. `jq` is used when present but not required. Check what you have with `isolation-check.sh --runtime` (see [Runtime compatibility](#runtime-compatibility)).

Optional, only for the optional features (the workflow never installs them):

| Feature | Needs |
|---|---|
| Parallel tickets | nothing extra (`claude --worktree` is built in); `tmux` only for `--tmux` |
| Browser verification | a dev server command for your app; `playwright-cli` (`npm install -g @playwright/cli@latest`, **Node.js 20+**: its bundled playwright-core requires it, although the CLI itself declares 18+), plus Google Chrome, which it opens by default (or `playwright-cli install-browser chrome`); tested with 0.1.23. Or Claude in Chrome (`claude --chrome`); `@playwright/test` only for existing E2E suites |
| Codex review | Codex CLI (`npm install -g @openai/codex`, tested with 0.179.0) and `codex login` (ChatGPT sign-in is enough) |

```bash
git clone <this repo> ticket-dev-workflow
cd ticket-dev-workflow
./scripts/install.sh --global                  # all your projects
# or: ./scripts/install.sh --project ~/code/my-app   (commit it with that repo)
```

Restart Claude Code if the installer says so. Then open your project in VS Code, start Claude Code, and run:

```
/ticket-dev Implement pagination on the existing products API
```

To try it without changing anything, add `--plan-only`.

**Recommended: install a code intelligence plugin for your language.** It gives the explorer and implementer symbol navigation (fewer file reads) and type errors right after each edit. For TypeScript/JavaScript:

```bash
npm install -g typescript-language-server typescript     # the language server
# then inside Claude Code:
/plugin install typescript-lsp@claude-plugins-official
```

Other languages use the same pattern: Go (`gopls-lsp`, binary `gopls`), Python (`pyright-lsp`, `pyright-langserver`), Rust (`rust-analyzer-lsp`, `rust-analyzer`) and more; see the [code intelligence docs](https://code.claude.com/docs/en/plugins/code-intelligence). The workflow works without it; the agents simply use the `LSP` tool when it exists.

## How a ticket runs

```
/ticket-dev <ticket> [@paths] [flags]
        │
        ▼
 preflight.sh ─ git state + baseline snapshot, project config, models, the repo's check commands
        │                                                           (deterministic, no model)
        ▼
 PR setup ─ pr-handoff.sh setup: remembered target branch (asked once per repository)
        ▼   ticket-worktree.sh create --pr: new ticket/<slug>-<hex> worktree from fresh origin/<target>
        ▼
 triage ─ route.sh --triage: risk keywords → fast path (trivial) or exploration
        │
        ├─► ticket-dev-explorer (haiku, read-only) ─ compact map of files, patterns, tests, risks
        ▼
 assess ─ route.sh: evidence → complexity, risk, route, model, gates  (same inputs ⇒ same answer)
        ▼
 contract ─ objective, acceptance criteria, coverage assessment, affected code (path:line), risks
        ▼
 gates ─ blocking questions · plan approval (HIGH) · optional GPT review · --plan-only stop
        ▼
 ticket-dev-implementer (model chosen per invocation: haiku | sonnet | opus)
        ▼
 ticket-dev-verifier (haiku) ─ runs checks via run-check.sh, scope vs baseline, criteria → evidence
        ▼
 coverage-check.sh ─ verdict held to the evidence (failed, skipped, untested critical criteria)
        ▼
 browser-check.sh detect ─ UI files changed? (deterministic)  ── optional ──┐
        │                                                                  ▼
        │                     ticket-dev-browser-verifier (sonnet) ─ journeys in a real browser
        ▼
 one independent review: codex-review.sh (Codex CLI, opt-in) or /code-review (complex route)
        ▼
 validated findings → at most two fix rounds in total → re-verify
        ▼
 diff review by the orchestrator ─ scope, criteria, pre-existing work intact
        ▼
 DONE only ─ pr-handoff.sh publish: evidence re-checked → commit ticket files → push ticket/ branch
        ▼     → one draft PR (gh) → confirmed on GitHub        (anything else: nothing is published)
        ▼
 report with verbatim check results, coverage, PR link, assumptions and risks

 all along: preflight, route.sh, run-check.sh, browser-check.sh, coverage-check.sh and a few
 orchestrator calls append events to benchmark.sh (local JSONL outside the repository)
```

Run in parallel, each ticket gets this whole pipeline in its own worktree and session (`ticket-worktree.sh start`). Nothing is shared except the git object store.

What each level looks like in practice:

| | LOW | MEDIUM | HIGH |
|---|---|---|---|
| Exploration | Often skipped (fast path) | Haiku explorer | Haiku explorer |
| Contract | Compact, in chat | Standard | Standard + Opus plan |
| Implementation | Haiku (light route) or Sonnet | Sonnet | Opus |
| Approval | No | Only for blocking questions | Plan approval; required for HIGH risk |
| GPT review | Never | Offered only if uncertainty is high | Offered only if independent reasoning would change the outcome |
| Verification | Targeted tests | + typecheck + lint | + full suite + build |
| Independent review | No | No | `/code-review` in a fresh context after the checks pass |

See [examples/tickets.md](examples/tickets.md) for a simple frontend fix, a moderate API feature and a complex database/external integration ticket. Each one includes the real routing output.

## Architecture

The design uses native Claude Code features only: a skill, three custom subagents and hooks. Each piece exists for a specific reason.

| Component | Where | Why it exists |
|---|---|---|
| `/ticket-dev` skill (orchestrator) | `.claude/skills/ticket-dev/SKILL.md` | Coordinates the workflow in your main session. It is short (about 100 lines); details live in `references/` and load only when needed. `disable-model-invocation: true`, so it runs only when you invoke it. |
| `preflight.sh` | `scripts/` | Injected into the skill when it starts (`` !`…` ``): git status, a non-destructive baseline (`git stash create`), project config, models and check commands, at no model cost. |
| `route.sh` + `routing.conf` + `risk-keywords.txt` | skill root and `scripts/` | Deterministic assessor/router. The model supplies evidence; the script applies the policy the same way every time. All model names live in `routing.conf`. |
| `detect-checks.sh`, `run-check.sh` | `scripts/` | Find the repository's own verification commands, and run them with an unambiguous `[PASS]`/`[FAIL]`/`[SKIP]`/`[TIMEOUT]` status and trimmed output. |
| `guard.sh` | `scripts/` | `PreToolUse` hook that keeps each subagent in its role (see [Safety](#safety)). |
| `scan-secrets.sh` | `scripts/` | Checks a GPT review package for credentials and personal data before you copy it. |
| `ticket-env.sh` | `scripts/` | Per-checkout identity: private temp dir, port and log dir, so parallel worktrees never collide. Also lists the ticket's own changes against the baseline, and fingerprints the repository to prove read-only steps changed nothing. |
| `ticket-worktree.sh` | `scripts/` | Parallel tickets. For you, in a terminal: a launcher over `claude --worktree` with conflict checks, status, diff, and a cleanup that never deletes work. For the orchestrator: records which session owns a checkout, and creates a worktree from a chosen base branch. |
| `browser-check.sh` + `browser.conf` | `scripts/`, skill root | Decides from changed files whether browser verification applies, finds tools, runs the project's dev server per ticket, and rejects reports that claim more than they show. |
| `codex-review.sh` | `scripts/` | Runs `codex exec review` read-only on a synthetic commit that contains exactly the ticket's changes, and normalizes the findings. |
| `coverage-check.sh` | `scripts/` | Holds the verifier's verdict to its own evidence: failed and skipped checks, criteria that cite a check that did not pass, and critical criteria without a passing test. |
| `isolation-check.sh` | `scripts/` | Read-only readiness report: Claude Code version, sandbox prerequisites, sandbox and permission settings per file, whether a sandbox is observed, and the strict-mode verdict. Never changes settings. |
| `benchmark.sh` | `scripts/` | Records each run's lifecycle as local JSONL (one file per run) and prints the history report. No model, no network. |
| `ticket-dev-browser-verifier` | `.claude/agents/` | Optional. Interacts with the running app and reports observed behavior with evidence files. Never edits; its guard allows only approved local URLs. |
| `ticket-dev-explorer` | `.claude/agents/` | Context isolation: exploration output stays out of your session, and only a compact summary returns. Runs on Haiku; read-only. |
| `ticket-dev-implementer` | `.claude/agents/` | One implementer whose model is chosen **per invocation** by the router (haiku, sonnet or opus), so there are no three near-identical agent files to keep in sync. |
| `ticket-dev-verifier` | `.claude/agents/` | Keeps verbose test output out of your session and reports exactly what ran. Runs on Haiku; never edits. |

Design decisions, the documentation they rely on, and rejected alternatives are in [docs/design-notes.md](docs/design-notes.md).

## Installation

### Global (all your projects)

```bash
./scripts/install.sh --global            # into ~/.claude (or $CLAUDE_CONFIG_DIR)
./scripts/install.sh --global --dry-run  # show what would happen
```

### Project (version-controlled with one repository)

```bash
./scripts/install.sh --project /path/to/repo
cd /path/to/repo && git add .claude/skills/ticket-dev .claude/agents/ticket-dev-*.md
```

When you first open the project, accept Claude Code's workspace trust prompt. Hooks defined by project-level subagents, which is how the safety guard runs, only run in trusted folders.

### What the installer does and does not do

- It copies `skills/ticket-dev/` and `agents/ticket-dev-*.md`. It never touches `settings.json`, `CLAUDE.md`, other skills or agents, and it never uses `sudo`.
- A file that exists with different content (not installed by this tool, or modified by you) is **not** overwritten. You get a `CONFLICT` line and exit code 1, unless you answer "y" interactively or pass `--force`, which keeps a `.bak-<timestamp>` copy.
- A manifest (`skills/ticket-dev/.install-manifest`) records checksums. Re-running the installer upgrades only files that are still as installed, and removes files a newer version no longer ships.
- **Restart:** skills are picked up live. If the installer created a new `agents/` directory, restart Claude Code (new agent directories are only read at startup). If it created a new `skills/` directory, run `/reload-skills` or restart. The installer tells you which applies.
- It never installs or signs in to the GitHub CLI and never writes git config. The PR target is saved only when you choose it in a ticket or run `pr-handoff.sh set-base`.
- **Do not install both globally and in the same project.** Claude Code gives personal skills precedence over project skills, but project agents precedence over user agents, so you would mix versions. The installer warns when this happens.

### Uninstall

```bash
./scripts/uninstall.sh --global
./scripts/uninstall.sh --project /path/to/repo
./scripts/uninstall.sh --global --dry-run
```

Only files listed in the manifest are removed. Files you modified since installing are kept (exit code 1) unless you pass `--force`, which moves them to `.bak-<timestamp>`. Your project settings in `.claude/ticket-dev/` your benchmark history (`~/.local/state/ticket-dev/`), the draft-PR target saved in each repository's git config, and your `ticket/` branches and pull requests are never removed. Uninstall prints where they are, so you can delete them yourself.

## Using /ticket-dev

```
/ticket-dev <ticket text> [@path ...] [--plan-only] [--model haiku|sonnet|opus] [--gpt]
            [--browser|--no-browser] [--record] [--codex-review|--no-codex-review]
            [--worktree] [--base <branch>] [--here] [--no-pr]
```

| Flag | Effect |
|---|---|
| `@path` | Starting hints for exploration (files or folders). The workflow still looks beyond them. |
| `--plan-only` | Stops after the contract and routing (and the Opus plan for HIGH tickets). Edits nothing. Reply `proceed` to implement in the same session without re-exploring. |
| `--model <alias>` | Forces the implementation model. If it is below the computed route for a high-risk ticket, the report says so. |
| `--gpt` | Prepares a GPT review package even if one was not suggested. |
| `--browser` / `--no-browser` | Forces (and requires) or skips browser verification for this ticket. |
| `--record` | Keeps a private MP4 of this ticket's browser verification, if that stage runs ([details](#recording-a-verification-run-optional-mp4)). |
| `--codex-review` / `--no-codex-review` | Requests a Codex CLI review for this ticket, or declines the project's configured one. |
| `--no-pr` | No feature branch, commit, push or draft PR for this ticket ([Draft pull requests](#draft-pull-requests)). |
| `--base <branch>` | With draft PRs: this ticket's PR target (the saved one is unchanged). Without: the worktree's base. |
| `--here` | Stay in this checkout. With draft PRs on, the workflow asks first, because a PR needs its own branch. |

Without these flags and without project configuration, `/ticket-dev Fix a simple backend bug` runs with no browser and no Codex. In a GitHub repository it runs on its own `ticket/` branch and ends in a draft PR. Elsewhere, or with `--no-pr`, it runs in your checkout exactly as before.

What you will see:

1. A contract: compact for trivial tickets, standard otherwise.
2. A stop only when needed: a blocking question, plan approval for HIGH tickets, or an optional GPT-review offer. Reply in plain words, such as `approved`, `proceed`, `use offset pagination`, or `skip`.
3. A report with the routing decision, changed files, verbatim check lines, assumptions, and remaining risks. It also has a **review checklist** for your own review: one row per acceptance criterion, with the specific test that checks it (`file:line` and test name) and a command that re-runs only that test. Criteria without a test point you to the diff lines to read instead.

With draft PRs, review the PR and mark it ready yourself. Otherwise the workflow never commits: review `git diff <baseline>` (the baseline is in the preflight output) and commit yourself. Run `/clear` before starting an unrelated ticket.

The orchestrator runs on **your session model** (Opus by default on Pro, Max, Team and Enterprise). Its own work is mostly reading summaries and making judgment calls. Exploration, implementation and verification run in subagents on the routed models. To reduce usage further, run the session on Sonnet (`/model sonnet`); Haiku is not recommended for the orchestrator.

## How models are selected

`route.sh` turns evidence into a decision:

- **Complexity** points come from files changed (0-2 / 3-6 / 7+), modules touched, technical uncertainty, a missing precedent pattern, and external-integration, concurrency or migration work. 0-1 points is LOW, 2-3 is MEDIUM, 4 or more is HIGH.
- **Risk** is rated separately. Any of `auth security secrets migration data-loss payments irreversible infra` makes it HIGH. `public-api external-integration concurrency pii performance`, or untested behavior-bearing code, makes it MEDIUM.
- **Route:**
  - `complex` if complexity or risk is HIGH;
  - `light` only for LOW/LOW changes with no uncertainty, no open decisions, an existing pattern, and at most 2 files;
  - `standard` otherwise.
- **Keyword flags** from the ticket text (`risk-keywords.txt`) must be confirmed or dismissed *with a reason*. Unaddressed flags count as confirmed, so a risky ticket can't be downgraded by omission.
- **Escalation:**
  - The implementer gets at most two fix attempts per failing check, and there are at most two verifier fix rounds.
  - A failure, an architecture conflict, or newly found data, security or compatibility risk causes a re-assessment and at most one automatic step up (light → standard → complex), announced in the report.
  - The workflow never steps down to save usage.

Full rules: [references/routing-policy.md](.claude/skills/ticket-dev/references/routing-policy.md).

### Overriding and updating models

| You want to... | Do this |
|---|---|
| Force a model for one ticket | `/ticket-dev --model opus <ticket>` |
| Change routing for one project | `.claude/ticket-dev/routing.conf` in that project, with only the keys to change (template in [examples/project-config/routing.conf](examples/project-config/routing.conf)) |
| Change routing everywhere | Edit `routing.conf` in this repo and re-run the installer (or edit the installed copy) |
| Adopt a new model family | Set its alias, e.g. `MODEL_COMPLEX=fable`. Unknown aliases are accepted with a warning. No agent or skill file changes are needed. |
| Pin exact versions | Keep aliases in `routing.conf` and set `ANTHROPIC_DEFAULT_OPUS_MODEL`, `ANTHROPIC_DEFAULT_SONNET_MODEL`, `ANTHROPIC_DEFAULT_HAIKU_MODEL` in your environment or settings |

`routing.conf` keys are `MODEL_LIGHT`, `MODEL_STANDARD`, `MODEL_COMPLEX`, `MODEL_EXPLORER`, `MODEL_VERIFIER`, `MODEL_BROWSER_VERIFIER`, `LIGHT_MAX_FILES`, `REVIEW_ROUTES` (which routes get the independent `/code-review` pass: default `complex`, or e.g. `standard,complex`, or `none`) and `CODEX_REVIEW_ROUTES` (project config only; see [Codex review](#cross-model-review-with-codex-cli)). The agent files' own `model:` lines are fallbacks used only outside the workflow; a test keeps them equal to the defaults.

Before changing defaults, measure: [docs/benchmarking.md](docs/benchmarking.md). Organization `availableModels` restrictions and `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` take precedence over this routing.

### Adaptive effort (opt-in)

The model decides *which* model works on a subagent. Effort decides *how much* that model reasons ([model-config docs](https://code.claude.com/docs/en/model-config)). These are separate decisions: an effort level never changes the model, and no route gets a cheaper model because its effort is low.

**Off by default** (`EFFORT_ROUTING=off`). No level is requested, every subagent runs at its model's default, and the output and behavior are exactly as before. To turn it on for one project:

```ini
# .claude/ticket-dev/routing.conf
EFFORT_ROUTING=on
EFFORT_LIGHT=low        # defaults shown; low, medium, high, xhigh or max
EFFORT_STANDARD=medium
EFFORT_COMPLEX=high
```

route.sh then prints a level for each subagent:

```text
route=standard
model=sonnet
effort=high
effort_reason=standard route, raised for concurrency or transactions
verifier_effort=low
browser_verifier_effort=medium
effective_effort=unknown (recorded per subagent by the guard hook; see benchmark.sh report --runs)
```

- **How it is applied:** the orchestrator passes the level with the Agent tool's documented per-invocation `effort` parameter (Claude Code 2.1.292 or later). This works next to the per-invocation `model`, with the single implementer: no duplicate agents and no nested sessions. The level persists when a subagent is resumed after plan approval. On an older Claude Code, route.sh prints `effort=default` and says why.
- **Rules:** the levels come from the existing route inputs and only go up:
  - high uncertainty, no existing pattern, open decisions or `concurrency` raise a non-complex route by one level;
  - HIGH risk (auth, security, migrations, payments...) always gets at least `EFFORT_COMPLEX`;
  - a configuration that puts a harder route below an easier one is clamped upwards;
  - escalation re-runs route.sh, so there is no separate effort retry.
- **Supporting agents:** the explorer runs at the light level for narrow lookups. The verifier runs at the light level, or the standard level for broad verification. The browser verifier runs at the standard level, or the complex level on the complex route.

**Verify what actually applied.** A request is not proof, so route.sh always prints `effective_effort=unknown`. Claude Code hands every hook the level a subagent actually runs at (`effort.level`): after model fallbacks (`xhigh` runs as `high` where unsupported), `maxEffortLevel` caps, and `CLAUDE_CODE_EFFORT_LEVEL`, which overrides everything. The guard hook records it per agent on the benchmark run:

```bash
B=~/.claude/skills/ticket-dev/scripts/benchmark.sh
bash $B report --runs        # effort column: requested>applied, e.g. medium>medium, or high>? (not observed)
bash $B report --by-effort   # route table split by requested effort, for comparisons
```

You can also check it in Claude Code: `/tasks` shows each subagent's effort, and `/effort status` shows the session's.

**What it does not do.** It never sets `effortLevel` or environment variables, never overrides an organization cap, and never claims savings. Models without effort support, such as a pinned Haiku 4.5, ignore the level; route.sh says so in `effort_note`. Whether lower effort keeps your tickets correct is only answered by measuring: see the effort A/B in [docs/benchmarking.md](docs/benchmarking.md#comparing-effort-settings). Correctness wins over speed.

## Project-specific conventions

**Recommended: put area-specific conventions in `.claude/rules/`.** Rules are a native Claude Code feature. A rule with a `paths:` header loads automatically whenever Claude reads or edits a matching file, in subagents too. So the implementer gets your API rules when it touches `src/api/`, without anyone copying them. Preflight lists your rules and their scopes. Example: [examples/project-config/rules/api.md](examples/project-config/rules/api.md).

```markdown
---
paths:
  - "src/api/**/*.ts"
---
- Paginate list endpoints with src/lib/pagination.ts (page/pageSize, max 100).
```

Optional workflow files in `<repo>/.claude/ticket-dev/`. Templates are in [examples/project-config/](examples/project-config/).

| File | Purpose |
|---|---|
| `conventions.md` | Rules about the ticket workflow itself (for example "anything under `src/billing/` needs approval"). Code conventions are better in `.claude/rules/`. Preflight shows the first 80 lines to `/ticket-dev` runs only, so it costs nothing in other sessions. |
| `checks.txt` | Verification commands (`name: command`, `targeted-name: template`). When present, it replaces auto-detection. Useful for monorepos. |
| `routing.conf` | Model routing overrides for this repo, and the Codex opt-in (`CODEX_REVIEW_ROUTES`). |
| `browser.conf` | Browser verification for this repo: mode, URL, dev command, allowed hosts, viewports, E2E command. |

**Existing project skills are used too.** Preflight lists the project's other skills in `.claude/skills/` (name and description). For each ticket, the orchestrator reads the relevant ones, such as an API or testing conventions skill, and copies the applicable rules into the contract, citing the skill. This matters because subagents don't see your skills on their own. Skills that perform actions (deploy, release, migrate) are never invoked by the workflow.

General project rules (build commands, code style) still belong in `CLAUDE.md`, which every session and subagent loads. Keep `CLAUDE.md` short, and put workflow-only detail in `conventions.md`.

## Optional GPT review

GPT is **never** part of the mandatory path, and Version 1 needs no OpenAI API key. A ChatGPT subscription does not include API access, so the review is manual copy and paste.

- **When it is offered:** only when an independent opinion could change what gets built. That means real uncertainty on a non-trivial ticket, or an open decision on a HIGH ticket. A HIGH label alone never triggers it.
- **How to request it anyway:** pass `--gpt`, or say "prepare a GPT review" at a gate.
- **What you get:** a review package saved outside the working tree, in the ticket's temp dir (`.git/ticket-dev/<checkout>/`). It has:
  1. objective
  2. repository findings
  3. confirmed requirements
  4. constraints
  5. unresolved decisions
  6. options
  7. specific questions

  It contains signatures and summaries rather than source files, and no secrets, customer data, hostnames or IPs. `scan-secrets.sh` must report `CLEAN` before you are given the path.
- **How to use it:**
  1. Paste the package into ChatGPT (GPT-6 High, or stronger only if the questions warrant it).
  2. Paste the reply back into the same Claude Code session, starting with `GPT feedback:`.
  3. Each recommendation is checked against the repository and marked VERIFIED, CONFLICTS, UNVERIFIABLE or OUT OF SCOPE. Only verified advice is adopted, and the gates still apply.

A possible future OpenAI API adapter is sketched in [docs/design-notes.md](docs/design-notes.md#future-openai-api-adapter-not-implemented). It is not implemented.

## Draft pull requests

In a repository whose `origin` is on GitHub, every ticket that ends **DONE** becomes one draft pull request, without extra commands or model calls. Tickets that end BLOCKED, PARTIAL or PLAN ONLY, or whose verification is not PASS, are never published. `/ticket-dev --no-pr <ticket>` skips publication for one ticket; `git config ticket-dev.prPublish off` turns it off for a repository. Repositories without a GitHub remote work exactly as before.

### Prerequisites

Install the [GitHub CLI](https://cli.github.com) and sign in once, yourself: `gh auth login` (GitHub Enterprise: `gh auth login --hostname <host>` and `git config ticket-dev.prHost <host>`). Check with `gh auth status`. The workflow never installs `gh`, never logs in and never stores tokens. Your normal git credentials are used for the push. Without `gh`, the ticket still runs. Publication then stops before committing and tells you what to set up.

### The target branch, chosen once per repository

The first ticket in a repository asks which branch draft PRs should target. It lists the branches that exist on `origin` (GitHub's default branch is labelled, never preselected):

```
GitHub PR setup for github.com/acme/my-app: which branch should draft PRs target?
  develop (GitHub's default branch) · main · staging · Other…
```

The answer is saved in the repository's **local git config** (`.git/config`), together with the repository it was chosen for:

```
ticket-dev.prBase = develop
ticket-dev.prRepo = github.com/acme/my-app
```

Why git config: every linked worktree of the repository reads the same file, so all ticket worktrees agree. It survives Claude Code sessions and is never committed or shared with your team. Each repository has its own value, and no credential is stored. The trade-off: a second clone of the same repository asks once more.

Each ticket re-checks the saved branch against `origin` (a `git ls-remote`, no fetch). The workflow asks again only when the branch was deleted or renamed, or when `origin` now points to a different GitHub repository. It never falls back to `main`.

Change or reset it from your terminal (or ask in a chat):

```bash
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh set-base staging   # must exist on origin
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh reset              # ask on the next ticket
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh setup              # show what is saved
```

`/ticket-dev --base hotfix-1.2 <ticket>` targets another branch for one ticket without changing the saved one.

### Test recording, chosen once per repository

The same first ticket also asks whether draft PRs should come with a screen recording of the change. The answer is saved next to the target (`ticket-dev.prRecording = on|off` in `.git/config`).

```bash
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh set-recording on    # or off
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh set-recording ask   # ask on the next ticket
```

With recordings on, and only for tickets that get browser verification:

1. **Probe.** Browser verification is the probe run, with no video. The verifier also screenshots each journey, so cut-off or unreadable text is a FAIL and gets fixed before publication.
2. **Record.** After the draft PR exists, the browser verifier records a 1440×900 `.webm` of about 25-40 seconds (`pr-recording.sh`, see [references/pr-recording.md](.claude/skills/ticket-dev/references/pr-recording.md)):
   - every changed section in a solid green box tagged "Changed in PR #N";
   - unchanged context that explains the change in a dashed blue outline;
   - a legend and a caption for each scene;
   - the main path, other views the change appears on, fallback, empty and error states (forced by simulating a request, and captioned as simulated), and a centred 390 px phone frame with a check that nothing scrolls sideways;
   - every PR description bullet gets a scene or is listed as "can't be shown on screen" with the reason.

   The boxes, tags, legend and captions are an overlay drawn by the recording script, not part of the app. The legend says so on screen, and no application code changes.
3. **Bugs first.** Anything wrong seen while recording (an unexpected console error, sideways scroll at phone width, wrong or unreadable text) is listed under `Findings:`. The report starts with "Bug found in the test recording:". The checker refuses a report that says "none" when the recording showed a problem.
4. **Size.** GitHub refuses PR attachments over 10 MB. A larger video is compressed on export, in up to three tries that each go smaller: 720p (1152×720), then 15 fps with stronger compression, then 960×600 at 12 fps. It stops at the first try that fits. A 30 s, 11.6 MB test recording came down to 3.2 MB on the first try. `ffmpeg` comes from your PATH or the copy Playwright already downloaded for recording, and nothing is installed. If the video is still too big after three tries, the report says so right after any bugs, and suggests shortening the recording.
5. **Hand-off.** GitHub's API cannot attach videos, so the video is copied to `~/Downloads/<KEY>-pr<N>-test-recording.webm`, and you drag it into the PR editor in place of `[Test Recording to be added]`. The report lists each scene, what is not shown and why, the simulated states, and any cosmetic overlay side effects. With recordings off, the PR has no placeholder.

The recording uses the dev server from `browser.conf` and its data, never production. The workflow never copies databases or sets passwords. If you want recordings on a copy of your local dev database, point `BROWSER_DEV_COMMAND` at it. If the app needs a login, name a test account in project config.

### PR title

The title is the ticket key and the ticket's title: `PHI-88: Say whose view the Reporting demo shows`. The key comes from the ticket text or a tracker link in it. When there is none, the workflow asks for it (or "No ticket number", which leaves the prefix out). It never guesses a key.

### One feature branch per ticket

Before triage, the ticket moves into its own worktree on a new branch, for example `ticket/improve-receipt-item-validation-a1b2c3` in `.claude/worktrees/`. The branch starts from `origin/<target>`, fetched just now; if that fetch fails, nothing is created, so the ticket never starts from a stale copy. The random suffix gives each ticket run its own branch. A resumed ticket (one whose preflight shows `checkout=ticket-branch`) keeps its branch and never gets a second one. Your main checkout, its branch and its uncommitted changes are not touched. Everything in [Parallel tickets](#parallel-tickets-in-worktrees) still applies per worktree: temp dir, port, browser session and checkout claim.

Flags: `--worktree` is implied, and `--base <branch>` sets this ticket's target. `--here` conflicts with a separate feature branch, so the workflow asks: new PR worktree, here without a PR, or cancel. `--plan-only` creates no branch. If you reply `proceed`, the branch is created then.

### Commit, push and draft PR

After the report would say DONE, the orchestrator runs one command: `pr-handoff.sh publish`. It takes the ticket key, a title and 2-5 description bullets the orchestrator already wrote, and no command text. It re-checks before changing anything:

- it runs on the ticket's own `ticket/` branch, with no commits made outside publication, and `origin` is still the same GitHub repository;
- `gh` is installed and authenticated;
- the verifier's saved report validates to PASS (`coverage-check.sh`) and is newer than every changed file; a browser report, if any, is PASS or SKIP;
- every changed file belongs to the ticket (compared with the worktree's baseline; pre-existing or unattributable changes stop it);
- no `.env` or other secret file, local settings, log, database, `.jsonl`, coverage, Playwright or browser artifact, or file over 5 MB is included, and no credential pattern appears in the added lines.

Then it stages exactly those paths (`git add -- ':(literal)path' ...`, never `git add -A`) and commits with your hooks and signing settings (never `--no-verify`). It pushes only `refs/heads/ticket/...` (`git push --no-follow-tags -u origin`, never forced; an existing remote branch with other commits stops it). It looks for an existing PR for that branch, runs `gh pr create --draft --repo <owner/repo> --base <target> --head <branch> --title … --body-file …` only if there is none, and reads the PR back with `gh pr view`. It reports success only when GitHub shows an open draft in the right repository, from the right branch, targeting the right base, with the generated title and description.

The description always has exactly two sections. The Testing lines come from the verifier's own `run-check.sh` results, never from a summary, with secrets and local paths redacted:

```markdown
## Description:

- Reject receipt items with a negative quantity
- Show the validation message next to the item

## Testing

- `npm test -- src/receipts` — Passed
- `npx tsc --noEmit` — Passed
- `npx eslint src/receipts` — Passed
- Browser verification (exploratory, not an automated test) — PASS, 3/3 journeys passed

[Test Recording to be added]
```

The last line is there only when a recording will be made (recordings on and browser verification passed), or when the repository has not chosen yet (see [Test recording](#test-recording-chosen-once-per-repository)).

The report then shows `Pull request: Draft PR #42 https://github.com/acme/my-app/pull/42 (develop <- ticket/improve-receipt-item-validation-a1b2c3, verified on GitHub)`. Add the recording, review the PR and mark it ready for review yourself: the workflow never merges, never marks a PR ready, never requests reviewers, never adds labels and never changes repository settings.

### Failures and retries

Implementation status and publication status are reported separately. Each finished step is recorded in the worktree's git dir (`.git/worktrees/<name>/ticket-dev-pr`, with the title and description next to it; no tokens). Re-running `publish` skips finished steps, so a retry never commits twice, pushes something else or opens a second PR.

| What happened | What you see | What to do |
|---|---|---|
| `gh` missing or not signed in | `publish=SETUP_NEEDED`, nothing committed | install `gh` / `gh auth login`, then say "publish" |
| Verification not PASS, or files changed after it | `publish=REFUSED`, nothing changed | the ticket is not DONE; fix and verify again |
| A secret, artifact or unattributable file | `publish=REFUSED`, the file named | remove it or commit by hand |
| Commit hook failed | `publish=REFUSED`, hook output | fix what the hook reports; your changes are untouched |
| Push failed (auth, network, protection) | `commit=SUCCESS`, `push=FAILED`, `handoff=PARTIAL` | fix access, then "publish" (the commit is reused) |
| PR creation failed | `push=SUCCESS`, `pr=FAILED` | "publish" again; GitHub is asked first, so no duplicate |
| Response lost after creation | `note=… reusing it` on the retry | nothing |
| PR for the branch already open | `pr=EXISTING #N` (ready-for-review PRs are left alone) | nothing |
| Closed or merged PR for the branch | `pr=NEEDS_CONFIRMATION` | answer the question; only "yes" creates a new draft |

Retry by saying "publish" in the ticket's chat. Once the commit exists, you can also retry from a terminal inside the ticket worktree. The title and description come from the saved state:

```bash
cd .claude/worktrees/<name>
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh status                       # what was done
bash ~/.claude/skills/ticket-dev/scripts/pr-handoff.sh publish --status DONE </dev/null   # push and/or PR again
```

When you are finished with the branch, `ticket-worktree.sh clean <name>` removes the worktree (`--delete-branch` deletes the branch only once it is merged).

### How the safety model is kept

Only the orchestrator's publication stage can commit or push, and only through `pr-handoff.sh`. The guard blocks `pr-handoff.sh`, `git commit/push/add`, `gh` and git config writes for the explorer, implementer, verifier and browser verifier exactly as before. The script accepts no command text, works only in a worktree that `ticket-worktree.sh create --pr` recorded, and refuses every unverified or ambiguous case before changing anything.

## Parallel tickets in worktrees

Each ticket runs in its own [git worktree](https://code.claude.com/docs/en/worktrees) (its own directory and branch) with its own interactive Claude Code session and its own `/ticket-dev` run, including the approval gates and checks. Parallelism happens across tickets; each ticket still has one implementer. Start with **two tickets at a time**. Add more only if your machine (test suites, dev servers) and your review capacity keep up.

### From a chat (VS Code or terminal): automatic

1. Ticket 1 is running in chat A.
2. Open a new chat B and type `/ticket-dev <ticket 2>` as usual.
3. Preflight sees that chat A's session still owns this checkout (`checkout=busy`), so chat B asks whether to use a new worktree, take over this checkout (if chat A has finished), or cancel. With a new worktree, chat B:
   1. asks which branch the worktree should start from, offering your remote's default branch, `staging`, `develop` and so on, and whether to save it as the default. With a saved default, it doesn't ask;
   2. fetches that branch and creates `.claude/worktrees/<name>` on a new branch `worktree-<name>`, with no upstream, so a stray `git push` cannot hit `staging`;
   3. copies the git-ignored files that `.worktreeinclude` lists, such as `.env`;
   4. moves chat B into the worktree with Claude Code's `EnterWorktree` tool;
   5. runs the repository's lockfile install, such as `npm ci`, plus one per subdirectory with its own lockfile (for example `server/`);
   6. re-runs preflight there and continues with the normal workflow. If a dev server (Expo, Metro, Vite, Next...) is still running from the main checkout, chat B warns you, and the report repeats it: that server keeps showing the old code.

| Flag | Effect |
|---|---|
| `--base <branch>` | Use this base and skip the questions; implies a new worktree |
| `--worktree` | New worktree without asking, even if nobody else is running a ticket here |
| `--here` | Stay in this checkout without asking, even though it is busy; both chats then edit the same files |

- **Default base:** stored per repository in local git config, never committed. Change it with `git config ticket-dev.worktreeBase main`, or clear it with `git config --unset ticket-dev.worktreeBase`.
- **How "busy" works:** when `/ticket-dev` starts, it records its session ID and Claude Code process in the checkout's git directory (`.git/ticket-dev-session`, or the worktree's own git dir). The ticket releases it whenever it stops (report, BLOCKED, plan only, a gate that waits for you). Otherwise the record counts only while that process runs *and* the session's transcript changed in the last 30 minutes (`TICKET_DEV_CLAIM_IDLE_MINUTES`). The IDE extension keeps its process alive after a chat ends, so the process alone proves nothing. A single chat behaves exactly as before.
- **When you're done:** commit in the worktree chat, close it, then use `ticket-worktree diff|clean <name>` from a terminal. `clean` refuses while a chat still owns the worktree.

### From a terminal

The launcher is installed with the skill. Give it a short name:

```bash
alias ticket-worktree='bash ~/.claude/skills/ticket-dev/scripts/ticket-worktree.sh'   # global install
# project install: bash .claude/skills/ticket-dev/scripts/ticket-worktree.sh
echo '.claude/worktrees/' >> .git/info/exclude      # once per repository (or add to .gitignore)
```

Start two tickets, each in its own terminal:

```bash
ticket-worktree start feature-pagination --ticket "Implement frontend pagination on the products page"
ticket-worktree start backend-filtering  --ticket "Add a category filter to GET /products"
```

This runs `claude --worktree <name> --name ticket-<name> "/ticket-dev <ticket>"` from your main checkout. Claude Code creates `.claude/worktrees/<name>/` on branch `worktree-<name>`, branched from your default branch. Add `--base head` to branch from your current HEAD instead, or `--tmux` to open it in a tmux session (native `claude --tmux`). Pass arguments for `claude` after `--`.

| Task | Command |
|---|---|
| See all ticket worktrees | `ticket-worktree list` (name, branch, changed files, commits, in use) |
| Inspect one | `ticket-worktree status <name>`; `ticket-worktree diff <name>` (committed and uncommitted, plus untracked files) |
| Continue later | `ticket-worktree resume <name>` (`claude --worktree <name> --resume`) |
| Finish | review, commit on `worktree-<name>`, merge it yourself (`git merge worktree-<name>` or a PR) |
| Remove | `ticket-worktree clean <name>` (add `--delete-branch` to delete a merged branch) |

Safety rules:

- **Start** refuses invalid names, an existing worktree or `worktree-<name>` branch, a repository with no commits, a missing `claude` CLI, and a repository where the new checkout would not contain ticket-dev (install globally, or commit the project install first). It also refuses inside a Claude Code session, so an agent cannot launch sessions.
- **Clean** refuses while a session holds the worktree lock, while there are uncommitted changes or untracked files, and while git-ignored files exist unless you pass `--discard-ignored` (for `node_modules`, build output, copied `.env`). It never uses `--force`, and it deletes a branch only with `git branch -d`, which git refuses for unmerged work. When you exit a session, Claude Code also offers its own keep-or-remove prompt.
- **Nothing is merged, committed or pushed** for you.
- **Isolation:** each worktree has its own baseline, temp dir (`<its git dir>/ticket-dev/<worktree>-<hash>/` for check logs, browser artifacts and Codex output; outside the working tree, ignored by git, removed with the worktree), dev-server port (`{port}`) and browser session. Preflight shows them. Claude Code also blocks a worktree session from editing the main checkout.
- **Worktree isolation is not a security sandbox.** Sessions share your user account, the git object store, network, databases and any service your tests touch. Two tickets that run migrations against one local database can still collide.
- A worktree is a fresh checkout: install dependencies there yourself, and use [`.worktreeinclude`](https://code.claude.com/docs/en/worktrees#copy-gitignored-files-into-worktrees) to copy files such as `.env.local`.

Single-checkout use is unchanged: run `/ticket-dev` as before and preflight shows `worktree=main`.

## Browser verification

An optional stage after the code verifier passes. It checks what a user sees: clicks, forms, navigation, modals, loading and error states, console errors, and a mobile viewport. It never replaces the code checks.

**When it runs:** after the code verifier passes, `browser-check.sh detect` decides deterministically from the ticket's changed files and `browser.conf`, without a model and without reading the ticket text.
- **UI files:** `.tsx/.jsx/.vue/.svelte/.astro/.html/.css...`, JS or TS under `app/`, `pages/`, `components/`, `layouts/`, `hooks/`, `store/` and similar, framework configs, `public/`, and your own `BROWSER_FRONTEND_PATHS`.
- **Framework-specific:** Next.js `middleware.ts`; `routes/` and `router/` in SvelteKit, Vue, Nuxt, Solid and Remix projects. In an Express app, `routes/` is server code.
- **Never:** tests, docs, migrations, backend files (for example Go), and server code inside frontend folders: `app/api/**`, `pages/api/**`, `server/`, `*.server.ts`, SvelteKit `+server.ts`.
- **Web project:** it applies only in a project with a web framework (Next.js, React, Vue/Nuxt, Svelte/SvelteKit, Astro, Angular, Solid, Preact, Remix, Gatsby, Vite) or an `index.html`.

```
code verifier PASS -> detect: no UI change -> SKIP
                            UI change -> env: tool, URL ready? no -> INCOMPLETE (what is missing)
                                         -> server start (this checkout's own port) -> browser verifier
                                         -> validate-report -> behavior FAIL -> fix round (shared limit of two)
                                                            -> PASS -> independent review -> report
```

| `BROWSER_VERIFICATION` | Behavior |
|---|---|
| `off` (default) | Never runs; the report notes it when UI files changed. |
| `auto` | Runs when UI files changed in a web project. |
| `required` | Always runs. The ticket cannot be reported as a clean DONE unless the browser result is PASS. |
| per ticket | `--browser` forces it on and makes it required for that ticket; `--no-browser` skips it. |

**Enable it for a React or Next.js project:** it stays off everywhere else, because the shipped default is `off`.

```bash
cd ~/code/my-next-app
bash ~/.claude/skills/ticket-dev/scripts/browser-check.sh init     # or .claude/skills/... for a project install
#   created=.claude/ticket-dev/browser.conf
#   BROWSER_VERIFICATION=auto
#   BROWSER_BASE_URL=http://localhost:{port}
#   BROWSER_DEV_COMMAND=pnpm run dev --port {port}
bash ~/.claude/skills/ticket-dev/scripts/browser-check.sh env      # tool, URL, artifact dir; installs nothing
git add .claude/ticket-dev/browser.conf                             # share it with the team
```

- **What `init` does:** it picks the package manager from the lockfile (npm, pnpm, yarn or Bun), and the dev command only if `package.json` has a `dev` script. It is idempotent: in a project that already has `BROWSER_VERIFICATION=auto` or `required` it reports `status=already-enabled` and changes nothing. It never overwrites an existing file (it prints what to add instead), refuses a repository with no web framework or `index.html` unless you pass `--force`, and `--dry-run` shows the file without writing it.
- **By hand:** copy the template [examples/project-config/browser.conf](examples/project-config/browser.conf), for example with `BROWSER_DEV_COMMAND=npx next dev -p {port}`.
- **A backend-only project** needs nothing: `off` is the default. Write `BROWSER_VERIFICATION=off` there only to make it explicit.
- **Tools:** `playwright-cli` (`npm install -g @playwright/cli@latest`) on Node.js 20+, and Google Chrome, which it opens by default with a fresh in-memory profile (or `playwright-cli install-browser chrome`). You install them; the workflow never does. `browser-check.sh tools` shows what it finds. A missing tool, an old Node.js, a missing browser, uninstalled dependencies in the checkout, or a dev server that does not start are environment problems: the stage reports INCOMPLETE with the setup line, never FAIL, and no fix round starts.
- **Your own dev command:** set `BROWSER_DEV_COMMAND` to anything that serves this checkout on `{port}` (also exported as `PORT`), for example `npm run dev -- --port {port}`, `pnpm next dev -p {port}`, `yarn dev --port {port}` or `bun run dev --port {port}`. `BROWSER_READY_TIMEOUT` (default 90 s) bounds the wait. Each new worktree needs its own `node_modules`; `server start` says so instead of reporting a crash.

`{port}` is this checkout's own port, so parallel worktrees run separate dev servers. `browser-check.sh server start` runs the command (after checking it against the guard), waits up to the timeout for the URL to answer, and keeps the log in the ticket's temp dir. `server stop` stops only a server this ticket started. With no `BROWSER_DEV_COMMAND`, it only reuses a server you started yourself at `BROWSER_BASE_URL`.

**Two kinds of evidence, never mixed:**

- **Exploratory (agent):** the `ticket-dev-browser-verifier` subagent (Sonnet, from `MODEL_BROWSER_VERIFIER`) drives `playwright-cli` (headless): `open`, `snapshot`, `click`, `fill`, `console`, `resize`, `screenshot`. It derives one to five journeys from the acceptance criteria and asserts facts from snapshots, such as text, state and URL. Artifacts go to `.git/ticket-dev/<checkout>/browser/`, outside the working tree. Claude in Chrome (`claude --chrome`) is used only with `BROWSER_ALLOW_CHROME=yes`, because it acts in your real browser, with your logins.
- **Repeatable (your suite):** if the project has `playwright.config.*` with `@playwright/test` installed, or `BROWSER_E2E_COMMAND`, it runs through `run-check.sh` as `e2e`, with output under the temp dir. A green E2E suite is reported as such and never as "exploratory checks passed".

`browser-check.sh validate-report` rejects a PASS without executed journeys, without evidence files, or with a failed journey, and flags tokens in the report. The orchestrator re-runs it and uses its `effective=` status. Sample report:

```text
BROWSER VERIFICATION: FAIL

Environment: feature-pagination, server started (http://127.0.0.1:3412)
URL: http://127.0.0.1:3412
Browser/tool: playwright-cli 0.1.x, headless chromium
Automated E2E: [PASS] e2e (exit 0, 41s) - npx playwright test --reporter=line --output ~/code/shop/.git/ticket-dev/shop-1234/browser/test-results

Journeys:
- Scenario: J1 go to page 2 of the product list
  Expected: list shows items 21-40 and "Page 2 of 5"
  Observed: URL changed to ?page=2 but the list still shows items 1-20
  Result: FAIL
  Evidence: ~/code/shop/.git/ticket-dev/shop-1234/browser/j1-after.yml, ~/code/shop/.git/ticket-dev/shop-1234/browser/j1-fail.png

Console/navigation errors: GET /api/products?page=2 -> 500 (J1)
Responsive checks: mobile 390x844: pager visible and tappable, j1-mobile.png
Artifacts: ~/code/shop/.git/ticket-dev/shop-1234/browser
Limitations: logged-out state only (no test account configured)
```

### Recording a verification run (optional MP4)

`BROWSER_RECORDING` in the project's `browser.conf` keeps a private MP4 of each browser verification run. It uses Playwright CLI's own recorder, with no `ffmpeg` and no extra model call.

| `BROWSER_RECORDING` | Behavior |
|---|---|
| `off` (default) | Nothing is recorded. |
| `on` | Records when the browser stage runs. A missing recording is reported and never changes the result. |
| `required` | As `on`, but without a saved recording the ticket ends PARTIAL and `pr-handoff.sh publish` refuses. |
| per ticket | `/ticket-dev --record <ticket>` turns it on once, if the browser stage runs for that ticket. |

```bash
echo 'BROWSER_RECORDING=on' >> .claude/ticket-dev/browser.conf      # in a project that ran browser-check.sh init
bash ~/.claude/skills/ticket-dev/scripts/browser-check.sh tools              # mp4_recording=yes|no (why)
bash ~/.claude/skills/ticket-dev/scripts/browser-check.sh recording status   # in the ticket's checkout: status and path
```

- **Needs Playwright CLI 0.1.26 or newer**, the first release that writes MP4 (AV1 video, Chromium only). Older versions accept a `.mp4` name, exit 0 and write WebM into it, so the version is checked first and the finished file after. On an older version the status is `UNSUPPORTED` and verification runs without a recording.
- **Status:** `SAVED`, `DISABLED`, `UNSUPPORTED` or `FAILED`, always separate from the browser verdict. `SAVED` means the file exists, is not empty and is a complete MP4 container.
- **Where:** `.git/ticket-dev/<checkout>/browser/recordings/verification.mp4`, readable only by you. Each worktree has its own. The previous run is kept as `verification.prev.mp4` and nothing older; `ticket-worktree.sh clean` removes both with the worktree.
- **Private:** never uploaded, never committed (publication refuses any `.mp4` a ticket adds, as it already did for `.webm`), and the PR never mentions its path. It shows whatever the pages showed, so look before you share it.
- **Interrupted runs:** the orchestrator finalizes a recording the verifier left open. If the browser was closed or crashed first, Playwright discards the video and the status is `FAILED`.
- **Not the PR recording.** [`set-recording`](#test-recording-chosen-once-per-repository) makes a separate, annotated `.webm` after publication, for you to attach to the PR. Neither setting turns the other on.

**Security:** only `localhost`, `127.0.0.1`, `::1`, `*.localhost` and hosts you add to `BROWSER_ALLOWED_HOSTS` can be opened. Three layers enforce this:

| Layer | Stops | Verified |
|---|---|---|
| Guard, before each command | a URL outside the list in a `playwright-cli` command or a Claude in Chrome tool call | offline tests |
| The browser's own origin filter (`network.allowedOrigins` in the session config, `BROWSER_BLOCK_OTHER_ORIGINS=yes`) | navigation, clicks, `fetch`, scripts and images to other hosts | live, with Chromium |
| PostToolUse hook, after each command | a page that ended up outside the list anyway. A server-side redirect (302) passes the origin filter, as the live test shows. The hook records it, tells the agent to stop, the guard then allows only `close`, and `validate-report` will not accept PASS for that ticket | live, with Chromium |

The guard also refuses `playwright-cli` commands that leave the isolated session or fake evidence: `run-code` (Playwright API code outside the page), `state-load`/`state-save` and cookie dumps (session secrets), `route` (mocked responses are not the app's behavior), `close-all`/`kill-all` (other tickets' sessions) and `attach`/`--cdp`/`--endpoint`/`--extension` (a real browser).

**Publication.** `detect` records its decision for the ticket. After `decision=run`, `pr-handoff.sh publish` refuses to publish without a valid browser report, and in required mode a SKIP counts as INCOMPLETE; `detect` also moves an earlier report aside, so one ticket's PASS can never stand in for another's.

The redirect check acts after the fact: the redirected request has already been sent. If your app calls an API on another local host, add that host to `BROWSER_ALLOWED_HOSTS`; never add production hosts. The guard checks every URL in commands and in Claude-in-Chrome tool calls. The agent treats page content as untrusted, uses only test accounts you name, stops at logins or CAPTCHAs it cannot pass legitimately, and never puts cookies or tokens in reports. The guard also blocks it from editing files, installing browsers, and starting servers outside `browser-check.sh`.

## Cross-model review with Codex CLI

An independent review by OpenAI's Codex CLI after the checks pass. Claude validates every finding before anything is fixed.

```bash
npm install -g @openai/codex
codex login            # choose "Sign in with ChatGPT"; no API key needed
```

```
/ticket-dev --codex-review Implement pagination on the products API
```

To opt a whole project in for some routes, set this in that project's `.claude/ticket-dev/routing.conf`:

```ini
CODEX_REVIEW_ROUTES=complex      # or standard,complex
```

Because reviewed code is sent to OpenAI, this key is honored only in a project's own config. A value in the installed or shared `routing.conf` is ignored with a warning. `codex-review.sh` itself also refuses to send anything without `--consent requested` (your `--codex-review`) or `--consent configured`, which it verifies against the project config.

**Exactly the ticket's changes:** `codex review --uncommitted` would include your pre-existing edits and untracked files, and `--base` would include the whole branch. `codex-review.sh` therefore builds a commit whose parent is the preflight baseline and whose tree is the baseline plus the ticket's changes, including new and deleted files. Untracked files that existed before preflight are left out. It builds this in a *temporary* index, so your index, files, stash and refs are untouched, and runs `codex exec --sandbox read-only review --commit <sha>` with `--ephemeral` and `--ignore-user-config` (your `~/.codex/config.toml`, and with it your MCP servers, are not loaded; your login is). It fingerprints the repository before and after. A pre-existing untracked file that the ticket edited cannot be attributed, so it is reported as a scope gap and not sent.

**One reviewer, bounded:** `--codex-review` > project opt-in > the Claude `/code-review` pass (`REVIEW_ROUTES`) > none. If Codex is selected but unavailable, the Claude review runs only if `REVIEW_ROUTES` would have selected it anyway, and is labeled as Claude's review. Codex runs at most once per ticket. VERIFIED correctness findings go to the implementer within the shared two-round fix limit. VERIFIED security, data-integrity and architecture findings stop for you.

Sample output (from a live run on a test repository):

```text
CROSS-MODEL REVIEW: FINDINGS

Reviewer: Codex CLI (codex-cli 0.164.0-alpha.11.1), auth: ChatGPT sign-in (counts against your ChatGPT plan; no API key used)
Scope: ticket changes only - 2 file(s) since baseline 1cd9581, review commit fa5a3ba
  M	src/stats.js
  A	src/version.js
Excluded: pre-existing untracked files unchanged since preflight (record 0c87107...); pre-existing tracked edits are part of the baseline
Scope gaps: none
Read-only check: repository unchanged by the review (HEAD, refs, index, working tree, untracked files)

Findings: 1
- F1 Severity: P1 (high)
  File and line: src/stats.js:4-4
  Description: Stop iteration before the array length
  Evidence: `i <= xs.length` adds xs[xs.length] (undefined), so average([1, 2, 3]) returns NaN instead of 2.
  Recommended action: decide after validation (fix if VERIFIED and in scope)

Disposition: pending - validate each finding against the repository (VERIFIED, CONFLICTS, UNVERIFIABLE, OUT OF SCOPE) before acting on it.
```

Statuses: `PASS` (ran, no findings), `FINDINGS`, `INCOMPLETE` (timeout, error, failed login, repository changed, unparseable output, or scope gaps without findings), and `SKIP` (nothing sent: Codex missing or logged out, or no changes). The default timeout is 540 s (`TICKET_DEV_CODEX_TIMEOUT`).

The manual `--gpt` package and the `/code-review` skill are unchanged and independent of this.

## Coverage assessment

On by default (`COVERAGE_ASSESSMENT=on` in `routing.conf`). It changes no routing decision and starts no extra agent: it is built from what the explorer already found.

**In the contract**, each acceptance criterion gets:

```
- AC2 Prevent duplicate items [critical]
  Existing: none - (explorer searched test/items.test.js; no duplicate case)
  Add: "rejects a duplicate item" in test/items.test.js (copy test/items.test.js:30)
  Risk cases: concurrent duplicate requests
  Verify: integration
- AC3 Show success feedback
  Existing: none
  Add: none - no UI test setup in this repository (package.json:5)
  Verify: browser journey
```

- Risk cases are picked from candidates that fit the change: empty, loading and error states and validation for React/Next.js; invalid payloads, missing parameters, unauthorized access, not-found and dependency failures for APIs; duplicates, constraint violations, rollback, concurrent updates and authorization boundaries for PostgreSQL. They are candidates, not a checklist: a copy change gets `Add: none - not behavior-bearing`.
- A criterion is tagged `critical` when it carries a confirmed HIGH risk signal (auth, payments, data loss, migrations...) or protects data integrity.
- The light route writes one line per criterion and mentions only critical risks.
- Nothing is invented: existing tests are cited as `path:line "test name"`, or the criterion says none were found.

**The implementer** adds exactly the listed cases with the repository's existing framework and helpers. It adds no new test dependencies and does no unrelated refactoring. If an essential case cannot be tested safely, it stops with `ESCALATE`.

**The verifier** classifies each criterion as `COVERED` (a test for it ran and passed in this run), `PARTIAL` (a required case is missing), `GAP` (no automated test; diff lines to read instead) or `MANUAL` (browser journey or manual check). Missing tests, failed checks and skipped checks are reported separately. It saves its report through `coverage-check.sh`, and the orchestrator re-validates it:

| Situation | Verdict |
|---|---|
| A `[FAIL]` or `[TIMEOUT]` check, or a criterion NOT MET | FAIL |
| Claimed PASS, but a check was skipped or not run, a criterion is UNVERIFIED, or a criterion cites a check that did not print `[PASS]` | INCOMPLETE |
| Claimed PASS, but a `critical` criterion is not COVERED by a passing test | INCOMPLETE |
| A non-critical criterion with no test (for example a copy change verified in the diff) | PASS, listed under coverage gaps |

The report gets a `Coverage:` line (covered, partial, manual and critical gaps per criterion), next to the existing review checklist with exact test names and single-test rerun commands. There are no coverage percentages: every class comes from evidence in this run.

Turn it off per project with `COVERAGE_ASSESSMENT=off` in `.claude/ticket-dev/routing.conf`. The contract and verifier then behave as before.

## Benchmarking your runs

On by default (`BENCHMARK_ENABLED=on`). You do not run anything to record a ticket.

**When a run starts and ends.**
- **Start:** the injected preflight starts a run when `/ticket-dev` begins.
- **Stop:** it ends when the orchestrator reaches the report (`DONE`/`PARTIAL`), `BLOCKED` or Cancel.
- **Pause and resume:** a gate that waits for you (questions, plan approval, GPT review, `--plan-only`) pauses it. Your answer or `proceed` resumes the same run. Time spent waiting is excluded from the active time.
- **Worktree handoff:** a ticket that moves into a worktree keeps its run.
- **Interruption:** a run with no end, for example a closed chat, counts as **interrupted** after 6 hours of inactivity (`TICKET_DEV_BENCH_STALE_HOURS`). It is also counted as interrupted as soon as a new ticket starts in the same checkout. A paused or plan-only run is never counted as completed.

**What records it.** No model is asked for a number:

| Stage | Recorded by | Data |
|---|---|---|
| Start | `preflight.sh` | run id, repository id, session id, worktree or main checkout |
| Triage, route | `route.sh` | fast-path decision, complexity, risk, route, model, reasons, whether exploration ran |
| Checks | `run-check.sh` | check name, PASS/FAIL/SKIP/TIMEOUT, seconds (never the command) |
| Verification | `coverage-check.sh` | validated verdict, criteria covered, gaps, critical gaps |
| Browser | `browser-check.sh` | validated browser verdict, journeys |
| Implementation, review, stop | the orchestrator (one script call each) | implementer status; reviewer, findings, verified, fixed; final status and ticket id |

Durations come from these timestamps: exploration (triage to route), implementation, verification and active total time. Attempts and fix rounds come from the order of events.

**Where it is stored.** `~/.local/state/ticket-dev/runs/<repository>-<hash>/<run>.jsonl` (`$XDG_STATE_HOME`, or `TICKET_DEV_STATE_DIR`). Each run has its own file, so parallel worktrees and sessions never write to the same file. Worktrees of one repository share its directory. Directories are `700`, files `600`, and nothing is written into a repository. Records hold ids, names, statuses, counts and timestamps. They never contain ticket text, prompts, code, commands or file paths. A duplicate event is dropped, and nothing is recorded after a run ends. A recording error never fails a ticket.

**Viewing results.**

```bash
B=~/.claude/skills/ticket-dev/scripts/benchmark.sh   # project install: .claude/skills/ticket-dev/scripts/benchmark.sh
bash $B report                    # this repository
bash $B report --days 30 --runs   # last 30 days, plus one line per run
bash $B report --all              # every repository, each in its own section
bash $B report --repo my-app      # a repository by name
bash $B correction --run <run id> note=missed-edge-case   # count a correction (prefer feedback.sh below)
bash $B path                      # where the data is
```

```
/ticket-dev Benchmark Report: my-app-41873

Runs recorded: 23 (done 20, partial 1, blocked 0, cancelled 0, interrupted 1, paused 0, plan only 1, in progress 0)
Completed tickets: 20

Route       Runs  Done  Completion       First-pass  Median time  Escalated
LIGHT          8     8        100%         7/8 88%       2m 10s          0
STANDARD      10     9         90%        7/9 78%       5m 40s          1
COMPLEX        3     3        100%         2/3 67%      11m 5s           0  *
...
Usage: unavailable (interactive runs record none; attach headless results with: benchmark.sh usage --from result.json)
```

The numbers above are illustrative. The report also gives:
- median implementation attempts and average fix rounds;
- final check results;
- runs that ended with critical coverage gaps;
- recorded corrections;
- browser and review outcomes;
- incomplete runs by kind.

Routes with fewer than 5 runs are marked as low confidence. Below 10 completed tickets, the report says there is not enough data instead of making observations. From 10, it points out patterns: frequent escalations, low first-pass rates, repeated fix rounds on standard tickets, reviews that keep finding defects the checks missed, and browser runs that fail on the environment. It never changes `routing.conf`.

**Interactive vs headless.** An interactive session exposes no structured usage, so interactive runs have none. The report says so instead of estimating tokens or cost from the model name. For headless runs, attach Claude Code's own numbers:

```bash
claude -p "/ticket-dev --plan-only <ticket>" --output-format json > result.json
bash $B usage --from result.json --basis subscription   # or api
```

These are reported separately by basis:
- **api:** billed per token; your Console or cloud bill is authoritative.
- **subscription:** a list-price estimate, not a bill.
- **unknown:** the basis was not given.

**Why it cannot pick your models.** These are observations, not experiments. Opus gets the hard tickets, so a lower first-pass rate on the complex route says nothing about whether Sonnet would do better there. Use the history to find where to look. Then test a change with the controlled A/B procedure in [docs/benchmarking.md](docs/benchmarking.md), which runs the same tickets under each configuration.

**Turning it off.**
- For your shell: `export TICKET_DEV_BENCHMARK=off`.
- For a repository: `BENCHMARK_ENABLED=off` in `.claude/ticket-dev/routing.conf`.
- To delete the history: `rm -rf ~/.local/state/ticket-dev`.

## Safety

Never automatic: merging, deploying, publishing packages, applying migrations, database access, destructive data operations, installing dependencies, touching credential files, or deleting unrelated files. Committing and pushing happen in exactly one place: `pr-handoff.sh publish`, after a verified DONE, for the ticket's own files on its own `ticket/` branch, ending in a draft PR ([Draft pull requests](#draft-pull-requests)).

- **Pre-existing work is preserved.**
  - Preflight lists uncommitted changes and takes a baseline snapshot with `git stash create`, which writes a dangling commit object and does not touch your working tree, index or stash list.
  - `git diff <baseline>` shows only what the ticket changed.
  - The verifier flags any pre-existing file the ticket touched.
- **Guard hooks** (`guard.sh`) run before every Bash, Read and Edit call in the subagents:
  - explorer: read-only allowlist (grep, find, sed -n, git log/show/diff...);
  - verifier: may run checks; blocks fixers, formatters, snapshot updates, installs, git changes and file writes;
  - implementer: may edit; blocks push/commit/stash/reset/checkout/clean, recursive or wildcard `rm`, installs, migration tools and `db:*` scripts, database clients, deploy/publish/cloud CLIs, mutating `curl`, and secret files;
  - browser verifier: verifier rules, plus approved URLs only (commands and MCP browser tools), `playwright-cli` only with the ticket's config, no direct dev-server starts, no browser installs;
  - all agents: no `claude`, `codex`, `codex-review.sh`, `ticket-worktree.sh`, `pr-handoff.sh`, `gh` or git config writes. Sessions, cross-provider review and PR publication belong to you and the orchestrator.

  A blocked subagent reports `BLOCKED`, and the orchestrator asks you.
- **Approval gates** are enforced by the orchestrator: blocking questions, plan approval, and HIGH risk.
- **Not a git repository:** the workflow asks before editing anything.

The guard is a guardrail against mistakes, not a security sandbox: it reads command text and can be bypassed by deliberately obfuscated commands. For OS-level enforcement, add Claude Code's sandbox (see [Execution isolation](#execution-isolation)). Frontmatter hooks of *project-level* agents only run after you accept the workspace trust prompt. They do not run in `claude -p` sessions; globally installed agents' hooks always run. Your normal Claude Code permission mode still applies on top.

## Developer feedback

When your own review of a finished ticket finds a problem, record it. The point is to see which problems keep coming back. Recording is optional and never prompted. Nothing changes in the workflow because of it.

```bash
F=~/.claude/skills/ticket-dev/scripts/feedback.sh     # project install: .claude/skills/ticket-dev/scripts/feedback.sh
bash $F add --run 20261109T101502Z-48213 --category missing-edge-case --severity medium \
  --note "Duplicate submissions were not tested" --ac AC2
bash $F update fb-20261109T113010Z-07731 --status resolved --correction yes --verified yes
bash $F list                      # this repository
bash $F report                    # what recurs, with suggestions
bash $F delete fb-20261109T113010Z-07731
```

Or say it in the same chat: *"Feedback for the previous ticket: the form validation did not handle duplicate submissions."* The orchestrator records it on that ticket's run with the same command and shows you the category it chose, so you can correct it. Ordinary follow-up requests are never treated as feedback.

- **Which run:** the run id is in preflight (`benchmark: run=...`), in the report's `Benchmark:` line, and in `benchmark.sh report --runs`. A run id must belong to this repository. When a ticket has no recorded run, use `--unlinked`. Nothing guesses the run.
- **Categories:** `requirement-gap`, `missing-edge-case`, `test-gap`, `incorrect-implementation`, `overengineering`, `routing-mismatch`, `verification-gap`, `security-gap`, `other`. Severity (`low`, `medium`, `high`) is your judgment, not an incident classification.
- **Stored:** one record per file, `~/.local/state/ticket-dev/feedback/<repository>/fb-*.json` (mode 600), next to the benchmark history. It is never in a repository, so it is never committed, and it is shared by all worktrees. Each record holds the category, severity, an optional criterion and file path, and the run's ticket id, route, model and effort. Notes are one line of at most 280 characters, with no code or diffs. A note that looks like a credential is refused. Adding the same report twice is refused.
- **Counted:** every record linked to a run also counts as a human correction in `benchmark.sh report`.

```text
/ticket-dev Feedback Report: shop-41873

Completed tickets with feedback: 4 of 23 completed runs recorded
Feedback entries: 7 (6 linked to 4 run(s), 1 unlinked)
...
Recurring (reported on at least 3 different tickets):

* missing-edge-case
  Evidence: 3 entries on 3 tickets: 20261102T..., 20261105T..., 20261109T...
  Routes (model): standard(sonnet) standard(sonnet) light(haiku)
  Suggestion: Strengthen the risk cases of the coverage assessment for the affected stack (references/coverage-assessment.md).
  Expected benefit: edge cases tested before review
  Possible downside: more tests and time per ticket
  Approval: required. Nothing changes until you edit the workflow yourself.
```

**How recurrence is counted:**
- A category counts as recurring only when it was reported on **three different tickets** (`TICKET_DEV_FEEDBACK_RECURRING`).
- Several reports about one ticket count once, and the report says so.
- Unlinked records never make a category recurring.
- Counts are what you chose to record. Tickets without feedback are not known to be defect-free, so this is not a defect rate.

The report suggests; it never edits `routing.conf`, `SKILL.md` or the agents. `routing-mismatch` always points to measuring with `benchmark.sh` first.

**Optional hints.** `FEEDBACK_HINTS=on` in a project's `routing.conf` makes preflight print up to three recurring categories with their generic suggestion. It prints counts only, never notes. It is off by default, because deciding which past finding fits *this* ticket would take a model call.

## Runtime compatibility

`/ticket-dev` depends on the behavior of Claude Code, Git, the GitHub CLI and, optionally, the Codex CLI and Playwright CLI. One read-only command checks the installed tools against what the workflow relies on:

```bash
bash ~/.claude/skills/ticket-dev/scripts/isolation-check.sh --runtime            # or .claude/skills/... for a project install
bash ~/.claude/skills/ticket-dev/scripts/isolation-check.sh --runtime --online   # also runs `gh auth status` (exit code only)
```

Sample output (a Linux machine with browser verification on and no Codex):

```text
Runtime compatibility (offline; nothing installed or changed):

Claude Code: 2.1.360
Codex CLI: none
Playwright CLI: 0.1.23
Node.js: 26.6.0
Git: 2.43.0
GitHub CLI: 2.45.0

WARN    claude_code: 2.1.360 (newer than tested 2.1.354: untested, capabilities checked separately)
PASS    agents: 4 ticket-dev agents: frontmatter, tools, model aliases and guard hooks valid (...)
PASS    config: routing.conf and browser.conf values and model aliases valid
PASS    guard: offline self-test: blocks push, gh, edits by read-only agents, installs, external URLs; allows tests
PASS    git: 2.43.0 (tested); worktree add --no-track and worktree list available
PASS    gh: 2.45.0 (tested); pr create/list options present; authentication not checked offline (...)
SKIP    codex: not configured and not installed (opt-in: --codex-review or CODEX_REVIEW_ROUTES)
PASS    node: 26.6.0 (tested) (playwright-cli needs 20+)
PASS    playwright_cli: 0.1.23 (tested); open --config, snapshot --filename, screenshot, console, requests, resize, close present
PASS    browser_binary: /usr/bin/google-chrome-stable

Claude Code: SUPPORTED (untested version)
Codex review: NOT CONFIGURED
Browser verification: AVAILABLE (BROWSER_VERIFICATION=auto)
GitHub PR handoff: AVAILABLE (auth unverified)
runtime=WARN
```

| Status | Meaning |
|---|---|
| `PASS` | verified: the version is one this workflow was tested with, and the options it needs are present |
| `WARN` | an untested (newer or older) version, an unparseable version, or an optional capability unavailable. Never stops a ticket |
| `BLOCKED` | a required capability is missing: no ticket-dev agents, an agent without its guard hook or with edit tools it must not have, a guard that does not block, no Git worktree support, a Claude Code too old for `ISOLATION=strict`, or Playwright CLI/Node.js unusable while `BROWSER_VERIFICATION=required`. Exit code 3 |
| `SKIP` | the feature is not configured here (browser off, Codex not opted in, PR publication off or not a GitHub repository) |

How it decides, without a model and without network:
- **Capabilities, not version numbers.** Each tool's `--help` is checked for the options the scripts use: `codex exec review --commit` (and the read-only options), `gh pr create --draft --body-file` and `gh pr list --json --jq`, `git worktree add --no-track`, `playwright-cli open --config` and `snapshot --filename`. MP4 recording is the exception: `--help` is the same with and without it, so with `BROWSER_RECORDING` on, a `recording:` line checks for 0.1.26 or newer. A newer version is never rejected for being newer; it is `WARN` until someone tests it, and its capabilities are still checked.
- **Agents.** The definitions Claude Code will load (project, then user, then beside the skill) must have a name, description and explicit tools list; the explorer, verifier and browser verifier no edit tools; every agent a `PreToolUse` hook that runs `guard.sh` in its own mode for each tool it guards (the browser verifier also its `PostToolUse` navigation hook); no `permissionMode` that bypasses approvals; a guard script where the hook will look for it. Unknown model aliases are `WARN`.
- **Guard self-test.** Eight offline hook calls (JSON on stdin, as Claude Code sends them) must be blocked or allowed as expected. Run `tests/test_guard.sh` for the full set; Claude Code's own `/status` and `/doctor` complement this, they do not replace it.
- **GitHub authentication** is not checked offline (it needs the network); `pr-handoff.sh` checks it before committing, and `--online` checks it now.
- **Preflight** prints a one-line summary (`runtime: PASS|WARN|BLOCKED claude_code=... codex=... playwright_cli=...`) without the `--help` probes or the guard self-test, and records the status and versions (never paths) on the benchmark run. On `BLOCKED` the ticket stops before editing anything.

**Versions.** Four different things, never mixed: the *minimum* a feature needs, the version *tested* here, the *latest stable release* when someone last looked, and anything *not yet verified*. "Tested" means the workflow was actually exercised with that version, as listed; anything else is reported as untested, not as unsupported.

| Tool | Minimum | Tested with (how) | Newer |
|---|---|---|---|
| Claude Code | none enforced; 2.1.292 for `EFFORT_ROUTING=on`, 2.1.314 for `ISOLATION=strict` | 2.1.354 (live `/ticket-dev` sessions via `TICKET_DEV_LIVE=1 tests/smoke.sh`: plan-only, HIGH-risk approval gate, LOW implementation; worktree flags checked against 2.1.314's `--help`) | `WARN`, capabilities checked |
| Codex CLI | a version with `codex exec review --commit` and `exec --sandbox` | 0.179.0 (live review, `tests/live.sh`); offline suite with a stub | `WARN` |
| Playwright CLI | `open --config`, `snapshot --filename`, network `allowedOrigins` in the config; 0.1.26 for MP4 recording | 0.1.23 (live browser test). Visible-only matching (`locateOnlyVisible`) exists from 0.1.24 as an opt-in; it is not used, because journeys act on snapshot refs | `WARN` |
| Node.js | 20 (playwright-core 1.65's `engines`), only for browser verification | 26.6.0 (local test server, offline suite) | `WARN` |
| Git | `worktree add --no-track` | 2.43.0 (offline suite, real Git) | `WARN` |
| GitHub CLI | `pr create --draft --body-file`, `pr list --json --jq` | 2.45.0 (options checked against its `--help`; publication tests use a stub `gh`, never real GitHub) | `WARN` |

Latest stable releases, checked on 2026-12-22:

| Tool | Latest stable | Verified here | Not yet verified |
|---|---|---|---|
| Claude Code | 2.1.354 | 2.1.354, as above | session resumption and `ISOLATION=strict` on 2.1.354 (offline tests only) |
| Codex CLI | 0.179.0 | 0.179.0: a live review found the seeded bug, stayed in the ticket's scope and left the repository unchanged; an invalid `--sandbox` value is rejected, and a missing login stops the run | an attempted write being blocked by the read-only sandbox |
| Playwright CLI | 0.1.27 | 0.1.27, from a temporary copy: the live browser test, including a saved and playable MP4 | the full `/ticket-dev` browser stage on 0.1.27. The tested version stays the installed one, 0.1.23 |

CI does not verify any of this. It runs the offline suite with stubs, and has no Claude Code, Codex or browser session.

When you upgrade a tool, run `--runtime`; to promote a new version to "tested", run the matching opt-in live test (`tests/smoke.sh` with `TICKET_DEV_LIVE=1`, or `tests/live.sh`) and then update the `TESTED_*` values at the top of the runtime section in `isolation-check.sh`. Nothing is installed or upgraded for you.

## Execution isolation

Five independent layers. Each covers something the others do not:

| Layer | Covers | Does not cover |
|---|---|---|
| Claude Code's [sandbox](https://code.claude.com/docs/en/sandboxing) (OS level, opt-in) | Bash commands and every process they start: file writes outside the checkout, reads you deny, network to hosts you did not allow | Read/Edit/Write tools, MCP tools, hooks (which run with your full access), Claude in Chrome |
| [Permissions](https://code.claude.com/docs/en/permissions) (`deny` rules, `blockWritesOutsideWorkingDirectories`) | Read/Edit/Write tools, and Bash commands matching a deny rule | programs that open files themselves |
| `guard.sh` hooks | each subagent's role: no pushes, commits, installs, migrations, deploys or secret files; approved URLs only | obfuscated commands (it reads command text) |
| Approval gates | HIGH risk, blocking questions, plan approval | — |
| Git worktrees | one ticket's files and branch per checkout | anything shared: the object store, network, databases |

The sandbox is **off unless you turn it on**. The workflow never edits `~/.claude/settings.json` or any settings file.

### Check readiness

```bash
bash ~/.claude/skills/ticket-dev/scripts/isolation-check.sh
```

```
version=2.1.319 (...)
platform=linux
dependencies=bwrap=/usr/bin/bwrap socat=missing userns=ok apparmor=restricted,no-bwrap-profile
sandbox_can_start=no: socat
settings_files=/home/me/.claude/settings.json
configured=sandbox.enabled=unset allowUnsandboxedCommands=unset (default true) ...
observed_sandbox=no (not observed in this process; ...)
isolation=standard (guard hooks, permissions and approval gates; sandbox not observed)
```

How to read it:
- **Read-only:** it changes nothing and installs nothing. Preflight shows a one-line summary.
- **`configured=`** is what the settings files say, with the file that wins by precedence. It is not proof that the sandbox is running. The precedence order is managed, then `--settings`, then `.claude/settings.local.json`, then `.claude/settings.json`, then `~/.claude/settings.json`.
- **`observed_sandbox=yes`** appears only with evidence from inside the process that ran the check: your home directory not writable while the checkout is, or traffic routed through the sandbox's localhost proxy. Hooks and the preflight injection may run outside the sandbox, so ask Claude to run the check through the Bash tool to see the session's real state.
- **In Claude Code itself:** `/sandbox` shows the resolved configuration, and `/status` shows which settings files were loaded.

### Turn the sandbox on (opt-in, per session or per project)

[examples/project-config/sandbox.settings.json](examples/project-config/sandbox.settings.json) is a strict starting point:

```bash
claude --settings ~/code/ticket-dev-workflow/examples/project-config/sandbox.settings.json   # one session
cp ~/code/ticket-dev-workflow/examples/project-config/sandbox.settings.json .claude/settings.local.json   # this project, not committed
```

| Key | Why |
|---|---|
| `sandbox.enabled: true` | Bash and its child processes run under bubblewrap (Linux, WSL2) or Seatbelt (macOS). |
| `sandbox.failIfUnavailable: true` | If the sandbox cannot start, Claude Code exits instead of silently running commands unsandboxed. |
| `sandbox.allowUnsandboxedCommands: false` | Claude Code ignores requests to rerun a refused command outside the sandbox. |
| `sandbox.filesystem.allowWrite: ["~/.local/state/ticket-dev"]` | The only write access added: the benchmark history. Without it, runs are not recorded; the ticket itself still works. |
| `sandbox.filesystem.denyRead` | SSH, cloud and Kubernetes credentials stay unreadable to commands. |
| `sandbox.network.allowedDomains: []` | No outbound host is pre-approved. You approve each new host, or it is refused. |
| `permissions.blockWritesOutsideWorkingDirectories: true` | Edit and Write cannot write outside the checkout (Claude Code 2.1.314 or later). |
| `permissions.deny` | Credential reads, `.env` files, `git push` and `sudo`, independent of the guard and of workspace trust. |

To confirm enforcement, ask Claude to run `touch ~/sandbox-probe`. On Linux it must fail with `Read-only file system`, and on macOS with `Operation not permitted`. Typing it yourself does not test the sandbox.

**Linux prerequisites** ([official list](https://code.claude.com/docs/en/sandboxing)): `sudo apt-get install bubblewrap socat`, or `sudo dnf install bubblewrap socat`. On Ubuntu 24.04, unprivileged user namespaces are restricted by AppArmor (`kernel.apparmor_restrict_unprivileged_userns=1`). If `/sandbox` reports it, or bubblewrap fails with `setting up uid map: Permission denied`, the documented fix is an AppArmor profile for `/usr/bin/bwrap`, saved as `/etc/apparmor.d/bwrap` and loaded with `sudo systemctl reload apparmor`:

```
abi <abi/4.0>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
  include if exists <local/bwrap>
}
```

These are system security changes, so nothing here applies them; `isolation-check.sh` only reports what it finds. WSL1 is not supported; use WSL2. On native Windows, Claude Code runs commands unsandboxed.

### What the workflow needs inside the sandbox

| Operation | In the sandbox |
|---|---|
| Baseline (`git stash create`), untracked record (`git hash-object -w`), Codex's synthetic commit | Write objects to the repository's own `.git`. Inside the checkout it is writable. From a linked worktree, Claude Code allows writes to the main repository's shared `.git`; only `hooks/` and `config` stay denied. No extra access is needed. |
| Ticket temp dir: check logs, browser artifacts, verifier report, benchmark pointer | `<git dir>/ticket-dev/<checkout>/`. It moved there from `$TMPDIR` because the sandbox gives sandboxed commands a different `$TMPDIR` than hooks and unsandboxed commands, and they must find the same files. |
| Benchmark history (`~/.local/state/ticket-dev`) | Needs the one `allowWrite` entry above; otherwise recording stops quietly. |
| Creating a worktree in-session (`ticket-worktree.sh create`) | Refused: `.claude/` is a protected path. The orchestrator stops and asks you to run the same command in your terminal. |
| `git fetch` of the base branch, `npm ci` in a new worktree | Network is refused unless you approve the host. `create` falls back to the cached branch and says so. A failed install is reported, never worked around. |
| Codex review | Needs network to OpenAI. Approve the host, or the review reports INCOMPLETE. |
| Draft-PR publication (`pr-handoff.sh publish`) | The commit is written to the ticket branch inside the checkout. `git push` and `gh` need network to GitHub: refused, publication reports PARTIAL with the local commit kept and the exact retry command. Approve the host or run the retry yourself; nothing retries outside the sandbox and nothing force-pushes. |
| Browser verification | On Linux, each sandboxed command has its own network namespace, and `allowLocalBinding` has no effect there, so a dev server started by one sandboxed command and a browser started by another are not expected to reach each other. Not verified here. Either start the dev server yourself outside Claude Code (`browser-check.sh` reuses it when `BROWSER_DEV_COMMAND` is empty), or add a narrow, explicit `sandbox.excludedCommands` entry for `playwright-cli` and check its pattern syntax in `/sandbox`. That runs those commands outside the sandbox, still behind the guard's URL checks and the origin filter. |

### Strict mode for unattended runs

```bash
# per project: ISOLATION=strict in .claude/ticket-dev/routing.conf; or per run:
TICKET_DEV_ISOLATION=strict claude -p --settings ./sandbox.settings.json "/ticket-dev --plan-only <ticket>"
```

With `ISOLATION=strict`, the orchestrator runs `isolation-check.sh` through the Bash tool before triage. It stops as **BLOCKED**, before editing anything, unless all of these hold:
- the sandbox is observed;
- `enabled`, `failIfUnavailable: true` and `allowUnsandboxedCommands: false` are configured;
- `blockWritesOutsideWorkingDirectories` is on;
- the version is 2.1.314 or later;
- the prerequisites are present.

The benchmark records it as stopped by isolation.

Interactive use is unchanged by default: same permission mode, same gates, no `bypassPermissions`, and nothing turns the sandbox off to get past an error.

**Hooks are not equally reliable everywhere:**

| Session | Subagent `guard.sh` hooks | Independent controls |
|---|---|---|
| Interactive, global install | run | sandbox, permission deny rules |
| Interactive, project install | run after you accept workspace trust | same |
| `claude -p` in an untrusted folder, project install | **do not run** (`-p` does not count as trust) | sandbox, deny rules (they apply without trust); prefer a global install for unattended runs |

### When something is blocked

The sandbox or a rule refused an operation when you see one of:
- `[BLOCKED]` from `run-check.sh`;
- `Read-only file system` or `Operation not permitted`;
- a host refused by the proxy;
- a denied tool call.

This is never a code failure and never a pass. Every agent stops and names the command, the refused path or host, and the setting that would allow it. Nothing retries outside the sandbox or widens access. You decide:
- **Approve once:** allow the host or command when Claude Code prompts.
- **Widen narrowly:** add one `allowedDomains` or `allowWrite` entry for that host or path.
- **Run it yourself** outside Claude Code.

A refused check makes the verifier's PASS impossible: `coverage-check.sh` turns it into INCOMPLETE.

## Usage and cost

What the design does to save context and usage:

- The full workflow loads only when invoked.
- Mechanical work (git state, check discovery, routing) is done by scripts.
- Exploration and verification run in isolated Haiku subagents that return compact summaries.
- Trivial tickets skip exploration.
- The implementer gets the explorer's findings so it doesn't re-explore.
- Checks run targeted first, and only failing output is shown.
- Retries are capped, and nothing calls a second model to "confirm" a trivial ticket.

What it does **not** do is claim savings. Whether the light route on Haiku is cheaper overall than Sonnet for your tickets depends on retries and corrections, so measure it with [docs/benchmarking.md](docs/benchmarking.md). For reference, the live `--plan-only` smoke run on the sample app reported `total_cost_usd` 0.24 at list price (Sonnet orchestrator $0.239, Haiku explorer $0.004). That is one run on a tiny repository, not a benchmark.

**Subscription vs API:**

- On Pro, Max, Team and Enterprise plans, usage counts against rolling plan limits (5-hour and weekly windows, shared with Claude chat). Dollar figures in `/usage` or `--output-format json` are list-price estimates, not bills. `/usage` also attributes recent usage to skills and subagents.
- On an API key or cloud provider, usage is billed per token. The Console or your cloud billing is authoritative.
- A ChatGPT subscription is separate from both, and does not include OpenAI API usage.
- **Codex review** with `codex login` via ChatGPT counts against your ChatGPT plan's Codex limits; nothing is billed per token. If Codex is logged in with an API key, or `OPENAI_API_KEY`/`CODEX_API_KEY` is set, the review may be billed to that API account; the report says which auth method was used.
- **Parallel tickets** multiply usage: two tickets use roughly twice the Claude usage at the same time, and count against the same 5-hour window.
- **Browser verification** adds one Sonnet subagent run per ticket where it applies (snapshots are text, and a screenshot is read only when needed).
- **Benchmarking and coverage** add no model calls: a few short script calls per ticket, and a few lines in the contract and the verifier's report. To see real usage per ticket, record headless runs with `benchmark.sh usage` (see [Benchmarking your runs](#benchmarking-your-runs)).

## Testing

```bash
bash tests/run.sh                    # offline: ~2,000 assertions, temp dirs and a temp HOME only
TICKET_DEV_LIVE=1 bash tests/smoke.sh   # also runs real /ticket-dev sessions (uses Claude usage)
TICKET_DEV_LIVE_CODEX=1 bash tests/live.sh   # real Codex review of a synthetic repo (ChatGPT plan usage)
TICKET_DEV_LIVE_BROWSER=1 bash tests/live.sh # real headless browser and MP4 recording (local only, no model)
```

### Continuous integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on pull requests to `main`, on pushes to `main`, and by hand (**Actions > CI > Run workflow**). One Ubuntu job:

| Check | Run it locally |
|---|---|
| Syntax of every tracked `*.sh` (parsed, never executed) | `git ls-files -z -- '*.sh' \| xargs -0 -n 1 bash -n` |
| Workflow files, with a checksum-verified [actionlint](https://github.com/rhysd/actionlint) | `actionlint` |
| The offline suite, including the guard, worktree and publication safety tests | `bash tests/run.sh` |

The job has read-only access to the repository, uses no secrets, and pins its one action to a commit. It never calls a model, installs a browser, or writes to GitHub.

**Live tests are not in CI.** They need your Claude or ChatGPT login, use your plan, or drive a real browser, and pull-request code must never get near those credentials. Run them yourself with the `TICKET_DEV_LIVE*` commands above before you raise a `TESTED_*` version.

To block merges on a red run, make **Offline checks** a required status check in the branch settings. The workflow does not change repository settings.

| Test file | Covers |
|---|---|
| `test_structure.sh` | Skill discoverable (frontmatter, `$ARGUMENTS`, references exist, preflight pre-approved), agents well-formed, read-only tools, model defaults equal `routing.conf`, no pinned model IDs, bash 3.2/BSD portability |
| `test_route.sh` | LOW→light with minimal process; MEDIUM→standard; HIGH→complex with approval; risk floors; unaddressed flags; GPT optional; overrides; alias changes via config only |
| `test_checks.sh` | Check detection per ecosystem, project overrides; `run-check.sh` PASS / FAIL / SKIP / TIMEOUT |
| `test_guard.sh` | ~100 allow/deny cases per mode, hook JSON with and without `jq`, the agents' real hook commands, fail-closed when the guard is missing |
| `test_preflight.sh` | Baseline isolates new changes, nothing in the repo is modified, non-git and empty repos, project config; secret scanning |
| `test_install.sh` | Dry run, foreign files untouched, conflicts, `--force` backups, upgrades, uninstall of modified files, project install, precedence warning |
| `test_worktree.sh` | Launcher with a stub `claude`: validation, name and branch conflicts, missing tools, refusal inside sessions, two concurrent workers isolated from each other and from the developer's work, per-worktree baselines, temp dirs, ports and logs, list/status/diff/resume, clean refusing dirty, untracked, ignored or locked worktrees, safe branch deletion |
| `test_runtime.sh` | Stub `claude`, `codex`, `gh`, `playwright-cli` and `node`, real Git: versions detected and printed; tested, newer (WARN, never rejected) and unparseable versions; missing optional tools (SKIP when not configured, WARN or BLOCKED when needed); missing CLI options (Codex `--commit`, `gh --draft`, `playwright-cli open --config`); Node.js older than 20; Claude Code minimums for strict isolation and effort routing; invalid routing and browser config; agent definitions (missing hook, wrong guard mode, unguarded Bash, edit tools on read-only agents, no tools list, `bypassPermissions`, missing PostToolUse, unknown model, missing agents, missing guard, user-level and plugin layouts); a guard that allows everything is BLOCKED; no network without `--online`; preflight's runtime line and benchmark event; an interrupted worktree ticket resumed by a new process keeps its unpushed commit, branch, temp dir, port and claim |
| `test_browser.sh` | Detection (frontend vs backend, docs, tests; API routes, server modules and migrations inside frontend folders; SvelteKit vs Express routes; non-web projects), off/auto/required and overrides, `init` that never overwrites (idempotent, web projects only unless `--force`, custom settings kept), a stale report moved aside and the decision recorded, Node.js 20+, missing browser binary and uninstalled dependencies reported as setup problems, blocked `playwright-cli` escape hatches, benchmark detection and journey fields, URL policy, the browser's origin filter config, Claude in Chrome opt-in, redirect violations (hook, guard stop, validator), separate ports/sessions/artifacts per worktree, tool discovery without installs, dev server unavailable, refused, crashed, timed out, reused and stopped, a simulated passing and failing journey against a real local server, report validation |
| `test_verification_recording.sh` | Stub `playwright-cli` that behaves as the real 0.1.23 and 0.1.27 did: off by default; project and per-ticket opt-in; saved, failed, empty, truncated and misnamed WebM files; too-old and unknown versions; finalized after a failed journey and after an interruption; the verdict never changes; `required`; backend-only tickets; private file modes; separate files per worktree; nothing in the checkout; independent of the PR recording |
| `test_ci.sh` | `ci.yml` triggers, read-only permissions, pinned actions, no secrets or live tests; its real steps run on fixtures: a failing test and a syntax error (also in a path with spaces) fail the job |
| `test_effort.sh` | Effort off: identical output and no level requested; on: models and routes unchanged, per-route and per-agent levels, raised for uncertainty, concurrency and HIGH risk, never lowered by a `--model` override; invalid and inverted config; old Claude Code, `CLAUDE_CODE_EFFORT_LEVEL` and models without effort reported; the applied level recorded once per run and agent from mocked hook input, with and without `jq`; requested vs applied in the report; still one implementer |
| `test_feedback.sh` | Linked, unlinked, unknown and foreign runs; invalid categories, severities, paths and notes (credentials, diffs, multi-line, too long); duplicates (also racing); update and delete; persistence across worktrees; 16 concurrent writers; counts per category and ticket; three-ticket recurrence, one-ticket repeats and unlinked records excluded; time window and repository grouping; policy files untouched; hints off by default and notes never shown; subagents cannot write feedback |
| `test_isolation.sh` | Mocked platform: readiness reports configuration per file and precedence, never "active" without evidence; missing bubblewrap/socat; strict mode refuses unless observed and strictly configured (and version ≥ 2.1.314); the check writes nothing; temp dir in each checkout's git dir; other worktrees untouched; guard scratch paths cannot reach `.git/config` or escape with `..`; `[BLOCKED]` vs `[FAIL]` in run-check; the example settings stay strict |
| `test_pr.sh` | Stub `gh` and a local bare repository posing as GitHub: first use asks and invents no default, branches listed from the remote, per-repository targets, shared by linked worktrees, reselection when the target is deleted or the repository changes, non-GitHub and unreachable remotes, credentials in URLs never printed; `ticket/` branches unique and from the freshly fetched target, never from a stale copy; refusals (status not DONE, main checkout, generic titles, extra sections, failed or stale verification, secret and log files, credentials in content, pre-staged index, manual commits) leave nothing committed; `gh` missing or signed out; only ticket files committed, the developer's untracked file and main checkout untouched; push failure keeps the commit and the retry continues; exact PR body; one draft PR, re-runs reuse it; create failure and lost responses; closed PRs need confirmation; ready-for-review PRs untouched; a non-draft result is reported, not claimed; no force push over an existing remote branch |
| `test_codex.sh` | Stub `codex`: scope excludes pre-existing tracked, staged and untracked work and includes new and deleted ticket files; read-only flags; repository untouched; finding normalization; PASS; not installed, logged out, old version, auth and rate-limit errors, timeout, empty and unparseable output, repository modified, scope gaps, API-key billing notes, worktrees |
| `test_benchmark.sh` | Runs recorded by preflight, route, run-check, browser-check and coverage-check; nothing stored in the repository or from the ticket text; file modes; done, blocked, cancelled, paused, resumed, plan-only, interrupted and superseded runs; duplicate events; concurrent writers from two worktrees; worktree handoff; disabled by env and by project config; unwritable state; usage import with and without `jq`; corrections; report statistics, grouping, time window, corrupted records and the observation threshold |
| `test_coverage.sh` | Verdict checks: fully covered PASS; critical GAP, PARTIAL and MANUAL → INCOMPLETE; non-critical gaps stay PASS; FAIL, TIMEOUT, SKIP and NOT RUN kept apart; citations of checks that did not pass; never upgraded; malformed reports; save/validate outside the repository; config on/off never changes the route; contract, agents and report carry the assessment |
| `smoke.sh` | Temporary sample app with uncommitted work: install, preflight, routing, honest verification, preservation, uninstall. With `TICKET_DEV_LIVE=1`: real plan-only, HIGH approval-gate and LOW implementation runs |
| `live.sh` (not in `run.sh`) | Opt-in real integrations on synthetic repositories: `TICKET_DEV_LIVE_CODEX=1` (real Codex review), `TICKET_DEV_LIVE_BROWSER=1` (real headless browser via playwright-cli, including the origin filter, a real redirect caught by the hook, and an MP4 recording), `TICKET_DEV_LIVE_SANDBOX=1` (OS-enforced: a sandboxed `claude -p` session cannot write to your home directory, and the readiness check observes the sandbox; Claude usage), `TICKET_DEV_LIVE_WORKTREE=1` (two concurrent `claude --worktree` sessions; Claude usage). Disabled parts print NOT RUN |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `/ticket-dev` not in the `/` menu | Run `/reload-skills`, or restart (needed if `~/.claude/skills` or the project's `.claude/skills` did not exist at startup). Check `ls ~/.claude/skills/ticket-dev/SKILL.md`. |
| "Shell command permission check failed" on start | A deny or ask rule in your settings matches `bash …/scripts/preflight.sh`. Allow `Bash(bash ~/.claude/skills/ticket-dev/scripts/*)`, or let the skill fall back to running preflight itself. |
| Subagents not found | Restart Claude Code after the first install that created an `agents/` directory. Run `/agents` to list them. |
| Wrong version runs | You have both a global and a project install. Remove one. |
| A subagent reports `BLOCKED` by the guard | Intended for pushes, installs, migrations and similar. Run the command yourself, or approve it to the orchestrator in the main session. If a harmless command was blocked, open an issue with the command; the rules are in `guard.sh`. |
| "ticket-dev guard not found" | The agent cannot find `scripts/guard.sh`. Reinstall. For project installs, start Claude Code inside the repository. |
| Guard never blocks anything | Project-level agent hooks need workspace trust, and do not run under `claude -p`. Accept the trust prompt, or install globally. |
| Checks are wrong or missing (monorepo) | Add `.claude/ticket-dev/checks.txt`. |
| Model not what you expected | Check the `routing:` lines in preflight output, `.claude/ticket-dev/routing.conf`, `CLAUDE_CODE_SUBAGENT_MODEL_FORCE`, and your organization's `availableModels`. |
| `ticket-worktree start` says ticket-dev is not installed or committed | The new checkout would lack the skill and its guard. Install globally, or commit `.claude/skills/ticket-dev` and `.claude/agents/ticket-dev-*.md` |
| `--worktree` exits asking about workspace trust | Run `claude` once in the repository and accept the trust dialog |
| Main checkout shows `?? .claude/worktrees/` | `echo '.claude/worktrees/' >> .git/info/exclude` |
| `ticket-worktree clean` refuses | It lists the uncommitted, untracked or ignored files. Commit or move them, or pass `--discard-ignored` for disposable ignored files. A lock means a session is still open |
| Browser verification always SKIP | `BROWSER_VERIFICATION` is `off` by default: run `browser-check.sh init` in the project, or pass `--browser` |
| `recording_status=UNSUPPORTED` | Playwright CLI is older than 0.1.26: `npm install -g @playwright/cli@latest`, then `isolation-check.sh --runtime` |
| Browser stage stops with "outside BROWSER_ALLOWED_HOSTS" | The app redirected the browser to another host (often an external login). Add the host only if it is a local service under your control; otherwise use a test account that stays local. The next ticket's `detect` starts a clean record |
| `[BLOCKED]` checks, `Read-only file system`, `Operation not permitted` | The sandbox refused something. See [When something is blocked](#when-something-is-blocked); never rerun with the sandbox off |
| Claude Code exits at start with the example settings | `failIfUnavailable` found no working sandbox: run `isolation-check.sh` (missing `socat`/`bubblewrap`, AppArmor, WSL1) |
| `isolation=BLOCKED` in strict mode | Its `reasons=` line lists each missing condition; fix them or use `ISOLATION=standard` for interactive work |
| `exploratory=unavailable` | Install `playwright-cli` and a browser yourself (see `setup=` in `browser-check.sh env`) |
| `server: unavailable` / `TIMEOUT` / `refused` | Set `BROWSER_DEV_COMMAND` (with `{port}`), raise `BROWSER_READY_TIMEOUT`, or stop the other process on that port (or set `TICKET_DEV_PORT`) |
| Codex review `SKIP: not installed` / `not logged in` | `npm install -g @openai/codex`, then `codex login` |
| Codex review `INCOMPLETE: timed out` | Raise `TICKET_DEV_CODEX_TIMEOUT`; for long reviews run the command in the background |
| `CODEX_REVIEW_ROUTES ... must be enabled per project` | Move the key into the project's `.claude/ticket-dev/routing.conf` |
| A tool or permission prompt appears after you reply at a gate | The skill's `allowed-tools` pre-approval lasts only for the invoking turn. Approve the prompt, or allow `Bash(bash <skill dir>/scripts/*)` in your settings. |

## Limitations

- **Instruction-level steps:**
  - The orchestrator's gates, retry limits and model choice are instructions to Claude, not code, so the model can still deviate.
  - Deterministic parts (routing, checks, guard) narrow that gap, and the live smoke tests check the main paths.
  - `--plan-only` is enforced by instructions. The smoke test verifies that it leaves the repository unchanged.
- **Guard:**
  - Pattern-based; see [Safety](#safety).
  - It needs workspace trust for project installs.
  - It does not cover the main session; there, your permission mode applies.
- **Inherited orchestrator model:** the orchestrator uses whatever model your session runs on. Skill-level model pinning was deliberately not used (see design notes).
- **Per-invocation model choice** relies on Claude Code's documented `model` parameter of the Agent tool. If your organization restricts models, subagents fall back as Claude Code decides.
- **Check detection** covers common ecosystems only; use `checks.txt` for anything else.
- **Platforms:** Linux and macOS only. Windows (outside WSL) is not supported.
- **Execution isolation:**
  - The sandbox protects Bash and its child processes only. It does not cover MCP tools, Claude in Chrome, or hooks.
  - Sandbox observation is a heuristic from inside one process: a read-only home directory, or a localhost proxy.
  - The OS-level checks are in `tests/live.sh` (`TICKET_DEV_LIVE_SANDBOX=1`). They were not run on the development machine, which lacks `socat`. The offline tests mock the platform.
  - Browser verification inside the Linux sandbox is expected to need a dev server started outside it. This is untested.
  - The redirect check detects and stops; it cannot un-send the redirected request.
  - A host allowlist does not protect against destructive operations on an allowed host.
- **GPT review** is manual in Version 1.
- **Benchmarking:**
  - Implementation, review and stop events depend on the orchestrator following its instructions. If it skips the stop, the run shows as interrupted, never as completed.
  - Durations are wall-clock time between events, excluding time waiting at gates.
  - Interactive runs have no usage data.
  - Two sessions forced into one checkout with `--here` share one current run.
- **Coverage assessment:** the assessment and the coverage classes are Claude's judgment, grounded in cited tests. Only the consistency between the verdict and the reported evidence is checked by a script, which cannot tell whether a cited test really exercises the criterion.
- **Worktrees:** the launcher relies on Claude Code's `--worktree` behavior (location, branch name, base ref, exit prompt), which was verified against v2.1.314 and its documentation. Worktrees are not a sandbox; they share the git object store, network, databases and your account. Each worktree needs its own dependency install.
- **Browser verification:**
  - It needs a runnable local app and tools you install.
  - Detection is by file path, so a UI change hidden in a generic `src/lib/*.ts` file needs `--browser` or `BROWSER_FRONTEND_PATHS`.
  - Journeys are only as good as the acceptance criteria.
  - Authenticated flows need a test account you configure.
  - The Claude in Chrome path is untested here (no extension in the test environment).
- **Codex review:**
  - It depends on the Codex CLI's `exec review --commit` (verified with 0.179.0; older versions are reported as INCOMPLETE).
  - Codex reads the repository from disk, so it sees your pre-existing edits in other files as context; only the reviewed diff is restricted.
  - Codex output is advice and is validated before use.
  - Gitignored files the ticket created are not reviewed.

## Repository layout

```
ticket-dev-workflow/
├── README.md                       this file
├── CLAUDE.md                       rules for working on this repository
├── .claude/
│   ├── skills/ticket-dev/
│   │   ├── SKILL.md                orchestrator
│   │   ├── routing.conf            models per route (single source of truth)
│   │   ├── browser.conf            browser verification defaults (off)
│   │   ├── risk-keywords.txt       triage keyword flags
│   │   ├── references/             routing-policy, implementation-contract, coverage-assessment,
│   │   │                           gpt-review, browser-verification, codex-review, worktree-handoff, pr-handoff
│   │   └── scripts/                preflight, route, detect-checks, run-check, guard, scan-secrets,
│   │                               ticket-env, ticket-worktree, browser-check, codex-review,
│   │                               coverage-check, benchmark, isolation-check, pr-handoff
│   └── agents/                     ticket-dev-explorer, -implementer, -verifier, -browser-verifier
├── .github/workflows/ci.yml        offline checks on pull requests and main
├── scripts/                        install.sh, uninstall.sh
├── tests/                          offline suite + smoke test; live.sh for opt-in real integrations
├── examples/                       tickets.md, project-config/ (incl. sandbox.settings.json), sample-app/
└── docs/                           design-notes.md, benchmarking.md
```
