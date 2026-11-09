#!/usr/bin/env bash
# Coverage assessment: the verifier's verdict is held to its own evidence (missing
# tests, failures and skipped checks stay apart; a critical criterion without a
# passing test is never PASS), and the contract, agents and config carry the assessment.
. "$(dirname "$0")/lib.sh"

CC="$SCRIPTS/coverage-check.sh"
R="$TEST_TMP/app"
new_repo "$R"
n=0
check() { # report text -> output of validate (exit code in $code)
	n=$((n + 1))
	printf '%s\n' "$1" >"$TEST_TMP/r$n.md"
	out=$(cd "$R" && bash "$CC" validate "$TEST_TMP/r$n.md")
	code=$?
}
CHECKS='Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test -- test/items.test.js
[PASS] typecheck (exit 0, 5s) - npx tsc --noEmit
Not run: none'

describe "fully covered criteria keep a PASS"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 MET COVERED - test/items.test.js:12 \"creates an item\" (passed in targeted-tests) - rerun: npx jest -t 'creates an item'
- AC2 MET COVERED critical - test/items.test.js:30 \"rejects a duplicate item\" (passed in targeted-tests)"
assert_eq "$code" "0" "exit code"
assert_eq "$(kv verdict "$out")" "PASS"
assert_contains "$out" "criteria=2 met=2 not_met=0 unverified=0"
assert_contains "$out" "coverage=covered:2 partial:0 gap:0 manual:0 unassessed:0"
assert_contains "$out" "critical=1 critical_gaps=0"
assert_contains "$out" "report: valid"

describe "a critical criterion without a passing test is never PASS"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 MET COVERED - test/items.test.js:12 \"creates an item\" (passed in targeted-tests)
- AC2 MET GAP critical - no test; diff src/items.js:40-48"
assert_eq "$code" "1" "exit code"
assert_eq "$(kv verdict "$out")" "INCOMPLETE"
assert_contains "$out" "critical_gaps=1"
assert_contains "$out" "AC2 is MET GAP"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 MET PARTIAL critical - test/items.test.js:30 \"creates\" (passed in targeted-tests); missing: concurrent duplicate requests"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "critical PARTIAL"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 UNVERIFIED MANUAL critical - payment confirmation needs the browser journey"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "critical MANUAL"
assert_contains "$out" "unverified=1"

describe "non-critical gaps are reported, not turned into failures (no tests forced for trivial changes)"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 MET GAP - copy change only; diff src/footer.tsx:8
- AC2 MET COVERED - test/items.test.js:12 \"creates an item\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "PASS"
assert_contains "$out" "gap:1"
assert_eq "$code" "0" "exit code"

describe "failures, skipped checks and missing tests stay apart"
check "VERDICT: PASS
Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test
[FAIL] typecheck (exit 2, 4s) - npx tsc --noEmit
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "FAIL" "a [FAIL] line"
assert_contains "$out" "report: ADJUSTED (PASS -> FAIL)"
assert_contains "$out" "checks=pass:1 fail:1 skip:0 timeout:0"
check "VERDICT: PASS
Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test
[SKIP] lint - not installed: eslint (exit 127; the check did not run)
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)
- AC2 MET GAP - no test; diff src/a.js:3"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "a skipped check"
assert_contains "$out" "checks=pass:1 fail:0 skip:1 timeout:0"
assert_contains "$out" "gap:1" "the missing test is a gap"
assert_contains "$out" "skipped, blocked or not run"
check "VERDICT: PASS
Checks:
[TIMEOUT] e2e (after 540s) - npx playwright test
Acceptance criteria:
- AC1 MET COVERED - e2e/a.spec.ts:3 \"x\" (passed in e2e)"
assert_eq "$(kv verdict "$out")" "FAIL" "a timeout"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 NOT MET - returns 500 instead of 409 (targeted-tests log line 40)"
assert_eq "$(kv verdict "$out")" "FAIL" "a criterion NOT MET"
check "VERDICT: PASS
Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test
Not run: full suite - targeted tests only at this level? no: skipped to save time
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "a check listed as not run"

describe "a check the sandbox refused is never a pass and never a code failure"
check "VERDICT: PASS
Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test
[BLOCKED] typecheck (exit 2, 1s) - npx tsc --noEmit
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "claimed PASS with a blocked check"
assert_contains "$out" "blocked:1"
assert_contains "$out" "fail:0" "not counted as a failure"
check "VERDICT: PASS
Checks:
[BLOCKED] targeted-tests (exit 1, 1s) - npm test
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "a test whose check was blocked does not count as passed"

describe "a test counts only if its check printed [PASS] in this run"
check "VERDICT: PASS
Checks:
[PASS] targeted-tests (exit 0, 2s) - npm test
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in integration-tests)"
assert_eq "$(kv verdict "$out")" "INCOMPLETE"
assert_contains "$out" "cites integration-tests, which did not print [PASS]"

describe "a verdict is never upgraded, and a malformed report is not PASS"
check "VERDICT: FAIL
$CHECKS
Acceptance criteria:
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "FAIL" "claimed FAIL stays FAIL"
check "$CHECKS
- AC1 MET COVERED - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "no VERDICT line"
check "VERDICT: PASS
$CHECKS"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "no acceptance criteria"
check "VERDICT: PASS
$CHECKS
Acceptance criteria:
- AC1 MET - test/a.test.js:3 \"x\" (passed in targeted-tests)"
assert_eq "$(kv verdict "$out")" "PASS" "coverage assessment off: criteria without a class"
assert_contains "$out" "unassessed:1"

describe "save keeps the report outside the repository; validate reads it back"
out=$(cd "$R" && printf 'VERDICT: PASS\n%s\nAcceptance criteria:\n- AC1 MET COVERED - t:1 "x" (passed in targeted-tests)\n' "$CHECKS" | bash "$CC" save)
saved=$(printf '%s\n' "$out" | sed -n 's/^saved: //p')
assert_file "$saved"
case "$saved" in "$R"/*) fail "report saved inside the repository" ;; *) pass ;; esac
assert_eq "$(git -C "$R" status --porcelain)" "" "repository untouched"
assert_eq "$(kv verdict "$(cd "$R" && bash "$CC" validate)")" "PASS" "validate without a file uses the saved report"
(cd "$TEST_TMP" && mkdir -p nogit && cd nogit && bash "$CC" validate >/dev/null 2>&1)
assert_eq "$?" "2" "no saved report"
(bash "$CC" bogus >/dev/null 2>&1)
assert_eq "$?" "2" "usage"

describe "config: COVERAGE_ASSESSMENT is on by default, per-project off, and never changes the route"
route() { (cd "$R" && bash "$SCRIPTS/route.sh" "$@"); }
args="--files 3 --modules 1 --uncertainty low --tests partial"
on=$(route $args)
assert_eq "$(kv coverage_assessment "$on")" "on"
mkdir -p "$R/.claude/ticket-dev"
printf 'COVERAGE_ASSESSMENT=off\n' >"$R/.claude/ticket-dev/routing.conf"
off=$(route $args)
assert_eq "$(kv coverage_assessment "$off")" "off"
assert_eq "$(kv route "$off")" "$(kv route "$on")" "same route"
assert_eq "$(kv model "$off")" "$(kv model "$on")" "same model"
assert_eq "$(kv verification "$off")" "$(kv verification "$on")" "same verification level"
assert_contains "$(route --print-config)" "COVERAGE_ASSESSMENT=off"
rm -f "$R/.claude/ticket-dev/routing.conf"

describe "the contract, agents and report carry the assessment"
REF="$SKILL/references/coverage-assessment.md"
assert_file "$REF"
assert_contains "$(cat "$SKILL/SKILL.md")" "references/coverage-assessment.md" "linked from SKILL.md"
assert_contains "$(cat "$SKILL/SKILL.md")" "<coverage-check> validate" "orchestrator re-validates"
assert_contains "$(cat "$SKILL/SKILL.md")" "Coverage: N criteria" "report section"
assert_contains "$(cat "$SKILL/SKILL.md")" "Review checklist:" "checklist kept"
assert_contains "$(cat "$SKILL/references/implementation-contract.md")" "Coverage assessment:" "standard form"
assert_contains "$(cat "$SKILL/references/implementation-contract.md")" "- Coverage: AC1" "compact form"
assert_contains "$(cat "$REF")" "Never invent a test path" "grounding"
assert_contains "$(cat "$REF")" "not behavior-bearing" "no tests for trivial changes"
assert_contains "$(cat "$REF")" "never changes the routing inputs" "no complexity inflation"
for c in "Invalid payload" "Unauthorized" "Duplicate record" "Empty state" "rollback"; do
	assert_contains "$(tr '[:upper:]' '[:lower:]' <"$REF")" "$(printf '%s' "$c" | tr '[:upper:]' '[:lower:]')" "risk candidate: $c"
done
V="$AGENTS/ticket-dev-verifier.md"
for c in COVERED PARTIAL GAP MANUAL "coverage-check> save" "A missing test is a GAP, not a failure"; do
	assert_contains "$(cat "$V")" "$c" "verifier: $c"
done
I="$AGENTS/ticket-dev-implementer.md"
assert_contains "$(cat "$I")" "No new testing dependency" "implementer: no new test deps"
assert_contains "$(cat "$I")" "Coverage not added:" "implementer: reports untestable cases"
assert_contains "$(cat "$I")" "STATUS: ESCALATE\` and name the case" "implementer: escalates essential gaps"
assert_contains "$(cat "$AGENTS/ticket-dev-explorer.md")" "Per behavior the ticket changes" "explorer finds existing tests"

describe "the verifier's report format in the agent passes the checker"
sample=$(awk '/^```$/ && f { exit } f; /^VERDICT: PASS \| FAIL \| INCOMPLETE$/ { f = 1; print "VERDICT: INCOMPLETE" }' "$V" |
	sed 's/^<status lines.*$/[PASS] targeted-tests (exit 0, 1s) - npm test/')
check "$sample"
assert_eq "$(kv verdict "$out")" "INCOMPLETE" "documented sample"
assert_contains "$out" "criteria=4 met=3 not_met=0 unverified=1"
assert_contains "$out" "coverage=covered:1 partial:1 gap:1 manual:1"

finish
