#!/usr/bin/env bash
# Developer feedback: explicit records linked only to real runs of this repository
# (or explicitly unlinked), validated, deduplicated, editable and deletable, stored
# outside every repository, and analyzed conservatively. Nothing here changes the
# workflow's policy files, and nothing reaches agents unless FEEDBACK_HINTS=on.
. "$(dirname "$0")/lib.sh"

FBS="$SCRIPTS/feedback.sh"
R="$TEST_TMP/app"
new_repo "$R"
fb() { (cd "$R" && bash "$FBS" "$@"); }
STATE="$HOME/.local/state/ticket-dev"
newrun() { # route model -> run id of a finished run
	_r=$(cd "$R" && bash "$SCRIPTS/benchmark.sh" start --enabled on --session "s$RANDOM" | sed 's/^run=//')
	(cd "$R" && bash "$SCRIPTS/route.sh" ${1:-} --ticket x >/dev/null)
	(cd "$R" && bash "$SCRIPTS/benchmark.sh" stop DONE "ticket=T-$_r" >/dev/null)
	echo "$_r"
}
POLICY_SUM=$(cat "$SKILL/routing.conf" "$SKILL/SKILL.md" "$AGENTS"/ticket-dev-*.md | cksum)
STD="--files 4 --modules 2 --uncertainty low --tests good"

describe "add: linked to a real run of this repository"
r1=$(newrun "$STD")
out=$(fb add --run "$r1" --category missing-edge-case --severity medium --note 'Duplicate submissions were not tested' --ac AC2)
assert_eq "$?" "0" "exit code"
id1=$(kv feedback_id "$out")
assert_contains "$id1" "fb-"
assert_contains "$out" "route standard (sonnet)" "run context copied from the run record"
f1=$(find "$STATE/feedback" -name "$id1.json")
assert_file "$f1"
for k in '"run_id":"'"$r1"'"' '"link":"linked"' '"category":"missing-edge-case"' '"severity":"medium"' '"status":"open"' '"source":"developer"' '"ac":"AC2"' '"created_at":"20'; do
	assert_contains "$(cat "$f1")" "$k"
done
case "$(ls -ld "$f1" | cut -c1-10)" in -rw-------) pass ;; *) fail "record mode" ;; esac
assert_eq "$(git -C "$R" status --porcelain)" "" "nothing in the repository"
assert_contains "$(cd "$R" && bash "$SCRIPTS/benchmark.sh" report)" "Human corrections recorded: 1 in 1 run(s)" "benchmark counts it once"

describe "add: unlinked must be explicit; unknown or foreign runs are refused"
out=$(fb add --category test-gap 2>&1); assert_eq "$?" "2" "no run and no --unlinked"
assert_contains "$out" "needs --run ID"
out=$(fb add --run 20990101T000000Z-00001 --category test-gap 2>&1); assert_eq "$?" "2" "unknown run"
assert_contains "$out" "no recorded run"
O="$TEST_TMP/other"; new_repo "$O"
ro=$(cd "$O" && bash "$SCRIPTS/benchmark.sh" start --enabled on --session o | sed 's/^run=//')
out=$(fb add --run "$ro" --category test-gap 2>&1); assert_eq "$?" "2" "run of another repository"
assert_contains "$out" "belongs to repository other-"
out=$(fb add --run "$r1" --unlinked --category test-gap 2>&1); assert_eq "$?" "2" "both"
out=$(fb add --unlinked --category overengineering --severity low --note 'Added an unused helper' --file src/util/helpers.ts)
assert_eq "$?" "0"
id2=$(kv feedback_id "$out")
assert_contains "$(fb show "$id2")" '"link":"unlinked"'
assert_contains "$(fb show "$id2")" '"run_id":""' "never an invented run id"

describe "validation: categories, severities, notes, paths"
for bad in "--category bogus" "--category test-gap --severity critical" "--category test-gap --ac 2" "--category test-gap --file /etc/passwd" \
	"--category test-gap --file ../x" "--category test-gap --correction maybe" "--category test-gap --source bot"; do
	(cd "$R" && bash "$FBS" add --unlinked $bad >/dev/null 2>&1) && fail "accepted: $bad" || pass
done
out=$(fb add --unlinked --category other --note 'token ghp_abcdefghijklmnopqrstuvwxyz0123456789AB leaked' 2>&1)
assert_eq "$?" "2" "credential in the note"
assert_not_contains "$out" "ghp_abc" "the secret is not echoed"
out=$(fb add --unlinked --category other --note "$(printf 'line one\nline two')" 2>&1); assert_eq "$?" "2" "multi-line note"
out=$(fb add --unlinked --category other --note "$(printf '%0300d' 0)" 2>&1); assert_eq "$?" "2" "over 280 characters"
out=$(fb add --unlinked --category other --note '@@ -1,3 +1,4 @@' 2>&1); assert_eq "$?" "2" "a diff"
out=$(fb add --unlinked --category other --note 'He said "use the old API" \ really')
assert_contains "$(fb show "$(kv feedback_id "$out")")" "He said 'use the old API'  really" "quotes and backslashes cannot break the record"

describe "duplicates are refused; the same issue on another run is not a duplicate"
out=$(fb add --run "$r1" --category missing-edge-case --severity medium --note 'duplicate  submissions were NOT tested' --ac AC2)
assert_eq "$?" "1" "same run, category, criterion and note"
assert_contains "$out" "already recorded as $id1"
r2=$(newrun "$STD")
fb add --run "$r2" --category missing-edge-case --note 'Duplicate submissions were not tested' --ac AC2 >/dev/null
assert_eq "$?" "0" "another ticket"

describe "update and delete"
out=$(fb update "$id1" --status resolved --correction yes --verified yes --severity high)
assert_contains "$out" "status=resolved correction=yes verified=yes"
assert_contains "$(fb show "$id1")" '"severity":"high"'
assert_contains "$(fb show "$id1")" '"run_id":"'"$r1"'"' "link kept"
(cd "$R" && bash "$FBS" update "$id1" --status gone >/dev/null 2>&1) && fail "invalid status" || pass
(cd "$R" && bash "$FBS" update fb-nope --status resolved >/dev/null 2>&1) && fail "unknown id" || pass
assert_contains "$(fb delete "$id2")" "deleted=$id2"
assert_eq "$(find "$STATE/feedback" -name "$id2.json" | wc -l | tr -d ' ')" "0" "file removed"

describe "persistence across sessions and worktrees; concurrent writers"
git -C "$R" worktree add -q "$TEST_TMP/wt" -b wt 2>/dev/null
assert_contains "$(cd "$TEST_TMP/wt" && bash "$FBS" list)" "$id1" "a worktree sees the repository's feedback"
for i in 1 2 3 4 5 6 7 8; do
	(cd "$R" && bash "$FBS" add --unlinked --category other --note "parallel note $i" >/dev/null) &
	(cd "$TEST_TMP/wt" && bash "$FBS" add --unlinked --category other --note "worktree note $i" >/dev/null) &
done
wait
assert_eq "$(fb list | grep -c 'parallel note\|worktree note' | tr -d ' ')" "16" "every concurrent record kept"
for i in 1 2 3; do (cd "$R" && bash "$FBS" add --unlinked --category other --note "same race" >/dev/null 2>&1) & done
wait
assert_eq "$(fb list | grep -c 'same race' | tr -d ' ')" "1" "a duplicate race keeps one"
find "$STATE/feedback" -name '*.tmp.*' -o -name '.lock' | grep -q . && fail "temp or lock files left behind" || pass

describe "report: counts from records; recurrence needs three different tickets"
r3=$(newrun "--files 1 --modules 1 --uncertainty none --tests good")
fb add --run "$r1" --category test-gap --note 'no test for the empty cart' >/dev/null
fb add --run "$r1" --category test-gap --note 'no test for the full cart' >/dev/null
fb add --run "$r1" --category test-gap --note 'no test for the coupon' >/dev/null
rep=$(fb report)
assert_contains "$rep" "missing-edge-case: 2 / 2"
assert_contains "$rep" "test-gap: 3 / 1"
assert_contains "$rep" "test-gap has 3 entries on only 1 ticket(s); repeated reports on one ticket are not recurrence"
assert_contains "$rep" "- none yet" "nothing reaches three tickets yet"
fb add --run "$r3" --category missing-edge-case --note 'negative quantity accepted' >/dev/null
rep=$(fb report)
assert_contains "$rep" "* missing-edge-case"
assert_contains "$rep" "Evidence: 3 entries on 3 tickets"
assert_contains "$rep" "$r1"
assert_contains "$rep" "$r3"
assert_contains "$rep" "Routes (model):"
assert_contains "$rep" "light(haiku)"
assert_contains "$rep" "references/coverage-assessment.md" "suggestion"
assert_contains "$rep" "Expected benefit:"
assert_contains "$rep" "Possible downside:"
assert_contains "$rep" "Approval: required"
assert_contains "$rep" "not a defect rate"
assert_contains "$rep" "Completed tickets with feedback: 3 of 3 completed runs recorded"
assert_contains "$rep" "Corrections you made: 1 (verified 1, unresolved 0)"
for i in 1 2 3 4; do fb add --unlinked --category security-gap --note "unlinked security $i" >/dev/null; done
assert_not_contains "$(fb report)" "* security-gap" "unlinked reports never make a category recurring"
assert_contains "$(TICKET_DEV_FEEDBACK_RECURRING=1 fb report)" "* test-gap" "threshold is configurable"
assert_contains "$(fb report --days 0)" "No feedback recorded." "time window"
assert_contains "$(cd "$O" && bash "$FBS" report)" "No feedback recorded" "other repositories are separate"
assert_contains "$(fb report --all)" "Feedback Report: app-" "all repositories, grouped"

describe "advisory only: no policy file changes, nothing in agents' context by default"
assert_eq "$(cat "$SKILL/routing.conf" "$SKILL/SKILL.md" "$AGENTS"/ticket-dev-*.md | cksum)" "$POLICY_SUM" "policy files untouched"
out=$(cd "$R" && bash "$SCRIPTS/preflight.sh" --session p1)
assert_not_contains "$out" "feedback hint: missing-edge-case" "hints off by default"
mkdir -p "$R/.claude/ticket-dev" && printf 'FEEDBACK_HINTS=on\n' >"$R/.claude/ticket-dev/routing.conf"
out=$(cd "$R" && bash "$SCRIPTS/preflight.sh" --session p2)
assert_contains "$out" "feedback hint: missing-edge-case reported on 3 tickets in this repository"
assert_not_contains "$out" "negative quantity" "never the notes"
assert_eq "$(printf '%s\n' "$out" | grep -c "^feedback hint: " | tr -d ' ')" "1" "only recurring categories, at most three"
rm -f "$R/.claude/ticket-dev/routing.conf"
G="$SCRIPTS/guard.sh"
for m in implement verify browser; do
	bash "$G" "$m" --command "bash /x/feedback.sh add --unlinked --category other" 2>/dev/null && fail "$m wrote feedback" || pass
done
assert_contains "$(cat "$SKILL/SKILL.md")" "Never ask for feedback" "no mandatory questionnaire"
assert_contains "$(cat "$SKILL/SKILL.md")" "never attach feedback to another run"

finish
