# Benchmarking routing choices

Two complementary tools:

| | Automatic history (`benchmark.sh`) | Controlled A/B (this page) |
|---|---|---|
| What | Every real `/ticket-dev` run, recorded as it happens | The same tickets re-run under each configuration |
| Effort | None; on by default | Manual: pick tickets, worktrees, repeat runs |
| Answers | Where does the workflow struggle? (escalations, first-pass rate, fix rounds, interrupted runs, review findings) | Is configuration B better than A on *these* tickets? |
| Cannot answer | Whether another model would do better: each route gets different tickets | How the workflow behaves on day-to-day work |

Use the history to find a question, and this procedure to answer it. Never change `routing.conf` from the history alone.

## Automatic history

`/ticket-dev` records each run without any command from you. The README section [Benchmarking your runs](../README.md#benchmarking-your-runs) explains the lifecycle, storage and privacy rules. The commands:

```bash
B=~/.claude/skills/ticket-dev/scripts/benchmark.sh     # or .claude/skills/ticket-dev/scripts/benchmark.sh
bash $B report                          # this repository: completion, first-pass, median time per route
bash $B report --days 30 --runs         # a time window, plus one line per run
bash $B report --all                    # every repository, in separate sections
bash $B correction --run <run id> note=wrong-validation   # count a correction (feedback.sh add records it with a category)
bash $B report --by-effort --runs       # with EFFORT_ROUTING=on: results per requested effort, requested>applied per run
bash $B usage --from result.json --basis subscription     # usage of a headless run (see below)
```

How the report counts:
- **Completed:** runs that ended `DONE`.
- **Completion rate:** done runs divided by routed runs that are not in progress and not plan-only. Paused, blocked, partial, cancelled and interrupted runs are therefore never counted as completions.
- **First-pass:** the first verification of a run passed (`coverage-check.sh` verdict).
- **Median time:** active time of done runs only, with waiting at gates excluded.
- **Attempts:** implementer invocations (PLAN phases excluded).
- **Fix rounds:** implementer invocations that follow a verification, browser or review result.
- **Sample sizes:** routes with fewer than 5 runs are marked as low confidence, and observations start at 10 completed tickets.

Usage is recorded only from structured output (`claude -p --output-format json`). Interactive runs show `n/a`, never an estimate.

## Comparing effort settings

Effort routing (`EFFORT_ROUTING`, README: Adaptive effort) is off by default. Before turning it on, or changing a level, compare it on the same tickets with this procedure:

1. Use the procedure below, with two configurations that differ in effort only: A = `EFFORT_ROUTING=off`; B = `EFFORT_ROUTING=on` with the levels to test. Models, `REVIEW_ROUTES` and verification levels stay identical, so verification requirements are equivalent.
2. Pick tickets that route the same way in both (check `route=` and `model=`). Comparing a light ticket in A with a standard one in B says nothing.
3. Run each pair at least twice, headless with `--output-format json`, and attach the usage: `benchmark.sh usage --from result.json --basis api|subscription`.
4. Check that the level was applied: `benchmark.sh report --runs` shows `requested>applied` per run. A `?` (not observed) or a different level, because of a model fallback, a `maxEffortLevel` cap or `CLAUDE_CODE_EFFORT_LEVEL`, makes the pair invalid for this comparison.
5. Compare per route: first-pass verification, fix rounds, corrections (`feedback.sh report`), then time and the usage you measured. `benchmark.sh report --by-effort` groups the history that way.
6. Adopt B only if it is at least as correct, and only by editing `routing.conf` yourself. Nothing in the workflow changes effort because a report looks faster, and the token figures come only from Claude Code's own JSON, never from duration.

## Controlled A/B

Use this before changing `routing.conf` defaults or adopting a new model, so the decision rests on measurements from your own tickets rather than on assumptions. It is optional and manual.

## What to measure

| Metric | How to get it |
|---|---|
| First-pass success | Verifier `VERDICT: PASS` and all acceptance criteria met without a human correction |
| Time to completion | `duration_ms` from `--output-format json`, or wall-clock for interactive runs |
| Usage | API key or cloud provider: `total_cost_usd` and per-model `modelUsage[*].costUSD` from `--output-format json` (a list-price estimate; the Console or cloud bill is authoritative). Subscription: the same JSON fields are list-price estimates, not billed amounts; `/usage` shows plan bars and the share attributed to skills and subagents. Record what you measured and label it. |
| Retries | Implementer invocations minus one, plus verifier fix rounds: `benchmark.sh report --runs` lists attempts and fix rounds per run |
| Human corrections | Follow-up prompts or manual edits needed before the change was acceptable |
| Test outcomes | The verbatim `[PASS]`/`[FAIL]`/`[SKIP]` lines in the report, plus the full suite run afterwards |
| Regression risk | Reviewer's judgment (0 none, 1 minor, 2 significant), and whether the broad suite passed |

Never fill in a number you did not measure. If a metric is unavailable, write `n/a`.

## Procedure

1. **Pick tickets.** Choose 6 to 10 past tickets from your repository with known good outcomes: about three LOW, three MEDIUM and two to four HIGH. Note the commit each started from.
2. **Pick configurations.** For example: the default routing, everything on Sonnet (`--model sonnet`), and a candidate change (a project `routing.conf` with the new alias). Change one thing at a time.
3. **Isolate each run.** Use a fresh worktree per ticket and configuration so runs do not see each other's changes. Interactively, `ticket-worktree.sh start <ticket>-<config> --ticket "<text>"` does this, and runs started this way can execute in parallel. Each gets its own temp dir, port and logs. Headless:

   ```bash
   git worktree add ../bench-T1-default <start-commit>
   cd ../bench-T1-default
   claude -p "/ticket-dev <ticket text>" --output-format json --permission-mode acceptEdits \
     --allowedTools "Bash(bash *)" "Bash(git *)" "Bash(npm *)" > ../bench-T1-default.json
   ```

   Headless runs cannot answer approval gates. For HIGH tickets, either benchmark the `--plan-only` phase headlessly and implement interactively, or run them interactively and time them by hand. Project-level agent hooks do not run under `-p`; install globally for benchmarks if you want the guard active.
4. **Read the results.**

   ```bash
   jq '{cost: .total_cost_usd, ms: .duration_ms, turns: .num_turns, models: (.modelUsage | map_values(.costUSD))}' ../bench-T1-default.json
   bash ~/.claude/skills/ticket-dev/scripts/benchmark.sh usage --from ../bench-T1-default.json --basis subscription
   ```

   The second command attaches the usage to the run that session recorded, so `benchmark.sh report --runs` shows it next to attempts, fix rounds and the outcome. Put that run id in the CSV's `run_id` column. These fields were present in Claude Code v2.1.301; check them in your version.
5. **Score correctness.** Review each diff against the ticket, run the full test suite, and count corrections.
6. **Repeat** each ticket-configuration pair at least twice. Model output varies, so a single run proves little.
7. **Record** results in [benchmark-results.template.csv](benchmark-results.template.csv). Compare medians per level, not totals.
8. **Decide.** Change a default only when the candidate is at least as correct (first-pass success, regressions) and measurably better on time or usage. Correctness wins ties.

## Optional stages

Measure the optional stages separately from the base workflow; they change cost and outcome on different tickets:

| Stage | Extra metric |
|---|---|
| Browser verification | Defects found that checks missed; false alarms (environment, flaky UI); added minutes; the browser verifier's `costUSD` in `modelUsage` |
| Codex review | Findings per ticket and how many were VERIFIED vs CONFLICTS; fixes that a reviewer confirmed; Codex wall time (`codex.log`); ChatGPT plan usage as Codex reports it |
| Parallel worktrees | Throughput (tickets per hour) vs single-session runs, and whether checks slowed down from sharing CPU |

Compare "Claude review only" with "Codex review" on the same complex tickets before opting a project in with `CODEX_REVIEW_ROUTES`.

## Subscription limits vs API billing

- **Claude subscription (Pro, Max, Team, Enterprise):** usage counts against rolling 5-hour and weekly limits that are shared with Claude chat. Cheaper routes stretch those limits, but no money changes hands per token, so report usage as list-price-equivalent estimates or plan percentages.
- **API key or cloud provider:** billed per token, at the provider's rates.
- **ChatGPT subscription:** separate from both. It does not include OpenAI API usage, so manual GPT reviews cost nothing extra and an API adapter would. Codex CLI reviews signed in with ChatGPT count against the plan's Codex limits; with an API-key login they are billed per token. Record which applied (the review report states it).
