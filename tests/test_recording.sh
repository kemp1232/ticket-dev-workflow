#!/usr/bin/env bash
# PR test recording (pr-recording.sh): starts only after a passing probe and a published
# PR, draws the overlay through the ticket's own playwright-cli session, logs simulated
# states, refuses reports that skip a PR bullet, a simulated state or a bug seen while
# recording, and exports the video without overwriting anything. Offline: a stub
# playwright-cli records its arguments; no browser, no network.
. "$(dirname "$0")/lib.sh"

cd "$TEST_TMP" || exit 1
PRR="$SCRIPTS/pr-recording.sh"
BC="$SCRIPTS/browser-check.sh"
NODEDIR="$TEST_TMP/nodebin"
mkdir -p "$NODEDIR" "$TEST_TMP/bin"
printf '#!/bin/sh\necho v22.11.0\n' >"$NODEDIR/node"
printf '#!/bin/sh\nexit 0\n' >"$NODEDIR/chrome"
STUB="$TEST_TMP/bin/playwright-cli"
cat >"$STUB" <<'EOF'
#!/usr/bin/env bash
# stub: logs every call; eval answers like playwright-cli (### Result + JSON string)
{ printf 'pw'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >>"$PW_LOG"
args=" $* "
case "$args" in *" --version "*) echo "0.1.0-stub"; exit 0 ;; esac
case "$args" in
*" eval "*)
	[ "${PW_FAIL:-0}" = 1 ] && { printf '### Error\nError: "e99" does not match any elements.\n'; exit 1; }
	case "$args" in
	*__td_phone_frame\"\;*) if [ "${PW_OVERFLOW:-0}" = 1 ]; then r='overflow=yes (content 512px wide in a 390px viewport)'; else r='overflow=no (390px viewport, nothing scrolls sideways)'; fi ;;
	*'marked changed'*) r='marked changed' ;;
	*) r=done ;;
	esac
	printf '### Result\n"%s"\n### Ran Playwright code\n```js\nawait page.evaluate(...)\n```\n' "$r" ;;
*" route "*) printf '### Result\nRoute added\n' ;;
esac
exit 0
EOF
chmod +x "$STUB" "$NODEDIR"/*
export TICKET_DEV_NODE_BIN="$NODEDIR/node" TICKET_DEV_CHROME_CANDIDATES="$NODEDIR/chrome"
export TICKET_DEV_PLAYWRIGHT_CLI="$STUB" PW_LOG="$TEST_TMP/pw.log"
export TICKET_DEV_DOWNLOADS="$TEST_TMP/Downloads" TICKET_DEV_BENCHMARK=off

P="$TEST_TMP/web"
new_repo "$P"
mkdir -p "$P/.claude/ticket-dev"
printf 'BROWSER_VERIFICATION=auto\n' >"$P/.claude/ticket-dev/browser.conf"
r() { (cd "$P" && bash "$PRR" "$@"); }
ART=$(cd "$P" && bash "$BC" env | sed -n 's/^artifacts=//p')
GD=$(git -C "$P" rev-parse --absolute-git-dir)
probe() { # a valid PASS browser report: the probe run
	printf 'x\n' >"$ART/j1-after.yml"
	cat >"$ART/report.md" <<EOF
BROWSER VERIFICATION: PASS
Journeys:
- Scenario: J1 open the report
  Expected: banner names the client
  Observed: banner names the client
  Result: PASS
  Evidence: $ART/j1-after.yml
Console/navigation errors: none
Responsive checks: n/a - text only
Artifacts: $ART
EOF
}
published() { # the PR state pr-handoff.sh publish leaves behind
	printf 'pr_number=42\n' >"$GD/ticket-dev-pr"
	printf 'PHI-88: Say whose view the Reporting demo shows\n' >"$GD/ticket-dev-pr.title"
	printf '## Description:\n\n- Say whose view the report shows\n- Fall back to a generic label\n- Rename a helper\n\n## Testing\n\n- `npm test` — Passed\n' >"$GD/ticket-dev-pr.body"
}
good_report() {
	cat <<'EOF'
RECORDING: DONE
PR: #42
Findings: none
Scenes:
- S1 desktop: the banner names the client (bullet 1)
- S2 simulated: **/api/clients/* answers 500, generic label (bullet 2)
Not shown:
- bullet 3: code-only rename
Simulated: **/api/clients/* -> 503 in S2
Console: expected: 503 from **/api/clients/* (simulated); other: none
Phone: 390 px frame, no sideways scroll
Cosmetic: none
EOF
}

describe "start: only with recording on, a passing probe and a PR number"
out=$(r start 2>&1)
assert_eq "$?" "1" "recording off"
assert_contains "$out" "not on for this repository"
git -C "$P" config ticket-dev.prRecording on
out=$(r start 2>&1)
assert_eq "$?" "1" "no PR yet"
assert_contains "$out" "publish the draft PR first"
published
out=$(r start 2>&1)
assert_eq "$?" "1" "no probe report"
assert_contains "$out" "probe run"
printf 'BROWSER VERIFICATION: FAIL\n- Scenario: J1\n  Result: FAIL\n  Observed: x\n  Evidence: none\n' >"$ART/report.md"
out=$(r start 2>&1)
assert_eq "$?" "1" "failed probe"
assert_contains "$out" "not PASS: fix, verify again and publish before recording"
assert_eq "$(r active; echo $?)" "1" "stage stays closed"
probe
printf 'old' >"$ART/recording.webm"
out=$(r start 2>&1)
assert_eq "$?" "0" "started"
assert_contains "$out" "pr=42" "PR number from the publication state"
assert_contains "$out" "bullets=3"
assert_contains "$out" "video_start=$STUB -s=td-"
assert_contains "$out" "video-start $ART/recording.webm --size 1440x900" "1440x900 webm"
assert_contains "$out" "resize 1440 900"
assert_file "$ART/recording.webm.prev" "an earlier video is set aside"
r active && pass || fail "stage open"

describe "overlay: drawn by the script through the ticket's session, labelled as not part of the app"
: >"$PW_LOG"
out=$(r changed e12 --hold 1)
assert_eq "$out" "marked changed" "only the result is printed"
L=$(cat "$PW_LOG")
assert_contains "$L" "[-s=td-" "the ticket's named session"
assert_contains "$L" "[e12]" "target passed to eval"
assert_contains "$L" "Changed in PR #" "changed tag"
assert_contains "$L" '"42"' "PR number in the tag"
assert_contains "$L" "solid " "solid box"
assert_contains "$L" "#16a34a" "green"
assert_contains "$L" "Boxes, tags and captions are recording overlays, not part of the app." "legend note"
assert_contains "$L" "Unchanged context" "legend row"
: >"$PW_LOG"
r context e3 --label 'client name "source" </script>' >/dev/null
L=$(cat "$PW_LOG")
assert_contains "$L" "dashed " "dashed outline"
assert_contains "$L" "#2563eb" "blue"
assert_contains "$L" 'Context: client name \"source\" \u003c/script\u003e' "label escaped as a JS string"
: >"$PW_LOG"
r caption "Client lookup fails" --simulated >/dev/null
assert_contains "$(cat "$PW_LOG")" "Simulated: Client lookup fails" "simulated caption"
out=$(PW_FAIL=1 r changed e99 2>&1)
assert_eq "$?" "1" "unknown ref reported"
assert_contains "$out" "does not match any elements"
s=$(date +%s); r hold 0.1; e=$(($(date +%s) - s))
[ "$e" -ge 2 ] && pass || fail "hold is at least 2.5 s (took ${e}s)"

describe "phone frame: 390 px by default, sideways scroll becomes a finding"
: >"$PW_LOG"
out=$(r phone)
assert_contains "$out" "overflow=no"
assert_contains "$(cat "$PW_LOG")" '"width:" + 390 + "px' "390 px frame"
out=$(PW_OVERFLOW=1 r phone)
assert_contains "$out" "overflow=yes"
assert_contains "$out" "finding=sideways scroll at 390px"

describe "simulated states are logged and must be named"
: >"$PW_LOG"
out=$(r simulate '**/api/clients/*')
assert_contains "$out" "simulated=**/api/clients/* -> 503"
assert_contains "$(cat "$PW_LOG")" "[route] [**/api/clients/*] [--status] [503]" "route through the session"
r simulate '**/api/x' --status abc >/dev/null 2>&1
assert_eq "$?" "2" "bad status"

describe "report: every bullet, every simulated state and every bug accounted for"
printf 'webm' >"$ART/recording.webm"
out=$(good_report | sed 's/^Findings: none/Findings: none/' | r save-report 2>&1)
assert_eq "$?" "1" "phone overflow recorded but Findings: none"
assert_contains "$out" "Findings: none, but the phone frame scrolled sideways"
out=$( { good_report | sed 's/^Findings: none/Findings:/'; } | sed '/^Findings:/a\
- At 390 px the client chip pushes the page 122 px wide (S3)' | r save-report 2>&1)
assert_eq "$?" "0" "valid with the finding named"
assert_contains "$out" "findings=1"
out=$(good_report | sed '/bullet 2/d' | sed 's/^Findings: none/Findings:\n- overflow/' | r save-report 2>&1)
assert_contains "$out" "PR bullet 2 has no scene"
out=$(good_report | sed 's/^Simulated:.*/Simulated: none/; s/^- S2.*/- S2 fallback label (bullet 2)/; s/^Console:.*/Console: expected: none; other: none/' | r save-report 2>&1)
assert_contains "$out" "simulated request **/api/clients/* (503) is not named"
assert_contains "$out" "Simulated: none, but states were simulated"
out=$(good_report | grep -v '^Findings:' | r save-report 2>&1)
assert_contains "$out" "missing 'Findings:' section"
out=$(good_report | sed 's/other: none/other: TypeError: x is undefined/' | r save-report 2>&1)
assert_contains "$out" "Console: lists errors other than expected ones"

describe "finish and export: valid report, video copied to Downloads, never overwritten"
: >"$ART/record.checks"
good_report | r save-report >/dev/null
out=$(r export 2>&1)
assert_eq "$?" "1" "export waits for finish"
out=$(r finish)
assert_eq "$?" "0" "finished"
assert_contains "$out" "recording=FINISHED"
r active && fail "stage still open" || pass
out=$(r simulate '**/x' 2>&1)
assert_eq "$?" "1" "no simulation after finish"
out=$(r export)
assert_eq "$?" "0" "exported"
assert_eq "$(kv exported "$out")" "$TEST_TMP/Downloads/PHI-88-pr42-test-recording.webm" "named after the ticket and PR"
assert_eq "$(cat "$TEST_TMP/Downloads/PHI-88-pr42-test-recording.webm")" "webm" "same bytes"
assert_contains "$out" "user-attachments URL on its own line (untested)"
assert_not_contains "$out" "findings=" "no findings line without findings"
out=$(r export)
assert_eq "$(kv exported "$out")" "$TEST_TMP/Downloads/PHI-88-pr42-test-recording-2.webm" "a second export never overwrites"
{ good_report | sed 's/^Findings: none/Findings:/'; } | sed '/^Findings:/a\
- The fallback label overlaps the date picker (S2)' >"$ART/recording.md"
out=$(r export)
assert_contains "$out" "findings=1 bug(s) seen while recording: tell the developer first"
good_report | sed 's/^RECORDING: DONE/RECORDING: INCOMPLETE/' >"$ART/recording.md"
out=$(r export 2>&1)
assert_eq "$?" "1" "an incomplete recording is not exported"
assert_eq "$(git -C "$P" status --porcelain | grep -v '^?? .claude/')" "" "nothing written into the repository"

describe "export fits GitHub's limit: original kept when small, else up to 3 smaller tries"
FF="$TEST_TMP/bin/ffmpeg-stub"
cat >"$FF" <<'EOF'
#!/usr/bin/env bash
# stub: logs the call; writes an output whose size depends on the crf (FF_SIZE_<crf>)
{ printf 'ff'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >>"$FF_LOG"
[ "${FF_FAIL:-0}" = 1 ] && { echo "Error while encoding" >&2; exit 1; }
crf=""; prev=""; for a in "$@"; do [ "$prev" = -crf ] && crf=$a; prev=$a; out=$a; done
eval "n=\${FF_SIZE_$crf:-50}"
head -c "$n" /dev/zero >"$out"
EOF
chmod +x "$FF"
export TICKET_DEV_FFMPEG="$FF" FF_LOG="$TEST_TMP/ff.log" TICKET_DEV_VIDEO_LIMIT_BYTES=1000
good_report >"$ART/recording.md"
ffcalls() { _n=$(grep -c '^ff' "$FF_LOG" 2>/dev/null); echo "${_n:-0}"; }
dlsize() { wc -c <"$(kv exported "$1")" | tr -d ' '; }

head -c 800 /dev/zero >"$ART/recording.webm"
: >"$FF_LOG"
out=$(r export)
assert_eq "$(ffcalls)" "0" "a video under the limit is not re-encoded"
assert_contains "$out" "original 1440x900"
assert_contains "$out" "size_check=OK"
assert_eq "$(dlsize "$out")" "800" "original bytes exported"

head -c 5000 /dev/zero >"$ART/recording.webm"
: >"$FF_LOG"
out=$(FF_SIZE_36=900 r export)
assert_eq "$(ffcalls)" "1" "first try fits: stop"
assert_contains "$(cat "$FF_LOG")" "[scale=1152:-2] [-r] [25] [-c:v] [libvpx-vp9] [-b:v] [0] [-crf] [36]" "try 1: 720p VP9"
assert_contains "$out" "compressed (try 1 of 3: 1152px wide, 25 fps, crf 36)"
assert_contains "$out" "size_check=OK"
assert_eq "$(dlsize "$out")" "900" "compressed video exported"
assert_eq "$(wc -c <"$ART/recording.webm" | tr -d ' ')" "5000" "the original stays in the temp dir"

: >"$FF_LOG"
out=$(FF_SIZE_36=4000 FF_SIZE_42=2000 FF_SIZE_48=700 r export)
assert_eq "$(ffcalls)" "3" "three tries"
assert_contains "$(cat "$FF_LOG")" "[scale=960:-2] [-r] [12]" "try 3: smaller and fewer frames"
assert_contains "$out" "compress_try_2=1152px wide, 15 fps, crf 42"
assert_contains "$out" "try 3 of 3"
assert_contains "$out" "size_check=OK"

: >"$FF_LOG"
out=$(FF_SIZE_36=4000 FF_SIZE_42=3000 FF_SIZE_48=2000 r export)
assert_eq "$(ffcalls)" "3" "never more than three tries"
assert_contains "$out" "size_check=OVER: still 0.0 MB after 3 compression tries" "the developer is told"
assert_contains "$out" "shorten the recording"
assert_eq "$(dlsize "$out")" "2000" "the smallest try is exported anyway"

out=$(FF_FAIL=1 r export)
assert_contains "$out" "compress_try_1=FAILED (Error while encoding)"
assert_contains "$out" "size_check=OVER"
assert_eq "$(dlsize "$out")" "5000" "the original when every try failed"

out=$(TICKET_DEV_FFMPEG="$TEST_TMP/none/ffmpeg" r export)
assert_contains "$out" "not compressed: no ffmpeg with VP9 found"
assert_contains "$out" "size_check=OVER"
assert_no_file "$TEST_TMP/home/.cache/ms-playwright" "nothing installed"
if PATH=/usr/bin:/bin command -v ffmpeg >/dev/null 2>&1; then
	echo "  (skipped: ffmpeg on /usr/bin; the Playwright copy is the fallback)"
else
	mkdir -p "$HOME/.cache/ms-playwright/ffmpeg-1011" "$HOME/.cache/ms-playwright/ffmpeg-1013"
	cp "$FF" "$HOME/.cache/ms-playwright/ffmpeg-1011/ffmpeg-linux"
	cp "$FF" "$HOME/.cache/ms-playwright/ffmpeg-1013/ffmpeg-linux"
	: >"$FF_LOG"
	out=$(TICKET_DEV_FFMPEG= FF_SIZE_36=900 PATH="$TEST_TMP/bin:/usr/bin:/bin" r export)
	assert_contains "$out" "size_check=OK" "Playwright's own ffmpeg is used when none is on PATH"
	assert_eq "$(ffcalls)" "1" "one try"
fi
unset TICKET_DEV_FFMPEG TICKET_DEV_VIDEO_LIMIT_BYTES

describe "guard: recording belongs to the browser verifier, export to the orchestrator"
G="$SCRIPTS/guard.sh"
gd() { (cd "$P" && bash "$G" "$1" --command "$2" >/dev/null 2>&1); }
gd browser "bash /x/pr-recording.sh changed e12 --hold 3" && pass || fail "browser may mark"
gd browser "bash /x/pr-recording.sh simulate '**/api/*' --status 500" && pass || fail "browser may simulate"
gd browser "bash /x/pr-recording.sh save-report <<'EOF'
RECORDING: DONE
EOF" && pass || fail "browser may save its recording report"
gd browser "bash /x/pr-recording.sh export" && fail "browser must not export" || pass
gd browser "playwright-cli -s=td-x route '**/api/*' --status 500" && fail "direct route stays blocked" || pass
gd implement "bash /x/pr-recording.sh start" && fail "implementer must not record" || pass
gd verify "bash /x/pr-recording.sh start" && fail "verifier must not record" || pass

finish
