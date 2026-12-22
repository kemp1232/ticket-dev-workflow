#!/usr/bin/env bash
# pr-handoff.sh - the only stage of /ticket-dev that commits, pushes and opens a pull
# request: one draft PR per verified ticket, from the ticket's own feature branch.
#
#   pr-handoff.sh status [--summary]     offline: PR settings of this repository and the
#                                        publication state of this checkout (preflight)
#   pr-handoff.sh setup                  identify the GitHub repository, list its remote
#                                        branches and check the saved target branch:
#                                        prints setup=ready|needed|unavailable
#   pr-handoff.sh set-base BRANCH        save BRANCH (must exist on the remote) as the PR
#                                        target of this repository
#   pr-handoff.sh reset                  forget the saved target (asked again next ticket)
#   pr-handoff.sh set-recording on|off|ask
#                                        save whether this repository's PRs get a browser
#                                        test recording (ask: forget, asked again next ticket)
#   pr-handoff.sh identity               host, owner/repo and remote this checkout publishes to
#   pr-handoff.sh publish --status DONE --title TEXT --baseline SHA
#                [--untracked-at-baseline BLOB|none] [--ticket KEY] [--recreate] < DESCRIPTION_BULLETS
#                                        title "KEY: TEXT" with --ticket (PHI-88: Fix ...);
#                                        verify the evidence, commit only the ticket's files,
#                                        push the feature branch, create or reuse ONE draft
#                                        PR and confirm it on GitHub. Safe to re-run: every
#                                        finished step is recorded and skipped next time.
#
# publish never force-pushes, never pushes another branch or tags, never merges, never
# marks a PR ready for review, never edits repository settings, reviewers or labels,
# never bypasses git hooks, and refuses to run outside a checkout that
# `ticket-worktree.sh create --pr` made. It takes no command text, so it cannot run
# arbitrary commands. Settings live in the repository's local git config (shared by all
# its linked worktrees, never committed): ticket-dev.prBase, ticket-dev.prRepo
# (HOST/OWNER/REPO the base was chosen for), optional ticket-dev.prRemote (default
# origin), ticket-dev.prHost (a GitHub Enterprise host), ticket-dev.prPublish=off and
# ticket-dev.prRecording=on|off (unset: ask). With it on, publish says when the recording
# stage is due (pr-recording.sh); a video is never uploaded by the workflow.
# Publication state: <checkout git dir>/ticket-dev-pr (never tokens).
# Exit: 0 ok / published, 1 refused before any change, 2 usage, 3 setup needed
# (gh missing or not authenticated, target not chosen), 4 partly published (see state).
# Env (tests): TICKET_DEV_GH_BIN, TICKET_DEV_NET_TIMEOUT (seconds, default 30).
# Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
GH=${TICKET_DEV_GH_BIN:-gh}
NL='
'

die() { echo "pr-handoff: $*" >&2; exit 2; }
usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in -h | --help | help) usage 0 ;; esac

SUMMARY=0
STATUS=""
TITLE=""
TICKET=""
BASELINE=""
UNTRACKED=none
RECREATE=0
ARG=""
while [ $# -gt 0 ]; do
	case "$1" in
	--summary) SUMMARY=1 ;;
	--status) STATUS=${2:-}; shift ;;
	--title) TITLE=${2:-}; shift ;;
	--ticket) TICKET=${2:-}; shift ;;
	--baseline) BASELINE=${2:-}; shift ;;
	--untracked-at-baseline) UNTRACKED=${2:-none}; shift ;;
	--recreate) RECREATE=1 ;;
	-*) die "unknown option $1 (see --help)" ;;
	*) [ -z "$ARG" ] || die "unexpected argument '$1'"; ARG=$1 ;;
	esac
	shift
done

# ------------------------------------------------------------------ repository
if ! command -v git >/dev/null 2>&1 || ! TOP=$(git rev-parse --show-toplevel 2>/dev/null); then
	[ "$CMD" = status ] && { echo "pr: unavailable (not a git repository)"; exit 0; }
	die "not inside a git repository"
fi
g() { git -C "$TOP" "$@"; }
GITDIR=$(g rev-parse --absolute-git-dir 2>/dev/null)
STATE="$GITDIR/ticket-dev-pr"
REMOTE=$(g config --get ticket-dev.prRemote 2>/dev/null || true)
REMOTE=${REMOTE:-origin}
case "$REMOTE" in *[!A-Za-z0-9._-]* | -*) die "invalid ticket-dev.prRemote '$REMOTE'" ;; esac
LIMIT=${TICKET_DEV_NET_TIMEOUT:-30}
TO=""
if command -v timeout >/dev/null 2>&1; then TO="timeout $LIMIT"
elif command -v gtimeout >/dev/null 2>&1; then TO="gtimeout $LIMIT"; fi
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 GH_SPINNER_DISABLED=1

lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

# Repository identity from the remote's configured URL (not the checkout path, so every
# clone path and linked worktree of one GitHub repository agrees). Credentials embedded
# in the URL are dropped and never printed.
HOST="" OWNER="" NAME="" WHY=""
identify() {
	u=$(g config --get "remote.$REMOTE.url" 2>/dev/null) || { WHY="no remote '$REMOTE'"; return 1; }
	case "$u" in
	git@*:*) r=${u#git@}; HOST=${r%%:*}; p=${r#*:} ;;
	ssh://*) r=${u#ssh://}; r=${r#*@}; HOST=${r%%/*}; HOST=${HOST%%:*}; p=${r#*/} ;;
	https://* | http://*) r=${u#*://}; r=${r##*@}; HOST=${r%%/*}; HOST=${HOST%%:*}; p=${r#*/} ;;
	*) WHY="remote '$REMOTE' is not a GitHub URL"; return 1 ;;
	esac
	HOST=$(lower "$HOST")
	p=${p%/}
	p=${p%.git}
	OWNER=${p%%/*}
	NAME=${p#*/}
	case "$OWNER/$NAME" in */*/* | /* | */ | *[!A-Za-z0-9._/-]*) WHY="cannot read owner/repo from remote '$REMOTE'"; return 1 ;; esac
	[ -n "$OWNER" ] && [ -n "$NAME" ] && [ "$OWNER" != "$p" ] || { WHY="cannot read owner/repo from remote '$REMOTE'"; return 1; }
	extra=$(lower "$(g config --get ticket-dev.prHost 2>/dev/null || true)")
	[ "$HOST" = github.com ] || { [ -n "$extra" ] && [ "$HOST" = "$extra" ]; } ||
		{ WHY="remote '$REMOTE' is on $HOST, not GitHub (set git config ticket-dev.prHost $HOST for GitHub Enterprise)"; return 1; }
	return 0
}
repo_id() { echo "$HOST/$OWNER/$NAME"; }
# gh --repo: OWNER/REPO on github.com, HOST/OWNER/REPO elsewhere.
gh_repo() { if [ "$HOST" = github.com ]; then echo "$OWNER/$NAME"; else echo "$HOST/$OWNER/$NAME"; fi; }

gh_state() {
	command -v "$GH" >/dev/null 2>&1 || { echo missing; return; }
	if $TO "$GH" auth status --hostname "$HOST" >/dev/null 2>&1 </dev/null; then echo ok; else echo unauthenticated; fi
}

# Remote branches, one per line (refs/heads only; no fetch, nothing written).
LS=""
ls_remote() {
	LS=$($TO git -C "$TOP" ls-remote --symref "$REMOTE" HEAD 'refs/heads/*' 2>/dev/null </dev/null) || return 1
}
remote_branches() { printf '%s\n' "$LS" | awk -F '\t' '$2 ~ /^refs\/heads\// { sub(/^refs\/heads\//, "", $2); print $2 }'; }
remote_default() { printf '%s\n' "$LS" | awk -F '\t' '$2 == "HEAD" && $1 ~ /^ref: refs\/heads\// { sub(/^ref: refs\/heads\//, "", $1); print $1; exit }'; }
remote_sha() { printf '%s\n' "$LS" | awk -F '\t' -v r="refs/heads/$1" '$2 == r { print $1 }'; }

st_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -n 1; }
st_set() { # key value: rewrite the state file atomically
	_t="$STATE.$$"
	{ grep -v "^$1=" "$STATE" 2>/dev/null; echo "$1=$2"; } >"$_t" && mv -f "$_t" "$STATE"
}

# Test recording for this repository's PRs: on, off or unset (never asked yet).
rec_setting() {
	case "$(g config --get ticket-dev.prRecording 2>/dev/null)" in on) echo on ;; off) echo off ;; *) echo unset ;; esac
}

valid_base() {
	git check-ref-format --branch "$1" >/dev/null 2>&1 || return 1
	case "$1" in -* | ticket/*) return 1 ;; esac
	return 0
}

# ------------------------------------------------------------------ commands
case "$CMD" in
identity)
	identify || { echo "identity=none"; echo "reason=$WHY"; exit 1; }
	echo "host=$HOST"
	echo "repo=$OWNER/$NAME"
	echo "remote=$REMOTE"
	;;

status)
	pub=$(g config --get ticket-dev.prPublish 2>/dev/null || echo on)
	base=$(g config --get ticket-dev.prBase 2>/dev/null || true)
	saved_repo=$(g config --get ticket-dev.prRepo 2>/dev/null || true)
	if [ "$pub" = off ]; then line="publish=off (git config ticket-dev.prPublish)"
	elif identify; then
		line="publish=on repo=$(repo_id) target=${base:-unset} recording=$(rec_setting)"
		[ -z "$base" ] || [ "$saved_repo" = "$(repo_id)" ] || line="$line (saved for ${saved_repo:-another repository}: ask again)"
	else line="publish=unavailable ($WHY)"; fi
	if [ -f "$STATE" ]; then
		line="$line checkout=ticket-branch branch=$(st_get branch) base=$(st_get base)@$(st_get base_sha | cut -c1-7) state=$(st_get status)"
		[ "$(g symbolic-ref --short -q HEAD)" = "$(st_get branch)" ] || line="$line WARNING: checked out $(g symbolic-ref --short -q HEAD || echo detached), not $(st_get branch)"
	else
		line="$line checkout=$( [ "$GITDIR" = "$(cd "$(g rev-parse --git-common-dir)" && pwd -P)" ] && echo main || echo other-worktree)"
	fi
	echo "pr: $line"
	[ "$SUMMARY" -eq 1 ] || { [ -f "$STATE" ] && sed 's/^/  /' "$STATE"; }
	exit 0
	;;

setup)
	if [ "$(g config --get ticket-dev.prPublish 2>/dev/null)" = off ]; then
		echo "setup=unavailable"; echo "reason=publication is off for this repository (git config ticket-dev.prPublish)"; exit 3
	fi
	identify || { echo "setup=unavailable"; echo "reason=$WHY"; exit 3; }
	echo "repo=$(repo_id)"
	echo "remote=$REMOTE"
	ghs=$(gh_state)
	echo "gh=$ghs"
	echo "recording=$(rec_setting)"
	if ! ls_remote; then
		echo "setup=unavailable"
		echo "reason=cannot list branches of remote '$REMOTE' (offline, no access, or credentials needed); nothing was saved"
		exit 3
	fi
	all=$(remote_branches | grep -v '^ticket/' | LC_ALL=C sort)
	def=$(remote_default)
	# Remote default first (a label, never a choice), then the rest alphabetically.
	list=$( { [ -z "$def" ] || printf '%s\n' "$all" | grep -Fx -- "$def"; printf '%s\n' "$all" | grep -Fvx -- "${def:-}"; } | grep . | head -n 50)
	echo "remote_default=${def:-unknown}"
	echo "branch_count=$(printf '%s\n' "$all" | grep -c .)"
	echo "branches=$(printf '%s\n' "$list" | tr '\n' ' ' | sed 's/ $//')"
	base=$(g config --get ticket-dev.prBase 2>/dev/null || true)
	saved_repo=$(g config --get ticket-dev.prRepo 2>/dev/null || true)
	echo "saved_base=$base"
	if [ -z "$base" ]; then check=unset
	elif [ "$saved_repo" != "$(repo_id)" ]; then check=repo-changed
	elif [ -z "$(remote_sha "$base")" ]; then check=missing
	else check=ok; fi
	echo "base_check=$check"
	if [ "$check" != ok ]; then
		echo "setup=needed"
		case "$check" in
		unset) echo "reason=no PR target branch chosen for $(repo_id) yet" ;;
		repo-changed) echo "reason=the saved target '$base' was chosen for ${saved_repo:-an unknown repository}, not $(repo_id)" ;;
		missing) echo "reason=the saved target '$base' no longer exists on $REMOTE (deleted or renamed)" ;;
		esac
		exit 3
	fi
	echo "base=$base"
	if [ "$ghs" != ok ]; then
		echo "setup=ready"
		echo "warning=gh is $ghs: the ticket can run, but publication will stop before committing until gh is installed and authenticated (gh auth login --hostname $HOST)"
		exit 0
	fi
	echo "setup=ready"
	;;

set-base)
	[ -n "$ARG" ] || die "set-base needs a branch name"
	valid_base "$ARG" || die "invalid target branch '$ARG'"
	identify || die "$WHY"
	ls_remote || die "cannot list branches of remote '$REMOTE'; nothing was saved"
	[ -n "$(remote_sha "$ARG")" ] || die "branch '$ARG' does not exist on $REMOTE ($(repo_id)); nothing was saved"
	g config --local ticket-dev.prBase "$ARG" && g config --local ticket-dev.prRepo "$(repo_id)" || die "cannot write local git config"
	echo "saved: PR target for $(repo_id) is '$ARG' (local git config ticket-dev.prBase; change with: pr-handoff.sh set-base BRANCH)"
	;;

reset)
	g config --local --unset ticket-dev.prBase 2>/dev/null
	g config --local --unset ticket-dev.prRepo 2>/dev/null
	echo "reset: the next /ticket-dev in this repository asks for the PR target branch again"
	;;

set-recording)
	case "$ARG" in
	on | off)
		g config --local ticket-dev.prRecording "$ARG" || die "cannot write local git config"
		if [ "$ARG" = on ]; then echo "saved: draft PRs of this repository get a browser test recording to attach (local git config ticket-dev.prRecording; change with: pr-handoff.sh set-recording on|off|ask)"
		else echo "saved: no test recording for this repository's draft PRs (change with: pr-handoff.sh set-recording on|off|ask)"; fi
		;;
	ask)
		g config --local --unset ticket-dev.prRecording 2>/dev/null
		echo "reset: the next /ticket-dev in this repository asks about test recordings again"
		;;
	*) die "set-recording needs on, off or ask" ;;
	esac
	;;

publish) ;; # below

*) die "unknown command '$CMD' (status, setup, set-base, reset, set-recording, identity, publish)" ;;
esac
[ "$CMD" = publish ] || exit 0

# ================================================================== publish
REPORTED=0
out() { echo "$1=$2"; }
# refuse REASON: nothing was changed by this call.
refuse() {
	out publish REFUSED
	out reason "$1"
	[ -f "$STATE" ] && st_set last_error "$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-200)"
	exit 1
}
# partial STAGE REASON: an earlier step succeeded; the state file lets a re-run continue.
partial() {
	out "$1" FAILED
	out reason "$2"
	st_set status "$1-failed"
	st_set last_error "$(printf '%s' "$2" | tr '\n' ' ' | cut -c1-200)"
	out handoff PARTIAL
	out retry "re-run the same publish command (finished steps are skipped)"
	bench "$1-failed"
	exit 4
}
bench() {
	bash "$SCRIPT_DIR/benchmark.sh" event publish "status=$1" "branch=$(st_get branch)" "target=$(st_get base)" \
		"commit=$(st_get commit | cut -c1-12)" "pr=$(st_get pr_number)" "url=$(st_get pr_url)" --dir "$TOP" >/dev/null 2>&1 </dev/null
	return 0
}

[ -f "$STATE" ] || refuse "this checkout was not created for PR publication (ticket-worktree.sh create --pr); nothing to publish"
[ "$STATUS" = DONE ] || refuse "publication needs ticket status DONE (got '${STATUS:-none}'); BLOCKED, PARTIAL and PLAN ONLY tickets are never published"
BRANCH=$(st_get branch)
BASE=$(st_get base)
BASE_SHA=$(st_get base_sha)
case "$BRANCH" in ticket/?*) ;; *) refuse "recorded feature branch '$BRANCH' is not a ticket/ branch" ;; esac
[ "$(g symbolic-ref --short -q HEAD)" = "$BRANCH" ] || refuse "this checkout is on '$(g symbolic-ref --short -q HEAD || echo detached)', not the ticket's branch $BRANCH"
[ -n "$BASE" ] && [ "$BASE" != "$BRANCH" ] && valid_base "$BASE" || refuse "invalid recorded target branch '$BASE'"
identify || refuse "$WHY"
[ "$(st_get repo)" = "$(repo_id)" ] || refuse "remote '$REMOTE' now points to $(repo_id), but this ticket was started for $(st_get repo)"
[ "$(st_get remote)" = "$REMOTE" ] || refuse "the PR remote changed from $(st_get remote) to $REMOTE"

# GitHub CLI first: never leave a commit behind that cannot be published.
ghs=$(gh_state)
[ "$ghs" = ok ] || {
	out publish SETUP_NEEDED
	kept="nothing was committed"
	[ -z "$(st_get commit)" ] || kept="the commit $(st_get commit | cut -c1-12) is kept"
	if [ "$ghs" = missing ]; then out reason "GitHub CLI (gh) is not installed: https://cli.github.com, then gh auth login --hostname $HOST; $kept"
	else out reason "gh is not authenticated for $HOST: run gh auth login --hostname $HOST yourself; $kept"; fi
	st_set last_error "gh $ghs"
	exit 3
}

TMPD=$(bash "$SCRIPT_DIR/ticket-env.sh" "$TOP" 2>/dev/null | sed -n 's/^tmp=//p')
REC=$(rec_setting)
TITLE_F="$STATE.title"
BODY_F="$STATE.body"
HEAD_SHA=$(g rev-parse HEAD)
COMMIT=$(st_get commit)

# ------------------------------------------------------------------ 1. commit
if [ -n "$COMMIT" ] && [ "$HEAD_SHA" = "$COMMIT" ]; then
	out commit "SKIPPED (already committed: $(printf '%s' "$COMMIT" | cut -c1-12))"
else
	[ -z "$COMMIT" ] || refuse "HEAD moved after the publication commit $COMMIT; publish by hand"
	[ "$HEAD_SHA" = "$BASE_SHA" ] || refuse "$BRANCH has commits that were not made by publication; nothing was changed. Review and publish them yourself"

	# Title: one concise line describing the change.
	TITLE=$(printf '%s' "$TITLE" | tr '\n\t' '  ' | sed -E 's/  +/ /g; s/^ +//; s/ +$//')
	# Ticket key from the tracker (PHI-88): the title becomes "KEY: TEXT". A key already
	# written at the start of --title is not repeated.
	if [ -n "$TICKET" ]; then
		printf '%s\n' "$TICKET" | grep -Eqx '[A-Z][A-Z0-9]{0,9}-[0-9]{1,7}' ||
			refuse "--ticket '$TICKET' is not a ticket key like PHI-88 (uppercase project key, dash, number)"
		TITLE=$(printf '%s' "$TITLE" | awk -v k="$TICKET" '{
			t = $0; u = toupper(t); n = length(k)
			if (substr(u, 1, n + 2) == "[" k "]") t = substr(t, n + 3)
			else if (substr(u, 1, n) == k && substr(t, n + 1, 1) ~ /[ :-]/) t = substr(t, n + 1)
			sub(/^[ :-]+/, "", t); print t }')
	fi
	[ "${#TITLE}" -ge 8 ] && [ "${#TITLE}" -le 72 ] || refuse "--title must be 8-72 characters on one line (got ${#TITLE})"
	case "$(lower "$TITLE" | sed -E 's/[.!]+$//')" in
	fix | 'fix bug' | 'bug fix' | bugfix | fixes | update | updates | changes | change | misc | wip | ticket | improvements | refactor)
		refuse "--title '$TITLE' is too generic: say what changed" ;;
	esac
	[ -z "$TICKET" ] || TITLE="$TICKET: $TITLE"

	# Description: 1-6 bullets from stdin (the orchestrator's summary of the diff).
	[ -t 0 ] && refuse "pass the description bullets on stdin"
	desc=$(sed -E 's/^[[:space:]]*(-|\*|•|[0-9]+[.)])[[:space:]]+//; s/[[:space:]]+$//' | grep -v '^[[:space:]]*$' || true)
	n=$(printf '%s' "$desc" | grep -c . | tr -d ' ')
	[ "$n" -ge 1 ] && [ "$n" -le 6 ] || refuse "the description needs 1-6 bullet lines on stdin (got $n); 2-5 is best"
	# GitHub drops <placeholder> text as HTML: wrap it in backticks (outside code spans).
	desc=$(printf '%s\n' "$desc" | awk -F '`' -v OFS='`' '{ for (i = 1; i <= NF; i += 2) $i = gensub_lt($i); print }
		function gensub_lt(t,   out, m) { out = ""; while (match(t, /<\/?[A-Za-z][^<>`]*>/)) { out = out substr(t, 1, RSTART - 1) "`" substr(t, RSTART, RLENGTH) "`"; t = substr(t, RSTART + RLENGTH) } return out t }')
	printf '%s\n' "$desc" | grep -q '^#' && refuse "description bullets must not contain headings; the PR has exactly two sections"
	[ -z "$(printf '%s\n' "$desc" | awk 'length($0) > 300')" ] || refuse "keep each description bullet under 300 characters"

	# Verification evidence: the verifier's validated report, saved after the last edit.
	[ -n "$TMPD" ] && [ -f "$TMPD/verifier-report.md" ] || refuse "no saved verifier report for this checkout (coverage-check.sh save); verification has not run here"
	v=$(cd "$TOP" && TICKET_DEV_BENCHMARK=off bash "$SCRIPT_DIR/coverage-check.sh" validate 2>&1 </dev/null | sed -n 's/^verdict=//p')
	[ "$v" = PASS ] || refuse "verification verdict is ${v:-unknown}, not PASS (coverage-check.sh validate)"
	BR_REPORT="$TMPD/browser/report.md"
	BROWSER=""
	# browser-check.sh detect records its decision: a stage it said must run cannot be
	# skipped by publishing without a report, and required mode never accepts SKIP.
	br_decision=$(sed -n 's/^decision=//p' "$TMPD/browser/detect.state" 2>/dev/null)
	br_required=$(sed -n 's/^required=//p' "$TMPD/browser/detect.state" 2>/dev/null)
	if [ "$br_decision" = run ] && [ ! -f "$BR_REPORT" ]; then
		refuse "browser verification was due (browser-check.sh detect: decision=run) but no browser report was saved for this checkout"
	fi
	if [ -f "$BR_REPORT" ]; then
		set -- validate-report "$BR_REPORT"
		[ "$br_required" = yes ] && set -- "$@" --required
		bo=$(cd "$TOP" && TICKET_DEV_BENCHMARK=off bash "$SCRIPT_DIR/browser-check.sh" "$@" 2>&1 </dev/null)
		be=$(printf '%s\n' "$bo" | sed -n 's/^effective=//p')
		case "$be" in PASS | SKIP) ;; *) refuse "browser verification is ${be:-invalid}, not PASS (browser-check.sh validate-report)" ;; esac
		if [ "$be" = PASS ]; then
			BROWSER="PASS, $(printf '%s\n' "$bo" | sed -n 's/^journeys=\([0-9]*\) passed=\([0-9]*\).*/\2\/\1/p') journeys passed"
		else
			BROWSER="Skipped"
		fi
		# An optional recording never matters here; a required one is evidence like any other.
		if [ "$br_decision" = run ]; then
			rs=$(cd "$TOP" && bash "$SCRIPT_DIR/browser-check.sh" recording status 2>/dev/null </dev/null)
			case "$rs" in *recording_missing=yes*) refuse "BROWSER_RECORDING=required but the verification recording is $(printf '%s\n' "$rs" | sed -n 's/^recording_status=//p'): $(printf '%s\n' "$rs" | sed -n 's/^recording_reason=//p')" ;; esac
		fi
	fi

	# The ticket's own files, against the baseline of THIS checkout.
	[ -n "$BASELINE" ] && g cat-file -e "$BASELINE^{commit}" 2>/dev/null || refuse "--baseline SHA (from this checkout's preflight) is required"
	[ "$(g rev-parse "$BASELINE^{tree}")" = "$(g rev-parse "$BASE_SHA^{tree}")" ] ||
		refuse "the checkout had tracked changes before the ticket started (baseline differs from $BASE@$(printf '%s' "$BASE_SHA" | cut -c1-7)); they cannot be separated safely"
	g diff --cached --quiet || refuse "the index already has staged changes; publication stages only the ticket's files into a clean index"
	changes=$(bash "$SCRIPT_DIR/ticket-env.sh" --changed-files --baseline "$BASELINE" --untracked-at-baseline "$UNTRACKED" "$TOP" 2>&1) ||
		refuse "cannot list the ticket's changes: $changes"
	gaps=$(printf '%s\n' "$changes" | sed -n 's/^gap //p')
	[ -z "$gaps" ] || refuse "changes that cannot be attributed to the ticket: $(printf '%s' "$gaps" | tr '\n' ';')"
	files=$(printf '%s\n' "$changes" | sed -n -e 's/^changed //p' -e 's/^new //p' | LC_ALL=C sort -u)
	[ -n "$files" ] || refuse "the ticket changed no files; there is nothing to publish"

	# Never commit secrets, local settings, logs, databases or browser/test artifacts.
	bad=""
	while IFS= read -r p; do
		[ -n "$p" ] || continue
		why=""
		bash "$SCRIPT_DIR/guard.sh" implement --edit "$p" >/dev/null 2>&1 || why="credential or secret file"
		case "$p" in
		*.log | logs/* | */logs/* | *.sqlite | *.sqlite3 | *.db | *.jsonl | *.har | *.trace.zip | *.webm | *.mp4 | \
			playwright-report/* | */playwright-report/* | test-results/* | */test-results/* | .playwright-cli/* | \
			.claude/settings.local.json | */.claude/settings.local.json | .claude/worktrees/* | .claude/ticket-dev/*.local* | \
			.DS_Store | */.DS_Store | *.swp | *.bak-* | coverage/* | */coverage/*) why=${why:-"log, database, local setting or generated artifact"} ;;
		esac
		if [ -z "$why" ] && [ -f "$TOP/$p" ] && [ "$(wc -c <"$TOP/$p" | tr -d ' ')" -gt 5242880 ]; then why="larger than 5 MB"; fi
		[ -z "$why" ] || bad="$bad$p ($why); "
	done <<EOF
$files
EOF
	[ -z "$bad" ] || refuse "files that are never committed automatically: $bad"
	# Verification must have seen the final state of every file.
	late=""
	while IFS= read -r p; do
		[ -n "$p" ] && [ "$TOP/$p" -nt "$TMPD/verifier-report.md" ] && late="$late$p "
	done <<EOF
$files
EOF
	[ -z "$late" ] || refuse "changed after the last verification: $late- verify again before publishing"

	# Stage exactly these paths (literal pathspecs: no globs, never the whole tree).
	set --
	while IFS= read -r p; do [ -n "$p" ] && set -- "$@" ":(literal)$p"; done <<EOF
$files
EOF
	unstage() { g reset -q -- "$@" >/dev/null 2>&1; }
	g add -- "$@" || { unstage "$@"; refuse "git add failed; nothing was committed"; }
	staged=$(g -c core.quotePath=false diff --cached --name-only --no-renames | LC_ALL=C sort -u)
	if [ "$staged" != "$files" ]; then
		unstage "$@"
		refuse "the staged set differs from the ticket's files; nothing was committed"
	fi
	# Credentials in the added lines (high-confidence patterns only).
	scan="$TMPD/pr-added-lines.txt"
	(umask 077 && g diff --cached -U0 --no-color | grep '^+' | grep -v '^+++ ' >"$scan")
	leaks=$(bash "$SCRIPT_DIR/scan-secrets.sh" "$scan" 2>/dev/null | grep '^FOUND' |
		grep -E '^FOUND (private key|aws access key|github token|slack token|api key \(sk-\)|stripe key|google api key|url with credentials) ' || true)
	rm -f "$scan"
	if [ -n "$leaks" ]; then
		unstage "$@"
		refuse "possible credentials in the ticket's changes: $(printf '%s' "$leaks" | sed 's/ on line.*//' | tr '\n' ';'); nothing was committed"
	fi

	# PR text, kept with the state so a retry publishes exactly the same thing.
	ROOT_RE=$(printf '%s' "$TOP" | sed 's/[][\\.*^$/+?(){}|]/\\&/g')
	HOME_RE=$(printf '%s' "$HOME" | sed 's/[][\\.*^$/+?(){}|]/\\&/g')
	tests=$(awk '
		/^[[:space:]]*\[(PASS|FAIL|SKIP|TIMEOUT|BLOCKED)\][[:space:]]/ {
			s = $0; sub(/^[[:space:]]*\[/, "", s); st = substr(s, 1, index(s, "]") - 1)
			rest = substr(s, index(s, "]") + 1); sub(/^[[:space:]]+/, "", rest)
			nm = rest; sub(/[[:space:]].*/, "", nm)
			i = index(rest, " - "); tail = (i ? substr(rest, i + 3) : "")
			if (st == "PASS") line = "`" tail "` — Passed"
			else if (st == "FAIL") line = "`" tail "` — Failed"
			else if (st == "TIMEOUT") line = "`" tail "` — Timed out"
			else if (st == "BLOCKED") line = "`" tail "` — Not run (blocked by the sandbox)"
			else line = "`" nm "` — Skipped (" tail ")"
			if (!(nm in seen)) order[++n] = nm
			seen[nm] = line
		}
		END { for (k = 1; k <= n; k++) print seen[order[k]] }' "$TMPD/verifier-report.md" |
		sed -E -e "s/$ROOT_RE/./g" -e "s/$HOME_RE/~/g" \
			-e 's/([A-Za-z_]*([Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Aa][Pp][Ii]_?[Kk][Ee][Yy])[A-Za-z_]*)=[^ `]*/\1=***/g' \
			-e 's#://[^/@ `]*@#://***@#g' | awk '{ if (length($0) > 200) $0 = substr($0, 1, 197) "...`"; print }')
	[ -n "$tests" ] || tests='No automated checks were run'
	{
		printf '## Description:\n\n'
		printf '%s\n' "$desc" | sed 's/^/- /'
		printf '\n## Testing\n\n'
		printf '%s\n' "$tests" | sed 's/^/- /'
		[ -z "$BROWSER" ] || printf -- '- Browser verification (exploratory, not an automated test) — %s\n' "$BROWSER"
		# The drop target for the recording: kept when one will be made (recording on and the
		# browser probe passed) and when the repository was never asked.
		if { [ "$REC" = on ] && [ "${BROWSER%%,*}" = PASS ]; } || [ "$REC" = unset ]; then printf '\n[Test Recording to be added]\n'; fi
	} >"$BODY_F.tmp" && mv -f "$BODY_F.tmp" "$BODY_F" && chmod 600 "$BODY_F"
	if bash "$SCRIPT_DIR/scan-secrets.sh" "$BODY_F" 2>/dev/null | grep '^FOUND' | grep -vqE '^FOUND (email address|ip address) '; then
		unstage "$@"
		refuse "the PR description looks like it contains credentials; nothing was committed"
	fi
	printf '%s\n' "$TITLE" >"$TITLE_F" && chmod 600 "$TITLE_F"
	if [ "$REC" = on ] && [ "${BROWSER%%,*}" = PASS ]; then st_set recording due; else st_set recording none; fi

	# Commit with the repository's own hooks and signing settings.
	msg="$STATE.msg"
	{ printf '%s\n\n' "$TITLE"; printf '%s\n' "$desc" | sed 's/^/- /'; } >"$msg"
	if ! cerr=$(g commit -q -F "$msg" 2>&1 </dev/null); then
		rm -f "$msg"
		unstage "$@"
		refuse "git commit failed (hooks and signing are never bypassed): $(printf '%s' "$cerr" | tail -n 3 | tr '\n' ' ' | cut -c1-200); your changes are untouched"
	fi
	rm -f "$msg"
	COMMIT=$(g rev-parse HEAD)
	st_set commit "$COMMIT"
	st_set status committed
	out commit "SUCCESS $(printf '%s' "$COMMIT" | cut -c1-12) ($(printf '%s\n' "$files" | grep -c .) file(s))"
fi
[ -f "$TITLE_F" ] && [ -f "$BODY_F" ] || partial pr "the saved PR title or description is missing ($STATE.title/.body)"
TITLE=$(head -n 1 "$TITLE_F")

# ------------------------------------------------------------------ 2. push
ls_remote || partial push "cannot reach remote '$REMOTE' (the commit is kept locally)"
rsha=$(remote_sha "$BRANCH")
if [ "$rsha" = "$COMMIT" ]; then
	out push "SKIPPED (already on $REMOTE)"
else
	[ -z "$rsha" ] || partial push "$REMOTE already has a different $BRANCH ($(printf '%s' "$rsha" | cut -c1-12)); never force-pushed. Inspect it yourself"
	[ -z "$(remote_sha "$BASE")" ] && partial push "target branch '$BASE' no longer exists on $REMOTE"
	# Exactly one ref, never forced, no tags.
	if ! perr=$($TO git -C "$TOP" push --no-follow-tags -u "$REMOTE" "refs/heads/$BRANCH:refs/heads/$BRANCH" 2>&1 </dev/null); then
		partial push "git push failed: $(printf '%s' "$perr" | grep -v '^ *$' | tail -n 2 | tr '\n' ' ' | cut -c1-200) (the commit is kept locally)"
	fi
	out push "SUCCESS $REMOTE/$BRANCH"
fi
st_set pushed "$COMMIT"
st_set status pushed

# ------------------------------------------------------------------ 3. draft PR
REPO=$(gh_repo)
OWNER_L=$(lower "$OWNER")
FIELDS='number,state,isDraft,url,baseRefName,headRefName,headRepositoryOwner'
JQ='.[] | select((.headRepositoryOwner.login | ascii_downcase) == "'"$OWNER_L"'") | [.number, .state, .isDraft, .url, .baseRefName] | @tsv'
find_prs() { $TO "$GH" pr list --repo "$REPO" --head "$BRANCH" --state all --json "$FIELDS" --jq "$JQ" 2>/dev/null </dev/null; }

prs=$(find_prs) || partial pr "gh pr list failed; cannot check for an existing PR, so none was created"
open=$(printf '%s\n' "$prs" | awk -F '\t' '$2 == "OPEN"' | head -n 1)
created=0
if [ -n "$open" ]; then
	num=$(printf '%s' "$open" | cut -f1)
	out pr "EXISTING #$num (reused; no new PR created)"
elif [ -n "$prs" ] && [ "$RECREATE" -eq 0 ]; then
	old=$(printf '%s\n' "$prs" | head -n 1)
	st_set status needs-confirmation
	out pr "NEEDS_CONFIRMATION"
	out reason "PR #$(printf '%s' "$old" | cut -f1) for $BRANCH is $(printf '%s' "$old" | cut -f2) ($(printf '%s' "$old" | cut -f4)). A new draft PR is created only after the developer confirms (--recreate)"
	out handoff PARTIAL
	exit 4
else
	if cout=$($TO "$GH" pr create --repo "$REPO" --draft --base "$BASE" --head "$BRANCH" --title "$TITLE" --body-file "$BODY_F" 2>&1 </dev/null); then
		created=1
	fi
	# Success or not, ask GitHub what exists now (a lost response must not lead to a duplicate).
	prs=$(find_prs) || partial pr "gh pr create $([ "$created" -eq 1 ] && echo returned || echo failed: $(printf '%s' "$cout" | tail -n 2 | tr '\n' ' ' | cut -c1-160)); confirming it with gh pr list failed"
	open=$(printf '%s\n' "$prs" | awk -F '\t' '$2 == "OPEN"' | head -n 1)
	[ -n "$open" ] || partial pr "gh pr create failed: $(printf '%s' "$cout" | tail -n 2 | tr '\n' ' ' | cut -c1-200) (the branch is pushed)"
	num=$(printf '%s' "$open" | cut -f1)
	[ "$created" -eq 1 ] || out note "gh pr create reported an error, but GitHub shows PR #$num; reusing it"
	created=1
	out pr "CREATED #$num"
fi
st_set pr_number "$num"

# ------------------------------------------------------------------ 4. verify on GitHub
v=$($TO "$GH" pr view "$num" --repo "$REPO" --json "$FIELDS,title" \
	--jq '[.number, .state, .isDraft, .url, .baseRefName, .headRefName, (.headRepositoryOwner.login | ascii_downcase), .title] | @tsv' 2>/dev/null </dev/null) ||
	partial verify "gh pr view #$num failed; the PR may exist but could not be confirmed"
IFS='	' read -r v_num v_state v_draft v_url v_base v_head v_owner v_title <<EOF
$v
EOF
st_set pr_url "$v_url"
problems=""
[ "$v_num" = "$num" ] || problems="${problems}number $v_num; "
[ "$v_state" = OPEN ] || problems="${problems}state $v_state; "
[ "$v_base" = "$BASE" ] || problems="${problems}targets $v_base, not $BASE; "
[ "$v_head" = "$BRANCH" ] || problems="${problems}head $v_head, not $BRANCH; "
[ "$v_owner" = "$OWNER_L" ] || problems="${problems}head repository owner $v_owner, not $OWNER; "
case "$(lower "$v_url")" in "https://$HOST/$(lower "$OWNER/$NAME")/pull/$num") ;; *) problems="${problems}url $v_url is not in $(repo_id); " ;; esac
if [ "$created" -eq 1 ]; then
	[ "$v_draft" = true ] || problems="${problems}not a draft; "
	[ "$v_title" = "$TITLE" ] || problems="${problems}title differs; "
	body=$($TO "$GH" pr view "$num" --repo "$REPO" --json body --jq .body 2>/dev/null </dev/null | tr -d '\r' | sed -e 's/[[:space:]]*$//')
	want=$(tr -d '\r' <"$BODY_F" | sed -e 's/[[:space:]]*$//')
	[ "$body" = "$want" ] || problems="${problems}description differs from the generated one; "
fi
out pr_url "$v_url"
out pr_base "$v_base"
out pr_head "$v_head"
if [ "$v_draft" = true ]; then out pr_status DRAFT; else out pr_status "READY FOR REVIEW (set by someone else; left unchanged)"; fi
[ -z "$problems" ] || partial verify "GitHub shows PR #$num but: $problems"
st_set status published
st_set last_error ""
out verify "SUCCESS (confirmed on GitHub)"
if [ "$REC" = on ] && [ "$(st_get recording)" = due ]; then
	out recording "due (pr-recording.sh start --pr $num; references/pr-recording.md)"
elif [ "$REC" = on ]; then
	out recording "none (no passing browser verification for this ticket: nothing to record)"
fi
out handoff DONE
bench published
exit 0
