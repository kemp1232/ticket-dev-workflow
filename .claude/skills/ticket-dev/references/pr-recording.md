# PR test recording

SKILL.md sends you here after step 9 when `<pr-handoff> publish` printed `recording=due`: the repository chose test recordings (`ticket-dev.prRecording=on`), the browser probe passed, and the draft PR exists. The video replaces the `[Test Recording to be added]` line in the PR's Testing section. `<rec>` is `bash ${CLAUDE_SKILL_DIR}/scripts/pr-recording.sh`.

## What the video must show

- **The change itself, marked.** Every changed section gets a solid green box with a "Changed in PR #N" tag.
- **Every PR description bullet accounted for.** Each one gets a scene, or is listed under `Not shown:` with the reason (code-only, a file left unchanged, ...).
- **Unchanged context, marked differently.** A dashed blue outline on things that explain the change without being part of it (in PHI-88: the header chip the client name comes from).
- **A legend and captions.** The legend explains the two colours and says that the boxes, tags and captions are recording overlays, not part of the app. Every scene has a caption.

## Which scenes

For each visible change:

- the main path;
- every other view the change appears on;
- its fallback, empty or error states, forced in the recording browser if needed (`<rec> simulate '<url pattern>' --status 500`) and captioned with `--simulated`;
- phone width: a centred 390 px frame inside the full-size video (`<rec> phone`), with its sideways-scroll check.

## How it is made

- **Code:** the PR worktree (this checkout), never the main checkout.
- **Data:** the server and data the probe used (`browser.conf`'s `BROWSER_DEV_COMMAND`, local hosts only; never production). The workflow never copies databases or changes passwords. If the project records against a copy of its local dev database, the developer sets that up in the dev command. If a login is needed, use the test account named in project config. If there is none, ask the developer to set a temporary password on their copy, and record without that scene until then.
- **Overlay:** drawn by `pr-recording.sh` only, never by application code, and labelled on screen as not part of the app.
- **Probe first:** step 7's browser verification is the probe run, with no video. With recordings on, the verifier also screenshots each journey and checks the on-screen text and console errors. A defect it finds is fixed, verified again and published before anything is recorded. The recording never starts unless the probe passed.
- **Video:** 1440×900 `.webm` (Playwright), about 25-40 seconds, 2.5-4.5 seconds on each highlight, and at most 10 MB as attached (compressed on export when needed).
- **Console:** errors caused by a simulated request are named as expected. Any other error is a finding.
- **Clean up:** the dev server is stopped afterwards. The video, report and scratch files stay in the ticket's private temp dir (`browser-check.sh env`: `artifacts=`), never in the repository.

## Steps

1. **Plan the scenes yourself, no subagent.** From the published description bullets (`<pr-handoff> status` shows the state; the body is in `<git dir>/ticket-dev-pr.body`) and the diff, write for each bullet either a scene (page path, what to show, which element is changed, which unchanged element explains it, the states to force) or the reason it cannot be shown on screen.
2. **Delegate** to `ticket-dev-browser-verifier` with `PHASE: RECORD`, the same `model` and `effort` as step 7, the PR number, the bullets, the scene plan, and the `browser-check`, `pr-recording` and this reference's paths. Run it in the foreground.
3. **Check** the result: re-run `<rec> validate` yourself and use its output, not the agent's summary. It refuses a report that skips a bullet, does not name a simulated state, or says `Findings: none` while the phone frame scrolled sideways or the console showed other errors.
4. **Export:** `<rec> export` copies the video to `~/Downloads/<KEY>-pr<N>-test-recording.webm` (never overwriting). It runs only for `RECORDING: DONE`. GitHub refuses PR attachments over 10 MB, so a larger video is compressed first, in at most three tries, each smaller: 720p (1152×720), then 720p at 15 fps with stronger compression, then 960×600 at 12 fps. It stops at the first try under the limit, and a video already under the limit is copied untouched. It uses `ffmpeg` from PATH or the copy Playwright downloaded for its own video recording, and never installs one. Encoding takes up to a minute for a 30-40 s video, so give the command a long timeout (5 minutes). The original stays in the temp dir.

`RECORDING: INCOMPLETE`, a refused `start`, or a stage that could not run never changes the ticket's status or the PR. Say what is missing on the `Recording:` line.

## The hand-off message

Put it in the report under `Recording:`, in this order:

1. **Bugs seen while recording, first.** If `Findings:` lists any, start with "Bug found in the test recording:" and each finding with its scene. The PR is already a draft and is left as it is: the developer decides whether to fix it before marking it ready.
2. **The size, when it is too big.** With `size_check=OVER`, say next, before the video: "The test recording is still <size> after 3 compression tries, over GitHub's 10 MB limit." Add the `size=` details, and the options: shorten the recording (fewer or shorter scenes) and record again, or attach it another way. Never upload it yourself. With `size_check=OK`, give the `size=` line in one short phrase (for example "3.2 MB, compressed to 720p").
3. The video's path in `~/Downloads`, and how to attach it: drag it into the PR editor in place of the `[Test Recording to be added]` line. GitHub's API cannot attach videos, so the workflow never uploads it. If GitHub shows a link instead of a player, try the bare `user-attachments` URL on its own line (untested).
4. What each scene shows, and which PR bullet it covers.
5. What is not shown, and why.
6. Simulated states, by name.
7. Anything cosmetic the overlay causes, such as the tag covering part of a neighbouring label.
8. One line: the green and blue boxes, tags, legend and captions are recording overlays, not part of the app.

When you write about the PR text, wrap any `<placeholder>` in backticks: GitHub strips it as HTML. `pr-handoff.sh` already does this for the description bullets.
