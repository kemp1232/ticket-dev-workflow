#!/usr/bin/env bash
# The CI workflow runs the offline checks and nothing else: triggers, read-only
# permissions, pinned actions, no secrets, no live tests or GitHub writes, and a real
# failure fails it. The run steps are extracted from ci.yml and executed on fixtures.
. "$(dirname "$0")/lib.sh"

cd "$TEST_TMP" || exit 1
CI="$REPO/.github/workflows/ci.yml"
assert_file "$CI"
yml=$(grep -v '^[[:space:]]*#' "$CI")
# step NAME: the shell code of that step (block or one-line run)
step() {
	awk -v name="$1" '
		/^      - name: / { on = ($0 == "      - name: " name); code = 0; next }
		on && /^        run: \|$/ { code = 1; next }
		on && /^        run: / { sub(/^        run: /, ""); print; next }
		on && code { sub(/^          /, ""); print }' "$CI"
}
# As GitHub runs `shell: bash`.
run_step() { step "$1" >"$TEST_TMP/step.sh"; (cd "$2" && bash --noprofile --norc -eo pipefail "$TEST_TMP/step.sh" 2>&1); }

describe "triggers, permissions and pinning"
assert_contains "$yml" "  pull_request:
    branches: [main]"
assert_contains "$yml" "  push:
    branches: [main]"
assert_contains "$yml" "  workflow_dispatch:"
assert_contains "$yml" "permissions:
  contents: read"
assert_contains "$yml" "persist-credentials: false"
assert_not_contains "$yml" "pull_request_target"
assert_not_contains "$yml" "write" "no write permission"
assert_eq "$(printf '%s\n' "$yml" | grep 'uses:' | grep -cvE 'uses: [^ ]+@[0-9a-f]{40}( |$)')" "0" "actions pinned to a commit"

describe "offline: no secrets, no live tests, no model or GitHub calls, no masked failures"
for w in 'secrets.' 'github.token' 'TICKET_DEV_LIVE' 'live.sh' 'codex' 'claude' 'playwright' 'gh pr' 'git push' '|| true' 'continue-on-error'; do
	assert_not_contains "$yml" "$w" "ci.yml"
done
assert_eq "$(step "Offline test suite")" "bash tests/run.sh" "the existing runner"
assert_not_contains "$(cat "$REPO/tests/run.sh")" "live.sh" "run.sh never runs the live integrations"

describe "a failing test file fails the step"
F="$TEST_TMP/fix"
mkdir -p "$F/tests"
cp "$REPO/tests/run.sh" "$F/tests/run.sh"
printf 'exit 0\n' >"$F/tests/test_ok.sh"
printf 'exit 0\n' >"$F/tests/smoke.sh"
out=$(run_step "Offline test suite" "$F")
assert_eq "$?" "0" "all pass"
printf 'exit 1\n' >"$F/tests/test_bad.sh"
out=$(run_step "Offline test suite" "$F")
assert_eq "$?" "1" "one failure"
assert_contains "$out" "FAILED: test_bad.sh"

describe "shell syntax: tracked scripts, paths with spaces, never executed"
G="$TEST_TMP/syntax"
new_repo "$G"
mkdir -p "$G/a dir"
printf 'touch "%s/executed"\n' "$TEST_TMP" >"$G/a dir/good one.sh"
git -C "$G" add -A
out=$(run_step "Shell syntax" "$G")
assert_eq "$?" "0" "valid scripts"
assert_contains "$out" "1 tracked shell scripts checked"
assert_no_file "$TEST_TMP/executed" "the script was not run"
printf 'if true; then\n' >"$G/a dir/bad one.sh"
git -C "$G" add -A
printf 'exit 0\n' >"$G/z.sh" && git -C "$G" add z.sh # a later valid file must not hide it
out=$(run_step "Shell syntax" "$G")
assert_eq "$?" "1" "a syntax error fails the step"
assert_contains "$out" "a dir/bad one.sh"
git -C "$G" rm -rqf . && out=$(run_step "Shell syntax" "$G")
assert_eq "$?" "1" "finding no scripts is a failure, not a pass"

finish
