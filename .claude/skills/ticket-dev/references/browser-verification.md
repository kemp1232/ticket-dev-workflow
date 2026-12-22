# Browser verification (optional stage)

Checks observable behavior of a web UI change in a real browser. It complements the code verifier and never replaces it. `<bc>` is the `browser-check` path from preflight.

## Decide (deterministic, no model)

Run after the code verifier passes:

```
bash <bc> detect --baseline <baseline> --untracked-at-baseline <record from preflight> [--override on|off] [--record]
```

`--override on` comes from the developer's `--browser`, `off` from `--no-browser`, `--record` from `--record`. Use `decision` and `required` as printed:
- `decision=skip`: report `Browser verification: SKIP - <reason>`. If the reason says browser-facing files changed while disabled, add one line suggesting `--browser`.
- `decision=run`: continue below.

Never decide by reading code or the ticket text, and never run it for backend-only, docs-only or test-only changes unless `--browser` was given. Projects turn it on with `browser-check.sh init` (the developer runs it; never run it yourself). `detect` also starts a clean navigation record for this ticket, moves an earlier `report.md` aside, and records its decision in `<artifacts>/detect.state`: after `decision=run`, `pr-handoff.sh publish` refuses to publish without a valid report (and applies `--required` in required mode), so a skipped or lost browser stage can never become a published PASS.

With test recordings on (`env` prints `recording=on`), this stage is also the probe run for the PR's video: the verifier screenshots each journey, and anything unreadable is a FAIL fixed before publication. The video itself is recorded after publication ([pr-recording.md](pr-recording.md)).

## Verification recording (optional MP4)

`detect` prints `artifact_recording=off|on|required` (`BROWSER_RECORDING`, or `--record` for one ticket; always `off` when `decision=skip`). It is a private MP4 of the verification run itself, made with playwright-cli's own `video-start`, and has nothing to do with the PR recording (`recording=` in `env`, a separate `.webm` made after publication). Either can be on without the other.

- The verifier runs `<bc> recording start` and `stop`. Right after it returns, for whatever reason (also a failure, an incomplete run or a timeout), run `bash <bc> recording stop` yourself unless it was `off`: it finalizes a recording left open and changes nothing otherwise.
- Use only its `recording_status=`: `SAVED` (the file was checked to be a complete MP4), `DISABLED`, `UNSUPPORTED` (for example playwright-cli older than 0.1.26) or `FAILED`.
- The status is separate from the verdict. With `on`, anything but `SAVED` is one line in the report: never a fix round, a re-run or a lower status. With `required`, `recording_missing=yes` means PARTIAL, and `pr-handoff.sh publish` refuses.
- The file stays in `<artifacts>/recordings/`: never upload, commit or copy it, and never put its path in the PR. Give the path only in your report.

## Delegate

1. Run `bash <ticket-env> --fingerprint` and keep the line.
2. Delegate to `ticket-dev-browser-verifier` with `model` = `browser_verifier_model` and, when it is not `default`, `effort` = `browser_verifier_effort` (route.sh output). Give it the ticket summary, acceptance criteria, one to five concrete user journeys derived from them (page path, actions, expected visible result), the expected affected paths, the `detect` output, any test-account names from project config, and the `browser-check` and `run-check` paths.
3. When it returns, run `bash <ticket-env> --fingerprint` again. If it differs, the stage changed the repository: report this under Risks and treat the browser result as INCOMPLETE.
4. Re-run `bash <bc> validate-report <artifacts>/report.md [--required]` yourself and use its `effective=` status. It downgrades claims that lack evidence.

## Act on the result

- `PASS`: quote the journey lines in the report.
- `FAIL`: confirm in the report that it is behavior (not environment). Send the failing journey, expected versus observed, and its evidence paths to the implementer as a fix round. It shares the ticket's limit of two fix rounds. Then re-run the code verifier and this stage once more.
- `INCOMPLETE` or `SKIP` because of the environment (playwright-cli missing, Node.js older than 20, no browser binary, dependencies not installed in this checkout, dev server unavailable, failed or timed out, test account missing): this is not an application defect and never starts a fix round. Report what is missing and the `setup` line from `env` or the `server` output. Do not install anything.
- `INCOMPLETE` because the browser left the allowed hosts (`validate-report` names the URL; usually a redirect to an external login): report it under Risks. Never add the host or retry to get a PASS; the developer decides whether that host is a local service that belongs in `BROWSER_ALLOWED_HOSTS`.
- With `required=yes`, any result other than PASS means the ticket cannot be reported as a clean DONE. Use PARTIAL and say why.

Report line: `Browser verification: <effective status> - mode <auto|required> (<source>), <detect reason>; tool <playwright-cli version | Claude in Chrome>; journeys <run>/<passed>/<failed>; E2E <line or not configured>; artifacts <dir>`. With recording on, add `Browser recording: <recording_status> - <recording_path | recording_reason>`. Use only `validate-report` output and the agent's report, never your own impression.

Keep the two kinds of evidence apart in the report. `Automated E2E` lines are an existing Playwright Test suite run through run-check. `Journeys` are exploratory checks the agent performed. Passing one never implies the other.

## Setup (developer, once per project)

- `bash <bc> init` in a web project writes `.claude/ticket-dev/browser.conf` with `BROWSER_VERIFICATION=auto` and a dev command for the lockfile's package manager. It is idempotent (an enabled project is reported as such), never overwrites a file, and refuses a repository without a web framework unless `--force`.
- `bash <bc> tools` (read-only) and `isolation-check.sh --runtime` show playwright-cli, Node.js (20+ required by its bundled playwright-core) and the browser binary (Google Chrome by default, with a fresh in-memory profile).
- Each new worktree needs its own installed dependencies; `server start` says so instead of reporting a crash.

## Parallel worktrees

Each checkout gets its own port, temp dir and browser session (`ticket-env.sh`). `{port}` in `BROWSER_BASE_URL` and `BROWSER_DEV_COMMAND` makes parallel dev servers coexist. `server start` refuses to reuse a server this ticket did not start when a dev command is configured, so one ticket never tests another ticket's app.
