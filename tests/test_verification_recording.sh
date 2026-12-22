#!/usr/bin/env bash
# The optional private MP4 of a browser verification run (BROWSER_RECORDING,
# browser-check.sh recording): off by default, project and per-ticket opt-in, status taken
# from the file and never from exit codes, separate from the verdict and from the PR
# recording, private and per worktree. Offline: the stub playwright-cli behaves as the
# real one was observed to (0.1.23 writes WebM into a .mp4 name and exits 0; 0.1.27 writes
# MP4; both write the file only at video-stop and lose it when the browser closes first).
. "$(dirname "$0")/lib.sh"

cd "$TEST_TMP" || exit 1
BC="$SCRIPTS/browser-check.sh"
BIN="$TEST_TMP/bin"
mkdir -p "$BIN"
printf '#!/bin/sh\necho v22.11.0\n' >"$BIN/node"
printf '#!/bin/sh\nexit 0\n' >"$BIN/chrome"
cat >"$BIN/playwright-cli" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$PW_LOG"
[ "$1" = --version ] && { echo "${STUB_V:-0.1.27}"; exit 0; }
s=${1#-s=}
f="$PW_STATE/$s"
case "$2" in
video-start)
	[ "${STUB_START:-ok}" = ok ] || { printf '### Error\nError: cannot start video\n'; exit 0; }
	printf '%s' "$3" >"$f"; printf '### Result\nVideo recording started.\n' ;;
video-stop)
	[ -f "$f" ] || { echo "The browser '$s' is not open, please run open first"; exit 1; }
	out=$(cat "$f"); rm -f "$f"
	case "${STUB_VIDEO:-mp4}" in
	mp4) printf '\000\000\000\044ftypisom\000\000\002\000isomiso6\000\000\002\277moov\000\000mdat-%s' "$s" >"$out" ;;
	webm) printf '\032\105\337\243\237B\206\201\001webm' >"$out" ;;
	partial) printf '\000\000\000\044ftypisom' >"$out" ;;
	empty) : >"$out" ;;
	esac
	printf '### Result\n- [Video](%s)\n' "$out" ;;
close) rm -f "$f" ;;
esac
exit 0
STUB
chmod +x "$BIN"/*
export TICKET_DEV_NODE_BIN="$BIN/node" TICKET_DEV_CHROME_CANDIDATES="$BIN/chrome" TICKET_DEV_BENCHMARK=off
export TICKET_DEV_PLAYWRIGHT_CLI="$BIN/playwright-cli" PW_LOG="$TEST_TMP/pw.log" PW_STATE="$TEST_TMP/pwstate"
mkdir -p "$PW_STATE"
: >"$PW_LOG"

P="$TEST_TMP/web"
new_repo "$P"
mkdir -p "$P/src/components" "$P/api"
printf '{ "dependencies": { "react-dom": "19.0.0" } }\n' >"$P/package.json"
printf 'package api\n' >"$P/api/h.go"
git -C "$P" add -A && git -C "$P" commit -qm web
BASE=$(git -C "$P" rev-parse HEAD)
bc() { (cd "$P" && bash "$BC" "$@"); }
conf() { mkdir -p "$P/.claude/ticket-dev"; printf '%s\n' BROWSER_VERIFICATION=auto "$@" >"$P/.claude/ticket-dev/browser.conf"; }
det() { bc detect --baseline "$BASE" "$@"; }
status() { kv recording_status "$1"; }
ui() { printf 'export const B = 1\n' >"$P/src/components/B.tsx"; }
ART=$(kv artifacts "$(bc env)")
MP4="$ART/recordings/verification.mp4"
report() { # PASS|FAIL journey report on stdin of save-report
	printf 'x\n' >"$ART/j1.yml"
	cat <<R | bc save-report
BROWSER VERIFICATION: $1
Journeys:
- Scenario: J1 press the button
  Expected: saved
  Observed: ${2:-saved}
  Result: $1
  Evidence: $ART/j1.yml
Console/navigation errors: none
Responsive checks: n/a - text only
Artifacts: $ART
R
}

describe "off by default: nothing is recorded and reports are unchanged"
conf
ui
assert_eq "$(sed -n 's/^BROWSER_RECORDING=//p' "$SKILL/browser.conf")" "off" "shipped default"
out=$(det)
assert_eq "$(kv decision "$out")/$(kv artifact_recording "$out")" "run/off" "detect"
assert_contains "$(bc env)" "artifact_recording=off"
out=$(bc recording start)
assert_eq "$?/$(status "$out")" "0/DISABLED" "start is a no-op"
out=$(bc recording stop)
assert_eq "$?/$(status "$out")" "0/DISABLED" "stop is a no-op"
assert_not_contains "$(cat "$PW_LOG")" "video-" "no video command"
assert_no_file "$ART/recordings"
out=$(report PASS)
assert_contains "$out" "effective=PASS"
assert_not_contains "$out$(cat "$ART/report.md")" "ecording" "report unchanged"

describe "invalid values keep the default"
conf BROWSER_RECORDING=always
assert_contains "$(bc config)" "ignored invalid BROWSER_RECORDING=always"
assert_contains "$(bc config)" "BROWSER_RECORDING=off"

describe "project configuration records a real MP4, private and outside the checkout"
conf BROWSER_RECORDING=on
assert_contains "$(bc config --summary)" "recording=on"
assert_eq "$(kv artifact_recording "$(det)")" "on" "detect"
assert_contains "$(bc env)" "artifact_recording=on (run 'browser-check.sh recording start'"
: >"$PW_LOG"
fp=$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$P")
out=$(bc recording start)
assert_eq "$?/$(status "$out")" "0/RECORDING" "started"
sess=$(sed -n 's/^-s=\([^ ]*\) video-start.*/\1/p' "$PW_LOG")
assert_contains "$(bc env)" "exploratory_cmd=$BIN/playwright-cli -s=$sess" "the verifier's own session"
assert_contains "$(cat "$PW_LOG")" "video-start $MP4 --size 1280x800" "path and size"
assert_contains "$(report PASS)" "recording_status=FAILED" "an open recording is not claimed as saved"
out=$(bc recording stop)
assert_eq "$?/$(status "$out")" "0/SAVED" "saved"
assert_eq "$(kv recording_path "$out")" "$MP4" "path"
assert_file "$MP4"
assert_eq "$(ls -ld "$ART/recordings" | cut -c1-10)/$(ls -l "$MP4" | cut -c1-10)" "drwx------/-rw-------" "private"
assert_eq "$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$P")" "$fp" "nothing new in the checkout"
: >"$PW_LOG"
assert_eq "$(status "$(bc recording stop)")" "SAVED" "stop again is harmless"
assert_not_contains "$(cat "$PW_LOG")" "video-stop" "no second video-stop"
out=$(report PASS)
assert_contains "$out" "effective=PASS"
assert_contains "$out" "recording_status=SAVED"
assert_contains "$(cat "$ART/report.md")" "Recording:
  Status: SAVED
  Format: MP4
  Path: $MP4" "report block"

describe "a failed journey still gets its video, and stays a failure"
det >/dev/null
bc recording start >/dev/null
bc recording stop >/dev/null
out=$(report FAIL "nothing happened")
assert_contains "$out" "effective=FAIL"
assert_contains "$out" "recording_status=SAVED"

describe "an interrupted run is finalized later; an earlier video never counts for a new run"
det >/dev/null
assert_file "$ART/recordings/verification.prev.mp4" "the previous run is kept once"
assert_no_file "$MP4"
assert_eq "$(status "$(bc recording status)")" "FAILED" "never started"
bc recording start >/dev/null
assert_eq "$(status "$(bc recording stop)")" "SAVED" "orchestrator finalizes after the agent is gone"
det >/dev/null
bc recording start >/dev/null
det >/dev/null # the next run begins while the old recording is still open
assert_eq "$(ls "$PW_STATE" | wc -l | tr -d ' ')" "0" "the open recording was stopped"
assert_eq "$(ls "$ART/recordings" | sort | tr '\n' ' ')" "verification.prev.mp4 " "at most one older video"

describe "failures are reported as they are and never change the verdict"
bc recording start >/dev/null
"$BIN/playwright-cli" "-s=$sess" close
out=$(bc recording stop)
assert_eq "$?/$(status "$out")" "4/FAILED" "closed before stop"
assert_contains "$(kv recording_reason "$out")" "not open"
out=$(report PASS)
assert_eq "$?" "0" "report valid"
assert_contains "$out" "effective=PASS" "optional recording failure"
assert_contains "$out" "recording_status=FAILED"
assert_not_contains "$(cat "$ART/report.md")" "$MP4" "no path for a missing file"
out=$(STUB_START=bad bc recording start)
assert_eq "$?/$(status "$out")" "4/FAILED" "start error despite exit 0"
assert_contains "$(kv recording_reason "$out")" "cannot start video"
for v in empty partial; do
	bc recording start >/dev/null
	out=$(STUB_VIDEO=$v bc recording stop)
	[ "$(status "$out")" != SAVED ] && pass || fail "$v file reported as SAVED"
done
bc recording start >/dev/null
bc recording stop >/dev/null
rm -f "$MP4"
assert_eq "$(status "$(bc recording status)")" "FAILED" "a deleted file is no longer SAVED"

describe "unsupported by the installed CLI: said up front, and WebM is never called MP4"
: >"$PW_LOG"
out=$(STUB_V=0.1.23 bc recording start)
assert_eq "$?/$(status "$out")" "3/UNSUPPORTED" "0.1.23"
assert_contains "$(kv recording_reason "$out")" "needs 0.1.26+"
assert_not_contains "$(cat "$PW_LOG")" "video-start" "not even tried"
assert_contains "$(STUB_V=0.1.23 bc env)" "artifact_recording=on, UNSUPPORTED"
assert_contains "$(STUB_V=0.1.23 bc tools)" "mp4_recording=no"
for v in 0.1.26 0.1.27 0.2.0 1.0.0; do assert_contains "$(STUB_V=$v bc tools)" "mp4_recording=yes" "$v"; done
for v in 0.1.9 0.1.25 0.0.99; do assert_contains "$(STUB_V=$v bc tools)" "mp4_recording=no" "$v"; done
STUB_V=dev bc recording start >/dev/null
out=$(STUB_V=dev STUB_VIDEO=webm bc recording stop)
assert_eq "$(status "$out")" "UNSUPPORTED" "unknown version that writes WebM"
assert_no_file "$MP4" "misnamed WebM"
assert_contains "$(STUB_V=0.1.23 report PASS)" "effective=PASS"

describe "required: separate from the verdict, but reported as missing"
conf BROWSER_RECORDING=required
det >/dev/null
out=$(report PASS)
assert_contains "$out" "effective=PASS" "the verdict stays honest"
assert_contains "$out" "recording_missing=yes"
bc recording start >/dev/null
bc recording stop >/dev/null
assert_not_contains "$(report PASS)" "recording_missing" "saved"

describe "--record: one ticket only; never lowers required"
conf BROWSER_RECORDING=required
assert_eq "$(kv artifact_recording "$(det --record)")" "required" "kept"
conf
assert_eq "$(kv artifact_recording "$(det --record)")" "on" "this ticket"
assert_eq "$(status "$(bc recording start)")" "RECORDING" "follows detect"
bc recording stop >/dev/null
assert_eq "$(kv artifact_recording "$(det)")" "off" "not the next one"

describe "backend-only tickets skip the browser stage and the recording"
rm -f "$P/src/components/B.tsx"
printf 'package api // x\n' >"$P/api/h.go"
conf BROWSER_RECORDING=required
: >"$PW_LOG"
out=$(det --record)
assert_eq "$(kv decision "$out")/$(kv artifact_recording "$out")" "skip/off" "detect"
out=$(bc recording start)
assert_eq "$(status "$out")" "DISABLED" "nothing to record"
assert_not_contains "$(bc recording status)" "recording_missing" "required applies only when the stage runs"
assert_not_contains "$(cat "$PW_LOG")" "video-start"

describe "parallel worktrees: own session, own file"
git -C "$P" checkout -q -- api
git -C "$P" worktree add -q -b other "$TEST_TMP/wt" "$BASE"
conf BROWSER_RECORDING=on
mkdir -p "$TEST_TMP/wt/.claude" && cp -R "$P/.claude/ticket-dev" "$TEST_TMP/wt/.claude/"
ui
printf 'export const C = 1\n' >"$TEST_TMP/wt/src.tsx"
det >/dev/null
wbc() { (cd "$TEST_TMP/wt" && bash "$BC" "$@"); }
wbc detect --baseline "$BASE" >/dev/null
bc recording start >/dev/null
wbc recording start >/dev/null
a=$(kv recording_path "$(bc recording stop)")
assert_eq "$(status "$(wbc recording status)")" "RECORDING" "stopping one leaves the other running"
b=$(kv recording_path "$(wbc recording stop)")
[ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] && pass || fail "recordings collide: '$a' '$b'"
[ "$(LC_ALL=C tail -c 12 "$a")" != "$(LC_ALL=C tail -c 12 "$b")" ] && pass || fail "both files come from one session"
assert_not_contains "$(git -C "$TEST_TMP/wt" status --porcelain)" "mp4" "nothing in the worktree"

describe "independent of the PR recording preference"
git -C "$P" config ticket-dev.prRecording on
out=$(bc env)
assert_contains "$out" "recording=on (this run is the probe"
assert_contains "$out" "artifact_recording=on"
conf
det >/dev/null
assert_contains "$(bc env)" "artifact_recording=off" "a PR recording does not turn it on"

describe "agents: the verifier may start and stop it, and usage errors are errors"
g() { (cd "$P" && bash "$SCRIPTS/guard.sh" browser --command "$1" >/dev/null 2>&1; echo $?); }
assert_eq "$(g "bash $BC recording start")/$(g "bash $BC recording stop")" "0/0" "guard"
bc recording begin >/dev/null 2>&1
assert_eq "$?" "2" "unknown subcommand"

finish
