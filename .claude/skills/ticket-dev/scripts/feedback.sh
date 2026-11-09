#!/usr/bin/env bash
# feedback.sh - developer feedback on finished /ticket-dev runs, and what recurs.
#
#   feedback.sh add (--run ID | --unlinked) --category CAT [--severity low|medium|high]
#                   [--note TEXT] [--ac AC2] [--file PATH] [--correction yes|no]
#                   [--source developer|conversation]
#   feedback.sh update ID [--category CAT] [--severity S] [--note TEXT] [--ac AC] [--file PATH]
#                   [--status open|resolved|wontfix] [--correction yes|no] [--verified yes|no]
#   feedback.sh delete ID
#   feedback.sh list [--run ID] [--all]
#   feedback.sh show ID
#   feedback.sh report [--repo NAME | --all] [--days N]
#   feedback.sh hints              at most three recurring categories of this repository
#                                  (preflight shows them with FEEDBACK_HINTS=on)
#
# Categories: requirement-gap missing-edge-case test-gap incorrect-implementation
#             overengineering routing-mismatch verification-gap security-gap other
#
# --run must name a run recorded by benchmark.sh for THIS repository (the `benchmark:
# run=` line of preflight; list them with benchmark.sh report --runs). Nothing guesses a
# run: without one, use --unlinked. Records live next to the benchmark history,
# one file per record (mode 600) under <state>/feedback/<repo>/, never in a repository.
# Notes: one line, at most 280 characters, no credentials (scan-secrets.sh), no code.
# Analysis is advisory: nothing here edits routing.conf, SKILL.md or agents. A category
# counts as recurring only when reported on at least TICKET_DEV_FEEDBACK_RECURRING (3)
# different runs; unlinked records and repeated reports on one run never add up to it.
# Bash 3.2 compatible; no network, no model.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
STATE=${TICKET_DEV_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ticket-dev}
RUNS="$STATE/runs"
FB="$STATE/feedback"
THRESHOLD=${TICKET_DEV_FEEDBACK_RECURRING:-3}
CATEGORIES="requirement-gap missing-edge-case test-gap incorrect-implementation overengineering routing-mismatch verification-gap security-gap other"

die() { echo "feedback.sh: $*" >&2; exit 2; }
usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in -h | --help | help) usage 0 ;; esac

ID="" RUN="" UNLINKED=0 CAT="" SEV="" NOTE="" NOTE_SET=0 AC="" FILEP="" CORR="" VERIF="" STATUS="" SOURCE=developer
ALL=0 REPO="" DAYS=""
while [ $# -gt 0 ]; do
	case "$1" in
	--run) RUN=${2:-}; shift ;;
	--unlinked) UNLINKED=1 ;;
	--category) CAT=${2:-}; shift ;;
	--severity) SEV=${2:-}; shift ;;
	--note) NOTE=${2:-}; NOTE_SET=1; shift ;;
	--ac) AC=${2:-}; shift ;;
	--file) FILEP=${2:-}; shift ;;
	--correction) CORR=${2:-}; shift ;;
	--verified) VERIF=${2:-}; shift ;;
	--status) STATUS=${2:-}; shift ;;
	--source) SOURCE=${2:-}; shift ;;
	--all) ALL=1 ;;
	--repo) REPO=${2:-}; shift ;;
	--days) DAYS=${2:-}; shift ;;
	-*) die "unknown option $1 (see --help)" ;;
	*) [ -z "$ID" ] || die "unexpected argument '$1'"; ID=$1 ;;
	esac
	shift
done

# ------------------------------------------------------------------ helpers
clean_id() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | cut -c1-64; }
clean_val() { printf '%s' "$1" | tr '"' "'" | tr -d '\\' | tr -d '\000-\037' | sed 's/^ *//; s/ *$//'; }
PID=$(bash "$SCRIPT_DIR/benchmark.sh" path 2>/dev/null | sed -n 's#^this_repository=.*/##p')
[ -n "$PID" ] || PID=unknown

validate() {
	[ -z "$CAT" ] || case " $CATEGORIES " in *" $CAT "*) ;; *) die "unknown category '$CAT' (one of: $CATEGORIES)" ;; esac
	case "$SEV" in '' | low | medium | high) ;; *) die "severity must be low, medium or high" ;; esac
	case "$CORR" in '' | yes | no) ;; *) die "--correction must be yes or no" ;; esac
	case "$VERIF" in '' | yes | no) ;; *) die "--verified must be yes or no" ;; esac
	case "$STATUS" in '' | open | resolved | wontfix) ;; *) die "--status must be open, resolved or wontfix" ;; esac
	case "$SOURCE" in developer | conversation) ;; *) die "--source must be developer or conversation" ;; esac
	[ -z "$AC" ] || printf '%s' "$AC" | grep -Eq '^AC[0-9]{1,3}$' || die "--ac must look like AC2"
	if [ -n "$FILEP" ]; then
		case "$FILEP" in /* | *..* | ~*) die "--file must be a path relative to the repository, without '..'" ;; esac
		[ "$(clean_id "$(printf '%s' "$FILEP" | tr '/' '.')")" = "$(printf '%s' "$FILEP" | tr '/' '.')" ] || die "--file contains unexpected characters"
	fi
	if [ "$NOTE_SET" -eq 1 ]; then
		case "$NOTE" in *'
'*) die "--note must be one line (no code or diffs)" ;; esac
		[ "${#NOTE}" -le 280 ] || die "--note is longer than 280 characters; summarize it"
		printf '%s' "$NOTE" | grep -Eq '^(\+\+\+|---|@@|diff --git)' && die "--note looks like a diff; describe the problem instead"
		t=$(mktemp "${TMPDIR:-/tmp}/td-note.XXXXXX") || die "cannot check the note"
		printf '%s\n' "$NOTE" >"$t"
		found=$(bash "$SCRIPT_DIR/scan-secrets.sh" "$t" 2>/dev/null | grep '^FOUND' | grep -vE '^FOUND (email address|ip address) ')
		rm -f "$t"
		[ -z "$found" ] || die "--note seems to contain a credential ($(printf '%s' "$found" | head -n 1)); remove it"
	fi
	return 0
}

lock() { _i=0; while ! mkdir "$1" 2>/dev/null; do _i=$((_i + 1)); [ "$_i" -lt 60 ] || return 0; sleep 0.05 2>/dev/null || sleep 1; done; }
unlock() { rmdir "$1" 2>/dev/null; }

get() { sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p" "$1" | head -n 1; }
record_file() { # ID -> path in any repository
	_id=$(clean_id "$1")
	[ -n "$_id" ] || return 1
	_f=$(find "$FB" -mindepth 2 -maxdepth 2 -type f -name "$_id.json" 2>/dev/null | head -n 1)
	[ -n "$_f" ] && echo "$_f"
}
iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# write_record FILE: from the variables below; atomic replace.
write_record() {
	_tmp="$1.tmp.$$"
	{
		printf '{"v":1,"feedback_id":"%s","run_id":"%s","link":"%s","project_id":"%s",' "$R_ID" "$R_RUN" "$R_LINK" "$R_PROJECT"
		printf '"ticket":"%s","route":"%s","model":"%s","effort":"%s","run_status":"%s",' "$R_TICKET" "$R_ROUTE" "$R_MODEL" "$R_EFFORT" "$R_RUNST"
		printf '"category":"%s","severity":"%s","note":"%s","ac":"%s","file":"%s",' "$R_CAT" "$R_SEV" "$R_NOTE" "$R_AC" "$R_FILE"
		printf '"correction_required":"%s","correction_verified":"%s","source":"%s","status":"%s",' "$R_CORR" "$R_VERIF" "$R_SOURCE" "$R_STATUS"
		printf '"created_at":"%s","created_ts":"%s","updated_at":"%s"}\n' "$R_CREATED" "$R_CTS" "$(iso_now)"
	} >"$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$1"
}
load_record() { # FILE
	R_ID=$(get "$1" feedback_id); R_RUN=$(get "$1" run_id); R_LINK=$(get "$1" link); R_PROJECT=$(get "$1" project_id)
	R_TICKET=$(get "$1" ticket); R_ROUTE=$(get "$1" route); R_MODEL=$(get "$1" model); R_EFFORT=$(get "$1" effort)
	R_RUNST=$(get "$1" run_status); R_CAT=$(get "$1" category); R_SEV=$(get "$1" severity); R_NOTE=$(get "$1" note)
	R_AC=$(get "$1" ac); R_FILE=$(get "$1" file); R_CORR=$(get "$1" correction_required); R_VERIF=$(get "$1" correction_verified)
	R_SOURCE=$(get "$1" source); R_STATUS=$(get "$1" status); R_CREATED=$(get "$1" created_at); R_CTS=$(get "$1" created_ts)
}
norm() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -s ' '; }

# ------------------------------------------------------------------ commands
case "$CMD" in
add)
	[ -n "$CAT" ] || die "add needs --category ($CATEGORIES)"
	if [ "$UNLINKED" -eq 1 ] && [ -n "$RUN" ]; then die "use --run ID or --unlinked, not both"; fi
	[ "$UNLINKED" -eq 1 ] || [ -n "$RUN" ] || die "add needs --run ID (preflight's benchmark run; list them with: benchmark.sh report --runs) or --unlinked when the ticket has no recorded run"
	validate
	R_RUN="" R_LINK=unlinked R_TICKET="" R_ROUTE="" R_MODEL="" R_EFFORT="" R_RUNST=""
	if [ -n "$RUN" ]; then
		rid=$(clean_id "$RUN")
		rf="$RUNS/$PID/$rid.jsonl"
		if [ ! -f "$rf" ]; then
			other=$(find "$RUNS" -mindepth 2 -maxdepth 2 -type f -name "$rid.jsonl" 2>/dev/null | head -n 1)
			[ -z "$other" ] || die "run $rid belongs to repository $(basename "$(dirname "$other")"), not this one ($PID); run feedback.sh from that repository"
			die "no recorded run $rid in this repository ($PID). Check the id with benchmark.sh report --runs, or use --unlinked"
		fi
		R_RUN=$rid R_LINK=linked
		R_TICKET=$(grep -o '"ticket":"[A-Za-z0-9._-]*"' "$rf" | sed 's/.*:"\(.*\)"/\1/' | grep . | tail -n 1)
		last_route=$(grep '"event":"route"' "$rf" | tail -n 1)
		R_ROUTE=$(printf '%s' "$last_route" | sed -n 's/.*"route":"\([^"]*\)".*/\1/p')
		R_MODEL=$(printf '%s' "$last_route" | sed -n 's/.*"model":"\([^"]*\)".*/\1/p')
		R_EFFORT=$(printf '%s' "$last_route" | sed -n 's/.*"effort":"\([^"]*\)".*/\1/p')
		R_RUNST=$(grep '"event":"stop"' "$rf" | tail -n 1 | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' | tr '[:upper:]' '[:lower:]')
		[ -n "$R_RUNST" ] || R_RUNST=open
	fi
	R_PROJECT=$PID R_CAT=$CAT R_SEV=${SEV:-unspecified} R_NOTE=$(clean_val "$NOTE") R_AC=$AC R_FILE=$FILEP
	R_CORR=${CORR:-unknown} R_VERIF=${VERIF:-unknown} R_SOURCE=$SOURCE R_STATUS=open R_CREATED=$(iso_now) R_CTS=$(date +%s)
	dir="$FB/$PID"
	(umask 077 && mkdir -p "$dir") || die "cannot write $dir"
	chmod 700 "$STATE" "$FB" "$dir" 2>/dev/null
	lock "$dir/.lock"
	# The same report twice (same run, category, criterion and note) is refused.
	key="$R_RUN|$R_CAT|$R_AC|$(norm "$R_NOTE")"
	for f in $(find "$dir" -maxdepth 1 -type f -name 'fb-*.json' 2>/dev/null); do
		[ "$(get "$f" run_id)|$(get "$f" category)|$(get "$f" ac)|$(norm "$(get "$f" note)")" = "$key" ] || continue
		unlock "$dir/.lock"
		echo "duplicate: already recorded as $(get "$f" feedback_id) (update it with: feedback.sh update $(get "$f" feedback_id) ...)"
		exit 1
	done
	R_ID="fb-$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%05d' $((($$ * 31 + ${RANDOM:-0}) % 100000)))"
	while [ -e "$dir/$R_ID.json" ]; do R_ID="$R_ID$((${RANDOM:-1} % 10))"; done
	write_record "$dir/$R_ID.json" || { unlock "$dir/.lock"; die "cannot write the record"; }
	unlock "$dir/.lock"
	echo "feedback_id=$R_ID"
	echo "run=${R_RUN:-unlinked}${R_TICKET:+ (ticket $R_TICKET)}${R_ROUTE:+, route $R_ROUTE ($R_MODEL)}"
	echo "category=$R_CAT severity=$R_SEV status=open"
	echo "stored=$dir/$R_ID.json (outside the repository; nothing in the workflow changes because of it)"
	;;

update)
	f=$(record_file "$ID") || die "no feedback record '$ID' (see feedback.sh list)"
	validate
	lock "$(dirname "$f")/.lock"
	load_record "$f"
	[ -z "$CAT" ] || R_CAT=$CAT
	[ -z "$SEV" ] || R_SEV=$SEV
	[ "$NOTE_SET" -eq 0 ] || R_NOTE=$(clean_val "$NOTE")
	[ -z "$AC" ] || R_AC=$AC
	[ -z "$FILEP" ] || R_FILE=$FILEP
	[ -z "$CORR" ] || R_CORR=$CORR
	[ -z "$VERIF" ] || R_VERIF=$VERIF
	[ -z "$STATUS" ] || R_STATUS=$STATUS
	write_record "$f" || { unlock "$(dirname "$f")/.lock"; die "cannot write $f"; }
	unlock "$(dirname "$f")/.lock"
	echo "updated=$R_ID category=$R_CAT severity=$R_SEV status=$R_STATUS correction=$R_CORR verified=$R_VERIF"
	;;

delete)
	f=$(record_file "$ID") || die "no feedback record '$ID' (see feedback.sh list)"
	rm -f "$f" && echo "deleted=$(clean_id "$ID")"
	;;

show)
	f=$(record_file "$ID") || die "no feedback record '$ID'"
	cat "$f"
	;;

list)
	if [ "$ALL" -eq 1 ]; then dirs=$(ls "$FB" 2>/dev/null | sed "s#^#$FB/#"); else dirs="$FB/$PID"; fi
	printf '%-28s %-24s %-12s %-24s %-11s %-8s %s\n' ID RUN TICKET CATEGORY SEVERITY STATUS NOTE
	for d in $dirs; do
		for f in $(find "$d" -maxdepth 1 -type f -name 'fb-*.json' 2>/dev/null | LC_ALL=C sort); do
			[ -z "$RUN" ] || [ "$(get "$f" run_id)" = "$(clean_id "$RUN")" ] || continue
			r=$(get "$f" run_id)
			printf '%-28s %-24s %-12s %-24s %-11s %-8s %s\n' "$(get "$f" feedback_id)" "${r:-unlinked}" "$(get "$f" ticket | cut -c1-12)" \
				"$(get "$f" category)" "$(get "$f" severity)" "$(get "$f" status)" "$(get "$f" note | cut -c1-60)"
		done
	done
	;;

report | hints)
	case "$DAYS" in '' | *[!0-9]*) DAYS="" ;; esac
	since=0
	[ -z "$DAYS" ] || since=$(($(date +%s) - DAYS * 86400))
	if [ "$CMD" = hints ]; then projects=$PID
	elif [ "$ALL" -eq 1 ]; then projects=$(ls "$FB" 2>/dev/null)
	elif [ -n "$REPO" ]; then projects=$(ls "$FB" 2>/dev/null | awk -v r="$REPO" '$0 == r || substr($0, 1, length(r) + 1) == r "-"')
	else projects=$PID; fi
	[ -n "$projects" ] || { [ "$CMD" = hints ] || echo "/ticket-dev Feedback Report: no feedback recorded${REPO:+ for '$REPO'}."; exit 0; }
	for p in $projects; do
		files=$(find "$FB/$p" -maxdepth 1 -type f -name 'fb-*.json' 2>/dev/null)
		done_runs=$(find "$RUNS/$p" -maxdepth 1 -type f -name '*.jsonl' 2>/dev/null | while IFS= read -r rf; do
			ts=$(head -n 1 "$rf" | sed -n 's/.*"ts":\([0-9]*\).*/\1/p')
			[ "${ts:-0}" -ge "$since" ] && grep -q '"event":"stop".*"status":"DONE"' "$rf" && echo x
		done | grep -c x)
		# One tab-separated line per record: run category severity status corr verif route model ts
		rows=$(for f in $files; do
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(get "$f" run_id)" "$(get "$f" category)" "$(get "$f" severity)" \
				"$(get "$f" status)" "$(get "$f" correction_required)" "$(get "$f" correction_verified)" "$(get "$f" route)" \
				"$(get "$f" model)" "$(get "$f" created_ts)" "$(get "$f" run_status)"
		done)
		printf '%s\n' "$rows" | awk -F '\t' -v p="$p" -v since="$since" -v th="$THRESHOLD" -v done_runs="${done_runs:-0}" -v mode="$CMD" -v days="$DAYS" '
		function advice(c) {
			if (c == "requirement-gap") return "Tighten the contract: every ticket requirement needs a checkable acceptance criterion, and unclear ones become blocking questions (references/implementation-contract.md).|fewer misunderstood requirements|more questions at the contract gate"
			if (c == "missing-edge-case") return "Strengthen the risk cases of the coverage assessment for the affected stack (references/coverage-assessment.md).|edge cases tested before review|more tests and time per ticket"
			if (c == "test-gap") return "Make the coverage assessment'"'"'s required tests binding on the affected routes and check how the verifier handles PARTIAL and GAP.|missing tests caught before review|slower tickets on those routes"
			if (c == "incorrect-implementation") return "Compare first-pass rates per route (benchmark.sh report) and consider a higher verification level or effort for the affected route.|fewer functional defects reaching review|more check time or usage"
			if (c == "overengineering") return "Reinforce the minimal-diff rule in the implementer and the scope review in step 8.|smaller, easier reviews|risk of under-building when a larger change was needed"
			if (c == "routing-mismatch") return "Compare benchmark outcomes for these routes (benchmark.sh report --by-effort, A/B in docs/benchmarking.md) before changing routing.conf.|routes that fit the tickets|a model or threshold change can raise usage or lower quality; measure first"
			if (c == "verification-gap") return "Check that the verifier ran checks covering the reported behavior; consider COVERAGE_ASSESSMENT=on and a higher verification level.|fewer false PASS reports|longer verification"
			if (c == "security-gap") return "Review risk-keywords.txt and the triage signals so such tickets route as HIGH risk.|security work gets approval gates and broad checks|more tickets routed as complex"
			return "Read the notes (feedback.sh list) and decide whether a new category or instruction is warranted.|a clearer picture|none until acted on"
		}
		$1 == "" && $2 == "" { next }
		$9 + 0 < since { next }
		{
			n++; cat[$2]++; sev[$3]++; st[$4]++
			if ($5 == "yes") corr++
			if ($5 == "yes" && $6 == "yes") verified++
			if ($5 == "yes" && $4 == "open") unresolved++
			if ($1 == "") { unl++; ucat[$2]++ }
			else {
				if (!(($1) in runs)) { runs[$1] = 1; nr++; if ($10 == "done") donefb++ }
				k = $2 SUBSEP $1
				if (!(k in seen)) { seen[k] = 1; cruns[$2]++; clist[$2] = clist[$2] (clist[$2] == "" ? "" : ", ") $1; if ($7 != "") croute[$2] = croute[$2] " " $7 "(" $8 ")" }
			}
		}
		END {
			if (mode == "hints") {
				shown = 0
				for (c in cruns) if (cruns[c] >= th && shown < 3) { split(advice(c), a, "|"); printf "feedback hint: %s reported on %d tickets in this repository; %s\n", c, cruns[c], a[1]; shown++ }
				exit
			}
			print "/ticket-dev Feedback Report: " p (days != "" ? " (last " days " days)" : "")
			print ""
			if (n == 0) { print "No feedback recorded."; exit }
			printf "Completed tickets with feedback: %d of %d completed runs recorded\n", donefb, done_runs
			printf "Feedback entries: %d (%d linked to %d run(s), %d unlinked)\n\n", n, n - unl, nr, unl + 0
			print "By category (entries / different tickets):"
			for (c in cat) printf "- %s: %d / %d%s\n", c, cat[c], cruns[c] + 0, (ucat[c] ? " (+" ucat[c] " unlinked)" : "")
			printf "\nSeverity (developer judgment): high %d, medium %d, low %d, unspecified %d\n", sev["high"], sev["medium"], sev["low"], sev["unspecified"]
			printf "Status: open %d, resolved %d, won'"'"'t fix %d\n", st["open"], st["resolved"], st["wontfix"]
			printf "Corrections you made: %d (verified %d, unresolved %d)\n", corr, verified + 0, unresolved + 0
			print ""
			print "Recurring (reported on at least " th " different tickets):"
			any = 0
			for (c in cruns) {
				if (cruns[c] < th) continue
				any = 1; split(advice(c), a, "|")
				printf "\n* %s\n  Evidence: %d entries on %d tickets: %s\n  Routes (model): %s\n  Suggestion: %s\n  Expected benefit: %s\n  Possible downside: %s\n  Approval: required. Nothing changes until you edit the workflow yourself.\n", \
					c, cat[c], cruns[c], clist[c], croute[c], a[1], a[2], a[3]
			}
			if (!any) print "- none yet"
			for (c in cat) if (cat[c] > cruns[c] && cruns[c] < th && cruns[c] > 0) printf "Note: %s has %d entries on only %d ticket(s); repeated reports on one ticket are not recurrence.\n", c, cat[c], cruns[c]
			print ""
			print "Feedback is what you chose to record: tickets without feedback are not known to be defect-free,"
			print "and these counts are not a defect rate."
		}'
		[ "$CMD" = hints ] || [ "$p" = "$(echo "$projects" | tail -n 1)" ] || printf '\n%s\n\n' '----------------------------------------'
	done
	;;

*) die "unknown command '$CMD' (add, update, delete, list, show, report, hints)" ;;
esac
exit 0
