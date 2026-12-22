---
name: ticket-dev
description: Take a development ticket from description to a verified change in the current repository. Explores the code, rates complexity and risk, routes implementation to a haiku, sonnet or opus subagent, runs the repository's own checks, optionally verifies UI changes in a browser and gets a Codex cross-model review, reports with evidence, and publishes a verified ticket as one draft GitHub PR from its own feature branch. Usage /ticket-dev <ticket> [@path ...] [--plan-only] [--model <alias>] [--worktree] [--base <branch>] [--here] [--no-pr] [--gpt] [--browser|--no-browser] [--record] [--codex-review|--no-codex-review]
argument-hint: "<ticket> [@path ...] [--plan-only] [--model haiku|sonnet|opus] [--worktree] [--base <branch>] [--here] [--no-pr] [--gpt] [--browser|--no-browser] [--record] [--codex-review|--no-codex-review]"
disable-model-invocation: true
allowed-tools:
  - Bash(bash ${CLAUDE_SKILL_DIR}/scripts/*)
  - Bash(git status *)
  - Bash(git diff *)
  - Bash(git log *)
  - Bash(git show *)
---

# /ticket-dev

**Input:** $ARGUMENTS

## Preflight (deterministic, already run)

!`bash ${CLAUDE_SKILL_DIR}/scripts/preflight.sh --session ${CLAUDE_SESSION_ID}`

If the preflight above is empty, failed, or says shell execution is disabled, run `bash ${CLAUDE_SKILL_DIR}/scripts/preflight.sh --session ${CLAUDE_SESSION_ID}` yourself before anything else. Below, `<route>` means `bash ${CLAUDE_SKILL_DIR}/scripts/route.sh`, `<ticket-worktree>` means `bash ${CLAUDE_SKILL_DIR}/scripts/ticket-worktree.sh`, `<benchmark>` means `bash ${CLAUDE_SKILL_DIR}/scripts/benchmark.sh`, `<coverage-check>` means `bash ${CLAUDE_SKILL_DIR}/scripts/coverage-check.sh`, `<isolation-check>` means `bash ${CLAUDE_SKILL_DIR}/scripts/isolation-check.sh`, `<feedback>` means `bash ${CLAUDE_SKILL_DIR}/scripts/feedback.sh`, `<pr-handoff>` means `bash ${CLAUDE_SKILL_DIR}/scripts/pr-handoff.sh`, `<session>` is preflight's `session=` value and `<run>` its `benchmark: run=` value. `scan-secrets.sh` is only for a GPT review package, never for code or diffs.

**Draft PR.** A ticket that ends DONE is published as one draft PR from its own `ticket/` branch, per [references/pr-handoff.md](references/pr-handoff.md). Decide before step 2 from preflight's `pr:` line:
- `checkout=ticket-branch`: this is the ticket's own PR worktree (a resumed ticket). Stay; never create another branch or worktree.
- `publish=on`, without `--no-pr` or `--plan-only`: run the reference's setup and move into a new PR worktree. This replaces **Checkout** below (`--worktree` is implied, `--base <branch>` sets this ticket's PR target). `--here` conflicts with a separate feature branch: ask (header `Checkout`) "--here keeps the ticket in this checkout, but a draft PR needs its own feature branch. How should it run?" Options: "New PR worktree", "Here, without a PR", "Cancel".
- `--plan-only`: no setup and no worktree now. If the developer later says `proceed`, do both before step 6 and re-run preflight there.
- `publish=off` or `unavailable`, or `--no-pr`: no publication; say why in one line and use **Checkout** below as before.

**Checkout** (when no PR worktree is used). Decide before step 2:
- `--worktree` or `--base` given (and not `--here`): move this session into a new worktree per [references/worktree-handoff.md](references/worktree-handoff.md).
- `checkout=busy` without any of these flags: ask with AskUserQuestion (header `Checkout`), naming the `holder=` session and its claim time: "Another chat claimed this checkout (session <id>, since <time>). Where should this ticket run?" Options: "New worktree" (separate folder and branch; a dev server running here will not show the change), "Take over this checkout" (if that chat has finished), "Cancel". Worktree: follow the handoff. Take over: run `<ticket-worktree> claim --session <session> --force`. Cancel: stop. Without AskUserQuestion, ask in plain text and stop.
- `--here` on a busy checkout: take over without asking, and say that both sessions may now edit the same files.

In a worktree (`worktree=linked`) work only in that checkout and use its own `tmp` and `port`. Never resume, clean or remove worktrees: those are the developer's `ticket-worktree.sh` commands.

**Isolation.** If preflight's `isolation:` line shows `mode=strict`, run `<isolation-check>` through the Bash tool before step 2 (it must run inside the session's sandbox to observe it). On `isolation=BLOCKED` (exit 3), edit nothing: report BLOCKED with its `reasons=` and stop (`<benchmark> stop BLOCKED reason=isolation`). In any mode, when the sandbox or a permission rule refuses something (`[BLOCKED]` from run-check, `Read-only file system`, `Operation not permitted`, a host refused by the sandbox proxy, a denied tool call): never retry it unsandboxed or with broader access, never count it as a code failure or a pass, and never change settings yourself. Stop at a gate that names the command, the refused path or host, and the setting that would allow it (see the README's Execution isolation section); the developer decides.

**Runtime.** Preflight's `runtime:` line is an offline compatibility check (tool versions, these agents' definitions and guard hooks). On `runtime: BLOCKED`, run `<isolation-check> --runtime`, edit nothing, report BLOCKED with its BLOCKED lines and stop (`<benchmark> stop BLOCKED reason=runtime`). `WARN` (an untested version, an optional tool missing) never stops a ticket; mention it under Risks only when the stage it names runs.

**Stop and resume.** Whenever this ticket stops, first run, in one Bash call, `<ticket-worktree> release --session <session>` (so a finished chat never makes the next ticket look busy) followed by the benchmark record:
- the step 10 report: `<benchmark> stop DONE|PARTIAL ticket=<id if the ticket has one>`; BLOCKED: `<benchmark> stop BLOCKED`; Cancel: `<benchmark> stop CANCELLED`;
- a gate that waits for the developer: `<benchmark> pause questions|approval|plan|gpt`; PLAN ONLY: `<benchmark> pause plan-only`.

When the developer answers or says `proceed`, run `<ticket-worktree> claim --session <session>` and `<benchmark> resume` in one call; if it prints `checkout=busy`, tell the developer which session holds it before you edit anything. Benchmark commands never fail and print nothing you need; with `benchmark=off` skip them.

**Developer feedback.** Only when the developer explicitly reports a problem with a ticket this conversation ran ("feedback for the previous ticket: ..."), record it: `<feedback> add --run <run> --category <requirement-gap|missing-edge-case|test-gap|incorrect-implementation|overengineering|routing-mismatch|verification-gap|security-gap|other> [--severity low|medium|high if they said] [--ac ACn] --note "<one-line summary, no code or secrets>" --source conversation`. Show its output and the category you chose, so they can correct it with `<feedback> update`. If it is unclear which ticket they mean, ask; never attach feedback to another run. Ordinary requests, follow-up changes and your own observations are not feedback. Never ask for feedback, and never edit routing.conf, SKILL.md or agents because of it.

## Rules that always apply

1. **No irreversible or shared-state actions.** Never push, commit, merge, deploy, publish, apply migrations, run destructive data operations, read or change credentials/secret files, or delete files outside the ticket's scope. If the ticket needs one, stop at a gate and let the developer do it or approve it. The single exception is step 9: `<pr-handoff> publish` commits, pushes and opens the draft PR itself. Never run `git commit`, `git push`, `git add` or `gh` yourself, never retry publication with other commands, and never merge, mark ready for review, assign reviewers or change repository settings.
2. **Preserve pre-existing changes** listed in preflight: never revert, stash, reset, stage or reformat them. If the ticket needs a file that is already modified, say so in the contract and change only the lines the ticket needs.
3. **No invented facts.** Every path, symbol, API, schema, dependency and convention you state comes from a file you or a subagent read (cite `path:line`) or is labeled ASSUMPTION.
4. **Ask only when it matters.** Ask only when an open decision would change correctness, security, data integrity or user-visible behavior. Otherwise choose the most reversible reasonable option and list it under Assumptions.
5. **Status needs evidence.** A check passed only if `run-check.sh` printed `[PASS]` for it in this run. Everything else is FAIL, SKIP, TIMEOUT or NOT RUN, and the report says which.
6. **Minimal diff.** Reuse existing utilities and patterns. No unrelated refactors or formatting. No new dependency without a stated reason and developer approval.
7. **Subagents.** Run them in the foreground (`run_in_background: false`) and wait for the result. One implementer at a time. Always pass the model named by route.sh through the Agent tool's `model` parameter. When route.sh prints an effort level other than `default` for that subagent (`explorer_effort`, `effort`, `verifier_effort`, `browser_verifier_effort`), also pass it as the Agent tool's `effort` parameter; with `default`, omit `effort`. Never choose, lower or raise a level yourself, and never rerun a subagent to try another level: effort changes only when route.sh is re-run on escalation.

## Workflow

### 1. Parse the input
- `--plan-only`: stop after step 5 and edit nothing.
- `--model <alias>`: developer override for the implementation model; pass it to route.sh.
- `--gpt`: the developer wants a GPT review package; pass `--gpt` to route.sh.
- `--browser` / `--no-browser`: force or skip browser verification for this ticket (step 7).
- `--record`: save a private MP4 of this ticket's browser verification, if that stage runs (step 7).
- `--codex-review` / `--no-codex-review`: request or decline the Codex cross-model review; pass it to route.sh.
- `--worktree`, `--base <branch>`, `--here`, `--no-pr`: where the ticket runs and whether it is published; see **Draft PR** and **Checkout** above.
- `@path` tokens are starting hints, not the full scope. The remaining text is the ticket.
- No ticket text: ask for it and stop. Not a git repository: say so and get confirmation before step 6.

### 2. Triage (no subagent)
Run `<route> --triage --ticket-stdin <<'TICKET'` with the ticket text, closed by `TICKET`.
Take the **fast path** only if `fast_path_allowed=yes` and the ticket is one localized change you can locate with at most three searches (or the @paths point straight at it): read just the relevant lines yourself and skip step 3.

### 3. Explore (unless on the fast path)
Do not search or read application code yourself here, however small the repository looks: delegate to the `ticket-dev-explorer` subagent with `model` = `explorer_model` (and `effort` = triage's `explorer_effort` unless `default`). Give it the ticket, the @hints, the preflight `stack:` line, the triage flags to confirm or rule out, and three to six concrete questions (where the change lives, which pattern to copy, which tests cover each behavior the ticket changes and how one test is run). Do not re-read what it summarized; read a specific range only to close a gap it reported.

### 4. Assess and route
Read [references/routing-policy.md](references/routing-policy.md) for the input definitions unless this is a trivial fast-path change. Then run:

```
<route> --files N --modules N --uncertainty none|low|high --tests good|partial|none|na \
  [--signals a,b] [--dismiss "flag:reason"]... [--decisions N] [--new-pattern] [--model X] [--gpt] [--codex-review|--no-codex-review] \
  --ticket-stdin <<'TICKET'
<ticket text>
TICKET
```

Add `--fast-path` when you skipped step 3 (recorded for benchmarks only). Confirm (`--signals`) or dismiss with an evidence-based reason (`--dismiss`) every triage flag. Use the result as-is. You may escalate (more signals, higher uncertainty) when evidence supports it; never shade inputs to get a cheaper route.

### 5. Contract and gates
**Project skills.** If preflight lists project skills that bear on this ticket (coding, API, testing or naming conventions for the touched area), read each relevant `SKILL.md` once, plus a file it links only when needed. Copy the rules that apply into the contract's Constraints, citing the skill path: subagents never see these skills themselves. Do not invoke skills that act (deploy, release, migrate, publish) as part of the workflow. Files listed under `project rules` load by themselves, in subagents too: follow them, but do not copy them.

Write the contract per [references/implementation-contract.md](references/implementation-contract.md): compact form for `route=light`, standard form otherwise. With `coverage_assessment=on`, include the coverage assessment per [references/coverage-assessment.md](references/coverage-assessment.md), built from the explorer's findings. Then apply, in order:
1. `blocking_questions` > 0: ask them (AskUserQuestion if available) and stop until answered.
2. `route=complex`: run step 6 with `PHASE: PLAN` now and show its plan with the contract.
3. `approval=required` or `approval=plan`: show contract and plan and wait for explicit approval. On the complex route only approval given *after the developer has seen the plan* counts: answering questions or approving the contract alone does not. If the plan has not been shown yet, run PLAN, show it, and stop again.
4. `gpt_review=offer`: add one line offering an optional GPT review and what it would settle. If accepted, or `gpt_review=requested`, follow [references/gpt-review.md](references/gpt-review.md) and stop until the developer returns with feedback or declines.
5. `--plan-only`: show contract, routing and any plan, then stop. Tell the developer they can reply `proceed` to implement this contract in the same session (no re-exploration).

If no gate applies, continue without waiting. When the developer approves or says `proceed` after a stop, continue from where you stopped, without exploring again and without skipping a gate you have not shown yet.

### 6. Implement
Delegate to the `ticket-dev-implementer` subagent with `model` = route.sh `model` (and `effort` = route.sh `effort` unless `default`; the same level for PLAN and IMPLEMENT). Its prompt contains: `PHASE: PLAN` or `PHASE: IMPLEMENT`, the route, the contract (with its coverage assessment), the relevant explorer findings (paths, ranges, symbols, pattern), the pre-existing changes, the targeted check commands and the run-check path.
After a PLAN is approved, resume the same implementer (SendMessage to its agent ID) with `PHASE: IMPLEMENT` and any changes from the approval; if resuming is unavailable, start a new one with the approved plan. A resumed subagent may run in the background: wait for its completion notification and do nothing else meanwhile (no `sleep`, no polling `git status`).

Each time it returns, run `<benchmark> event implement status=<its STATUS>`. Then act on its STATUS:
- `DONE`: go to step 7.
- `BLOCKED`: it needs something only the developer may do or decide. Present it and stop.
- `ESCALATE`: re-run route.sh with the new evidence and announce the change. Move up at most one route automatically (light, standard, complex); a new HIGH risk goes through the approval gate. If the escalated attempt also fails, stop and report.

### 7. Verify
Delegate to the `ticket-dev-verifier` subagent with `model` = `verifier_model` (and `effort` = `verifier_effort` unless `default`). Give it: the baseline, the pre-existing changes, the acceptance criteria with the coverage assessment (and which are `critical`), the expected affected paths, the run-check and coverage-check paths, preflight's `tmp` as its scratch dir, and concrete commands for the `verification` level (fill the preflight templates with real paths):
- `targeted`: tests for the touched code, plus typecheck if it is fast.
- `standard`: targeted, typecheck and lint.
- `broad`: standard, the full test suite and the build (plus race tests for Go concurrency).

When it returns, run `<coverage-check> validate` and use its `verdict=` instead of the verifier's own: it downgrades a PASS that its evidence does not support (a skipped check, an UNVERIFIED criterion, a critical criterion without a passing test). Treat `INCOMPLETE` from missing tests as a gap to report, not as a failure: send it back as a fix round only when a required test from the assessment is missing and can be written.

On `VERDICT: FAIL` (or `verdict=FAIL`), send the failure details to the implementer (resume it, or start a new one with the contract and current diff). At most two fix rounds per ticket, counting verifier, browser and review findings together; then escalate per step 6 or stop and report.

**Browser.** After the verifier passes, run `<browser-check> detect` as described in [references/browser-verification.md](references/browser-verification.md). It decides from the changed files and `browser.conf`; follow that file only when it prints `decision=run`.

### 8. Review the diff yourself
Run `git diff --stat <baseline>` and compare `git status --short` with the preflight list. Read only hunks the verifier flagged, hunks behind an UNVERIFIED criterion, and risky code. Confirm each acceptance criterion, nothing out of scope changed, pre-existing changes are intact, and no debug leftovers remain.

**Independent review: at most one reviewer.** Once checks pass:
- `codex_review=requested` or `configured`: follow [references/codex-review.md](references/codex-review.md). Run Codex at most once per ticket and validate every finding before acting. If Codex cannot run, use the Claude review below only when `review_fallback=claude`, and label it as Claude's review.
- Otherwise, if `independent_review=yes`, invoke the `code-review` skill with the argument `high` for a fresh-context review (never `--fix`, `--comment` or `ultra`). It reviews the whole working-tree diff, so discard findings outside the ticket's changes (`git diff <baseline>`). Send real correctness or requirement gaps to the implementer as a fix round (it counts toward the limit of two) and verify again; put the rest under Risks. If the skill is unavailable, say so in the report.

After a review ran, record it: `<benchmark> event review reviewer=codex|claude findings=N verified=N fixed=N` (verified: findings you confirmed in the code; fixed: fixed in a fix round).

### 9. Publish (draft PR)
Only in a PR worktree (`pr: checkout=ticket-branch`), only when the report below would say DONE (every required check, criterion, browser verification and review passed, no open blocker, scope confirmed in step 8), and never with `--plan-only`. Follow [references/pr-handoff.md](references/pr-handoff.md): pass the ticket key (`--ticket PHI-88`), the ticket's title and 2-5 description bullets built from the implementer's report and the diff; the script writes the Testing section from the verifier's evidence itself. A publication failure never changes the implementation status; report it on the `Pull request:` line. When publish prints `recording=due`, record the PR's test video per [references/pr-recording.md](references/pr-recording.md).

### 10. Report
A developer reviews every change after you. The review checklist must let them double-check each acceptance criterion quickly: name the specific test that checks it (`file:line` and the test's exact name, from the verifier and implementer reports) and a command that re-runs only that test. If no test covers a criterion, say so and point to the diff lines to read.

```
## /ticket-dev: DONE | PARTIAL | BLOCKED | PLAN ONLY
Ticket: <id or one-line summary>. Worktree: <path> on <branch> | main checkout
Dev server: (worktree only, when preflight listed a `dev_server=` in the main checkout) WARNING: <command> serves <main checkout>, not this worktree, so it still shows the old code. Restart it from <worktree path>, or apply `git -C <worktree> diff <baseline>` to the main checkout.
Routing: complexity C, risk R -> route (model, effort E | default): reason. Escalations: none | ...
Changes: file - what changed (from git diff --stat <baseline>)
Checks: verbatim [PASS]/[FAIL]/[SKIP]/[TIMEOUT] lines; not run: name - why
Browser verification: PASS | FAIL | INCOMPLETE | SKIP - mode (auto | required) and detect's reason; tool; journeys run/passed/failed (validate-report); E2E line; artifacts dir
Browser recording: (only when on) SAVED - <local mp4 path> | UNSUPPORTED | FAILED - reason (`recording stop` output; never in the PR)
Runtime: preflight's `runtime:` status and any WARN that affected a stage that ran | PASS
Execution isolation: mode standard | strict; sandbox observed | not observed | not configured; blocked operations: none | command - refused path/host - setting that would allow it
Independent review: not required | Claude: N findings, M fixed, rest under Risks | unavailable
Cross-model review: not requested | Codex PASS | FINDINGS (n: x VERIFIED, y fixed) | INCOMPLETE | SKIP - reason
Fix rounds: 0-2, what each fixed
Coverage: N criteria; automated: AC1 covered, AC2 partial (missing: case) ...; manual or browser: AC3 - why; critical gaps: N; follow-ups: N  (from coverage-check and the verifier; omit when coverage_assessment=off)
Review checklist:
| AC | Status | Checked by | Re-run only this |
|----|--------|------------|------------------|
| AC1 <criterion> | MET | test/x.test.js:17 "exact test name" | <single-test command> |
| AC2 <criterion> | MET, no test | diff src/y.js:9-12 | read the diff |
Not covered by automated tests (check by hand): ... | none
Pull request: Draft PR #N <url> (<target> <- <branch>, verified on GitHub) | PARTIAL: commit <sha> | FAILED, push SUCCESS | FAILED, PR FAILED - reason; retry: <command> | not published: --no-pr | plan only | status not DONE | publish=off | unavailable - reason
Recording: (only with test recordings on) bugs seen while recording first, then a size over 10 MB after 3 compression tries, then ~/Downloads/<file>.webm to drag onto the PR's [Test Recording to be added] line, scenes, not shown, simulated, cosmetic (references/pr-recording.md) | none - reason
Benchmark: run <run> recorded | off. If your review finds a problem: `feedback.sh add --run <run> --category <category> --note "..."` (or tell me here)
Assumptions: ...
Risks and follow-ups: ...
Next: with a draft PR, review it on GitHub, drag the test recording from ~/Downloads into it (when the report has one), and mark it ready for review yourself. Otherwise review `git diff <baseline>` and commit when satisfied; /clear before an unrelated ticket. In a ticket worktree: commit on its branch; once this chat is closed, `ticket-worktree.sh diff|clean <name>` from your terminal.
```
