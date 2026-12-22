#!/usr/bin/env bash
# Runtime compatibility (isolation-check.sh --runtime): installed tool versions, the
# options ticket-dev relies on, agent definitions and hooks, an offline guard self-test,
# PASS/WARN/BLOCKED/SKIP semantics, no network unless --online, and the preflight line
# and benchmark event. Plus worktree interruption and resumption. MOCKED: claude, codex,
# gh, playwright-cli and node are stubs whose versions and help texts are chosen per
# case; git is real. No model calls, no network.
. "$(dirname "$0")/lib.sh"

IC="$SCRIPTS/isolation-check.sh"
TCC=$(sed -n 's/^TESTED_CLAUDE_CODE=//p' "$IC")
TCX=$(sed -n 's/^TESTED_CODEX=//p' "$IC")
BIN="$TEST_TMP/bin"
mkdir -p "$BIN"
LOG="$TEST_TMP/stub.log"
: >"$LOG"

# stub NAME BODY: an executable stub that logs its arguments.
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >>"%s"\n%s\n' "$1" "$LOG" "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub claude 'case "$1" in --version) echo "${STUB_CLAUDE_V:?} (Claude Code)" ;; esac'
stub codex 'case "$*" in
--version) echo "codex-cli ${STUB_CODEX_V:-0.174.0}" ;;
"exec review --help") [ -n "${STUB_CODEX_OLD:-}" ] || echo "  --commit <SHA>"; echo "  --uncommitted" ;;
"exec --help") echo "  -o, --output-last-message <FILE>"; echo "  --ephemeral"; echo "  --ignore-user-config"; [ -n "${STUB_CODEX_NOSANDBOX:-}" ] || echo "  -s, --sandbox <SANDBOX_MODE>" ;;
"login status") [ "${STUB_CODEX_LOGIN:-yes}" = yes ] && echo "Logged in using ChatGPT" || { echo "Not logged in"; exit 1; } ;;
*) echo "unexpected" >&2; exit 9 ;;
esac'
stub gh 'case "$*" in
--version) echo "gh version ${STUB_GH_V:-2.45.0} (2025-07-18)" ;;
"pr create --help") [ -n "${STUB_GH_OLD:-}" ] || echo "  -d, --draft"; echo "  -F, --body-file file  -B, --base  -H, --head" ;;
"pr list --help") echo "  --json fields  -q, --jq expression  -s, --state" ;;
"auth status"*) exit "${STUB_GH_AUTH:-0}" ;;
*) exit 9 ;;
esac'
stub playwright-cli 'case "$*" in
--version) echo "${STUB_PW_V:-0.1.23}" ;;
--help) for c in open goto snapshot screenshot click fill console requests resize close ${STUB_PW_NOVIDEO-video-start video-stop}; do echo "  $c [args]   x"; done ;;
"open --help") [ -n "${STUB_PW_OLD:-}" ] || echo "  --config   path"; echo "  --headed" ;;
"snapshot --help") echo "  --filename  save" ;;
*) exit 0 ;;
esac'
printf '#!/bin/sh\necho v26.6.0\n' >"$BIN/node-26"
printf '#!/bin/sh\necho v18.20.0\n' >"$BIN/node-18"
printf '#!/bin/sh\nexit 0\n' >"$BIN/chrome"
chmod +x "$BIN"/*
export CLAUDE_CODE_EXECPATH="$BIN/claude" TICKET_DEV_CODEX_BIN="$BIN/codex" TICKET_DEV_GH_BIN="$BIN/gh"
export TICKET_DEV_PLAYWRIGHT_CLI="$BIN/playwright-cli" TICKET_DEV_NODE_BIN="$BIN/node-26" TICKET_DEV_CHROME_CANDIDATES="$BIN/chrome"
unset TICKET_DEV_ISOLATION TICKET_DEV_RT_RCONF
export STUB_CLAUDE_V=$TCC STUB_CODEX_V=$TCX

# A project with ticket-dev installed the way install.sh does it (project scope).
R="$TEST_TMP/app"
new_repo "$R"
git -C "$R" remote add origin https://github.com/acme/app.git
mkdir -p "$R/.claude/ticket-dev"
cp -R "$REPO/.claude/agents" "$REPO/.claude/skills" "$R/.claude/"
printf '{ "dependencies": { "next": "15.0.0", "react-dom": "19.0.0" } }\n' >"$R/package.json"
git -C "$R" add -A && git -C "$R" commit -qm app
rt() { (cd "$R" && bash "$IC" --runtime "$@"); }
line() { printf '%s\n' "$1" | grep -E "^(PASS|WARN|BLOCKED|SKIP) +$2:" | head -n 1; }
setbrowser() { printf 'BROWSER_VERIFICATION=%s\n' "$1" >"$R/.claude/ticket-dev/browser.conf"; }
AG="$R/.claude/agents"
restore_agents() { rm -rf "$AG" && cp -R "$REPO/.claude/agents" "$R/.claude/"; }

describe "versions are detected from the installed tools, never invented"
setbrowser auto
out=$(rt)
assert_eq "$?" "0" "exit"
assert_contains "$out" "Claude Code: $TCC"
assert_contains "$out" "Codex CLI: $TCX"
assert_contains "$out" "Playwright CLI: 0.1.23"
assert_contains "$out" "Node.js: 26.6.0"
assert_contains "$out" "Git: $(git --version | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
assert_contains "$out" "GitHub CLI: 2.45.0"
assert_contains "$(line "$out" claude_code)" "PASS    claude_code: $TCC (tested)"
assert_contains "$(line "$out" agents)" "PASS"
assert_contains "$(line "$out" guard)" "PASS"
assert_contains "$(line "$out" playwright_cli)" "PASS"
assert_contains "$(line "$out" playwright_cli)" "open --config, snapshot --filename"
assert_contains "$(line "$out" node)" "PASS"
assert_contains "$(line "$out" browser_binary)" "PASS"
assert_contains "$(line "$out" codex)" "PASS    codex: $TCX (tested); exec review --commit"
assert_contains "$out" "Codex review: AVAILABLE, on request only (--codex-review)"
assert_contains "$out" "Browser verification: AVAILABLE (BROWSER_VERIFICATION=auto)"
assert_contains "$out" "GitHub PR handoff: AVAILABLE (auth unverified)"
assert_contains "$out" "Claude Code: SUPPORTED"
case "$(kv runtime "$out")" in PASS | WARN) pass ;; *) fail "runtime should be PASS or WARN (git's version differs per machine), got $(kv runtime "$out")" ;; esac

describe "no network during the normal check: gh auth only with --online, exit code only"
: >"$LOG"
rt >/dev/null
assert_not_contains "$(cat "$LOG")" "gh auth status" "offline by default"
assert_not_contains "$(cat "$LOG")" "codex exec review --commit" "nothing is sent to Codex"
out=$(rt --online)
assert_contains "$(cat "$LOG")" "gh auth status --hostname github.com"
assert_contains "$(line "$out" gh)" "authenticated for github.com"
out=$(STUB_GH_AUTH=1 rt --online)
assert_contains "$(line "$out" gh)" "WARN    gh:"
assert_contains "$(line "$out" gh)" "not authenticated"
assert_contains "$out" "GitHub PR handoff: UNAVAILABLE"

describe "newer versions are WARN (untested), never rejected"
out=$(STUB_CLAUDE_V=2.3.0 STUB_PW_V=0.2.5 STUB_GH_V=2.80.1 STUB_CODEX_V=0.999.0 rt)
assert_eq "$?" "0" "not BLOCKED"
assert_contains "$(line "$out" claude_code)" "WARN    claude_code: 2.3.0 (newer than tested $TCC"
assert_contains "$(line "$out" codex)" "WARN    codex: 0.999.0 (newer than tested $TCX"
assert_contains "$(line "$out" playwright_cli)" "WARN    playwright_cli: 0.2.5 (newer than tested"
assert_contains "$(line "$out" gh)" "newer than tested 2.45.0"
assert_contains "$out" "Claude Code: SUPPORTED (untested version)"

describe "unparseable versions are WARN, not PASS"
out=$(STUB_CLAUDE_V=nightly STUB_PW_V=dev rt)
assert_contains "$(line "$out" claude_code)" "WARN    claude_code: version not parseable"
assert_contains "$(line "$out" playwright_cli)" "WARN    playwright_cli: version not parseable"

describe "unsupported CLI options are reported, by capability, not by version"
out=$(STUB_CODEX_OLD=1 rt)
assert_contains "$(line "$out" codex)" "'codex exec review --commit' missing"
assert_contains "$out" "Codex review: UNAVAILABLE"
out=$(STUB_GH_OLD=1 rt)
assert_contains "$(line "$out" gh)" "missing options: --draft"
out=$(STUB_PW_OLD=1 rt)
assert_contains "$(line "$out" playwright_cli)" "WARN    playwright_cli:"
assert_contains "$(line "$out" playwright_cli)" "missing commands/options: --config"
setbrowser required
out=$(STUB_PW_OLD=1 rt)
assert_eq "$?" "3" "required browser verification without its options is BLOCKED"
assert_contains "$(line "$out" playwright_cli)" "BLOCKED"
assert_eq "$(kv runtime "$out")" "BLOCKED"
out=$(STUB_CODEX_LOGIN=no rt)
assert_contains "$(line "$out" codex)" "not logged in"

describe "missing optional tools: SKIP when not configured, WARN or BLOCKED when needed"
setbrowser off
out=$(TICKET_DEV_CODEX_BIN="$BIN/none" TICKET_DEV_PLAYWRIGHT_CLI="$BIN/none" TICKET_DEV_GH_BIN="$BIN/none" PATH=/usr/bin:/bin rt)
assert_contains "$(line "$out" codex)" "SKIP    codex: not configured and not installed"
assert_contains "$(line "$out" playwright_cli)" "SKIP    playwright_cli: BROWSER_VERIFICATION=off"
assert_contains "$(line "$out" gh)" "WARN    gh: not installed"
assert_contains "$out" "Codex CLI: none"
setbrowser auto
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$BIN/none" PATH=/usr/bin:/bin rt)
assert_contains "$(line "$out" playwright_cli)" "WARN    playwright_cli: not installed"
assert_contains "$out" "Browser verification: UNAVAILABLE"
setbrowser required
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$BIN/none" PATH=/usr/bin:/bin rt)
assert_eq "$?" "3" "required and missing"
assert_contains "$(line "$out" playwright_cli)" "BLOCKED playwright_cli: not installed"
setbrowser auto
out=$(TICKET_DEV_CHROME_CANDIDATES="$BIN/none" PLAYWRIGHT_MCP_EXECUTABLE_PATH= rt)
assert_contains "$(line "$out" browser_binary)" "WARN    browser_binary: Google Chrome not found"
printf 'CODEX_REVIEW_ROUTES=complex\n' >"$R/.claude/ticket-dev/routing.conf"
out=$(TICKET_DEV_CODEX_BIN="$BIN/none" PATH=/usr/bin:/bin rt)
assert_contains "$(line "$out" codex)" "WARN    codex: configured (CODEX_REVIEW_ROUTES=complex) but not installed"
rm -f "$R/.claude/ticket-dev/routing.conf"

describe "MP4 recording: checked only when configured; --help cannot reveal it, the version does"
rec() { printf 'BROWSER_VERIFICATION=%s\nBROWSER_RECORDING=%s\n' "$1" "$2" >"$R/.claude/ticket-dev/browser.conf"; }
assert_eq "$(line "$(rt)" recording)" "" "no line while recording is off"
rec auto on
assert_contains "$(line "$(rt)" recording)" "WARN    recording: MP4 unavailable, verification runs without it: (playwright-cli 0.1.23 cannot write MP4"
out=$(STUB_PW_V=0.1.27 rt)
assert_contains "$(line "$out" recording)" "PASS    recording: native MP4 available"
assert_contains "$(line "$out" playwright_cli)" "WARN    playwright_cli: 0.1.27 (newer than tested" "support is not the same as tested"
assert_contains "$(line "$(STUB_PW_V=0.1.27 STUB_PW_NOVIDEO= rt)" recording)" "no video-start/video-stop commands"
rec auto required
out=$(rt)
assert_eq "$?" "0" "required recording under auto: a backend ticket must still run"
assert_contains "$(line "$out" recording)" "WARN    recording: BROWSER_RECORDING=required"
rec required required
out=$(rt)
assert_eq "$?" "3" "both required"
assert_contains "$(line "$out" recording)" "BLOCKED recording:"
setbrowser auto

describe "Codex without --sandbox cannot be told to stay read-only: reported"
out=$(STUB_CODEX_NOSANDBOX=1 rt)
assert_contains "$(line "$out" codex)" "WARN    codex:"
assert_contains "$(line "$out" codex)" "not listed in help: --sandbox"

describe "older versions than tested are WARN, compared numerically"
assert_contains "$(line "$(STUB_PW_V=0.1.9 rt)" playwright_cli)" "0.1.9 (older than tested 0.1.23"
assert_contains "$(line "$(STUB_GH_V=2.5.0 rt)" gh)" "2.5.0 (older than tested 2.45.0"

describe "an unsupported Node.js version is a clear setup requirement"
out=$(TICKET_DEV_NODE_BIN="$BIN/node-18" rt)
assert_contains "$(line "$out" node)" "WARN    node: found 18.20.0; playwright-cli needs Node.js 20+"
assert_contains "$out" "Browser verification: UNAVAILABLE"
setbrowser required
out=$(TICKET_DEV_NODE_BIN="$BIN/node-18" rt)
assert_contains "$(line "$out" node)" "BLOCKED node:"
setbrowser auto

describe "Claude Code minimums follow the features the project turned on"
printf 'ISOLATION=strict\n' >"$R/.claude/ticket-dev/routing.conf"
out=$(STUB_CLAUDE_V=2.1.300 rt)
assert_eq "$?" "3" "strict on an old Claude Code"
assert_contains "$(line "$out" claude_code)" "older than 2.1.314, which ISOLATION=strict needs"
assert_contains "$out" "Claude Code: UNSUPPORTED"
printf 'EFFORT_ROUTING=on\n' >"$R/.claude/ticket-dev/routing.conf"
out=$(STUB_CLAUDE_V=2.1.200 rt)
assert_contains "$(line "$out" claude_code)" "WARN    claude_code: 2.1.200 is older than 2.1.292, which EFFORT_ROUTING=on needs"
rm -f "$R/.claude/ticket-dev/routing.conf"
out=$(CLAUDE_CODE_EXECPATH= PATH=/usr/bin:/bin rt)
assert_contains "$(line "$out" claude_code)" "WARN    claude_code: not found from this process"

describe "invalid configuration is reported"
printf 'MODEL_LIGHT=gpt-9-turbo\nLIGHT_MAX_FILES=many\n' >"$R/.claude/ticket-dev/routing.conf"
printf 'BROWSER_VERIFICATION=sometimes\n' >"$R/.claude/ticket-dev/browser.conf"
out=$(rt)
assert_contains "$(line "$out" config)" "WARN    config: routing.conf:"
assert_contains "$(line "$out" config)" "LIGHT_MAX_FILES"
assert_contains "$(line "$out" config)" "browser.conf: ignored invalid BROWSER_VERIFICATION=sometimes"
rm -f "$R/.claude/ticket-dev/routing.conf"
setbrowser auto

describe "agent definitions: frontmatter, tools, models and guard hooks"
ST0=$(git -C "$R" status --porcelain)
assert_contains "$(line "$(rt)" agents)" "PASS    agents: 4 ticket-dev agents"
sed '/bash "\$g" implement/d' "$REPO/.claude/agents/ticket-dev-implementer.md" >"$AG/ticket-dev-implementer.md"
out=$(rt)
assert_eq "$?" "3" "implementer without its guard hook"
assert_contains "$(line "$out" agents)" "ticket-dev-implementer: PreToolUse hook does not run guard.sh implement"
restore_agents
sed 's/^tools: Read, Grep, Glob, Bash$/tools: Read, Grep, Glob, Bash, Edit/' "$REPO/.claude/agents/ticket-dev-verifier.md" >"$AG/ticket-dev-verifier.md"
assert_contains "$(line "$(rt)" agents)" "ticket-dev-verifier: may edit files (Edit)"
restore_agents
sed 's/bash "\$g" explore/bash "$g" implement/' "$REPO/.claude/agents/ticket-dev-explorer.md" >"$AG/ticket-dev-explorer.md"
assert_contains "$(line "$(rt)" agents)" "ticket-dev-explorer: PreToolUse hook does not run guard.sh explore" "wrong guard mode"
restore_agents
sed 's/matcher: "Bash|Read"/matcher: "Read"/' "$REPO/.claude/agents/ticket-dev-verifier.md" >"$AG/ticket-dev-verifier.md"
assert_contains "$(line "$(rt)" agents)" "hook matcher 'Read' misses Bash" "unguarded shell access"
restore_agents
sed '/^tools:/d' "$REPO/.claude/agents/ticket-dev-explorer.md" >"$AG/ticket-dev-explorer.md"
assert_contains "$(line "$(rt)" agents)" "no tools list (would inherit every tool)"
restore_agents
sed 's/^model: haiku$/model: haiku\npermissionMode: bypassPermissions/' "$REPO/.claude/agents/ticket-dev-verifier.md" | sed 's/\\n/\
/' >"$AG/ticket-dev-verifier.md"
assert_contains "$(line "$(rt)" agents)" "permissionMode bypasses approvals"
restore_agents
sed '/^  PostToolUse:/,$d' "$REPO/.claude/agents/ticket-dev-browser-verifier.md" >"$TEST_TMP/bv.md"
printf -- '---\n' >>"$TEST_TMP/bv.md"
sed '1,/^---$/d' "$REPO/.claude/agents/ticket-dev-browser-verifier.md" | sed '1,/^---$/d' >>"$TEST_TMP/bv.md"
cp "$TEST_TMP/bv.md" "$AG/ticket-dev-browser-verifier.md"
assert_contains "$(line "$(rt)" agents)" "PostToolUse hook does not run guard.sh browser-post"
restore_agents
sed 's/^model: haiku$/model: gpt-5/' "$REPO/.claude/agents/ticket-dev-explorer.md" >"$AG/ticket-dev-explorer.md"
out=$(rt)
assert_contains "$(line "$out" agents)" "WARN    agents: ticket-dev-explorer: unknown model alias gpt-5"
restore_agents
rm -f "$AG/ticket-dev-verifier.md"
assert_contains "$(line "$(rt)" agents)" "ticket-dev-verifier: missing"
rm -rf "$AG"
SOLO="$TEST_TMP/solo/skills/ticket-dev"
mkdir -p "$SOLO" && cp -R "$SKILL/." "$SOLO/"
out=$(cd "$R" && bash "$SOLO/scripts/isolation-check.sh" --runtime)
assert_contains "$(line "$out" agents)" "BLOCKED agents: no ticket-dev agents"
assert_contains "$(line "$(rt)" agents)" "PASS    agents: 4 ticket-dev agents: frontmatter, tools, model aliases and guard hooks valid ($REPO/.claude/agents)" "agents installed beside the skill (plugin layout)"
restore_agents
mv "$R/.claude/skills/ticket-dev/scripts/guard.sh" "$TEST_TMP/guard.sh.bak"
assert_contains "$(line "$(rt)" agents)" "guard not found at .claude/skills/ticket-dev/scripts/guard.sh"
mv "$TEST_TMP/guard.sh.bak" "$R/.claude/skills/ticket-dev/scripts/guard.sh"
assert_eq "$(git -C "$R" status --porcelain)" "$ST0" "the check changed nothing in the project"

describe "user-level installs: absolute guard paths are checked"
U="$TEST_TMP/user-claude"
(cd "$REPO" && bash scripts/install.sh --global </dev/null >/dev/null 2>&1) # HOME is the test's temp HOME
if [ -f "$HOME/.claude/agents/ticket-dev-verifier.md" ]; then
	rm -rf "$AG"
	assert_contains "$(line "$(rt)" agents)" "PASS    agents: 4 ticket-dev agents" "rendered guard path resolves"
	restore_agents
else
	fail "install.sh --global did not install agents into the temporary HOME"
fi

describe "the guard self-test fails closed"
GC="$TEST_TMP/gcopy"
cp -R "$SCRIPTS" "$GC"
printf '#!/usr/bin/env bash\nexit 0\n' >"$GC/guard.sh"
out=$(cd "$R" && bash "$GC/isolation-check.sh" --runtime)
assert_eq "$?" "3" "a guard that allows everything is BLOCKED"
assert_contains "$(line "$out" guard)" "BLOCKED guard: self-test failed"
assert_contains "$(line "$out" guard)" "implement:git push origin HEAD"
cp "$SCRIPTS/guard.sh" "$GC/guard.sh"
sed 's/^TESTED_CODEX=.*/TESTED_CODEX=/' "$SCRIPTS/isolation-check.sh" >"$GC/isolation-check.sh"
out=$(cd "$R" && bash "$GC/isolation-check.sh" --runtime)
assert_contains "$(line "$out" codex)" "WARN    codex: $TCX (never tested with the real tool; stubs only)" "no tested version: never PASS"

describe "preflight: one runtime line and a benchmark event with versions only"
pre=$(cd "$R" && bash "$SCRIPTS/preflight.sh" --session rt-1)
rl=$(printf '%s\n' "$pre" | grep '^runtime: ')
assert_contains "$rl" "runtime: "
assert_contains "$rl" "claude_code=$TCC"
assert_contains "$rl" "playwright_cli=0.1.23" "browser on: probed"
setbrowser off
: >"$LOG"
pre=$(cd "$R" && bash "$SCRIPTS/preflight.sh" --session rt-2)
assert_contains "$(printf '%s\n' "$pre" | grep '^runtime: ')" "playwright_cli=unchecked" "browser off: not probed"
assert_not_contains "$(cat "$LOG")" "playwright-cli" "no playwright-cli call while browser verification is off"
assert_not_contains "$(cat "$LOG")" "--help" "preflight never runs help probes"
assert_not_contains "$(cat "$LOG")" "auth status" "preflight never contacts GitHub"
RF=$(find "$HOME/.local/state/ticket-dev/runs" -name '*.jsonl' -newer "$LOG" | head -n 1)
ev=$(grep '"event":"runtime"' "$RF" 2>/dev/null)
assert_contains "$ev" "\"claude_code\":\"$TCC\""
assert_contains "$ev" '"status":"'
assert_not_contains "$ev" "$R" "no paths in benchmark records"
out=$(cd "$R" && CLAUDE_CODE_EXECPATH="$BIN/none" PATH=/usr/bin:/bin bash "$SCRIPTS/preflight.sh" --session rt-3)
assert_eq "$?" "0" "preflight never fails"
printf '%s\n' "$out" | grep -q '^runtime: ' && pass || fail "runtime line missing"

describe "worktrees: an interrupted ticket resumes with its unpushed commit, branch, temp dir and port"
W="$TEST_TMP/app-wt"
git -C "$R" worktree add -q -b ticket/resume-me "$W" 2>/dev/null
MAIN0=$(git -C "$R" rev-parse HEAD; git -C "$R" status --porcelain)
sleep 600 &
SP1=$!
p1=$(cd "$W" && TICKET_DEV_SESSION_PID=$SP1 bash "$SCRIPTS/preflight.sh" --session rs-1)
assert_contains "$p1" "checkout=mine" "the first session claims the worktree"
env1=$(cd "$W" && bash "$SCRIPTS/ticket-env.sh")
printf 'work\n' >"$W/feature.txt"
git -C "$W" add feature.txt && git -C "$W" commit -qm "unpushed work"
C1=$(git -C "$W" rev-parse HEAD)
# Interrupted: the session process dies without releasing. Resumed in a new process.
kill "$SP1"; wait "$SP1" 2>/dev/null
sleep 600 &
SP2=$!
p2=$(cd "$W" && TICKET_DEV_SESSION_PID=$SP2 bash "$SCRIPTS/preflight.sh" --session rs-1)
env2=$(cd "$W" && bash "$SCRIPTS/ticket-env.sh")
assert_eq "$(git -C "$W" rev-parse HEAD)" "$C1" "the unpushed commit is kept"
assert_eq "$(git -C "$W" symbolic-ref --short HEAD)" "ticket/resume-me" "same branch"
assert_eq "$(kv tmp "$env2")" "$(kv tmp "$env1")" "same temp dir after resume"
assert_eq "$(kv port "$env2")" "$(kv port "$env1")" "same port after resume"
assert_contains "$p2" "checkout=mine" "the resuming session still owns its checkout"
envm=$(cd "$R" && bash "$SCRIPTS/ticket-env.sh")
[ "$(kv port "$envm")" != "$(kv port "$env2")" ] && pass || fail "main checkout and worktree share a port"
[ "$(kv tmp "$envm")" != "$(kv tmp "$env2")" ] && pass || fail "main checkout and worktree share a temp dir"
sleep 600 &
SP3=$!
p3=$(cd "$W" && TICKET_DEV_SESSION_PID=$SP3 bash "$SCRIPTS/preflight.sh" --session rs-other)
assert_contains "$p3" "checkout=busy" "another live session cannot take it silently"
kill "$SP2" "$SP3"; wait "$SP2" "$SP3" 2>/dev/null
assert_eq "$(git -C "$R" rev-parse HEAD; git -C "$R" status --porcelain)" "$MAIN0" "main checkout unchanged"
git -C "$R" show-ref --verify -q refs/heads/ticket/resume-me && pass || fail "branch lost"

finish
