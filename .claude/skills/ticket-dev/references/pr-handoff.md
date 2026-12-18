# Draft pull request for a verified ticket

SKILL.md sends you here twice: before triage (**Draft PR**: setup and the ticket's feature branch) and at step 9 (publication). `<pr-handoff>`, `<ticket-worktree>`, `<benchmark>` and `<session>` are defined in SKILL.md. The script does every git and GitHub operation itself, and so do you never: no `git add`, `git commit`, `git push` or `gh` from the orchestrator or any subagent.

## 1. Setup: the repository's PR target branch

Run `<pr-handoff> setup` (it lists the remote's branches without fetching, and checks `gh`).

- `setup=ready`: the target is `base=`. Say in one line: "Draft PR target: `<base>` (saved for `<repo>`; change it with `pr-handoff.sh set-base <branch>`)". With `--base <branch>`, use that branch for this ticket only if it is in `branches=` (otherwise say so and stop); the saved target does not change. If a `warning=` line says `gh` is missing or not authenticated, repeat it in one line and continue: publication will stop before committing until the developer fixes it.
- `setup=needed`: the developer chooses; you never do. Ask with AskUserQuestion (header `PR target`): "GitHub PR setup for `<repo>`: which branch should draft PRs target? (saved for this repository)". If `base_check=missing` or `repo-changed`, start the question with the `reason=`. Offer up to four `branches=` in their order; describe the one equal to `remote_default` as "GitHub's default branch", and mark no option as recommended. When `branch_count` is over four, list the others in the question so the developer can type one under Other. Then run `<pr-handoff> set-base <branch>`; if it fails, show why and ask again. Without AskUserQuestion, print `GitHub PR setup`, the repository and the numbered branch list, ask in plain text, run `<benchmark> pause questions` and stop until answered.
- `setup=unavailable` (not a GitHub remote, remote unreachable, `ticket-dev.prPublish=off`): no publication for this ticket. Tell the developer the `reason=` in one line and continue with SKILL.md's **Checkout** rules, as with `--no-pr`.

Never choose a branch yourself, never fall back to `main` or the remote default, and never write `ticket-dev.*` git config by hand.

**Test recording.** With `setup=ready` or `setup=needed`, setup also prints `recording=`:

- `on` or `off`: say it in the same line as the target ("test recording: on; change it with `pr-handoff.sh set-recording on|off|ask`").
- `unset`: the developer has not chosen for this repository yet. Ask once with AskUserQuestion (header `Recording`), in the same call as the PR target question when that one is asked too: "Should draft PRs for `<repo>` come with a screen recording of the browser test? (saved for this repository)". Options: "Record every PR" ("after the draft PR is opened, a short video shows the change marked on screen; it is saved to ~/Downloads for you to drag into the PR's Testing section. Only tickets that get browser verification are recorded") and "No recordings" ("the PR has no recording placeholder"). Mark neither as recommended. Then run `<pr-handoff> set-recording on` or `off`. Without AskUserQuestion, ask in plain text with the other setup question.

**Ticket key.** Take the tracker key (`PHI-88`: uppercase project key, dash, number) from the ticket text or a tracker link in it. If there is none, ask once (header `Ticket key`) "Which ticket number should the PR title start with?", with the option "No ticket number"; ask it together with any setup question above. Never invent or guess a key.

## 2. The ticket's feature branch

Pick a slug from the ticket summary: lowercase letters, digits and dashes, at most 40 characters (`improve-receipt-item-validation`). Then, before editing anything:

```
<ticket-worktree> release --session <session>
<ticket-worktree> create <slug> --base <target> --pr
```

`create --pr` fetches `origin/<target>` and starts the new branch `ticket/<slug>-<6 hex>` from it, in its own worktree with its own temp dir, port, browser session and checkout claim. It never starts from a stale or local copy: if the fetch fails, it stops. The random suffix keeps every ticket run on its own branch. Developer changes in the current checkout are never touched.

If `create` fails, show its message and stop: never continue in the current checkout instead. Under Claude Code's sandbox, `.claude/` is write-protected, so `create` fails with `Read-only file system` or `Operation not permitted`. Never retry it unsandboxed: ask the developer to run the same command in their own terminal, then continue with the `worktree=` path it prints.

Then follow [worktree-handoff.md](worktree-handoff.md) steps 3 and 4 (move into the worktree, install, re-run preflight). The new preflight shows `pr: ... checkout=ticket-branch branch=ticket/...`; its `baseline:` and `baseline-untracked:` values are the ones step 9 needs. In the report's `Worktree:` line give the path, the branch and `origin/<target> @ <sha>`.

A resumed ticket (`checkout=ticket-branch` in the first preflight) already has its branch: never run `create` again.

## 3. Publication (SKILL.md step 9)

Only when every completion gate has passed and the report will say DONE. BLOCKED, PARTIAL, PLAN ONLY, a FAIL or INCOMPLETE verdict, or a required stage that could not run (a missing tool is never a pass) means no publication: say so on the `Pull request:` line.

**Title**: `<KEY>: <ticket title>`, for example `PHI-88: Say whose view the Reporting demo shows`. Pass the key with `--ticket` and only the text with `--title`; the script adds `KEY: ` (a key you already wrote at the start is not repeated). The text is the ticket's own title when it has one, otherwise what actually changed in plain words: 8 to 72 characters, one line, sentence case without a final period. Not generic ("Fix bug", "Update"). Without a key (the developer chose "No ticket number"), leave out `--ticket`. Use the ticket and the diff you already have; never call a model just for the title.

**Description bullets**: 2 to 5 lines on stdin, each what changed and why it matters to a reviewer, from the implementer's report and `git diff --stat <baseline>`. No file lists, no implementation diary, nothing the diff does not show. The script adds the Testing section from the verifier's saved report (the `[PASS]`/`[FAIL]`/`[SKIP]`/`[TIMEOUT]` lines, secrets redacted), a browser line when a browser report exists (labelled as exploratory, not an automated test), and the closing `[Test Recording to be added]` line when there is a recording to attach (or the repository never chose; see **Test recording**). You cannot add other sections.

```
<pr-handoff> publish --status DONE --ticket <KEY> --title "<ticket title>" --baseline <baseline> --untracked-at-baseline <blob|none> <<'BULLETS'
- <change 1 and why it matters>
- <change 2>
BULLETS
```

Before it changes anything, the script re-checks: this is the ticket's `ticket/` branch with no commits made outside publication, the remote still is the same GitHub repository, `gh` is installed and authenticated, the verifier report validates to PASS and is newer than every changed file, a browser report (if any) is PASS or SKIP (PASS only when `detect` said `required=yes`), a browser report exists whenever `browser-check.sh detect` said `decision=run`, every changed file is attributable to the ticket (no developer-owned or pre-existing changes), and no file is a secret, local setting, log, database or test/browser artifact, and the added lines hold no credentials. It then stages exactly those paths, commits with the repository's own hooks, pushes only `ticket/...` (never forced, no tags), looks for an existing PR for that branch, creates one draft PR if there is none, and confirms on GitHub that it is a draft in the right repository, from the right branch, targeting the right base, with the generated title and description.

Read the result by exit code:

| Exit | Lines | Do |
|---|---|---|
| 0 | `handoff=DONE`, `pr_url=`, `pr_status=DRAFT` | Report the PR. With `recording=due`, record the video now per [pr-recording.md](pr-recording.md). `recording=none`: say on the `Recording:` line that nothing was recorded and why. Never upload or commit a video. |
| 0 | `pr=EXISTING`, `pr_status=READY FOR REVIEW` | Report the existing PR; it is left as it is. |
| 1 | `publish=REFUSED`, `reason=` | Nothing was changed. Report the reason. If it is "changed after the last verification", run step 7 again (it counts as a fix round) and publish once more; otherwise do not work around it. |
| 3 | `publish=SETUP_NEEDED` | Nothing was committed. Report the `gh` instruction; publish again when the developer says it is fixed. |
| 4 | `commit=`, `push=`, `pr=`, `verify=` with one `FAILED`; `handoff=PARTIAL` | Earlier steps are kept and recorded. Report every line and the retry; never retry on your own. |
| 4 | `pr=NEEDS_CONFIRMATION` | A closed or merged PR exists for this branch. Ask (header `PR`) "PR #N for this branch is closed/merged. Open a new draft PR?" Only on yes, run the same command with `--recreate`. |

Implementation status and publication status are separate. When publication did not finish, the report's `Pull request:` line expands to:

```
Ticket implementation: DONE
Verification: PASS
Commit: SUCCESS <sha> | FAILED | SKIPPED
Push: SUCCESS | FAILED | not attempted
Draft PR: CREATED #N | EXISTING #N | FAILED | NEEDS CONFIRMATION | not attempted
Overall handoff: PARTIAL - <reason>. Retry: say "publish" (re-runs the same command; finished steps are skipped)
```

When the developer asks to retry, run the same `publish` command once. The title and description come from the saved state, so retries need no stdin.

## Never

- Commit, push, stage or call `gh` yourself, or ask a subagent to.
- Publish from the main checkout, a non-`ticket/` branch, or a worktree created without `--pr`.
- Force-push, push the target branch, tags or any other branch, or delete remote branches.
- Merge, mark ready for review, convert a ready PR back to draft, request reviewers, add labels, or change repository settings.
- Create a non-draft PR, or a second PR when one exists for the branch.
- Report a PR as created before `verify=SUCCESS`.
