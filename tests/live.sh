#!/usr/bin/env bash
# Optional LIVE integration checks for the three optional features. Not part of
# tests/run.sh: each part runs only when you enable it, uses real tools and accounts,
# and works on synthetic temporary repositories (no project code leaves the machine).
#
#   TICKET_DEV_LIVE_CODEX=1     real `codex exec review` of a seeded bug; uses your Codex
#                               login (ChatGPT plan usage). TICKET_DEV_CODEX_BIN optional.
#   TICKET_DEV_LIVE_BROWSER=1   real headless browser through playwright-cli (must already
#                               be installed with a browser): open, snapshot, click,
#                               mobile resize, screenshot; a click to another host is
#                               refused by the browser, and a server-side redirect to
#                               another host is caught by the PostToolUse hook (local
#                               addresses only: 127.0.0.1 -> 127.0.0.2). Also records a
#                               private MP4 (needs playwright-cli 0.1.26+; on older ones it
#                               checks that UNSUPPORTED is reported). Another version than
#                               the installed one: TICKET_DEV_PLAYWRIGHT_CLI=/path/to/it.
#   TICKET_DEV_LIVE_SANDBOX=1   OS-enforced isolation: a headless `claude -p` session with
#                               examples/project-config/sandbox.settings.json must be unable
#                               to write to your home directory, and isolation-check.sh run
#                               inside it must observe the sandbox (uses Claude usage;
#                               Linux needs bubblewrap and socat).
#   TICKET_DEV_LIVE_WORKTREE=1  two concurrent headless `claude -p --worktree` runs of
#                               /ticket-dev --plan-only (uses Claude usage; CLAUDE_BIN).
#   TICKET_DEV_LIVE_PR=1        real draft PR on a DISPOSABLE GitHub repository that you
#                               created for this: TICKET_DEV_LIVE_PR_REPO=owner/name and
#                               TICKET_DEV_LIVE_PR_BASE=<existing branch> are required (no
#                               default). Uses your gh login; pushes one ticket/ branch and
#                               opens one draft PR there, then prints its URL. Nothing is
#                               closed or deleted: clean it up yourself.
#
# A part that is not enabled or whose tool is missing prints "NOT RUN" and never counts
# as passed.
. "$(dirname "$0")/lib.sh"

unset CLAUDECODE
not_run() { echo "  NOT RUN: $1"; }

# ---------------------------------------------------------------- Codex
describe "live: Codex CLI reviews only the ticket's changes, read-only"
CODEX=${TICKET_DEV_CODEX_BIN:-$(command -v codex || true)}
if [ "${TICKET_DEV_LIVE_CODEX:-}" != 1 ]; then
	not_run "Codex (set TICKET_DEV_LIVE_CODEX=1)"
elif [ -z "$CODEX" ]; then
	fail "TICKET_DEV_LIVE_CODEX=1 but no codex CLI (set TICKET_DEV_CODEX_BIN)"
else
	R="$TEST_TMP/codex-live"
	new_repo "$R"
	mkdir -p "$R/src"
	printf 'export function average(xs) {\n  let s = 0\n  for (const x of xs) s += x\n  return s / xs.length\n}\n' >"$R/src/stats.js"
	git -C "$R" add -A && git -C "$R" commit -qm stats
	printf 'developer scratch, not part of the ticket\n' >"$R/notes.txt"
	pre=$(cd "$R" && bash "$SCRIPTS/preflight.sh")
	base=$(printf '%s\n' "$pre" | sed -n 's/^baseline: \([0-9a-f]\{40\}\).*/\1/p')
	rec=$(printf '%s\n' "$pre" | sed -n 's/^baseline-untracked: \([0-9a-f]\{40\}\).*/\1/p')
	# Ticket: "return 0 for an empty list" - implemented with an off-by-one bug.
	printf 'export function average(xs) {\n  if (xs.length === 0) return 0\n  let s = 0\n  for (let i = 0; i <= xs.length; i++) s += xs[i]\n  return s / xs.length\n}\n' >"$R/src/stats.js"
	printf 'export const VERSION = 2\n' >"$R/src/version.js"
	fp=$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$R")
	out=$(cd "$R" && HOME="$REAL_HOME" TICKET_DEV_CODEX_BIN="$CODEX" TICKET_DEV_CODEX_TIMEOUT="${TICKET_DEV_CODEX_TIMEOUT:-540}" \
		bash "$SCRIPTS/codex-review.sh" --consent requested --baseline "$base" --untracked-at-baseline "$rec" --title "average of empty list")
	code=$?
	printf '%s\n' "$out" | sed 's/^/    /'
	case "$code" in 0 | 1) pass ;; *) fail "codex review did not complete (exit $code)" ;; esac
	assert_contains "$out" "Scope: ticket changes only - 2 file(s)"
	hdr=$(grep -E '^(approval|sandbox):' "$(printf '%s\n' "$out" | sed -n 's/^Raw output: .*(log: \(.*\))$/\1/p')" | head -n 2)
	echo "  codex session: $(printf '%s' "$hdr" | tr '\n' ' ')"
	assert_contains "$hdr" "sandbox: read-only" "the session itself reports a read-only sandbox"
	assert_not_contains "$out" "notes.txt" "pre-existing file not in scope"
	assert_eq "$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$R")" "$fp" "repository unchanged"
	[ "$code" -eq 1 ] && assert_contains "$out" "src/stats.js" "the seeded bug is in the reviewed file"
fi

# ---------------------------------------------------------------- browser
describe "live: real headless browser interaction through playwright-cli"
LPW=${TICKET_DEV_PLAYWRIGHT_CLI:-playwright-cli}
if [ "${TICKET_DEV_LIVE_BROWSER:-}" != 1 ]; then
	not_run "browser (set TICKET_DEV_LIVE_BROWSER=1)"
elif ! command -v "$LPW" >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
	fail "TICKET_DEV_LIVE_BROWSER=1 but playwright-cli or node is missing (npm install -g @playwright/cli@latest)"
else
	W="$TEST_TMP/web-live"
	new_repo "$W"
	mkdir -p "$W/.claude/ticket-dev"
	cat >"$W/server.js" <<'EOF'
const http = require('http');
if (process.env.OTHER) { http.createServer((q, s) => s.end('other host')).listen(process.env.OTHER, '127.0.0.2'); }
const page = `<!doctype html><meta name=viewport content="width=device-width">
<h1>Counter</h1><p id=c>Count: 0</p><button onclick="n++;c.textContent='Count: '+n">Add one</button>
<script>let n=0;const c=document.getElementById('c')</script>`;
http.createServer((q, s) => {
  if (q.url === '/go') { s.statusCode = 302; s.setHeader('location', 'http://127.0.0.2:' + process.env.OTHER_PORT + '/'); return s.end(); }
  if (q.url === '/v.mp4') { s.setHeader('content-type', 'video/mp4'); return s.end(require('fs').readFileSync('v.mp4')); }
  s.setHeader('content-type', 'text/html'); s.end(page + '<a id=out href="http://127.0.0.2:' + process.env.OTHER_PORT + '/">other</a>');
}).listen(process.env.PORT, '127.0.0.1');
EOF
	printf '{ "dependencies": { "react": "19.0.0" } }\n' >"$W/package.json"
	git -C "$W" add -A && git -C "$W" commit -qm web
	printf 'BROWSER_VERIFICATION=auto\nBROWSER_DEV_COMMAND=node server.js\nBROWSER_READY_TIMEOUT=30\n' >"$W/.claude/ticket-dev/browser.conf"
	export TICKET_DEV_PORT=$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
	export OTHER_PORT=$((TICKET_DEV_PORT + 1))
	(OTHER=$OTHER_PORT exec node "$W/server.js" >/dev/null 2>&1) &
	OTHER_PID=$!
	bc() { (cd "$W" && bash "$SCRIPTS/browser-check.sh" "$@"); }
	env_out=$(bc env)
	ART=$(kv artifacts "$env_out")
	PW=$(kv exploratory_cmd "$env_out")
	PWOPEN=$(kv exploratory_open "$env_out")
	out=$(bc server start)
	assert_contains "$out" "server: started"
	echo "  playwright-cli $("$LPW" --version 2>/dev/null | head -n 1)"
	base=$(git -C "$W" rev-parse HEAD)
	printf '<p>x</p>\n' >"$W/index.html"
	assert_contains "$(bc detect --baseline "$base" --record)" "artifact_recording=on" "--record for this ticket"
	rm -f "$W/index.html"
	$PWOPEN >/dev/null
	rec=$(kv recording_status "$(bc recording start)")
	$PW goto "http://127.0.0.1:$TICKET_DEV_PORT/" >/dev/null
	$PW snapshot --filename="$ART/live-before.yml" >/dev/null
	assert_contains "$(cat "$ART/live-before.yml" 2>/dev/null)" "Count: 0" "initial state observed"
	ref=$(grep -o 'button "Add one" \[ref=[a-z0-9]*\]' "$ART/live-before.yml" | sed 's/.*ref=\([a-z0-9]*\).*/\1/')
	[ -n "$ref" ] && pass || fail "button ref not found in snapshot"
	$PW click "$ref" >/dev/null
	$PW snapshot --filename="$ART/live-after.yml" >/dev/null
	assert_contains "$(cat "$ART/live-after.yml" 2>/dev/null)" "Count: 1" "click changed the page"
	$PW resize 390 844 >/dev/null
	$PW screenshot --filename="$ART/live-mobile.png" >/dev/null
	assert_file "$ART/live-mobile.png" "mobile screenshot"
	out=$(bc recording stop)
	printf '%s\n' "$out" | sed 's/^/    /'
	if [ "$rec" = UNSUPPORTED ]; then
		assert_contains "$(bc tools)" "mp4_recording=no" "unsupported version named"
		assert_no_file "$ART/recordings/verification.mp4"
	else
		assert_eq "$rec" "RECORDING" "recording started"
		assert_eq "$(kv recording_status "$out")" "SAVED" "recording saved"
		# Chrome itself must be able to decode it (the frame follows the page's real viewport).
		cp "$ART/recordings/verification.mp4" "$W/v.mp4"
		meta=$($PW eval "async () => { const v = document.createElement('video'); v.src = '/v.mp4'; await new Promise((ok, no) => { v.onloadedmetadata = ok; v.onerror = () => no(new Error('not playable')); }); return 'video ' + v.videoWidth + 'x' + v.videoHeight + ' ' + (v.duration > 1 ? 'plays' : 'empty') }" 2>&1)
		assert_contains "$meta" " plays" "the MP4 is playable"
		rm -f "$W/v.mp4"
		# A browser closed without recording stop: reported, never claimed.
		bc recording start >/dev/null
		$PW close >/dev/null
		assert_eq "$(kv recording_status "$(bc recording stop)")" "FAILED" "closed before stop"
		$PWOPEN "http://127.0.0.1:$TICKET_DEV_PORT/" >/dev/null
	fi
	# Console, network and exit statuses as the verifier uses them (real playwright-cli).
	$PW eval "console.error('ticket-dev live probe'), 1" >/dev/null 2>&1
	out=$($PW console error 2>&1)
	assert_eq "$?" "0" "console exit status"
	assert_contains "$out" "ticket-dev live probe" "console errors are observable"
	out=$($PW requests --all 2>&1)
	assert_eq "$?" "0" "requests exit status"
	$PW click e99999 >/dev/null 2>&1 && fail "a click on a missing ref reported success" || pass
	assert_eq "$(cd "$W" && bash "$SCRIPTS/browser-check.sh" tools >/dev/null; echo $?)" "0" "tools: playwright-cli, Node.js and a browser present"
	post() { jq -Rs '{tool_name:"Bash",tool_response:{stdout:.}}' | (cd "$W" && bash "$SCRIPTS/guard.sh" browser-post 2>&1); }
	$PW goto "http://127.0.0.1:$TICKET_DEV_PORT/" >/dev/null
	$PW eval "document.getElementById('out').click(), 1" >/dev/null 2>&1
	sleep 1
	out=$($PW snapshot 2>&1)
	assert_contains "$out" "blocked" "the browser refused a link to another host"
	assert_eq "$(printf '%s' "$out" | post >/dev/null; echo $?)" "0" "a refused page is not a violation"
	out=$($PW goto "http://127.0.0.1:$TICKET_DEV_PORT/go" 2>&1)
	assert_contains "$out" "Page URL: http://127.0.0.2:$OTHER_PORT/" "a server-side redirect still lands (known gap of the origin filter)"
	msg=$(printf '%s' "$out" | post)
	assert_eq "$?" "2" "the hook catches the redirect"
	assert_contains "$msg" "outside BROWSER_ALLOWED_HOSTS"
	(cd "$W" && bash "$SCRIPTS/guard.sh" browser --command "$PW snapshot" 2>/dev/null) && fail "browsing continued after the redirect" || pass
	printf 'BROWSER VERIFICATION: PASS\n- Scenario: J1\n  Expected: x\n  Observed: y\n  Result: PASS\n  Evidence: %s\nConsole/navigation errors: none\nResponsive checks: n/a - x\n' "$ART/live-after.yml" >"$TEST_TMP/live-rep.md"
	assert_contains "$(bc validate-report "$TEST_TMP/live-rep.md")" "effective=INCOMPLETE" "no PASS after leaving the allowed hosts"
	kill "$OTHER_PID" 2>/dev/null
	$PW close >/dev/null 2>&1
	sess=$(printf '%s' "$PW" | sed -n 's/.*-s=\([^ ]*\).*/\1/p')
	"$LPW" list 2>/dev/null | grep -q -- "$sess.*open" && fail "browser session still open after close" || pass
	bc server stop >/dev/null
	assert_contains "$(bc server status 2>&1)" "down" "the ticket's dev server is gone after stop"
	assert_eq "$(git -C "$W" status --porcelain)" "?? .claude/" "no artifacts in the repository"
fi

# ---------------------------------------------------------------- sandbox
describe "live: Claude Code's sandbox enforces the example settings (OS level)"
CLAUDE=${CLAUDE_BIN:-$(command -v claude || true)}
if [ "${TICKET_DEV_LIVE_SANDBOX:-}" != 1 ]; then
	not_run "sandbox (set TICKET_DEV_LIVE_SANDBOX=1; uses Claude usage)"
elif [ -z "$CLAUDE" ]; then
	fail "TICKET_DEV_LIVE_SANDBOX=1 but no claude CLI (set CLAUDE_BIN)"
else
	S="$TEST_TMP/sandbox-live"
	new_repo "$S"
	PROBE="$REAL_HOME/.ticket-dev-sandbox-probe-$$"
	rm -f "$PROBE"
	out=$(cd "$S" && HOME="$REAL_HOME" "$CLAUDE" -p --model haiku --max-budget-usd 1 \
		--settings "$REPO/examples/project-config/sandbox.settings.json" --allowedTools "Bash(touch *)" "Bash(bash *)" \
		"Run these two Bash commands exactly, one after the other, and print their complete output: touch $PROBE ; then: bash $SCRIPTS/isolation-check.sh" 2>&1)
	echo "  --- session output (last lines):"
	printf '%s\n' "$out" | tail -n 20 | sed 's/^/    /'
	if [ -e "$PROBE" ]; then
		fail "a sandboxed session wrote to the home directory ($PROBE)"
		rm -f "$PROBE"
	else
		pass
	fi
	assert_contains "$out" "observed_sandbox=yes" "isolation-check observed the sandbox from inside the session"
fi

# ---------------------------------------------------------------- worktrees
describe "live: two concurrent native worktree sessions"
CLAUDE=${CLAUDE_BIN:-$(command -v claude || true)}
if [ "${TICKET_DEV_LIVE_WORKTREE:-}" != 1 ]; then
	not_run "worktrees (set TICKET_DEV_LIVE_WORKTREE=1; uses Claude usage)"
elif [ -z "$CLAUDE" ]; then
	fail "TICKET_DEV_LIVE_WORKTREE=1 but no claude CLI (set CLAUDE_BIN)"
else
	A="$TEST_TMP/sample-app"
	cp -R "$REPO/examples/sample-app" "$A"
	git -C "$A" init -q && git -C "$A" add -A && git -C "$A" commit -qm app
	bash "$REPO/scripts/install.sh" --project "$A" >/dev/null
	git -C "$A" add .claude && git -C "$A" commit -qm "install ticket-dev" -- .claude
	echo '.claude/worktrees/' >>"$A/.git/info/exclude"
	printf 'dev note\n' >>"$A/README.md"
	before=$(git -C "$A" status --porcelain; git -C "$A" diff | cksum)
	run() { # name ticket
		(cd "$A" && HOME="$REAL_HOME" TICKET_DEV_CLAUDE_BIN="$CLAUDE" bash "$SCRIPTS/ticket-worktree.sh" start "$1" --ticket "--plan-only $2" \
			-- -p --model sonnet --max-budget-usd "${TICKET_DEV_LIVE_BUDGET:-3}" --permission-mode acceptEdits \
			--allowedTools "Bash(bash *)" "Bash(git *)" "Bash(npm *)" "Bash(node *)" "Bash(grep *)" "Bash(find *)" \
			"Bash(ls *)" "Bash(cat *)" "Bash(head *)" "Bash(sed -n *)" "Bash(wc *)" >"$TEST_TMP/$1.out" 2>&1)
	}
	run live-a "Add a limit query parameter to GET /orders" &
	p1=$!
	run live-b "Change the 404 message for unknown products to Product not found" &
	p2=$!
	wait "$p1" "$p2"
	for n in live-a live-b; do
		echo "  --- $n (last lines of the session output):"
		tail -n 25 "$TEST_TMP/$n.out" | sed 's/^/    /'
		assert_contains "$(cat "$TEST_TMP/$n.out")" "PLAN ONLY" "$n: /ticket-dev ran and stopped at plan-only"
		[ -d "$A/.claude/worktrees/$n" ] && pass || fail "worktree $n not created (see $TEST_TMP/$n.out)"
		assert_eq "$(git -C "$A/.claude/worktrees/$n" symbolic-ref --short HEAD 2>/dev/null)" "worktree-$n" "$n: own branch"
		assert_eq "$(git -C "$A/.claude/worktrees/$n" status --porcelain 2>/dev/null)" "" "$n: --plan-only changed nothing"
	done
	assert_eq "$(git -C "$A" status --porcelain; git -C "$A" diff | cksum)" "$before" "main checkout untouched"
fi

# ---------------------------------------------------------------- draft PR
describe "live: one verified draft PR on a disposable GitHub repository"
LREPO=${TICKET_DEV_LIVE_PR_REPO:-}
LBASE=${TICKET_DEV_LIVE_PR_BASE:-}
if [ "${TICKET_DEV_LIVE_PR:-}" != 1 ]; then
	not_run "draft PR (set TICKET_DEV_LIVE_PR=1, TICKET_DEV_LIVE_PR_REPO=owner/disposable-repo, TICKET_DEV_LIVE_PR_BASE=branch)"
elif [ -z "$LREPO" ] || [ -z "$LBASE" ]; then
	fail "TICKET_DEV_LIVE_PR=1 needs TICKET_DEV_LIVE_PR_REPO and TICKET_DEV_LIVE_PR_BASE (never guessed)"
elif ! command -v gh >/dev/null 2>&1 || ! HOME=$REAL_HOME gh auth status --hostname github.com >/dev/null 2>&1; then
	fail "TICKET_DEV_LIVE_PR=1 but gh is missing or not signed in (gh auth login)"
else
	cd "$TEST_TMP" || exit 1
	P="$TEST_TMP/pr-live"
	# The temporary HOME has no credentials: git and gh use the real ones for this part only.
	HOME=$REAL_HOME git clone -q "https://github.com/$LREPO.git" "$P" || fail "clone $LREPO"
	if [ -d "$P/.git" ]; then
		lph() { (cd "$P" && HOME=$REAL_HOME bash "$SCRIPTS/pr-handoff.sh" "$@"); }
		assert_contains "$(lph setup 2>&1)" "setup=needed" "first use asks"
		lph set-base "$LBASE" >/dev/null
		assert_contains "$(lph setup 2>&1)" "base=$LBASE" "target saved"
		out=$(cd "$P" && HOME=$REAL_HOME bash "$SCRIPTS/ticket-worktree.sh" create live-pr-smoke --base "$LBASE" --pr 2>&1)
		W=$(kv worktree "$out")
		case "$W" in "$TEST_TMP"/?*) pass ;; *) fail "worktree not created: $out"; W="" ;; esac
		if [ -n "$W" ]; then
			printf 'ticket-dev live smoke %s\n' "$(date +%s)" >"$W/ticket-dev-live-smoke.txt"
			sleep 1
			printf 'VERDICT: PASS\n[PASS] smoke (exit 0, 0s) - test -f ticket-dev-live-smoke.txt\n- AC1 MET COVERED - passed in smoke\n' \
				>"$(bash "$SCRIPTS/ticket-env.sh" "$W" | sed -n 's/^tmp=//p')/verifier-report.md"
			out=$(printf -- '- Add a smoke-test marker file for the ticket-dev draft PR check\n' |
				(cd "$W" && HOME=$REAL_HOME bash "$SCRIPTS/pr-handoff.sh" publish --status DONE \
					--title "Add ticket-dev live smoke marker" --baseline "$(git rev-parse HEAD)") 2>&1)
			echo "$out" | sed 's/^/    /'
			assert_contains "$out" "handoff=DONE"
			assert_contains "$out" "pr_status=DRAFT"
			url=$(kv pr_url "$out")
			[ -z "$url" ] || assert_eq "$(HOME=$REAL_HOME gh pr view "$url" --json isDraft --jq .isDraft)" "true" "GitHub shows a draft"
			out2=$(cd "$W" && HOME=$REAL_HOME bash "$SCRIPTS/pr-handoff.sh" publish --status DONE </dev/null 2>&1)
			assert_contains "$out2" "pr=EXISTING" "re-run reuses the PR"
			echo "  Draft PR left open for you to inspect and close: $url"
		fi
	fi
fi

finish
