#!/usr/bin/env bash
# Execution isolation support. These are MOCKED tests: a stub Claude Code binary for
# the version, a minimal PATH without bubblewrap/socat, and simulated sandbox evidence
# (a read-only HOME, a localhost proxy). They check the readiness report, strict-mode
# refusal, the per-checkout temp dir, sandbox refusals in run-check, and that nothing
# here writes settings or touches other worktrees. They do NOT prove OS enforcement:
# that is tests/live.sh with TICKET_DEV_LIVE_SANDBOX=1.
. "$(dirname "$0")/lib.sh"

IC="$SCRIPTS/isolation-check.sh"
R="$TEST_TMP/app"
new_repo "$R"
ic() { (cd "$R" && bash "$IC" "$@"); }
EXAMPLE="$REPO/examples/project-config/sandbox.settings.json"
BIN="$TEST_TMP/bin"
mkdir -p "$BIN"
printf '#!/bin/sh\necho "2.1.319 (Claude Code)"\n' >"$BIN/claude-new"
printf '#!/bin/sh\necho "2.1.300 (Claude Code)"\n' >"$BIN/claude-old"
printf '#!/bin/sh\nexit 0\n' >"$BIN/bwrap"
printf '#!/bin/sh\nexit 0\n' >"$BIN/socat"
chmod +x "$BIN"/*
# A PATH with the basic tools but without bubblewrap and socat.
MIN="$TEST_TMP/minbin"
mkdir -p "$MIN"
for t in bash sh git sed grep awk cat cut head tail tr uname ps jq dirname basename wc sort date cksum mkdir pwd find id env printf ls rm mv; do
	p=$(command -v "$t" 2>/dev/null) && ln -s "$p" "$MIN/$t"
done
with_deps() { PATH="$BIN:$MIN" "$@"; }
no_deps() { PATH="$MIN" "$@"; }

describe "readiness: defaults are reported as configuration, never as active"
out=$(ic)
assert_eq "$?" "0" "exit code"
assert_contains "$out" "mode=standard"
assert_contains "$out" "configured=sandbox.enabled=unset"
assert_contains "$out" "observed_sandbox=no"
assert_contains "$out" "isolation=standard"
assert_contains "$(ic --summary)" "isolation: mode=standard"
before=$(ls -la "$HOME" "$R/.claude" 2>&1; git -C "$R" status --porcelain)
FP=$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$R")
ic >/dev/null
TICKET_DEV_ISOLATION=strict ic >/dev/null
assert_eq "$(ls -la "$HOME" "$R/.claude" 2>&1; git -C "$R" status --porcelain)" "$before" "the check writes nothing in HOME or the project"
assert_eq "$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$R")" "$FP" "repository unchanged"

describe "readiness: the example strict settings are recognized per file, with precedence"
mkdir -p "$R/.claude"
cp "$EXAMPLE" "$R/.claude/settings.local.json"
out=$(ic)
assert_contains "$out" "sandbox.enabled=true ($R/.claude/settings.local.json)"
assert_contains "$out" "allowUnsandboxedCommands=false"
assert_contains "$out" "failIfUnavailable=true"
assert_contains "$out" "blockWritesOutsideWorkingDirectories=true"
assert_contains "$out" "configured_allow_write=~/.local/state/ticket-dev"
mkdir -p "$HOME/.claude"
printf '{"sandbox":{"enabled":false}}\n' >"$HOME/.claude/settings.json"
assert_contains "$(ic)" "sandbox.enabled=true ($R/.claude/settings.local.json)" "project local beats user"
printf '{"sandbox":{"enabled":false}}\n' >"$R/.claude/settings.local.json"
printf '{"sandbox":{"enabled":true}}\n' >"$HOME/.claude/settings.json"
assert_contains "$(ic)" "sandbox.enabled=false ($R/.claude/settings.local.json)" "user does not override project local"
printf '{"permissions":{"blockWritesOutsideWorkingDirectories":true}}\n' >"$HOME/.claude/settings.json"
assert_contains "$(ic)" "blockWritesOutsideWorkingDirectories=true ($HOME/.claude/settings.json)" "true in any file applies"
rm -f "$HOME/.claude/settings.json"
assert_contains "$(TICKET_DEV_ISO_NO_JQ=1 ic)" "configured=unknown (jq is not installed" "no jq: unknown, not guessed"

describe "readiness: missing Linux prerequisites are named"
if [ "$(uname -s)" = Linux ]; then
	out=$(cd "$R" && no_deps bash "$IC")
	assert_contains "$out" "bwrap=missing"
	assert_contains "$out" "socat=missing"
	assert_contains "$out" "sandbox_can_start=no: bwrap, socat"
	out=$(cd "$R" && with_deps bash "$IC")
	assert_contains "$out" "bwrap=$BIN/bwrap"
	assert_contains "$out" "socat=$BIN/socat"
else
	echo "  (skipped: Linux prerequisites on $(uname -s))"
fi

describe "strict mode refuses unless the sandbox is observed and strictly configured"
cp "$EXAMPLE" "$R/.claude/settings.local.json"
out=$(cd "$R" && TICKET_DEV_ISOLATION=strict CLAUDE_CODE_EXECPATH="$BIN/claude-new" with_deps bash "$IC")
assert_eq "$?" "3" "not observed: BLOCKED"
assert_contains "$out" "isolation=BLOCKED"
assert_contains "$out" "no sandbox observed in this process"
# Simulated sandbox: HOME read-only while the checkout is writable, traffic via a localhost proxy.
RO="$TEST_TMP/rohome"
mkdir -p "$RO/.claude"
chmod 555 "$RO"
if [ -w "$RO" ]; then
	echo "  (skipped: running as root, a read-only HOME cannot be simulated)"
else
	sim() { (cd "$R" && HOME="$RO" HTTPS_PROXY=http://localhost:3128 TICKET_DEV_ISOLATION=strict CLAUDE_CODE_EXECPATH="$BIN/$1" with_deps bash "$IC"); }
	out=$(sim claude-new)
	assert_eq "$?" "0" "observed and strictly configured"
	assert_contains "$out" "observed_sandbox=yes (home is not writable while the checkout is; outbound traffic goes through a localhost proxy)"
	assert_contains "$out" "isolation=ok (strict)"
	assert_contains "$out" "benchmark_history=not writable" "benchmark history needs allowWrite"
	out=$(sim claude-old)
	assert_eq "$?" "3" "too old for blockWritesOutsideWorkingDirectories"
	assert_contains "$out" "older than 2.1.314"
	printf '{"sandbox":{"enabled":true,"allowUnsandboxedCommands":true,"failIfUnavailable":true},"permissions":{"blockWritesOutsideWorkingDirectories":true}}\n' >"$R/.claude/settings.local.json"
	out=$(sim claude-new)
	assert_eq "$?" "3" "unsandboxed retries allowed"
	assert_contains "$out" "allowUnsandboxedCommands is not false"
	cp "$EXAMPLE" "$R/.claude/settings.local.json"
	out=$(cd "$R" && HOME="$RO" HTTPS_PROXY=http://localhost:3128 TICKET_DEV_ISOLATION=strict CLAUDE_CODE_EXECPATH="$BIN/claude-new" no_deps bash "$IC")
	assert_eq "$?" "3" "prerequisites missing"
	assert_contains "$out" "missing: bwrap, socat"
fi
chmod 755 "$RO"
mkdir -p "$R/.claude/ticket-dev"
printf 'ISOLATION=strict\n' >"$R/.claude/ticket-dev/routing.conf"
assert_contains "$(ic --summary)" "mode=strict" "per-project strict mode"
assert_contains "$(cd "$R" && bash "$SCRIPTS/route.sh" --print-config)" "ISOLATION=strict"
printf 'ISOLATION=lax\n' >"$R/.claude/ticket-dev/routing.conf"
assert_contains "$(cd "$R" && bash "$SCRIPTS/route.sh" --print-config)" "ignored invalid ISOLATION=lax"
rm -f "$R/.claude/ticket-dev/routing.conf"

describe "preflight shows isolation and records it on the benchmark run, never failing"
out=$(cd "$R" && TICKET_DEV_ISOLATION=strict bash "$SCRIPTS/preflight.sh" --session iso-s)
assert_eq "$?" "0" "preflight exit code"
assert_contains "$out" "isolation: mode=strict"
assert_contains "$out" "run isolation-check.sh through the Bash tool before editing"
run=$(printf '%s\n' "$out" | sed -n 's/^benchmark: run=\([^ ]*\).*/\1/p')
assert_contains "$(cat "$(find "$HOME/.local/state/ticket-dev" -name "$run.jsonl")")" '"isolation":"strict"'

describe "the ticket temp dir lives in each checkout's own git dir, never in the working tree"
unset TICKET_DEV_TMP_BASE
t=$(bash "$SCRIPTS/ticket-env.sh" "$R" | sed -n 's/^tmp=//p')
case "$t" in "$(cd "$R/.git" && pwd -P)"/ticket-dev/?*) pass ;; *) fail "tmp not in the git dir: $t" ;; esac
assert_eq "$(git -C "$R" status --porcelain --untracked-files=all | grep -c ticket-dev | tr -d ' ')" "0" "invisible to git status"
git -C "$R" worktree add -q "$TEST_TMP/wt" -b wt 2>/dev/null
tw=$(bash "$SCRIPTS/ticket-env.sh" "$TEST_TMP/wt" | sed -n 's/^tmp=//p')
case "$tw" in */.git/worktrees/wt/ticket-dev/?*) pass ;; *) fail "linked worktree tmp: $tw" ;; esac
[ "$t" != "$tw" ] && pass || fail "two checkouts share a temp dir"
FPW=$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$TEST_TMP/wt")
(cd "$R" && bash "$SCRIPTS/preflight.sh" --session other >/dev/null && bash "$SCRIPTS/run-check.sh" t -- true >/dev/null && bash "$IC" >/dev/null)
assert_eq "$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$TEST_TMP/wt")" "$FPW" "work in one checkout leaves the other worktree untouched"
G="$SCRIPTS/guard.sh"
bash "$G" verify --command "npm test > $t/out.log 2>&1" && pass || fail "verifier redirect into its git-dir scratch"
bash "$G" verify --command "mkdir -p $tw/baseline" && pass || fail "verifier mkdir in a worktree's scratch"
bash "$G" verify --command "echo x > $R/.git/config" 2>/dev/null && fail "verifier wrote .git/config" || pass
bash "$G" verify --command "echo x > $t/../../config" 2>/dev/null && fail "verifier escaped with .." || pass
bash "$G" verify --command "mkdir -p $R/.git/hooks/x" 2>/dev/null && fail "verifier created a git hooks dir" || pass
export TICKET_DEV_TMP_BASE="$TEST_TMP/tmpbase"

describe "run-check: a sandbox refusal is BLOCKED, not a code failure; outside the sandbox nothing changes"
refuse='echo "touch: cannot touch /home/x/out: Read-only file system" >&2; exit 1'
out=$(cd "$R" && bash "$SCRIPTS/run-check.sh" build -- "$refuse")
assert_eq "$?" "1" "no sandbox evidence: still a FAIL"
assert_contains "$out" "[FAIL] build"
chmod 555 "$RO"
if [ -w "$RO" ]; then
	echo "  (skipped: running as root)"
else
	out=$(cd "$R" && HOME="$RO" bash "$SCRIPTS/run-check.sh" build -- "$refuse")
	assert_eq "$?" "5" "inside the sandbox: BLOCKED"
	assert_contains "$out" "[BLOCKED] build"
	assert_contains "$out" "not a code failure"
	assert_contains "$out" "Read-only file system"
	out=$(cd "$R" && HOME="$RO" bash "$SCRIPTS/run-check.sh" unit -- 'echo "expected 2, got 3"; exit 1')
	assert_eq "$?" "1" "an ordinary test failure in the sandbox stays FAIL"
	out=$(cd "$R" && HOME="$RO" bash "$SCRIPTS/run-check.sh" unit -- true)
	assert_eq "$?" "0" "a passing check stays PASS"
fi
chmod 755 "$RO"
out=$(cd "$R" && HTTPS_PROXY=http://localhost:3128 bash "$SCRIPTS/run-check.sh" deps -- 'echo "npm ERR! getaddrinfo ENOTFOUND registry.npmjs.org"; exit 1')
assert_eq "$?" "5" "network refused through the sandbox proxy"

describe "the example settings stay strict and never bypass anything"
assert_eq "$(jq -r '.sandbox.enabled, .sandbox.allowUnsandboxedCommands, .sandbox.failIfUnavailable, .permissions.blockWritesOutsideWorkingDirectories' "$EXAMPLE" | tr '\n' ' ')" "true false true true " "strict keys"
assert_eq "$(jq -r '.sandbox.network.allowedDomains | length' "$EXAMPLE")" "0" "no network allowed by default"
assert_eq "$(jq -r '.sandbox.filesystem.allowWrite | join(",")' "$EXAMPLE")" "~/.local/state/ticket-dev" "only the benchmark history is added"
assert_not_contains "$(cat "$EXAMPLE")" "bypassPermissions"
assert_not_contains "$(cat "$EXAMPLE")" "excludedCommands" "nothing runs outside the sandbox by default"
assert_not_contains "$(cat "$EXAMPLE")" ".git" "no blanket access to git metadata"
for f in "$SKILL/SKILL.md" "$AGENTS"/ticket-dev-*.md "$SKILL"/references/*.md; do
	grep -qE 'dangerouslyDisableSandbox: *true|--dangerously-skip-permissions|bypassPermissions' "$f" && fail "$f suggests a bypass" || pass
done

describe "the workflow stops on refusals instead of working around them"
SK="$SKILL/SKILL.md"
assert_contains "$(cat "$SK")" "never retry it unsandboxed or with broader access" "orchestrator"
assert_contains "$(cat "$SK")" "isolation=BLOCKED" "strict gate"
assert_contains "$(cat "$SK")" "approval=required" "approval gates kept"
assert_contains "$(cat "$AGENTS/ticket-dev-implementer.md")" "Never retry with the sandbox disabled" "implementer"
assert_contains "$(cat "$AGENTS/ticket-dev-verifier.md")" "never call it a failure of the code" "verifier"
assert_contains "$(cat "$SKILL/references/worktree-handoff.md")" "never retry it unsandboxed" "worktree handoff"

finish
