#!/usr/bin/env bash
# Draft-PR publication: per-repository target branch, ticket/ feature branches from a
# fresh remote base, and pr-handoff.sh publish (scoped commit, push, one verified draft
# PR, retry-safe). Offline: "GitHub" is a local bare repository reached through
# url.<bare>.insteadOf, and gh is a stateful stub. Nothing leaves the machine.
. "$(dirname "$0")/lib.sh"

unset CLAUDECODE
# Never run from a real checkout: an empty path in `git -C "$X"` must hit a non-repository.
cd "$TEST_TMP" || exit 1
# need_wt PATH: stop this file if a worktree path is empty or outside the test's temp dir.
need_wt() {
	case "$1" in "$TEST_TMP"/?*) ;; *) fail "worktree path '$1' is not inside the test dir; aborting"; finish; exit 1 ;; esac
}
PH="$SCRIPTS/pr-handoff.sh"
TW="$SCRIPTS/ticket-worktree.sh"
BIN="$TEST_TMP/bin"
mkdir -p "$BIN"
export GH_STUB_DIR="$TEST_TMP/gh"
mkdir -p "$GH_STUB_DIR"

# ------------------------------------------------------------------ gh stub
# Emulates the gh commands pr-handoff.sh uses; the --jq output shapes are the ones it asks for.
# Rows in $GH_STUB_DIR/prs: number<TAB>state<TAB>isDraft<TAB>url<TAB>base<TAB>head<TAB>owner<TAB>title
cat >"$BIN/gh" <<'EOF'
#!/usr/bin/env bash
d=$GH_STUB_DIR
{ printf 'gh'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >>"$d/log"
touch "$d/prs"
sub="$1 ${2:-}"
shift 2 2>/dev/null
repo="" head="" base="" title="" bodyf="" draft=false jq="" num=""
while [ $# -gt 0 ]; do
	case "$1" in
	--repo) repo=$2; shift ;; --head) head=$2; shift ;; --base) base=$2; shift ;;
	--title) title=$2; shift ;; --body-file) bodyf=$2; shift ;; --draft) draft=true ;;
	--jq) jq=$2; shift ;; --json | --state | --hostname) shift ;;
	-*) ;; *) num=$1 ;;
	esac
	shift
done
case "$sub" in
"auth status") exit "${GH_STUB_AUTH:-0}" ;;
"pr list")
	[ "${GH_STUB_LIST_FAIL:-0}" = 1 ] && exit 1
	awk -F '\t' -v h="$head" '$6 == h && tolower($7) == "acme" { print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $5 }' "$d/prs" | sort -rn ;;
"pr create")
	[ "${GH_STUB_CREATE_FAIL:-0}" = 1 ] && { echo "GraphQL: something went wrong" >&2; exit 1; }
	git --git-dir="$GH_STUB_BARE" rev-parse -q --verify "refs/heads/$head" >/dev/null || { echo "head branch not pushed" >&2; exit 1; }
	[ "${GH_STUB_IGNORE_DRAFT:-0}" = 1 ] && draft=false
	n=$(( $(wc -l <"$d/prs") + 1 ))
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" OPEN "$draft" "https://github.com/acme/app/pull/$n" "$base" "$head" acme "$title" >>"$d/prs"
	cp "$bodyf" "$d/body-$n"
	[ "${GH_STUB_CREATE_LOST:-0}" = 1 ] && { echo "connection reset" >&2; exit 1; }
	echo "https://github.com/acme/app/pull/$n" ;;
"pr view")
	row=$(awk -F '\t' -v n="$num" '$1 == n' "$d/prs")
	[ -n "$row" ] || exit 1
	if [ "$jq" = .body ]; then cat "$d/body-$num" 2>/dev/null; else printf '%s\n' "$row"; fi ;;
*) echo "gh stub: unsupported $sub" >&2; exit 1 ;;
esac
EOF
chmod +x "$BIN/gh"
export TICKET_DEV_GH_BIN="$BIN/gh"
export TICKET_DEV_NET_TIMEOUT=20

# ------------------------------------------------------------------ fake GitHub remote
BARE="$TEST_TMP/github/acme/app.git"
export GH_STUB_BARE="$BARE"
seed="$TEST_TMP/seed"
new_repo "$seed"
mkdir -p "$seed/src" && printf 'v1\n' >"$seed/src/app.js" && git -C "$seed" add -A && git -C "$seed" commit -qm app
git -C "$seed" branch develop && git -C "$seed" branch staging && git -C "$seed" branch ticket/old-abc123
mkdir -p "$(dirname "$BARE")"
git clone -q --bare "$seed" "$BARE"
git --git-dir="$BARE" symbolic-ref HEAD refs/heads/main

R="$TEST_TMP/app"
git clone -q "$BARE" "$R"
git -C "$R" remote set-url origin https://github.com/acme/app.git
git -C "$R" config "url.$BARE.insteadOf" https://github.com/acme/app.git
ph() { (cd "$1" && shift && bash "$PH" "$@"); }

describe "first use: an explicit target choice is required, nothing is assumed"
out=$(ph "$R" setup 2>&1)
assert_eq "$?" "3" "setup exit (needs a choice)"
assert_contains "$out" "setup=needed"
assert_contains "$out" "repo=github.com/acme/app"
assert_contains "$out" "base_check=unset"
assert_contains "$out" "branches=main develop staging" "remote branches (remote default first, labelled)"
assert_contains "$out" "remote_default=main"
assert_not_contains "$out" "ticket/old" "feature branches are not offered as targets"
assert_eq "$(git -C "$R" config --get ticket-dev.prBase)" "" "no default invented"
assert_contains "$(ph "$R" status --summary)" "target=unset" "preflight line"

describe "set-base validates against the remote and saves per repository"
out=$(ph "$R" set-base nope 2>&1)
assert_eq "$?" "2" "unknown branch refused"
assert_contains "$out" "does not exist on origin"
ph "$R" set-base ticket/old-abc123 >/dev/null 2>&1
assert_eq "$?" "2" "a ticket branch is not a target"
assert_eq "$(git -C "$R" config --get ticket-dev.prBase)" "" "nothing saved after refusals"
out=$(ph "$R" set-base develop 2>&1)
assert_eq "$?" "0" "set-base"
assert_eq "$(git -C "$R" config --get ticket-dev.prBase)" "develop" "saved target"
assert_eq "$(git -C "$R" config --get ticket-dev.prRepo)" "github.com/acme/app" "saved identity"
out=$(ph "$R" setup 2>&1)
assert_eq "$?" "0" "setup ready"
assert_contains "$out" "setup=ready"
assert_contains "$out" "base=develop"
assert_eq "$(git -C "$R" status --porcelain)" "" "settings never touch the working tree"
assert_not_contains "$(git -C "$R" config --list --show-origin | grep ticket-dev)" ".gitconfig" "stored in the repository's local config only"

describe "a second repository keeps its own target"
B2="$TEST_TMP/github/acme/other.git"
git clone -q --bare "$seed" "$B2"
R2="$TEST_TMP/other"
git clone -q "$B2" "$R2"
git -C "$R2" remote set-url origin git@github.com:acme/other.git
git -C "$R2" config "url.$B2.insteadOf" git@github.com:acme/other.git
assert_contains "$(ph "$R2" setup 2>&1)" "base_check=unset" "other repository asks"
ph "$R2" set-base staging >/dev/null
assert_eq "$(git -C "$R2" config --get ticket-dev.prBase)" "staging" "other repository target"
assert_eq "$(git -C "$R" config --get ticket-dev.prBase)" "develop" "first repository unchanged"

describe "identity changes and deleted targets trigger reselection"
git -C "$R2" remote set-url origin https://github.com/acme/renamed.git
git -C "$R2" config "url.$B2.insteadOf" https://github.com/acme/renamed.git
out=$(ph "$R2" setup 2>&1)
assert_eq "$?" "3" "repo changed"
assert_contains "$out" "base_check=repo-changed"
git -C "$R2" remote set-url origin git@github.com:acme/other.git
git -C "$R2" config "url.$B2.insteadOf" git@github.com:acme/other.git
git --git-dir="$B2" branch -q -D staging
out=$(ph "$R2" setup 2>&1)
assert_eq "$?" "3" "target deleted"
assert_contains "$out" "base_check=missing"
assert_not_contains "$out" "base=main" "never falls back to main"
ph "$R2" reset >/dev/null
assert_eq "$(git -C "$R2" config --get ticket-dev.prBase)" "" "reset forgets the target"

describe "non-GitHub remotes, opt-out and unreachable remotes are reported, never guessed"
R3="$TEST_TMP/gl"
new_repo "$R3"
git -C "$R3" remote add origin https://gitlab.com/acme/app.git
out=$(ph "$R3" setup 2>&1)
assert_eq "$?" "3" "gitlab"
assert_contains "$out" "setup=unavailable"
assert_contains "$(ph "$R3" status --summary)" "publish=unavailable"
git -C "$R3" config ticket-dev.prPublish off
assert_contains "$(ph "$R3" status --summary)" "publish=off"
R4="$TEST_TMP/offline"
git clone -q "$BARE" "$R4"
git -C "$R4" remote set-url origin https://github.com/acme/gone.git
git -C "$R4" config url."$TEST_TMP/missing.git".insteadOf https://github.com/acme/gone.git
out=$(ph "$R4" setup 2>&1)
assert_eq "$?" "3" "unreachable"
assert_contains "$out" "cannot list branches"
out=$(cd "$R" && GIT_CONFIG_COUNT=0 bash "$PH" identity)
assert_contains "$out" "repo=acme/app"
git -C "$R4" remote set-url origin https://x-access-token:SECRET123@github.com/acme/app.git
out=$(ph "$R4" identity 2>&1; ph "$R4" status 2>&1)
assert_not_contains "$out" "SECRET123" "credentials in the remote URL are never printed"
assert_contains "$out" "repo=acme/app"

# ------------------------------------------------------------------ feature branches
# Developer's own uncommitted work in the main checkout: must survive everything below.
printf 'dev edit\n' >>"$R/README.md"
printf 'notes\n' >"$R/notes.txt"
DEV_STATE=$( (git -C "$R" status --porcelain; git -C "$R" diff) | cksum)
# The remote moves on after the clone: the local origin/develop is stale.
git -C "$seed" checkout -q develop && printf 'v2\n' >"$seed/src/app.js" && git -C "$seed" commit -qam v2
git -C "$seed" push -q "$BARE" develop
FRESH=$(git --git-dir="$BARE" rev-parse develop)
assert_eq "$([ "$(git -C "$R" rev-parse origin/develop)" != "$FRESH" ] && echo stale)" "stale" "local copy is stale"

describe "create --pr: a new ticket/ branch from the freshly fetched target"
out=$(cd "$R" && bash "$TW" create improve-receipt-validation --base develop --pr 2>&1)
assert_eq "$?" "0" "create --pr"
WT=$(kv worktree "$out")
BR=$(kv branch "$out")
need_wt "$WT"
case "$BR" in ticket/improve-receipt-validation-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) pass ;; *) fail "branch name '$BR'" ;; esac
git check-ref-format --branch "$BR" >/dev/null && pass || fail "valid ref"
assert_eq "$(git -C "$WT" rev-parse HEAD)" "$FRESH" "starts at the remote's current develop"
assert_eq "$(git -C "$WT" symbolic-ref --short HEAD)" "$BR" "checked out"
assert_eq "$(git -C "$WT" config --get "branch.$BR.merge")" "" "no upstream (cannot push to develop by accident)"
assert_contains "$(ph "$WT" status --summary)" "checkout=ticket-branch branch=$BR" "preflight recognizes the ticket worktree"
assert_contains "$(ph "$WT" setup 2>&1)" "base=develop" "linked worktree shares the repository's target"
out2=$(cd "$R" && bash "$TW" create improve-receipt-validation --base develop --pr 2>&1)
BR2=$(kv branch "$out2")
WT2=$(kv worktree "$out2")
need_wt "$WT2"
[ -n "$BR2" ] && [ "$BR2" != "$BR" ] && pass || fail "a second run gets its own branch ($BR2)"
(cd "$R" && bash "$TW" create x --base ticket/old-abc123 --pr >/dev/null 2>&1)
assert_eq "$?" "2" "a ticket branch is never a PR base"
(cd "$R4" && bash "$TW" create y --base develop --pr >/dev/null 2>&1)
assert_eq "$?" "2" "no worktree from a remote that cannot be fetched"
assert_no_file "$R4/.claude/worktrees" "nothing created"
(cd "$R3" && bash "$TW" create z --base main --pr >/dev/null 2>&1)
assert_eq "$?" "2" "non-GitHub remote refused"
cleanbranch=$(cd "$R" && bash "$TW" clean "${WT2##*/}" --delete-branch 2>&1)
assert_contains "$cleanbranch" "Kept branch $BR2" "clean resolves the ticket/ branch (unmerged, so kept)"

# ------------------------------------------------------------------ publish helpers
tmp_of() { bash "$SCRIPTS/ticket-env.sh" "$1" | sed -n 's/^tmp=//p'; }
report() { # dir: a valid verifier report, saved after the edits
	sleep 1
	cat >"$(tmp_of "$1")/verifier-report.md" <<'R'
VERDICT: PASS
[PASS] unit (exit 0, 2s) - API_KEY=abc123 npm test -- src/receipts
[PASS] lint (exit 0, 1s) - npx eslint src
Acceptance criteria:
- AC1 MET COVERED - passed in unit
R
}
publish() { # dir [args...] < bullets
	_d=$1; shift
	(cd "$_d" && bash "$PH" publish --status DONE --title "Improve receipt item validation" \
		--baseline "$(git -C "$_d" rev-parse HEAD)" "$@")
}
bullets() { printf -- '- Reject receipt items with a negative quantity\n- Show the validation message next to the item\n'; }
creates() { _n=$(grep -c '\[pr\] \[create\]' "$GH_STUB_DIR/log" 2>/dev/null); echo "${_n:-0}"; }

describe "publication refuses without its preconditions, changing nothing"
printf 'v3\n' >"$WT/src/app.js"
printf 'export const x = 1\n' >"$WT/src/receipt.js"
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "no verifier report"
assert_contains "$out" "no saved verifier report"
report "$WT"
for st in PARTIAL BLOCKED "PLAN ONLY" ""; do
	out=$(bullets | (cd "$WT" && bash "$PH" publish --status "$st" --title "Improve receipt item validation" --baseline HEAD) 2>&1)
	assert_eq "$?" "1" "status '$st' never publishes"
done
out=$(bullets | publish "$R" 2>&1)
assert_eq "$?" "1" "main checkout"
assert_contains "$out" "not created for PR publication"
for t in "Fix bug" "Update" "short"; do
	bullets | publish "$WT" --title "$t" >/dev/null 2>&1
	assert_eq "$?" "1" "generic title '$t'"
done
out=$(printf -- '- a\n- b\n- c\n- d\n- e\n- f\n- g\n' | publish "$WT" 2>&1)
assert_eq "$?" "1" "too many bullets"
out=$(printf '## Extra\n' | publish "$WT" 2>&1)
assert_eq "$?" "1" "no extra sections"
sed -i.bak 's/^VERDICT: PASS/VERDICT: FAIL/; s/^\[PASS\] unit (exit 0/[FAIL] unit (exit 1/' "$(tmp_of "$WT")/verifier-report.md"
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "failed verification"
assert_contains "$out" "not PASS"
report "$WT"
sleep 1
printf 'v4\n' >"$WT/src/app.js"
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "edited after verification"
assert_contains "$out" "changed after the last verification"
report "$WT"
printf 'TOKEN=1\n' >"$WT/src/.env.local"
printf 'debug\n' >"$WT/src/debug.log"
report "$WT"
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "secret and log files"
assert_contains "$out" "src/.env.local (credential or secret file)"
assert_contains "$out" "src/debug.log"
rm -f "$WT/src/.env.local" "$WT/src/debug.log"
printf 'const k = "AKIAABCDEFGHIJKLMNOP"\n' >"$WT/src/keys.js"
report "$WT"
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "credential in content"
assert_contains "$out" "aws access key"
assert_eq "$(git -C "$WT" diff --cached --name-only)" "" "index restored after a refusal"
rm -f "$WT/src/keys.js"
report "$WT"
git -C "$WT" add src/app.js
out=$(bullets | publish "$WT" 2>&1)
assert_eq "$?" "1" "pre-staged index"
git -C "$WT" reset -q
assert_eq "$(git -C "$WT" rev-parse HEAD)" "$FRESH" "no commit after any refusal"
assert_eq "$(git --git-dir="$BARE" rev-parse -q --verify "refs/heads/$BR")" "" "nothing pushed"
assert_eq "$(creates)" "0" "no PR"

describe "gh missing or unauthenticated: stop before committing"
out=$(bullets | TICKET_DEV_GH_BIN="$TEST_TMP/nope/gh" publish "$WT" 2>&1)
assert_eq "$?" "3" "gh missing"
assert_contains "$out" "publish=SETUP_NEEDED"
assert_contains "$out" "not installed"
out=$(bullets | GH_STUB_AUTH=1 publish "$WT" 2>&1)
assert_eq "$?" "3" "gh unauthenticated"
assert_contains "$out" "gh auth login"
assert_eq "$(git -C "$WT" rev-parse HEAD)" "$FRESH" "work stays uncommitted and intact"
assert_eq "$(cat "$WT/src/receipt.js")" "export const x = 1" "files intact"

describe "push failure keeps the local commit; the retry continues"
# A pre-existing untracked file recorded at baseline is the developer's, never committed.
printf 'mine\n' >"$WT/scratch.txt"
UNT=$( (cd "$WT" && printf '%s %s\n' "$(git hash-object scratch.txt)" scratch.txt) | git -C "$WT" hash-object -w --stdin)
report "$WT"
mkdir -p "$BARE/hooks" && printf '#!/bin/sh\necho "denied by test" >&2\nexit 1\n' >"$BARE/hooks/pre-receive" && chmod +x "$BARE/hooks/pre-receive"
out=$(bullets | publish "$WT" --untracked-at-baseline "$UNT" 2>&1)
assert_eq "$?" "4" "partial"
assert_contains "$out" "commit=SUCCESS"
assert_contains "$out" "push=FAILED"
assert_contains "$out" "handoff=PARTIAL"
C=$(git -C "$WT" rev-parse HEAD)
[ "$C" != "$FRESH" ] && pass || fail "commit kept"
assert_eq "$(git -C "$WT" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ')" "src/app.js src/receipt.js " "only the ticket's files"
assert_eq "$(git -C "$WT" status --porcelain)" "?? scratch.txt" "developer's untracked file left alone"
assert_eq "$(git -C "$WT" log -1 --format=%s)" "Improve receipt item validation" "commit subject"
assert_eq "$(creates)" "0" "no PR without a pushed branch"
rm -f "$BARE/hooks/pre-receive"

describe "retry: push once, one draft PR, verified on GitHub"
out=$(publish "$WT" </dev/null 2>&1)
assert_eq "$?" "0" "published"
assert_contains "$out" "commit=SKIPPED"
assert_contains "$out" "push=SUCCESS origin/$BR"
assert_contains "$out" "pr=CREATED #1"
assert_contains "$out" "pr_status=DRAFT"
assert_contains "$out" "pr_url=https://github.com/acme/app/pull/1"
assert_contains "$out" "verify=SUCCESS"
assert_contains "$out" "handoff=DONE"
assert_eq "$(git --git-dir="$BARE" rev-parse "refs/heads/$BR")" "$C" "feature branch pushed"
assert_eq "$(git --git-dir="$BARE" rev-parse develop)" "$FRESH" "target untouched"
assert_eq "$(git --git-dir="$BARE" rev-parse main)" "$(git -C "$seed" rev-parse main)" "main untouched"
assert_eq "$(git --git-dir="$BARE" tag | wc -l | tr -d ' ')" "0" "no tags pushed"
L=$(cat "$GH_STUB_DIR/log")
assert_contains "$L" "[pr] [create] [--repo] [acme/app] [--draft] [--base] [develop] [--head] [$BR] [--title] [Improve receipt item validation]"
for bad in merge ready edit --reviewer --assignee --label --web "repo edit" api; do assert_not_contains "$L" "[$bad]" "gh $bad never used"; done
BODY=$(cat "$GH_STUB_DIR/body-1")
EXPECTED='## Description:

- Reject receipt items with a negative quantity
- Show the validation message next to the item

## Testing

- `API_KEY=*** npm test -- src/receipts` — Passed
- `npx eslint src` — Passed

[Test Recording to be added]'
assert_eq "$BODY" "$EXPECTED" "PR description"
assert_eq "$(printf '%s\n' "$BODY" | grep -c '^## ')" "2" "exactly two sections"
assert_eq "$(printf '%s\n' "$BODY" | tail -n 1)" "[Test Recording to be added]" "placeholder last"
assert_contains "$(ph "$WT" status --summary)" "state=published"
assert_eq "$( (git -C "$R" status --porcelain; git -C "$R" diff) | cksum)" "$DEV_STATE" "main checkout's own changes untouched"

describe "re-running never duplicates"
out=$(publish "$WT" </dev/null 2>&1)
assert_eq "$?" "0" "idempotent"
assert_contains "$out" "push=SKIPPED"
assert_contains "$out" "pr=EXISTING #1"
assert_eq "$(creates)" "1" "still one create"

describe "PR creation failure keeps the pushed branch; lost responses are found, not duplicated"
new_ticket() { # name -> sets WT BR, with one change and a fresh report
	_o=$(cd "$R" && bash "$TW" create "$1" --base develop --pr 2>&1)
	WT=$(kv worktree "$_o"); BR=$(kv branch "$_o")
	need_wt "$WT"
	printf '%s\n' "$1" >"$WT/src/$1.js"
	report "$WT"
}
new_ticket fix-duplicate-stamp
out=$(bullets | GH_STUB_CREATE_FAIL=1 publish "$WT" --title "Fix duplicate stamp redemption" 2>&1)
assert_eq "$?" "4" "create failed"
assert_contains "$out" "pr=FAILED"
assert_contains "$out" "the branch is pushed"
[ -n "$(git --git-dir="$BARE" rev-parse -q --verify "refs/heads/$BR")" ] && pass || fail "branch stays pushed"
out=$(GH_STUB_CREATE_LOST=1 publish "$WT" --title "Fix duplicate stamp redemption" </dev/null 2>&1)
assert_eq "$?" "0" "lost response recovered"
assert_contains "$out" "reusing it"
assert_eq "$(creates)" "3" "one PR per branch (the failed call created none)"
assert_eq "$(awk -F '\t' -v h="$BR" '$6 == h' "$GH_STUB_DIR/prs" | wc -l | tr -d ' ')" "1" "no duplicate"

describe "closed or merged PRs are not recreated without confirmation"
new_ticket add-attendance-checks
printf '99\tCLOSED\ttrue\thttps://github.com/acme/app/pull/99\tdevelop\t%s\tacme\told\n' "$BR" >>"$GH_STUB_DIR/prs"
before=$(creates)
out=$(bullets | publish "$WT" --title "Add attendance location accuracy checks" 2>&1)
assert_eq "$?" "4" "needs confirmation"
assert_contains "$out" "pr=NEEDS_CONFIRMATION"
assert_contains "$out" "CLOSED"
assert_eq "$(creates)" "$before" "nothing created"
out=$(publish "$WT" --title "Add attendance location accuracy checks" --recreate </dev/null 2>&1)
assert_eq "$?" "0" "explicit confirmation"
assert_contains "$out" "pr=CREATED"

describe "a PR marked ready for review stays as it is"
new_ticket mobile-settings
printf '50\tOPEN\tfalse\thttps://github.com/acme/app/pull/50\tdevelop\t%s\tacme\tMobile\n' "$BR" >>"$GH_STUB_DIR/prs"
before=$(creates)
out=$(bullets | publish "$WT" --title "Improve mobile settings layout" 2>&1)
assert_eq "$?" "0" "reused"
assert_contains "$out" "pr=EXISTING #50"
assert_contains "$out" "READY FOR REVIEW"
assert_eq "$(creates)" "$before" "no new PR"
assert_not_contains "$(cat "$GH_STUB_DIR/log")" "[ready]" "never toggled"

describe "a PR that GitHub does not show as a draft is reported, not claimed"
new_ticket not-a-draft
out=$(bullets | GH_STUB_IGNORE_DRAFT=1 publish "$WT" --title "Improve receipt totals rounding" 2>&1)
assert_eq "$?" "4" "verification failed"
assert_contains "$out" "verify=FAILED"
assert_contains "$out" "not a draft"
assert_not_contains "$out" "handoff=DONE"

describe "browser evidence: a failed report blocks publication, a skipped one is labelled"
new_ticket browser-check
mkdir -p "$(tmp_of "$WT")/browser"
printf 'BROWSER VERIFICATION: FAIL\n- Scenario: open the receipt\n  Result: FAIL\n  Observed: error page\n  Evidence: console error\n' >"$(tmp_of "$WT")/browser/report.md"
out=$(bullets | publish "$WT" --title "Improve receipt page errors" 2>&1)
assert_eq "$?" "1" "browser FAIL refuses"
assert_contains "$out" "browser verification is FAIL"
printf 'BROWSER VERIFICATION: SKIP\nLimitations: no UI change\n' >"$(tmp_of "$WT")/browser/report.md"
out=$(bullets | publish "$WT" --title "Improve receipt page errors" 2>&1)
assert_eq "$?" "0" "browser SKIP publishes"
n=$(kv pr "$out" | sed 's/^CREATED #//')
assert_contains "$(cat "$GH_STUB_DIR/body-$n")" "- Browser verification (exploratory, not an automated test) — Skipped
" "browser line kept apart from automated tests"

describe "browser stage due by detect: no report or a SKIP in required mode never publishes"
new_ticket browser-due
mkdir -p "$(tmp_of "$WT")/browser"
printf 'decision=run\nrequired=no\nmode=auto\nts=1\n' >"$(tmp_of "$WT")/browser/detect.state"
head0=$(git -C "$WT" rev-parse HEAD)
c0=$(creates)
out=$(bullets | publish "$WT" --title "Improve receipt page layout" 2>&1)
assert_eq "$?" "1" "detect said run, no report"
assert_contains "$out" "browser verification was due"
assert_eq "$(git -C "$WT" rev-parse HEAD)" "$head0" "nothing committed"
assert_eq "$(creates)" "$c0" "no PR created"
printf 'decision=run\nrequired=yes\nmode=required\nts=1\n' >"$(tmp_of "$WT")/browser/detect.state"
printf 'BROWSER VERIFICATION: SKIP\nLimitations: tool missing\n' >"$(tmp_of "$WT")/browser/report.md"
out=$(bullets | publish "$WT" --title "Improve receipt page layout" 2>&1)
assert_eq "$?" "1" "required mode: SKIP is not enough"
assert_contains "$out" "browser verification is INCOMPLETE"
printf 'decision=skip\nrequired=no\nmode=auto\nts=1\n' >"$(tmp_of "$WT")/browser/detect.state"
rm -f "$(tmp_of "$WT")/browser/report.md"
out=$(bullets | publish "$WT" --title "Improve receipt page layout" 2>&1)
assert_eq "$?" "0" "detect skipped the stage (backend-only): publishes"

describe "verification MP4: optional never blocks, required must exist, and it stays out of the PR"
new_ticket verification-mp4
B="$(tmp_of "$WT")/browser"
mkdir -p "$B/recordings" && printf 'x\n' >"$B/j1-after.yml"
printf 'BROWSER VERIFICATION: PASS\n- Scenario: J1 open the receipt\n  Expected: total shown\n  Observed: total shown\n  Result: PASS\n  Evidence: %s/j1-after.yml\nConsole/navigation errors: none\nResponsive checks: n/a - text only\n' "$B" >"$B/report.md"
vstate() { printf 'decision=run\nrequired=no\nmode=auto\nts=1\nartifact_recording=%s\n' "$1" >"$B/detect.state"; }
printf 'status=FAILED\nreason=the browser is not open\n' >"$B/recordings/recording.state"
vstate required
out=$(bullets | publish "$WT" --title "Improve receipt totals layout" 2>&1)
assert_eq "$?" "1" "required and missing"
assert_contains "$out" "BROWSER_RECORDING=required but the verification recording is FAILED: the browser is not open"
printf 'mp4\n' >"$WT/verification.mp4"
vstate on
out=$(bullets | publish "$WT" --title "Improve receipt totals layout" 2>&1)
assert_eq "$?" "1" "an MP4 inside the checkout"
assert_contains "$out" "verification.mp4 (log, database, local setting or generated artifact)"
rm -f "$WT/verification.mp4"
printf 'decision=run\nrequired=yes\nmode=required\nts=1\nartifact_recording=on\n' >"$B/detect.state"
sed 's/^BROWSER VERIFICATION: PASS/BROWSER VERIFICATION: FAIL/; s/Result: PASS/Result: FAIL/' "$B/report.md" >"$B/r" && cp "$B/report.md" "$B/ok" && mv "$B/r" "$B/report.md"
printf '\000\000\000\044ftypisom\000\000moov' >"$B/recordings/verification.mp4"
printf 'status=SAVED\nreason=\n' >"$B/recordings/recording.state"
out=$(bullets | publish "$WT" --title "Improve receipt totals layout" 2>&1)
assert_eq "$?" "1" "a saved video never makes a failed verification publishable"
assert_contains "$out" "browser verification is FAIL"
mv "$B/ok" "$B/report.md"
vstate required
out=$(bullets | publish "$WT" --title "Improve receipt totals layout" 2>&1)
assert_eq "$?" "0" "required and saved"
n=$(kv pr "$out" | sed 's/^CREATED #//')
assert_eq "$(tail -n 1 "$GH_STUB_DIR/body-$n")" "[Test Recording to be added]" "placeholder unchanged"
assert_not_contains "$(cat "$GH_STUB_DIR/body-$n")" ".mp4" "no local path in the PR"
assert_not_contains "$(git -C "$WT" show --name-only --format= HEAD)" ".mp4" "no video in the commit"
new_ticket verification-mp4-optional
B="$(tmp_of "$WT")/browser"
mkdir -p "$B" && printf 'x\n' >"$B/j1-after.yml"
printf 'BROWSER VERIFICATION: PASS\n- Scenario: J1 open the receipt\n  Expected: total shown\n  Observed: total shown\n  Result: PASS\n  Evidence: %s/j1-after.yml\nConsole/navigation errors: none\nResponsive checks: n/a - text only\n' "$B" >"$B/report.md"
vstate on
out=$(bullets | publish "$WT" --title "Improve receipt totals spacing" 2>&1)
assert_eq "$?" "0" "optional and missing still publishes"

describe "test recording: asked once per repository, saved in its local config"
out=$(ph "$R" setup 2>&1)
assert_contains "$out" "recording=unset" "never asked yet"
assert_contains "$(ph "$R" status --summary)" "recording=unset" "preflight line"
ph "$R" set-recording maybe >/dev/null 2>&1
assert_eq "$?" "2" "only on, off or ask"
ph "$R" set-recording >/dev/null 2>&1
assert_eq "$?" "2" "a value is required"
assert_eq "$(git -C "$R" config --get ticket-dev.prRecording)" "" "nothing saved after refusals"
out=$(ph "$R" set-recording off 2>&1)
assert_eq "$?" "0" "set-recording off"
assert_eq "$(git -C "$R" config --get ticket-dev.prRecording)" "off" "saved"
assert_contains "$(ph "$R" setup 2>&1)" "recording=off" "setup reports the choice"
assert_contains "$(ph "$R2" setup 2>&1)" "recording=unset" "another repository keeps its own choice"
assert_not_contains "$(git -C "$R" config --list --show-origin | grep prRecording)" ".gitconfig" "local config only"

describe "recording off: no placeholder in the PR"
new_ticket rec-off
assert_contains "$(ph "$WT" setup 2>&1)" "recording=off" "linked worktree shares the choice"
out=$(bullets | publish "$WT" --title "Improve receipt rounding notes" 2>&1)
assert_eq "$?" "0" "published"
assert_not_contains "$out" "recording=" "no recording line"
n=$(kv pr "$out" | sed 's/^CREATED #//')
assert_not_contains "$(cat "$GH_STUB_DIR/body-$n")" "Test Recording" "placeholder dropped"
assert_eq "$(tail -n 1 "$GH_STUB_DIR/body-$n")" '- `npx eslint src` — Passed' "Testing section ends with the checks"

describe "recording on: a passing browser probe makes the recording due after publication"
ph "$R" set-recording on >/dev/null
new_ticket rec-on
B="$(tmp_of "$WT")/browser"
mkdir -p "$B" && printf 'x\n' >"$B/j1-after.yml"
printf 'BROWSER VERIFICATION: PASS\n- Scenario: J1 open the receipt\n  Expected: total shown\n  Observed: total shown\n  Result: PASS\n  Evidence: %s/j1-after.yml\nConsole/navigation errors: none\nResponsive checks: n/a - text only\n' "$B" >"$B/report.md"
out=$(bullets | publish "$WT" --title "Improve receipt totals display" 2>&1)
assert_eq "$?" "0" "published"
n=$(kv pr "$out" | sed 's/^CREATED #//')
assert_contains "$out" "recording=due (pr-recording.sh start --pr $n" "recording stage named with the PR number"
assert_eq "$(tail -n 1 "$GH_STUB_DIR/body-$n")" "[Test Recording to be added]" "placeholder is the drop target"
assert_contains "$(cat "$GH_STUB_DIR/body-$n")" "Browser verification (exploratory, not an automated test) — PASS"
out=$(publish "$WT" --title "Improve receipt totals display" </dev/null 2>&1)
assert_contains "$out" "recording=due" "a re-run says so again"

describe "description text in <angle brackets> is wrapped in backticks (GitHub drops it as HTML)"
new_ticket placeholders
out=$(printf -- '- Show <client name> in the banner\n- Keep `<Banner>` and <b>bold</b> as typed\n' | publish "$WT" --title "Show the client name in the banner" 2>&1)
assert_eq "$?" "0" "published"
n=$(kv pr "$out" | sed 's/^CREATED #//')
BODY=$(cat "$GH_STUB_DIR/body-$n")
assert_contains "$BODY" '- Show `<client name>` in the banner' "placeholder wrapped"
assert_contains "$BODY" '- Keep `<Banner>` and `<b>`bold`</b>` as typed' "code spans left alone, tags wrapped"

describe "recording on, but no browser stage ran: nothing to attach"
new_ticket rec-none
out=$(bullets | publish "$WT" --title "Improve receipt API errors" 2>&1)
assert_eq "$?" "0" "published"
assert_contains "$out" "recording=none"
n=$(kv pr "$out" | sed 's/^CREATED #//')
assert_not_contains "$(cat "$GH_STUB_DIR/body-$n")" "Test Recording" "no empty placeholder"
ph "$R" set-recording ask >/dev/null
assert_eq "$(git -C "$R" config --get ticket-dev.prRecording)" "" "ask forgets the choice"

describe "ticket key: the title becomes 'KEY: ticket title'"
new_ticket phi-88
for k in phi-88 PHI88 "PHI-88 x" "-1" "PHI-"; do
	out=$(bullets | publish "$WT" --ticket "$k" --title "Say whose view the Reporting demo shows" 2>&1)
	assert_eq "$?" "1" "invalid key '$k' refused"
done
assert_contains "$out" "not a ticket key like PHI-88"
out=$(bullets | publish "$WT" --ticket PHI-88 --title "PHI-88: Fix" 2>&1)
assert_eq "$?" "1" "the text after the key is still checked"
out=$(bullets | publish "$WT" --ticket PHI-88 --title "PHI-88: Say whose view the Reporting demo shows" 2>&1)
assert_eq "$?" "0" "published"
assert_contains "$(cat "$GH_STUB_DIR/log")" "[--title] [PHI-88: Say whose view the Reporting demo shows]" "key written once"
assert_eq "$(git -C "$WT" log -1 --format=%s)" "PHI-88: Say whose view the Reporting demo shows" "commit subject"
new_ticket phi-89
out=$(bullets | publish "$WT" --ticket PHI-89 --title "Show the account owner on the Reporting demo" 2>&1)
assert_eq "$?" "0" "published"
assert_contains "$(cat "$GH_STUB_DIR/log")" "[--title] [PHI-89: Show the account owner on the Reporting demo]" "key prefixed"
out=$(publish "$WT" </dev/null 2>&1)
assert_eq "$?" "0" "a retry without --ticket keeps the saved title"
assert_contains "$out" "pr=EXISTING"

describe "an existing remote branch with other commits is never overwritten"
new_ticket collide
git -C "$seed" push -q "$BARE" "main:refs/heads/$BR"
out=$(bullets | publish "$WT" --title "Improve collision handling" 2>&1)
assert_eq "$?" "4" "refused push"
assert_contains "$out" "never force-pushed"
assert_eq "$(git --git-dir="$BARE" rev-parse "refs/heads/$BR")" "$(git -C "$seed" rev-parse main)" "remote branch untouched"

describe "commits made outside publication are not published"
new_ticket manual
git -C "$WT" add -A && git -C "$WT" commit -qm manual
out=$(bullets | publish "$WT" --title "Improve manual commit handling" 2>&1)
assert_eq "$?" "1" "refused"
assert_contains "$out" "not made by publication"

describe "the script never pushes with force, tags or other refspecs"
src=$(cat "$PH")
assert_not_contains "$src" "--force" "no force"
assert_not_contains "$src" "push -f" "no -f"
assert_not_contains "$src" "--tags" "no tags"
assert_not_contains "$src" "add -A" "no blanket staging"
assert_not_contains "$src" "add ." "no blanket staging"
assert_not_contains "$src" "--no-verify" "hooks never bypassed"
assert_not_contains "$src" "pr ready" "never ready for review"
assert_not_contains "$src" "pr merge" "never merges"
assert_not_contains "$src" "eval " "no eval"

finish
