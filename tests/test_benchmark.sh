#!/usr/bin/env bash
# Automatic benchmarking: runs are recorded by the workflow's own scripts, stored
# outside the repository one file per run, classified honestly (paused, plan-only,
# blocked and interrupted runs never count as completed), and reported per repository.
. "$(dirname "$0")/lib.sh"

B="$SCRIPTS/benchmark.sh"
STATE="$HOME/.local/state/ticket-dev"
R="$TEST_TMP/app"
new_repo "$R"
bm() { (cd "$R" && bash "$B" "$@"); }
pre() { (cd "$R" && bash "$SCRIPTS/preflight.sh" "$@"); }
run_of() { printf '%s\n' "$1" | sed -n 's/^benchmark: run=\([^ ]*\).*/\1/p'; }
file_of() { find "$STATE/runs" -name "$1.jsonl" | head -n 1; }
events() { sed -n 's/.*"event":"\([a-z_]*\)".*/\1/p' "$1" | tr '\n' ' '; }

describe "a normal ticket is recorded by the scripts it already runs"
out=$(pre --session sess-1)
assert_eq "$?" "0" "preflight exit code"
RUN=$(run_of "$out")
[ -n "$RUN" ] && pass || fail "no benchmark run in preflight: $(printf '%s' "$out" | grep benchmark)"
F=$(file_of "$RUN")
assert_file "$F" "run file"
SECRET_TICKET="Add pagination to /products; customer ACME-ZEBRA-7781 reported it"
(cd "$R" && bash "$SCRIPTS/route.sh" --triage --ticket "$SECRET_TICKET" >/dev/null)
(cd "$R" && bash "$SCRIPTS/route.sh" --files 2 --modules 1 --uncertainty none --tests good --ticket "$SECRET_TICKET" >/dev/null)
(cd "$R" && bash "$SCRIPTS/run-check.sh" unit -- true >/dev/null)
bm event implement status=DONE
(cd "$R" && bash "$SCRIPTS/run-check.sh" unit -- false >/dev/null)
(cd "$R" && bash "$SCRIPTS/run-check.sh" lint --skip "no linter" >/dev/null)
assert_eq "$(events "$F")" "start runtime triage route check implement check check " "events in order"
assert_contains "$(grep '"event":"route"' "$F")" '"route":"light"'
assert_contains "$(grep '"event":"route"' "$F")" '"model":"haiku"'
assert_contains "$(grep '"event":"route"' "$F")" '"explored":"yes"'
assert_contains "$(grep '"event":"check"' "$F" | tail -n 1)" '"status":"SKIP"'
assert_contains "$(grep '"event":"start"' "$F")" '"session":"sess-1"'
assert_not_contains "$(cat "$STATE"/runs/*/*.jsonl)" "ZEBRA" "ticket text is never stored"
assert_not_contains "$(cat "$STATE"/runs/*/*.jsonl)" "pagination" "ticket text is never stored"
assert_not_contains "$(cat "$F")" '"false"' "commands are never stored"
assert_eq "$(git -C "$R" status --porcelain)" "" "nothing written into the repository"
case "$(ls -ld "$F" | cut -c1-10)" in -rw-------) pass ;; *) fail "run file mode $(ls -ld "$F" | cut -c1-10)" ;; esac
case "$(ls -ld "$(dirname "$F")" | cut -c1-10)" in drwx------) pass ;; *) fail "run dir mode" ;; esac

describe "the verifier's validated verdict and the stop complete the run"
cat >"$TEST_TMP/vr.md" <<'EOF'
VERDICT: PASS
Checks:
[PASS] unit (exit 0, 1s) - npm test
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 "pages" (passed in unit)
EOF
(cd "$R" && bash "$SCRIPTS/coverage-check.sh" save <"$TEST_TMP/vr.md" >/dev/null)
(cd "$R" && bash "$SCRIPTS/coverage-check.sh" validate >/dev/null)
assert_eq "$(grep -c '"event":"verify"' "$F" | tr -d ' ')" "1" "save and validate record one verify event"
bm stop DONE ticket=ABC-12
bm stop DONE ticket=ABC-12
bm event verify verdict=FAIL
assert_eq "$(grep -c '"event":"stop"' "$F" | tr -d ' ')" "1" "stop recorded once"
assert_eq "$(tail -n 1 "$F" | sed -n 's/.*"event":"\([a-z]*\)".*/\1/p')" "stop" "nothing after the end"
assert_contains "$(tail -n 1 "$F")" '"ticket":"ABC-12"'
rep=$(bm report)
assert_contains "$rep" "Completed tickets: 1"
assert_contains "$rep" "LIGHT"
assert_contains "$rep" "1/1 100%" "first-pass"
assert_contains "$rep" "Not enough data: 1 completed"
assert_contains "$rep" "Usage: unavailable"
(cd "$R" && bash "$SCRIPTS/run-check.sh" unit -- true >/dev/null)
assert_not_contains "$(tail -n 1 "$F")" '"event":"check"' "a check after the end is not recorded"

describe "repeated delivery and the re-run preflight keep one record and one run"
out=$(pre --session sess-2)
RUN2=$(run_of "$out")
assert_eq "$(run_of "$(pre --session sess-2)")" "$RUN2" "preflight twice before any work: same run"
F2=$(file_of "$RUN2")
bm event implement status=DONE
bm event implement status=DONE
assert_eq "$(grep -c '"event":"implement"' "$F2" | tr -d ' ')" "1" "identical consecutive event"
printf 'BROWSER VERIFICATION: SKIP - no browser tool installed\n' >"$TEST_TMP/browser.md"
(cd "$R" && bash "$SCRIPTS/browser-check.sh" validate-report "$TEST_TMP/browser.md" >/dev/null)
assert_contains "$(tail -n 1 "$F2")" '"event":"browser","verdict":"SKIP"' "browser-check records its validated verdict"
(cd "$R" && bash "$SCRIPTS/browser-check.sh" validate-report "$TEST_TMP/browser.md" --required >/dev/null)
assert_contains "$(tail -n 1 "$F2")" '"verdict":"INCOMPLETE"' "required browser SKIP is recorded as INCOMPLETE"

describe "paused, resumed, blocked, plan-only and interrupted runs"
bm pause approval
assert_contains "$(bm report --runs | grep "$RUN2")" "paused" "paused run"
assert_contains "$(bm report)" "Completed tickets: 1" "a paused ticket is not completed"
bm resume
bm stop blocked
assert_contains "$(bm report --runs | grep "$RUN2")" "blocked"
RUN3=$(run_of "$(pre --session sess-3)")
bm pause plan-only
RUN4=$(run_of "$(pre --session sess-4)")
assert_contains "$(bm report --runs | grep "$RUN3")" "plan-only" "a new ticket leaves a plan-only run plan-only"
bm event implement status=DONE
RUN5=$(run_of "$(pre --session sess-5)")
assert_contains "$(bm report --runs | grep "$RUN4")" "interrupted" "abandoned for a new ticket"
assert_contains "$(cat "$(file_of "$RUN4")")" "superseded-by-new-run"
bm stop CANCELLED
bm stop bogus 2>/dev/null
assert_contains "$(bm report --runs | grep "$RUN5")" "cancelled"

describe "worktrees share the repository's history; concurrent runs never share a file"
git -C "$R" worktree add -q "$TEST_TMP/wt" -b wt-1 2>/dev/null
RA=$(run_of "$(pre --session main-s)")
RB=$(run_of "$(cd "$TEST_TMP/wt" && bash "$SCRIPTS/preflight.sh" --session wt-s)")
FA=$(file_of "$RA")
FB=$(file_of "$RB")
assert_eq "$(dirname "$FA")" "$(dirname "$FB")" "one repository directory"
[ "$FA" != "$FB" ] && pass || fail "two runs share a file"
for i in 1 2 3 4 5 6 7 8 9 10; do
	(cd "$R" && bash "$B" event check name=c$i status=PASS) &
	(cd "$TEST_TMP/wt" && bash "$B" event check name=w$i status=PASS) &
done
wait
assert_eq "$(grep -c '"event":"check"' "$FA" | tr -d ' ')" "10" "main checkout events"
assert_eq "$(grep -c '"event":"check"' "$FB" | tr -d ' ')" "10" "worktree events"
assert_eq "$(grep -c '"name":"w' "$FA" | tr -d ' ')" "0" "no cross-talk"
bad=$(cat "$FA" "$FB" | grep -cv '^{"v":1,.*}$' | tr -d ' ')
assert_eq "$bad" "0" "every concurrent line is a whole record"
ls "$(dirname "$FA")" | grep -q '\.lock$' && fail "a lock was left behind" || pass

describe "a ticket that moves into a worktree keeps its run"
RM=$(run_of "$(pre --session move-s)")
RW=$(run_of "$(cd "$TEST_TMP/wt" && bash "$SCRIPTS/preflight.sh" --session move-s --run "$RM")")
assert_eq "$RW" "$RM" "same run after the handoff"
assert_contains "$(events "$(file_of "$RM")")" "moved"
(cd "$TEST_TMP/wt" && bash "$B" stop DONE)
assert_contains "$(tail -n 1 "$(file_of "$RM")")" '"status":"DONE"' "recorded from the worktree"
RN=$(run_of "$(pre --session next-s)")
assert_not_contains "$(cat "$(file_of "$RM")")" "INTERRUPTED" "a new ticket in the main checkout does not touch it"

describe "disabled: nothing is recorded and the workflow output is unchanged"
records() { find "$STATE" -type f -name '*.jsonl' -exec cat {} + | wc -l | tr -d ' '; }
before=$(records)
out=$(cd "$R" && TICKET_DEV_BENCHMARK=off bash "$SCRIPTS/preflight.sh" --session off-s)
assert_eq "$?" "0" "preflight exit code"
assert_contains "$out" "benchmark: benchmark=off"
mkdir -p "$R/.claude/ticket-dev"
printf 'BENCHMARK_ENABLED=off\n' >"$R/.claude/ticket-dev/routing.conf"
out=$(pre --session off-2)
assert_contains "$out" "benchmark: benchmark=off" "project config"
assert_contains "$(cd "$R" && bash "$SCRIPTS/route.sh" --print-config)" "BENCHMARK_ENABLED=off"
rm -f "$R/.claude/ticket-dev/routing.conf"
(cd "$R" && TICKET_DEV_BENCHMARK=off bash "$SCRIPTS/run-check.sh" unit -- true >/dev/null)
assert_eq "$(records)" "$before" "no new records, not even on the run that was open before"
printf 'BENCHMARK_ENABLED=maybe\n' >"$R/.claude/ticket-dev/routing.conf"
assert_contains "$(cd "$R" && bash "$SCRIPTS/route.sh" --print-config)" "ignored invalid BENCHMARK_ENABLED=maybe"
rm -f "$R/.claude/ticket-dev/routing.conf"

describe "recording failures never fail the ticket"
out=$(cd "$R" && TICKET_DEV_STATE_DIR=/dev/null/nope bash "$SCRIPTS/preflight.sh" --session x)
assert_eq "$?" "0" "preflight with an unwritable state dir"
assert_contains "$out" "benchmark: benchmark=unavailable"
(cd "$R" && TICKET_DEV_STATE_DIR=/dev/null/nope bash "$SCRIPTS/run-check.sh" unit -- true >/dev/null)
assert_eq "$?" "0" "run-check result unchanged"
(cd "$R" && bash "$SCRIPTS/run-check.sh" unit -- false >/dev/null)
assert_eq "$?" "1" "run-check FAIL unchanged"
(cd "$TEST_TMP" && bash "$B" event check name=x status=PASS)
assert_eq "$?" "0" "outside any run"

describe "usage only from structured headless output, labeled by billing basis"
U=$(run_of "$(pre --session 0b7c-usage-sess)")
bm stop DONE
cat >"$TEST_TMP/result.json" <<'EOF'
{"type":"result","subtype":"success","session_id":"0b7c-usage-sess","duration_ms":81234,"num_turns":17,
 "total_cost_usd":0.4213,"usage":{"input_tokens":1200,"output_tokens":3400}}
EOF
assert_contains "$(bm usage --from "$TEST_TMP/result.json" --basis subscription)" "usage recorded on run $U"
assert_contains "$(tail -n 1 "$(file_of "$U")")" '"cost_usd":"0.4213"'
assert_contains "$(tail -n 1 "$(file_of "$U")")" '"input_tokens":"1200"'
rm "$(file_of "$U")"
U=$(run_of "$(pre --session 0b7c-usage-sess)")
bm stop DONE
assert_contains "$(TICKET_DEV_BENCH_NO_JQ=1 bm usage --from "$TEST_TMP/result.json")" "basis: unknown" "without jq"
assert_contains "$(tail -n 1 "$(file_of "$U")")" '"output_tokens":"3400"' "without jq"
assert_contains "$(bm report)" "Billing basis unknown: 1 run(s), 0.42 USD"
printf '{"session_id":"nobody"}\n' >"$TEST_TMP/other.json"
assert_contains "$(bm usage --from "$TEST_TMP/other.json")" "no recorded run" "unknown session"
assert_contains "$(bm correction --run "$U" note=wrong-field)" "correction recorded on run $U"
assert_contains "$(bm report)" "Human corrections recorded: 1 in 1 run(s)"

# ------------------------------------------------------------------ report from fixtures
# Fixed timestamps make durations and medians exact.
export TICKET_DEV_STATE_DIR="$TEST_TMP/fx"
FX="$TICKET_DEV_STATE_DIR/runs"
NOW=$(date +%s)
T0=$((NOW - 3600))
fx() { # project run "offset event k=v ..." ...
	p=$1 r=$2
	shift 2
	mkdir -p "$FX/$p"
	for e in "$@"; do
		set -- $e
		line="{\"v\":1,\"run\":\"$r\",\"project\":\"$p\",\"ts\":$((T0 + $1)),\"event\":\"$2\""
		shift 2
		for kv in "$@"; do line="$line,\"${kv%%=*}\":\"${kv#*=}\""; done
		printf '%s}\n' "$line" >>"$FX/$p/$r.jsonl"
	done
}
# done: 600s with 300s waiting at an approval gate -> 300s active; one fix round.
fx proj-1 r01 "0 start" "10 triage" "40 route route=standard model=sonnet explored=yes" "50 pause gate=approval" "350 resume" \
	"400 implement status=DONE" "450 verify verdict=FAIL" "500 implement status=DONE" "550 verify verdict=PASS" "600 stop status=DONE"
fx proj-1 r02 "0 start" "20 route route=standard model=sonnet" "100 implement status=DONE" "200 verify verdict=PASS" "220 stop status=DONE"
fx proj-1 r03 "0 start" "20 route route=light model=haiku" "60 implement status=DONE" "100 verify verdict=PASS" "120 stop status=DONE"
fx proj-1 r04 "0 start" "20 route route=light model=haiku" "30 implement status=ESCALATE" "40 route route=standard model=sonnet" \
	"200 implement status=DONE" "300 verify verdict=PASS critical_gaps=1" "330 review reviewer=claude findings=2 verified=1 fixed=1" "400 stop status=PARTIAL"
fx proj-1 r05 "0 start" "20 route route=complex model=opus" "30 pause gate=plan-only"
fx proj-1 r06 "0 start" "20 route route=standard model=sonnet" "30 implement status=BLOCKED" "40 stop status=BLOCKED"
fx proj-1 r07 "0 start" "20 route route=standard model=sonnet" "100 implement status=DONE"
fx proj-1 r08 "-200000 start" "-199990 route route=light model=haiku"
fx proj-2 s01 "0 start" "20 route route=light model=haiku" "60 implement status=DONE" "100 verify verdict=PASS" "120 stop status=DONE"
printf 'not json at all\n{"v":1,"run":"r02","broken\n' >>"$FX/proj-1/r02.jsonl"
rb() { bash "$B" report --repo "$@"; }

describe "report: statuses, routes, medians and active time"
rep=$(rb proj-1 --runs)
assert_contains "$rep" "Runs recorded: 8 (done 3, partial 1, blocked 1, cancelled 0, interrupted 1, paused 0, plan only 1, in progress 1)"
assert_contains "$rep" "Completed tickets: 3"
std=$(printf '%s\n' "$rep" | grep '^STANDARD')
assert_contains "$std" "STANDARD       4     2" "standard runs and done (r01 r02 r04-escalated r06; r07 in progress excluded)"
assert_contains "$std" "50%" "completion"
assert_contains "$std" "2/3 67%" "first-pass: r01 failed first, r02 and r04 passed"
assert_contains "$std" "4m 20s" "median active time of r01 (300s, gate excluded) and r02 (220s)"
assert_contains "$std" "1  *" "one escalation; low-sample marker"
lt=$(printf '%s\n' "$rep" | grep '^LIGHT')
assert_contains "$lt" "LIGHT          2     1" "light: r03 done, r08 interrupted"
assert_not_contains "$rep" "COMPLEX " "plan-only runs are not in the route table"
assert_contains "$rep" "Median implementation attempts: 1"
assert_contains "$rep" "Average fix rounds: 0.33 (done runs, n=3)"
assert_contains "$rep" "1 run(s) ended with critical acceptance criteria not covered"
assert_contains "$rep" "Independent review: 1 run(s) (claude 1, codex 0): 2 findings, 1 verified, 1 fixed"
assert_contains "$rep" "Warning: 2 unreadable record(s) were skipped"
assert_contains "$rep" "Not enough data: 3 completed ticket(s)"
assert_not_contains "$rep" "s01" "other repositories are not mixed in"
r01=$(printf '%s\n' "$rep" | grep ' r01 ')
assert_contains "$r01" "done" "r01 row"
assert_contains "$r01" "      5m    2    1    no" "r01: 300s active, 2 attempts, 1 fix round, first pass no"

describe "report: grouping, time window and unknown repositories"
rep=$(bash "$B" report --all)
assert_contains "$rep" "Benchmark Report: proj-1"
assert_contains "$rep" "Benchmark Report: proj-2"
assert_contains "$(rb proj)" "proj-1" "name prefix matches repo-hash ids"
assert_contains "$(rb nope)" "No recorded runs for repository 'nope'"
assert_contains "$(rb proj-1 --days 0)" "No runs recorded." "nothing started in the future"
assert_contains "$(rb proj-1 --days 1)" "Runs recorded: 7" "r08 started more than a day ago"
assert_contains "$(TICKET_DEV_STATE_DIR="$TEST_TMP/empty" bash "$B" report)" "No runs recorded yet"

describe "report: observations need enough completed tickets and stay cautious"
for i in 10 11 12 13 14 15 16 17 18 19 20; do
	fx proj-3 r$i "0 start" "20 route route=standard model=sonnet" "30 implement status=DONE" "60 verify verdict=FAIL" \
		"90 implement status=DONE" "120 verify verdict=PASS" "150 review reviewer=codex findings=1 verified=1 fixed=1" "200 stop status=DONE"
done
rep=$(rb proj-3)
assert_contains "$rep" "Completed tickets: 11"
assert_contains "$rep" "standard: first-pass verification 0% (0/11)"
assert_contains "$rep" "standard: 1.00 fix rounds on average over 11 done tickets"
assert_contains "$rep" "Independent review led to fixes in 11 of 11 reviewed runs"
assert_contains "$rep" "do not show"
assert_contains "$rep" "A/B procedure in docs/benchmarking.md"
assert_not_contains "$rep" "Not enough data"

finish
