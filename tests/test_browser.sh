#!/usr/bin/env bash
# Browser verification support: deterministic detection, modes and overrides, tool
# discovery without installing anything, URL policy, dev-server lifecycle with bounded
# readiness, and report validation that refuses unproven PASS claims. Offline: no real
# browser; a stub playwright-cli and (when node exists) a tiny local HTTP server.
. "$(dirname "$0")/lib.sh"

BC="$SCRIPTS/browser-check.sh"
# Node.js and the browser binary as playwright-cli would see them: stubs, so results never
# depend on the machine (the real node, if any, still runs the local test server).
NODEDIR="$TEST_TMP/nodebin"
mkdir -p "$NODEDIR"
for v in 22.11.0 18.19.0; do printf '#!/bin/sh\necho v%s\n' "$v" >"$NODEDIR/node-$v"; done
printf '#!/bin/sh\nexit 0\n' >"$NODEDIR/chrome"
chmod +x "$NODEDIR"/*
export TICKET_DEV_NODE_BIN="$NODEDIR/node-22.11.0" TICKET_DEV_CHROME_CANDIDATES="$NODEDIR/chrome"
bc() { (cd "$P" && bash "$BC" "$@"); }
P="$TEST_TMP/web"
new_repo "$P"
mkdir -p "$P/src/components" "$P/app/products" "$P/internal/api" "$P/docs" "$P/.claude/ticket-dev"
printf '{ "dependencies": { "next": "15.0.0", "react": "19.0.0" } }\n' >"$P/package.json"
printf 'package api\n' >"$P/internal/api/handler.go"
printf 'export default function Page() { return null }\n' >"$P/app/products/page.tsx"
git -C "$P" add -A && git -C "$P" commit -qm web
printf 'dev scratch\n' >"$P/scratch.tsx" # pre-existing untracked work, not the ticket's
pre=$(cd "$P" && bash "$SCRIPTS/preflight.sh")
BASE=$(printf '%s\n' "$pre" | sed -n 's/^baseline: \([0-9a-f]\{40\}\).*/\1/p')
REC=$(printf '%s\n' "$pre" | sed -n 's/^baseline-untracked: \([0-9a-f]\{40\}\).*/\1/p')
[ -n "$REC" ] && pass || fail "preflight recorded no untracked files"
setconf() { printf '%s\n' "$@" >"$P/.claude/ticket-dev/browser.conf"; }
det() { bc detect --baseline "$BASE" --untracked-at-baseline "$REC" "$@"; }
reset_changes() { git -C "$P" checkout -q -- . && git -C "$P" clean -qfd -e scratch.tsx -e .claude && mkdir -p "$P/src/components"; }

describe "defaults: off, and the existing workflow is unchanged"
out=$(bc config)
assert_contains "$out" "BROWSER_VERIFICATION=off"
assert_contains "$out" "url=http://127.0.0.1:"
assert_contains "$(cat "$SKILL/browser.conf")" "BROWSER_VERIFICATION=off" "shipped default"
assert_contains "$pre" "browser: BROWSER_VERIFICATION=off" "preflight summary"

describe "backend-only, docs-only and test-only changes skip in auto mode"
setconf BROWSER_VERIFICATION=auto
printf 'package api // changed\n' >"$P/internal/api/handler.go"
printf '# notes\n' >"$P/docs/guide.md"
printf 'test("x", () => {})\n' >"$P/src/components/Button.test.tsx"
out=$(det)
assert_eq "$(kv decision "$out")" "skip" "backend/docs/tests"
assert_contains "$(kv reason "$out")" "no browser-facing files changed"
assert_eq "$(kv frontend_changes "$out")" "0" "count"
assert_not_contains "$out" "scratch.tsx" "pre-existing untracked file is not the ticket's"

describe "frontend changes in a web project run in auto mode"
printf 'export function Button() { return <button>Next</button> }\n' >"$P/src/components/Button.tsx"
out=$(det)
assert_eq "$(kv decision "$out")" "run" "tsx change"
assert_eq "$(kv required "$out")" "no" "auto is not required"
assert_contains "$(kv web_project "$out")" "yes (next" "framework detected"
assert_contains "$(kv frontend_changes "$out")" "src/components/Button.tsx"
reset_changes
for f in app/products/page.tsx styles/site.css public/logo.svg next.config.js src/components/useCart.ts; do
	mkdir -p "$P/$(dirname "$f")" && printf 'x\n' >>"$P/$f"
	assert_eq "$(kv decision "$(det)")" "run" "$f"
	reset_changes
done
for f in src/server/db.ts lib/util.go README.md e2e/cart.spec.ts; do
	mkdir -p "$P/$(dirname "$f")" && printf 'x\n' >>"$P/$f"
	assert_eq "$(kv decision "$(det)")" "skip" "$f"
	reset_changes
done
setconf BROWSER_VERIFICATION=auto 'BROWSER_FRONTEND_PATHS=src/i18n/*,lib/ui/*'
mkdir -p "$P/src/i18n" && printf 'x\n' >"$P/src/i18n/en.json"
assert_eq "$(kv decision "$(det)")" "run" "project-defined frontend path"
reset_changes

describe "off, required and per-ticket overrides"
printf 'export function Button() {}\n' >"$P/src/components/Button.tsx"
setconf BROWSER_VERIFICATION=off
out=$(det)
assert_eq "$(kv decision "$out")" "skip" "off"
assert_contains "$(kv reason "$out")" "use --browser" "hint when UI changed"
out=$(det --override on)
assert_eq "$(kv decision "$out")/$(kv required "$out")" "run/yes" "--browser forces and requires"
setconf BROWSER_VERIFICATION=auto
assert_eq "$(kv decision "$(det --override off)")" "skip" "--no-browser"
reset_changes
setconf BROWSER_VERIFICATION=required
printf 'package api // x\n' >"$P/internal/api/handler.go"
out=$(det)
assert_eq "$(kv decision "$out")/$(kv required "$out")" "run/yes" "required runs even for backend changes"
reset_changes
setconf BROWSER_VERIFICATION=sometimes
assert_contains "$(bc config)" "ignored invalid BROWSER_VERIFICATION=sometimes" "invalid mode warned"
assert_contains "$(bc config)" "BROWSER_VERIFICATION=off" "invalid mode keeps the default"
det --override maybe >/dev/null 2>&1
assert_eq "$?" "2" "bad override"
bc detect >/dev/null 2>&1
assert_eq "$?" "2" "detect without baseline"

describe "non-web project: auto skips, required still runs and says why"
G="$TEST_TMP/goapp"
new_repo "$G"
printf 'module x\n' >"$G/go.mod" && git -C "$G" add -A && git -C "$G" commit -qm go
gb=$(git -C "$G" rev-parse HEAD)
mkdir -p "$G/.claude/ticket-dev" "$G/web" && printf 'BROWSER_VERIFICATION=auto\n' >"$G/.claude/ticket-dev/browser.conf"
printf '<p>x</p>\n' >"$G/web/x.html"
out=$(cd "$G" && bash "$BC" detect --baseline "$gb")
assert_eq "$(kv web_project "$out")" "no" "go project"
assert_contains "$(kv reason "$out")" "not a web project"

describe "URL policy: local by default, production refused"
setconf BROWSER_VERIFICATION=auto
for u in http://127.0.0.1:3000/ http://localhost:5173/cart https://app.localhost/x 'http://[::1]:8080/' about:blank; do
	bc url-allowed "$u" >/dev/null && pass || fail "should allow $u"
done
for u in https://shop.example.com/ http://10.0.0.5:3000 file:///etc/passwd 'javascript:alert(1)' http://localhost.evil.com/ 'http://user:pw@prod.example.com/'; do
	bc url-allowed "$u" >/dev/null && fail "should refuse $u" || pass
done
setconf 'BROWSER_ALLOWED_HOSTS=localhost,127.0.0.1,staging.internal.test'
bc url-allowed https://staging.internal.test/login >/dev/null && pass || fail "configured test host"

describe "tool discovery: missing tools are reported with setup guidance, nothing installed"
setconf BROWSER_VERIFICATION=auto
out=$(PATH=/usr/bin:/bin TICKET_DEV_PLAYWRIGHT_CLI= bc env)
assert_contains "$out" "exploratory=unavailable"
assert_contains "$out" "setup=exploratory: npm install -g @playwright/cli"
assert_contains "$out" "the workflow never installs"
assert_contains "$out" "e2e=none"
printf 'export default {}\n' >"$P/playwright.config.ts"
assert_contains "$(bc env)" "e2e=unavailable (playwright.config.ts found but node_modules/.bin/playwright is missing" "config without deps"
mkdir -p "$P/node_modules/.bin" && printf '#!/bin/sh\nexit 0\n' >"$P/node_modules/.bin/playwright" && chmod +x "$P/node_modules/.bin/playwright"
assert_contains "$(bc env)" "e2e_cmd=npx playwright test --reporter=line --output " "Playwright Test detected"
rm -rf "$P/node_modules" "$P/playwright.config.ts"
setconf 'BROWSER_E2E_COMMAND=pnpm test:e2e --port {port}'
assert_contains "$(bc env)" "e2e_cmd=pnpm test:e2e --port " "project e2e command"

describe "playwright-cli is configured to write artifacts outside the repository"
STUB="$TEST_TMP/bin/playwright-cli"
mkdir -p "$TEST_TMP/bin"
cat >"$STUB" <<'EOF'
#!/usr/bin/env bash
# stub: remembers the opened URL; snapshot --filename=F saves the page's HTML to F
state="${PWCLI_STATE:?}"
args=" $* "
case "$args" in *" --version "*) echo "0.1.0-stub"; exit 0 ;; esac
url=""; file=""
for a in "$@"; do case "$a" in http://* | https://*) url=$a ;; --filename=*) file=${a#--filename=} ;; esac; done
case "$args" in
*" open "* | *" goto "*) echo "$url" >"$state" ;;
*" snapshot "*) curl -s "$(cat "$state")" >"$file" ;;
*" console "*) echo "0 errors" ;;
esac
exit 0
EOF
chmod +x "$STUB"
export TICKET_DEV_PLAYWRIGHT_CLI="$STUB" PWCLI_STATE="$TEST_TMP/pw.state"
setconf BROWSER_VERIFICATION=auto
out=$(bc env)
ART=$(kv artifacts "$out")
assert_contains "$out" "exploratory=playwright-cli 0.1.0-stub"
assert_contains "$out" "exploratory_open=$STUB -s=td-"
assert_contains "$out" " open --config $ART/playwright-cli.json" "config is given when the session opens"
assert_contains "$out" "exploratory_cmd=$STUB -s=td-"
assert_contains "$(cat "$ART/playwright-cli.json")" "\"outputDir\": \"$ART\""
case "$ART" in "$P"*) fail "artifacts inside the repository" ;; *) pass ;; esac
assert_eq "$(git -C "$P" status --porcelain | grep -v scratch.tsx | grep -v '.claude/')" "" "env wrote nothing into the repository"

describe "test recording: off unless the repository chose it; verification is the probe"
assert_contains "$out" "recording=off" "off when never asked"
assert_not_contains "$out" "video=" "no video path when off"
git -C "$P" config --local ticket-dev.prRecording off
assert_contains "$(bc env)" "recording=off" "off when declined"
git -C "$P" config --local ticket-dev.prRecording on
out=$(bc env)
assert_contains "$out" "recording=on (this run is the probe: no video"
assert_not_contains "$out" "video=" "verification itself records nothing"
printf 'old video' >"$ART/recording.webm"
det >/dev/null 2>&1
assert_no_file "$ART/recording.webm" "a new ticket's detect sets an earlier video aside"
assert_file "$ART/recording.webm.prev" "kept as .prev"
rm -f "$ART/recording.webm.prev"
git -C "$P" config --local --unset ticket-dev.prRecording

describe "dev server: unavailable, refused and timeout are never a pass"
FREE=$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})' 2>/dev/null || echo 39517)
export TICKET_DEV_PORT=$FREE
setconf BROWSER_VERIFICATION=auto
out=$(bc server start)
assert_eq "$?" "3" "nothing running and no dev command"
assert_contains "$out" "server: unavailable"
setconf 'BROWSER_DEV_COMMAND=npm run deploy'
out=$(bc server start)
assert_eq "$?" "4" "guard-blocked dev command"
assert_contains "$out" "blocked by the guard"
setconf 'BROWSER_DEV_COMMAND=echo starting; exit 3'
out=$(bc server start)
assert_eq "$?" "4" "dev command crashes"
assert_contains "$out" "FAILED: the dev command exited"
assert_contains "$out" "starting" "log tail shown"
setconf 'BROWSER_DEV_COMMAND=sleep 30' BROWSER_READY_TIMEOUT=2
out=$(bc server start)
assert_eq "$?" "4" "never ready"
assert_contains "$out" "TIMEOUT"
assert_eq "$(ps -eo args | grep -c '^sleep 30$')" "0" "timed-out server stopped"
setconf 'BROWSER_BASE_URL=https://shop.example.com' 'BROWSER_DEV_COMMAND=sleep 1'
out=$(bc server start)
assert_eq "$?" "4" "production URL refused"

if command -v node >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
	describe "dev server: start, reuse, stop only our own"
	cat >"$TEST_TMP/server.js" <<'EOF'
const http = require('http');
const page = process.env.VARIANT === 'broken' ? '<h1>Products</h1><p>Page 1 of 5</p>' : '<h1>Products</h1><p>Page 2 of 5</p>';
http.createServer((q, s) => s.end(page)).listen(process.env.PORT, '127.0.0.1');
EOF
	setconf "BROWSER_DEV_COMMAND=node $TEST_TMP/server.js" BROWSER_READY_TIMEOUT=20
	CONF0=$(cat "$P/.claude/ticket-dev/browser.conf")
	FP0=$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$P")
	out=$(bc server start)
	assert_eq "$?" "0" "start"
	assert_contains "$out" "server: started at http://127.0.0.1:$FREE"
	assert_contains "$(bc server start)" "started by this ticket" "second start reuses our server"
	assert_contains "$(bc env)" "server=running (started by this ticket" "env sees it"

	describe "simulated passing journey produces evidence the validator accepts"
	CMDP=$(kv exploratory_cmd "$(bc env)")
	OPENP=$(kv exploratory_open "$(bc env)")
	$OPENP "http://127.0.0.1:$FREE/products?page=2" && $CMDP snapshot --filename="$ART/j1-after.yml"
	grep -q 'Page 2 of 5' "$ART/j1-after.yml" && r1=PASS || r1=FAIL
	assert_eq "$r1" "PASS" "observed via the browser tool"
	cat <<EOF | bc save-report >"$TEST_TMP/v.out"
BROWSER VERIFICATION: PASS

Environment: web, server started (http://127.0.0.1:$FREE)
URL: http://127.0.0.1:$FREE
Browser/tool: playwright-cli 0.1.0-stub
Automated E2E: not configured

Journeys:
- Scenario: J1 open page 2 of the product list
  Expected: the pager shows Page 2 of 5
  Observed: snapshot contains "Page 2 of 5"
  Result: $r1
  Evidence: $ART/j1-after.yml

Console/navigation errors: none
Responsive checks: n/a - pager text only, no layout change
Artifacts: $ART
Limitations: none
EOF
	assert_eq "$?" "0" "valid report"
	assert_contains "$(cat "$TEST_TMP/v.out")" "effective=PASS"
	assert_file "$ART/report.md" "report stored with the artifacts"

	describe "simulated failing journey is reported as FAIL with evidence"
	bc server stop >/dev/null
	setconf "BROWSER_DEV_COMMAND=VARIANT=broken node $TEST_TMP/server.js" BROWSER_READY_TIMEOUT=20
	bc server start >/dev/null
	$OPENP "http://127.0.0.1:$FREE/products?page=2" && $CMDP snapshot --filename="$ART/j1-fail.yml"
	grep -q 'Page 2 of 5' "$ART/j1-fail.yml" && r1=PASS || r1=FAIL
	assert_eq "$r1" "FAIL" "observed regression"
	cat >"$TEST_TMP/fail.md" <<EOF
BROWSER VERIFICATION: FAIL
URL: http://127.0.0.1:$FREE
Journeys:
- Scenario: J1 open page 2 of the product list
  Expected: the pager shows Page 2 of 5
  Observed: the pager still shows Page 1 of 5
  Result: FAIL
  Evidence: $ART/j1-fail.yml
Console/navigation errors: none
Responsive checks: n/a - not reached
Artifacts: $ART
Limitations: none
EOF
	out=$(bc validate-report "$TEST_TMP/fail.md")
	assert_eq "$?" "0" "a truthful FAIL report is valid"
	assert_contains "$out" "effective=FAIL"
	assert_contains "$out" "journeys=1 passed=0 failed=1"

	describe "foreign servers are never reused when this ticket owns a dev command"
	bc server stop >/dev/null
	PORT=$FREE node "$TEST_TMP/server.js" &
	foreign=$!
	sleep 1
	out=$(bc server start)
	assert_eq "$?" "4" "another process on our port"
	assert_contains "$out" "another ticket's server?"
	setconf BROWSER_VERIFICATION=auto
	assert_contains "$(bc server start)" "server: reused" "no dev command: reuse the developer's server"
	assert_contains "$(bc server stop)" "nothing started by this ticket" "stop leaves foreign servers alone"
	kill -0 "$foreign" 2>/dev/null && pass || fail "foreign server was killed"
	kill "$foreign" 2>/dev/null
	wait "$foreign" 2>/dev/null
	printf '%s\n' "$CONF0" >"$P/.claude/ticket-dev/browser.conf" # the test itself edited it
	assert_eq "$(bash "$SCRIPTS/ticket-env.sh" --fingerprint "$P")" "$FP0" "browser stage changed nothing in the repository"
else
	echo "  (skipped server lifecycle and journeys: node or curl missing)"
fi
unset TICKET_DEV_PORT

describe "report validation refuses claims without execution evidence"
ev="$TEST_TMP/shot.yml"
echo snapshot >"$ev"
report() { # status result evidence [extra]
	cat <<EOF
BROWSER VERIFICATION: $1
URL: http://127.0.0.1:3000
Journeys:
- Scenario: J1 submit the empty form
  Expected: a required-field error
  Observed: error "Email is required" shown
  Result: $2
  Evidence: $3
${4:-}
Console/navigation errors: none
Responsive checks: mobile 390x844 ok, $ev
Artifacts: $TEST_TMP
Limitations: none
EOF
}
vr() { printf '%s\n' "$1" >"$TEST_TMP/r.md"; bc validate-report "$TEST_TMP/r.md" "${@:2}"; }
out=$(vr "$(report PASS PASS "$ev")")
assert_eq "$?" "0" "complete PASS"
out=$(vr "$(report PASS PASS none)")
assert_eq "$?" "1" "PASS without evidence"
assert_contains "$out" "effective=INCOMPLETE"
out=$(vr "$(report PASS PASS "$TEST_TMP/missing.png")")
assert_contains "$out" "evidence file does not exist"
out=$(vr "$(report PASS FAIL "$ev")")
assert_contains "$out" "effective=FAIL" "failed journey cannot be PASS"
out=$(vr "$(report PASS BLOCKED "-")")
assert_contains "$out" "effective=INCOMPLETE" "blocked journey cannot be PASS"
out=$(vr "BROWSER VERIFICATION: PASS
Console/navigation errors: none
Responsive checks: n/a")
assert_contains "$out" "PASS without any executed journey"
out=$(vr "$(report PASS PASS "$ev" | grep -v '^Responsive')")
assert_contains "$out" "without a 'Responsive checks:' section"
out=$(vr "$(report PASS PASS "$ev" "Note: session cookie token=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghij")")
assert_contains "$out" "possible credentials" "tokens must be redacted"
out=$(vr "BROWSER VERIFICATION: SKIP
Limitations: playwright-cli not installed" --required)
assert_contains "$out" "effective=INCOMPLETE" "required stage cannot be skipped"
out=$(vr "BROWSER VERIFICATION: INCOMPLETE
Limitations: no dev server")
assert_eq "$?" "0" "honest INCOMPLETE is valid"
out=$(vr "everything looks great")
assert_eq "$?" "1" "no status line"

describe "detection: server code inside frontend folders and framework-specific routes"
setconf BROWSER_VERIFICATION=auto
for f in app/api/orders/route.ts pages/api/login.ts app/products/data.server.ts src/server/session.ts db/migrations/001_users.sql supabase/migrations/2.sql; do
	mkdir -p "$P/$(dirname "$f")" && printf 'x\n' >>"$P/$f"
	assert_eq "$(kv decision "$(det)")" "skip" "$f is server-only"
	reset_changes
done
printf 'export function middleware() {}\n' >"$P/middleware.ts"
assert_eq "$(kv decision "$(det)")" "run" "Next.js middleware changes what the browser gets"
reset_changes
mkdir -p "$P/src/routes" && printf 'x\n' >"$P/src/routes/+page.ts"
assert_eq "$(kv decision "$(det)")" "skip" "routes/ is not client routing in a Next.js project"
reset_changes
SK="$TEST_TMP/kit"
new_repo "$SK"
printf '{ "devDependencies": { "@sveltejs/kit": "2.0.0", "svelte": "5.0.0", "vite": "6.0.0" } }\n' >"$SK/package.json"
mkdir -p "$SK/src/routes/cart" "$SK/src/lib/server"
git -C "$SK" add -A && git -C "$SK" commit -qm kit
kpre=$(cd "$SK" && bash "$SCRIPTS/preflight.sh")
kb=$(printf '%s\n' "$kpre" | sed -n 's/^baseline: \([0-9a-f]\{40\}\).*/\1/p')
mkdir -p "$SK/.claude/ticket-dev" && printf 'BROWSER_VERIFICATION=auto\n' >"$SK/.claude/ticket-dev/browser.conf"
printf 'export const load = () => ({})\n' >"$SK/src/routes/cart/+page.ts"
kdet() { (cd "$SK" && bash "$BC" detect --baseline "$kb"); }
assert_eq "$(kv decision "$(kdet)")" "run" "SvelteKit route load function"
assert_contains "$(kv web_project "$(kdet)")" "@sveltejs/kit" "SvelteKit detected"
rm -f "$SK/src/routes/cart/+page.ts"
printf 'x\n' >"$SK/src/routes/cart/+server.ts"
assert_eq "$(kv decision "$(kdet)")" "skip" "SvelteKit endpoint (+server.ts)"
EX="$TEST_TMP/express"
new_repo "$EX"
printf '{ "dependencies": { "express": "4.0.0" } }\n' >"$EX/package.json"
git -C "$EX" add -A && git -C "$EX" commit -qm ex
eb=$(cd "$EX" && bash "$SCRIPTS/preflight.sh" | sed -n 's/^baseline: \([0-9a-f]\{40\}\).*/\1/p')
mkdir -p "$EX/.claude/ticket-dev" "$EX/routes" && printf 'BROWSER_VERIFICATION=auto\n' >"$EX/.claude/ticket-dev/browser.conf"
printf 'x\n' >"$EX/routes/users.js"
out=$(cd "$EX" && bash "$BC" detect --baseline "$eb")
assert_eq "$(kv decision "$out")" "skip" "Express routes are backend"
assert_eq "$(kv web_project "$out")" "no" "an API server is not a web project"

describe "init: per-project setup that never overwrites"
I="$TEST_TMP/initapp"
new_repo "$I"
printf '{ "scripts": { "dev": "next dev" }, "dependencies": { "next": "15.0.0", "react-dom": "19.0.0" } }\n' >"$I/package.json"
: >"$I/pnpm-lock.yaml"
out=$(cd "$I" && bash "$BC" init --dry-run)
assert_contains "$out" "dry_run=would create"
assert_no_file "$I/.claude/ticket-dev/browser.conf" "dry run"
out=$(cd "$I" && bash "$BC" init)
assert_eq "$?" "0" "created"
assert_contains "$(cat "$I/.claude/ticket-dev/browser.conf")" "BROWSER_VERIFICATION=auto"
assert_contains "$(cat "$I/.claude/ticket-dev/browser.conf")" "BROWSER_DEV_COMMAND=pnpm run dev --port {port}" "package manager from the lockfile"
assert_contains "$(cd "$I" && bash "$BC" config)" "BROWSER_VERIFICATION=auto" "the project file is used"
printf 'BROWSER_VERIFICATION=off\n# mine\n' >"$I/.claude/ticket-dev/browser.conf"
out=$(cd "$I" && bash "$BC" init)
assert_eq "$?" "1" "existing file"
assert_contains "$out" "left unchanged"
assert_eq "$(cat "$I/.claude/ticket-dev/browser.conf")" "$(printf 'BROWSER_VERIFICATION=off\n# mine')" "never overwritten"
(cd "$I" && bash "$BC" init --mode sometimes >/dev/null 2>&1)
assert_eq "$?" "2" "invalid mode"
N="$TEST_TMP/nodev"
new_repo "$N"
printf '{ "dependencies": { "vite": "6.0.0" } }\n' >"$N/package.json"
assert_contains "$(cd "$N" && bash "$BC" init --dry-run)" "no \"dev\" script" "no dev script: says so"

describe "the browser refuses other origins; Claude in Chrome needs an explicit opt-in"
setconf BROWSER_VERIFICATION=auto
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc env)
assert_contains "$out" "origin_filter=on"
assert_contains "$out" "chrome=disabled"
cfg=$(cat "$(kv artifacts "$out")/playwright-cli.json")
assert_contains "$cfg" '"allowedOrigins": ['
assert_contains "$cfg" '"http://127.0.0.1:*"'
assert_contains "$cfg" '"http://*.localhost:*"'
assert_not_contains "$cfg" "example.com"
setconf BROWSER_VERIFICATION=auto BROWSER_BLOCK_OTHER_ORIGINS=no BROWSER_ALLOW_CHROME=yes
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc env)
assert_not_contains "$(cat "$(kv artifacts "$out")/playwright-cli.json")" "allowedOrigins" "filter off on request"
assert_contains "$out" "chrome=allowed"
GD="$SCRIPTS/guard.sh"
J='{"tool_name":"mcp__claude-in-chrome__navigate","tool_input":{"url":"http://localhost:3000/"}}'
(cd "$P" && printf '%s' "$J" | bash "$GD" browser) && pass || fail "Chrome allowed with BROWSER_ALLOW_CHROME=yes"
setconf BROWSER_VERIFICATION=auto
(cd "$P" && printf '%s' "$J" | bash "$GD" browser 2>/dev/null) && fail "Chrome used without opt-in" || pass
J2='{"tool_name":"mcp__claude-in-chrome__read_page","tool_input":{}}'
(cd "$P" && printf '%s' "$J2" | bash "$GD" browser 2>/dev/null) && fail "Chrome tool without URL used without opt-in" || pass
assert_contains "$(cat "$SKILL/browser.conf")" "BROWSER_ALLOW_CHROME=no" "shipped default"

describe "redirects: a page outside the allowed hosts stops the stage and blocks PASS"
setconf BROWSER_VERIFICATION=auto
out=$(det)
ART=$(kv artifacts "$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc env)")
post() { (cd "$P" && printf '%s' "$1" | bash "$GD" browser-post 2>&1); }
out=$(post '{"tool_name":"Bash","tool_response":{"stdout":"### Page\n- Page URL: http://127.0.0.1:3100/cart\n- Page Title: Cart"}}')
assert_eq "$?" "0" "allowed page"
assert_no_file "$ART/navigation-violations.log"
out=$(post '{"tool_name":"Bash","tool_response":{"stdout":"- Page URL: chrome-error://chromewebdata/\n"}}')
assert_eq "$?" "0" "a page Chrome blocked is not a violation"
out=$(post '{"tool_name":"Bash","tool_response":{"stdout":"### Ran Playwright code\n- Page URL: https://login.example.com/oauth?next=1\n"}}')
assert_eq "$?" "2" "redirected to an external host"
assert_contains "$out" "https://login.example.com/oauth?next=1"
assert_contains "$out" "Stop browsing"
assert_file "$ART/navigation-violations.log"
deny_b() { (cd "$P" && bash "$GD" browser --command "$1" >/dev/null 2>&1) && fail "browser should block: $1" || pass; }
allow_b() { (cd "$P" && bash "$GD" browser --command "$1" >/dev/null 2>&1) && pass || fail "browser should allow: $1"; }
deny_b "playwright-cli -s=td-x snapshot"
deny_b "playwright-cli -s=td-x goto http://127.0.0.1:3100/"
allow_b "playwright-cli -s=td-x close"
allow_b "bash /x/browser-check.sh server stop"
deny_b "bash /x/browser-check.sh detect --baseline abc"
deny_b "bash /x/browser-check.sh nav-check"
assert_contains "$(bc nav-violations)" "login.example.com"
printf 'BROWSER VERIFICATION: SKIP - nothing\n' >"$TEST_TMP/skip.md"
out=$(bc validate-report "$TEST_TMP/skip.md")
assert_contains "$out" "effective=INCOMPLETE" "any report after leaving the hosts is at most INCOMPLETE"
assert_contains "$out" "left the allowed hosts"
det >/dev/null
assert_no_file "$ART/navigation-violations.log" "a new ticket's detect starts a clean record"
assert_file "$ART/navigation-violations.log.prev" "the old record is kept for diagnosis"
allow_b "playwright-cli -s=td-x snapshot"

describe "worktrees never share a port, browser session or artifact dir"
git -C "$P" worktree add -q "$TEST_TMP/web-wt" -b web-wt 2>/dev/null
e1=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc env)
e2=$(cd "$TEST_TMP/web-wt" && TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bash "$BC" env)
[ "$(kv url "$e1")" != "$(kv url "$e2")" ] && pass || fail "same URL/port in two worktrees"
[ "$(kv exploratory_cmd "$e1")" != "$(kv exploratory_cmd "$e2")" ] && pass || fail "same browser session in two worktrees"
[ "$(kv artifacts "$e1")" != "$(kv artifacts "$e2")" ] && pass || fail "same artifact dir in two worktrees"
assert_contains "$(cd "$TEST_TMP/web-wt" && bash "$BC" server stop)" "nothing started by this ticket" "a worktree never stops the other's server"


describe "tools and setup: Node.js 20+, a browser binary, installed dependencies (never installed for you)"
setconf BROWSER_VERIFICATION=auto
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc tools)
assert_eq "$?" "0" "all present"
assert_contains "$out" "playwright_cli_version=0.1.0"
assert_contains "$out" "node=22.11.0"
assert_contains "$out" "node_ok=yes"
assert_contains "$out" "browser_binary=$NODEDIR/chrome"
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" TICKET_DEV_NODE_BIN="$NODEDIR/node-18.19.0" bc tools)
assert_eq "$?" "3" "old Node is unavailable"
assert_contains "$out" "node_ok=no (found 18.19.0; playwright-cli needs Node.js 20+"
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" TICKET_DEV_NODE_BIN="$NODEDIR/node-18.19.0" bc env)
assert_contains "$out" "exploratory=unavailable" "unsupported Node: no exploratory commands"
assert_contains "$out" "needs Node.js 20+"
assert_contains "$out" "upgrade Node yourself"
assert_not_contains "$out" "exploratory_open=" "never offers a command that cannot run"
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" TICKET_DEV_NODE_BIN="$NODEDIR/missing-node" bc env)
assert_contains "$out" "Node.js was not found"
out=$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" TICKET_DEV_CHROME_CANDIDATES="$NODEDIR/none" PLAYWRIGHT_MCP_EXECUTABLE_PATH= bc env)
assert_contains "$out" "exploratory=playwright-cli" "missing Chrome is a warning, not a guess"
assert_contains "$out" "browser_binary=not found"
assert_contains "$out" "install-browser chrome' yourself"
assert_contains "$(TICKET_DEV_PLAYWRIGHT_CLI= PATH=/usr/bin:/bin bc tools)" "playwright_cli=missing"
setconf 'BROWSER_DEV_COMMAND=npm run dev -- --port {port}'
out=$(bc server start)
assert_eq "$?" "3" "dependencies missing in this checkout"
assert_contains "$out" "dependencies are not installed"
assert_contains "$out" "never installs"
assert_no_file "$P/node_modules" "nothing installed"

describe "detect: a stale report never stands in for this run; the decision is recorded"
setconf BROWSER_VERIFICATION=auto
ART=$(kv artifacts "$(TICKET_DEV_PLAYWRIGHT_CLI="$STUB" bc env)")
printf 'BROWSER VERIFICATION: PASS\n' >"$ART/report.md"
printf 'export const Btn = () => null\n' >"$P/src/components/Btn.tsx"
out=$(det)
assert_eq "$(kv decision "$out")" "run"
assert_no_file "$ART/report.md" "old report moved aside"
assert_file "$ART/report.md.prev"
assert_contains "$(cat "$ART/detect.state")" "decision=run"
assert_contains "$(cat "$ART/detect.state")" "required=no"
reset_changes
printf 'package api\n// x\n' >"$P/internal/api/handler.go"
out=$(det)
assert_eq "$(kv decision "$out")" "skip" "backend-only"
assert_contains "$(cat "$ART/detect.state")" "decision=skip"
out=$(det --override on)
assert_contains "$(cat "$ART/detect.state")" "required=yes" "--browser forces required"
out=$(det --override off)
assert_contains "$(cat "$ART/detect.state")" "decision=skip" "--no-browser"
reset_changes

describe "init: idempotent, web projects only unless forced"
out=$(cd "$I" && rm -f .claude/ticket-dev/browser.conf && bash "$BC" init && bash "$BC" init)
assert_eq "$?" "0" "second init succeeds"
assert_contains "$out" "status=already-enabled (BROWSER_VERIFICATION=auto"
assert_contains "$out" "node_modules is missing" "first init points at missing dependencies"
c1=$(cat "$I/.claude/ticket-dev/browser.conf")
printf '%s\nBROWSER_READY_TIMEOUT=30\n' "$c1" >"$I/.claude/ticket-dev/browser.conf"
(cd "$I" && bash "$BC" init >/dev/null)
assert_contains "$(cat "$I/.claude/ticket-dev/browser.conf")" "BROWSER_READY_TIMEOUT=30" "custom settings preserved"
B="$TEST_TMP/backend"
new_repo "$B"
printf '{ "dependencies": { "express": "4.0.0" } }\n' >"$B/package.json"
out=$(cd "$B" && bash "$BC" init)
assert_eq "$?" "1" "non-web project refused"
assert_contains "$out" "refused=no web framework"
assert_no_file "$B/.claude/ticket-dev/browser.conf" "nothing written"
out=$(cd "$B" && bash "$BC" init --force)
assert_eq "$?" "0" "--force"
assert_file "$B/.claude/ticket-dev/browser.conf"

describe "browser guard: no escape hatches from the isolated session"
for c in "playwright-cli -s=td-x run-code 'async page => page.context().browser()'" "playwright-cli -s=td-x run-code --filename=x.js" \
	"playwright-cli -s=td-x state-load /home/me/auth.json" "playwright-cli -s=td-x state-save /tmp/s.json" "playwright-cli -s=td-x cookie-list" \
	"playwright-cli -s=td-x cookie-get session" "playwright-cli -s=td-x kill-all" "playwright-cli -s=td-x close-all" \
	"playwright-cli -s=td-x route '**/api/*' --body x" "playwright-cli -s=td-x attach --cdp=chrome" "playwright-cli -s=td-x open --config c.json --cdp=http://127.0.0.1:9222" \
	"playwright-cli -s=td-x open --config c.json --endpoint ws://127.0.0.1:1"; do
	deny_b "$c"
done
allow_b "playwright-cli -s=td-x fill e5 'route'"
allow_b "playwright-cli -s=td-x requests --filter route"
allow_b "playwright-cli -s=td-x eval 'document.title'"
allow_b "playwright-cli -s=td-x resize 390 844"
allow_b "playwright-cli -s=td-x video-start /tmp/ticket-dev/x/browser/recording.webm"
allow_b "playwright-cli -s=td-x video-chapter 'J1 open page 2'"
allow_b "playwright-cli -s=td-x video-show-actions"
allow_b "playwright-cli -s=td-x video-stop"
deny_b "playwright-cli video-start /tmp/r.webm"


describe "benchmark: detection and journey counts recorded, no paths or report text"
evs=$(find "$HOME/.local/state/ticket-dev/runs" -path '*/web-*' -name '*.jsonl' -exec cat {} + 2>/dev/null)
assert_contains "$evs" '"event":"browser_detect","decision":"'
assert_contains "$evs" '"frontend_files":"'
assert_contains "$evs" '"event":"browser","verdict":"'
assert_contains "$evs" '"passed":"'
assert_contains "$evs" '"duration":"'
assert_not_contains "$evs" "$P/" "no repository paths"
assert_not_contains "$evs" "Scenario" "no report text"

finish
