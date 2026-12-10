#!/usr/bin/env bash
# benchmark.sh - automatic, local metrics for /ticket-dev runs, and a report built from them.
#
#   benchmark.sh start [--session ID] [--ticket ID] [--run ID] [--enabled on|off] [--isolation standard|strict]
#        begin a run for this checkout (preflight calls it) and print run=<id>.
#        --run ID re-attaches an open run (the session moved into a worktree).
#   benchmark.sh event TYPE [key=value ...]
#        append one event to this checkout's current run. Types used by the workflow:
#        triage route check implement verify browser review
#   benchmark.sh pause GATE        questions | approval | plan | gpt | plan-only: waits for the developer
#   benchmark.sh resume            the developer answered a gate; the run continues
#   benchmark.sh stop STATUS [key=value ...]   DONE | PARTIAL | BLOCKED | CANCELLED: the run ends
#   benchmark.sh correction [--run ID] [note=WORD]   record a human correction (also after the end)
#   benchmark.sh usage --from FILE [--basis api|subscription|unknown]
#        attach usage from `claude -p --output-format json` output to the run of its session
#   benchmark.sh report [--repo NAME | --all] [--days N] [--runs] [--by-effort]
#   benchmark.sh path              where the metrics are stored
# Common options: --dir DIR (the checkout, default $PWD), --tmp DIR (its ticket temp dir).
#
# Storage: ${TICKET_DEV_STATE_DIR:-${XDG_STATE_HOME:-~/.local/state}/ticket-dev}/runs/<repo>/<run>.jsonl:
# one file per run, so concurrent runs never share a file; mode 600 in 700 directories,
# never inside a repository. Records hold ids, names, statuses, counts and timestamps
# only: never ticket text, prompts, code, commands or paths. Recording never fails a
# ticket: every recording command exits 0 and prints nothing on its own errors.
# Env: TICKET_DEV_BENCHMARK=off disables recording; TICKET_DEV_BENCH_STALE_HOURS
# (default 6) is when an open run without activity counts as interrupted in reports.
# Bash 3.2 compatible; no network, no daemon, no LLM.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
STATE=${TICKET_DEV_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ticket-dev}
RUNS="$STATE/runs"
NL='
'

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in -h | --help | help) usage 0 ;; esac

DIR=""
TMPD=""
SESSION=""
TICKET=""
RUN_ARG=""
ENABLED=""
ISOLATION=""
FROM=""
BASIS=unknown
REPO=""
ALL=0
DAYS=""
LIST_RUNS=0
BY_EFFORT=0
POS=""
while [ $# -gt 0 ]; do
	case "$1" in
	--dir) DIR=${2:-}; shift ;;
	--tmp) TMPD=${2:-}; shift ;;
	--session) SESSION=${2:-}; shift ;;
	--ticket) TICKET=${2:-}; shift ;;
	--run) RUN_ARG=${2:-}; shift ;;
	--enabled) ENABLED=${2:-}; shift ;;
	--isolation) ISOLATION=${2:-}; shift ;;
	--from) FROM=${2:-}; shift ;;
	--basis) BASIS=${2:-}; shift ;;
	--repo) REPO=${2:-}; shift ;;
	--all) ALL=1 ;;
	--days) DAYS=${2:-}; shift ;;
	--runs) LIST_RUNS=1 ;;
	--by-effort) BY_EFFORT=1 ;;
	*) POS="$POS$1$NL" ;;
	esac
	shift
done
[ -n "$DIR" ] || DIR=$(pwd)

# ------------------------------------------------------------------ helpers
off() { [ "${TICKET_DEV_BENCHMARK:-on}" = off ]; }
clean_id() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | cut -c1-64; }
# Values never contain quotes, backslashes or control characters, so every record is
# valid JSON and the report can parse it with awk.
clean_val() { printf '%s' "$1" | tr -d '"\\' | tr -d '\000-\037' | cut -c1-200; }

# Repository identity: the main checkout, so all worktrees of one repository group together.
project_id() {
	_main=""
	if _common=$(git -C "$DIR" rev-parse --git-common-dir 2>/dev/null); then
		_main=$(cd "$DIR" && cd "$_common" 2>/dev/null && cd .. && pwd -P)
	fi
	[ -n "$_main" ] || _main=$(cd "$DIR" 2>/dev/null && pwd -P)
	_h=$(printf '%s' "$_main" | cksum | awk '{ print $1 % 100000 }')
	echo "$(printf '%s' "$(basename "$_main")" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-40)-$_h"
}

# ticket-env.sh output for this checkout, computed once per call of this script.
TENV=""
tenv() {
	[ -n "$TENV" ] || TENV=$(bash "$SCRIPT_DIR/ticket-env.sh" "$DIR" 2>/dev/null)
	printf '%s\n' "$TENV" | sed -n "s/^$1=//p"
}
ticket_tmp() { if [ -n "$TMPD" ]; then echo "$TMPD"; else tenv tmp; fi; }

# Serialize writers of one run file (mkdir is atomic everywhere). After about two
# seconds the record is written anyway: a single short append is atomic on its own.
lock() {
	_i=0
	while ! mkdir "$1.lock" 2>/dev/null; do
		_i=$((_i + 1))
		[ "$_i" -lt 40 ] || return 0
		sleep 0.05 2>/dev/null || sleep 1
	done
}
unlock() { rmdir "$1.lock" 2>/dev/null; }

ended() { grep -q '"event":"stop"' "$1" 2>/dev/null; }

# run_files DIR [NAME]: run files below DIR (globbing is off in this script).
run_files() { find "$1" -mindepth 1 -maxdepth 2 -type f -name "${2:-*}.jsonl" 2>/dev/null | LC_ALL=C sort; }

# write FILE EVENT [key=value ...]: append one record, unless the run has ended or the
# record repeats the run's previous record exactly (the same event delivered twice).
write() {
	_f=$1
	_ev=$2
	shift 2
	_body=""
	for _kv in "$@"; do
		case "$_kv" in *=*) ;; *) continue ;; esac
		_k=$(printf '%s' "${_kv%%=*}" | tr -cd 'a-z0-9_' | cut -c1-32)
		case "$_k" in '' | v | run | project | ts | event) continue ;; esac
		if [ "$_k" = ticket ]; then _v=$(clean_id "${_kv#*=}" | cut -c1-40); else _v=$(clean_val "${_kv#*=}"); fi
		_body="$_body,\"$_k\":\"$_v\""
	done
	_line="{\"v\":1,\"run\":\"$(basename "$_f" .jsonl)\",\"project\":\"$(basename "$(dirname "$_f")")\",\"ts\":$(date +%s),\"event\":\"$_ev\"$_body}"
	(
		umask 077
		lock "$_f"
		case "$_ev" in correction | usage) ;; *)
			if ended "$_f"; then unlock "$_f"; exit 0; fi
			_last=$(tail -n 1 "$_f" 2>/dev/null | sed 's/"ts":[0-9]*,//')
			if [ "$_last" = "$(printf '%s' "$_line" | sed 's/"ts":[0-9]*,//')" ]; then unlock "$_f"; exit 0; fi
			;;
		esac
		printf '%s\n' "$_line" >>"$_f"
		unlock "$_f"
	) 2>/dev/null
	return 0
}

# The current run of this checkout: <ticket tmp>/benchmark-run holds "<repo>/<run>".
current_file() {
	_t=$(ticket_tmp)
	[ -n "$_t" ] && [ -f "$_t/benchmark-run" ] || return 1
	_ptr=$(head -n 1 "$_t/benchmark-run" | tr -cd 'A-Za-z0-9._/-')
	case "$_ptr" in */*) ;; *) return 1 ;; esac
	[ -f "$RUNS/$_ptr.jsonl" ] || return 1
	echo "$RUNS/$_ptr.jsonl"
}

# The checkout a run lives in now (key of its last start or moved record).
run_key() { grep -E '"event":"(start|moved)"' "$1" 2>/dev/null | tail -n 1 | sed -n 's/.*"key":"\([^"]*\)".*/\1/p'; }

# ------------------------------------------------------------------ report
# Run ids that developer feedback (feedback.sh) is linked to, one per record: each
# counts as a human correction of that run.
feedback_runs() {
	[ -d "$STATE/feedback" ] || return 0
	find "$STATE/feedback" -type f -name 'fb-*.json' -exec sed -n 's/.*"run_id":"\([A-Za-z0-9._-]*\)".*/\1/p' {} + 2>/dev/null
}

# Stage 1: one tab-separated summary line per run, derived only from its records.
summarize() { # files...
	TD_FEEDBACK_RUNS=$(feedback_runs) awk -v now="$(date +%s)" -v stale="$((${TICKET_DEV_BENCH_STALE_HOURS:-6} * 3600))" '
	function get(k,   s, i, r) { s = "\"" k "\":\""; i = index($0, s); if (!i) return ""
		r = substr($0, i + length(s)); return substr(r, 1, index(r, "\"") - 1) }
	function reset() { run = ""; proj = ""; start = ""; ticket = ""; route = ""; model = ""; firstroute = ""; nroute = 0
		explored = ""; exs = ""; triage = ""; att = 0; impl = 0; nver = 0; fp = "-"; vers = 0; fix = 0; saw = 0
		cp = 0; cf = 0; cs = 0; ct = 0; br = "-"; rv = "-"; fnd = 0; vfd = 0; fxd = 0; corr = 0; cost = ""; basis = ""
		tin = ""; tout = ""; stopst = ""; stopts = ""; psince = ""; paused = 0; gate = ""; lastev = ""; lastts = 0
		mark = ""; limpl = ""; crit = 0; lastv = "-"; iso = "-"; sreason = "-"; effreq = "-"; effimpl = "-" }
	function flush(   st, endts, wall, act) {
		if (run == "" || start == "") { reset(); return }
		corr += (run in fbn) ? fbn[run] : 0
		if (stopst != "") st = tolower(stopst)
		else if (lastev == "pause") st = (gate == "plan-only") ? "plan-only" : "paused"
		else if (now - lastts > stale) st = "interrupted"
		else st = "in-progress"
		endts = (stopts != "") ? stopts : (psince != "" ? psince : lastts)
		wall = endts - start; act = wall - paused; if (act < 0) act = 0
		printf "%s\t%s\t%d\t%s\t%s\t%s\t%s\t%d\t%s\t%s\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%s\t%s\t%s\t%s\n",
			proj, run, start, st, (route == "" ? "-" : route), (model == "" ? "-" : model), (firstroute == "" ? "-" : firstroute), nroute,
			(explored == "" ? "-" : explored), (exs == "" ? "-" : exs), att, impl, nver, fp, vers, fix, cp, cf, cs, ct, br, rv, fnd, vfd, fxd,
			corr, act, wall, (cost == "" ? "-" : cost), (basis == "" ? "-" : basis), (tin == "" ? "-" : tin), (tout == "" ? "-" : tout),
			(ticket == "" ? "-" : ticket), crit, lastv, iso, sreason, effreq, effimpl
		reset()
	}
	BEGIN { reset(); n = split(ENVIRON["TD_FEEDBACK_RUNS"], fl, "\n"); for (i = 1; i <= n; i++) if (fl[i] != "") fbn[fl[i]]++ }
	FNR == 1 { flush() }
	{
		if ($0 !~ /^[{]"v":1,"run":"[A-Za-z0-9._-]+","project":"[A-Za-z0-9._-]+","ts":[0-9]+,"event":"[a-z_]+"(,"[a-z0-9_]+":"[^"\\]*")*[}]$/) {
			print "#corrupt\t" FILENAME; next }
		run = get("run"); proj = get("project"); ev = get("event")
		i = index($0, "\"ts\":"); r = substr($0, i + 5); ts = substr(r, 1, index(r, ",") - 1) + 0
		if (get("ticket") != "") ticket = get("ticket")
		if (ev == "correction") { corr++; next }
		# Applied effort, as the guard hook observed it (not the requested level).
		if (ev == "effort") { if (get("agent") == "implement") effimpl = get("level"); next }
		if (ev == "usage") { cost = get("cost_usd"); basis = get("basis"); tin = get("input_tokens"); tout = get("output_tokens"); next }
		if (ev == "start") { start = ts; mark = ts; if (get("isolation") != "") iso = get("isolation") }
		else if (ev == "triage") triage = ts
		else if (ev == "route") {
			nroute++; route = get("route"); model = get("model"); if (get("effort") != "") effreq = get("effort")
			if (nroute == 1) { firstroute = route; explored = get("explored"); if (triage != "") exs = ts - triage }
			mark = ts }
		else if (ev == "check") { s = get("status"); if (s == "PASS") cp++; else if (s == "FAIL") cf++; else if (s == "SKIP") cs++; else if (s == "TIMEOUT") ct++ }
		else if (ev == "implement") {
			if (get("status") == "PLAN") { mark = ts }
			else {
				att++; if (mark != "") impl += ts - mark
				if (att > 1 && saw) fix++
				saw = 0; cp = 0; cf = 0; cs = 0; ct = 0; limpl = ts; mark = ts } }
		else if (ev == "verify") {
			nver++; v = get("verdict"); lastv = v; if (nver == 1) fp = (v == "PASS") ? "yes" : "no"
			if (limpl != "") vers += ts - limpl
			crit = get("critical_gaps") + 0; saw = 1; mark = ts }
		else if (ev == "browser") { br = get("verdict"); saw = 1; mark = ts }
		else if (ev == "review") { rv = get("reviewer"); fnd += get("findings"); vfd += get("verified"); fxd += get("fixed"); saw = 1; mark = ts }
		else if (ev == "pause") { if (psince == "") psince = ts; gate = get("gate") }
		else if (ev == "resume") { if (psince != "") paused += ts - psince; psince = ""; mark = ts }
		else if (ev == "stop") { stopst = get("status"); stopts = ts; if (get("reason") != "") sreason = get("reason"); if (psince != "") { paused += ts - psince; psince = "" } }
		lastev = ev; lastts = ts
	}
	END { flush() }' "$@" 2>/dev/null
}

# Stage 2: the report for one repository's run summaries (stdin).
aggregate() { # project label
	awk -F '\t' -v proj="$1" -v label="$2" -v byeff="$BY_EFFORT" '
	function dur(s,   m) { s = int(s + 0.5); if (s < 60) return s "s"; m = int(s / 60)
		if (m < 60) return m "m " (s % 60) "s"; return int(m / 60) "h " (m % 60) "m" }
	function median(list,   n, a, i, j, t) { n = split(list, a, " "); if (n == 0) return ""
		for (i = 2; i <= n; i++) { t = a[i] + 0; for (j = i - 1; j >= 1 && a[j] + 0 > t; j--) a[j + 1] = a[j]; a[j + 1] = t }
		return (n % 2) ? a[(n + 1) / 2] + 0 : (a[n / 2] + a[n / 2 + 1]) / 2 }
	function pct(a, b) { return (b > 0) ? int(100 * a / b + 0.5) "%" : "-" }
	$1 == "#corrupt" { next }
	{
		n++; st = $4; cnt[st]++; r = $5
		if ($38 != "-" && $38 != "default") { effn++; if ($39 != "-") { effobs++; if ($39 != $38) effdiff++ } }
		if (byeff == 1 && r != "-") r = r "/" ($38 == "-" ? "default" : $38)
		if ($36 == "strict") strictn++
		if ($37 == "isolation") isoblock++
		corr += $26; if ($26 > 0) corrruns++
		if ($30 != "-") { un[$30]++; uc[$30] += $29; ti[$30] += $31; to[$30] += $32 }
		if (st == "in-progress" || st == "plan-only") next
		if (r == "-") { unrouted++; next }
		routes[r] = 1; rn[r]++
		if ($8 > 1) resc[r]++
		if ($13 > 0) { rver[r]++; if ($14 == "yes") rfp[r]++ }
		if (st == "done") {
			rd[r]++; rt[r] = rt[r] " " $27; done++
			att = att " " $11; fixsum += $16
			if ($13 > 0) { fc_p += $17; fc_f += $18; fc_s += $19; fc_t += $20 }
			rdfix[r] += $16
		}
		if ($21 != "-") { bn++; bv[$21]++ }
		if ($22 != "-") { rvn++; rvk[$22]++; fnd += $23; vfd += $24; fxd += $25; if ($25 > 0) rvfix++ }
		if ($34 > 0) critruns++
	}
	END {
		print "/ticket-dev Benchmark Report: " proj label
		print ""
		if (n == 0) { print "No runs recorded."; exit }
		printf "Runs recorded: %d (done %d, partial %d, blocked %d, cancelled %d, interrupted %d, paused %d, plan only %d, in progress %d)\n",
			n, cnt["done"], cnt["partial"], cnt["blocked"], cnt["cancelled"], cnt["interrupted"], cnt["paused"], cnt["plan-only"], cnt["in-progress"]
		printf "Completed tickets: %d\n\n", cnt["done"]
		printf "%-10s %5s %5s %11s %16s %12s %10s\n", (byeff == 1 ? "Route/eff" : "Route"), "Runs", "Done", "Completion", "First-pass", "Median time", "Escalated"
		split("light standard complex", order, " ")
		no = 3
		if (byeff == 1) {
			split("default low medium high xhigh max", lv, " "); no = 0
			for (k = 1; k <= 3; k++) for (e = 1; e <= 6; e++) order2[++no] = order[k] "/" lv[e]
			for (k = 1; k <= no; k++) order[k] = order2[k]
		}
		for (k = 1; k <= no; k++) {
			r = order[k]; if (!(r in routes)) continue
			fpt = (rver[r] > 0) ? sprintf("%d/%d %s", rfp[r], rver[r], pct(rfp[r], rver[r])) : "-"
			mt = (rd[r] > 0) ? dur(median(rt[r])) : "-"
			printf "%-10s %5d %5d %11s %16s %12s %10d%s\n", toupper(r), rn[r], rd[r], pct(rd[r], rn[r]), fpt, mt, resc[r], (rn[r] < 5 ? "  *" : "")
			if (rn[r] < 5) small = 1
		}
		if (unrouted) printf "(%d run(s) stopped before routing)\n", unrouted
		print "Runs: finished or abandoned runs with a route; plan-only and in-progress runs are not counted."
		print "Median time: active time of done runs (waiting at approval gates excluded)."
		if (small) print "* fewer than 5 runs on this route: low confidence."
		print ""
		print "Overall:"
		if (done > 0) {
			printf "- Median implementation attempts: %s (done runs, n=%d)\n", median(att), done
			printf "- Average fix rounds: %.2f (done runs, n=%d)\n", fixsum / done, done
			printf "- Final checks in done runs: %d PASS, %d FAIL, %d SKIP, %d TIMEOUT\n", fc_p, fc_f, fc_s, fc_t
		}
		printf "- Incomplete runs: %d (partial %d, blocked %d, cancelled %d, interrupted %d, paused %d)\n",
			cnt["partial"] + cnt["blocked"] + cnt["cancelled"] + cnt["interrupted"] + cnt["paused"], cnt["partial"], cnt["blocked"], cnt["cancelled"], cnt["interrupted"], cnt["paused"]
		printf "- Coverage: %d run(s) ended with critical acceptance criteria not covered by a passing test\n", critruns
		printf "- Human corrections recorded: %d in %d run(s) (feedback.sh records and benchmark.sh correction)\n", corr, corrruns
		if (effn > 0) printf "- Effort: requested in %d run(s); applied level observed in %d; different from the request in %d (fallback, cap or CLAUDE_CODE_EFFORT_LEVEL)\n", effn, effobs, effdiff
		if (strictn + isoblock > 0) printf "- Execution isolation: %d run(s) in strict mode, %d stopped because isolation was not in place\n", strictn, isoblock
		if (bn > 0) printf "- Browser verification: %d run(s): PASS %d, FAIL %d, INCOMPLETE %d, SKIP %d\n", bn, bv["PASS"], bv["FAIL"], bv["INCOMPLETE"], bv["SKIP"]
		else print "- Browser verification: not run"
		if (rvn > 0) printf "- Independent review: %d run(s) (claude %d, codex %d): %d findings, %d verified, %d fixed\n", rvn, rvk["claude"], rvk["codex"], fnd, vfd, fxd
		else print "- Independent review: not run"
		print ""
		if (un["api"] + un["subscription"] + un["unknown"] == 0)
			print "Usage: unavailable (interactive runs record none; attach headless results with: benchmark.sh usage --from result.json)"
		else {
			print "Usage (only runs with imported headless results):"
			if (un["api"]) printf "- API billing: %d run(s), %.2f USD total (list price; your Console or cloud bill is authoritative), tokens in %d / out %d\n", un["api"], uc["api"], ti["api"], to["api"]
			if (un["subscription"]) printf "- Subscription: %d run(s), %.2f USD list-price estimate (not billed per token), tokens in %d / out %d\n", un["subscription"], uc["subscription"], ti["subscription"], to["subscription"]
			if (un["unknown"]) printf "- Billing basis unknown: %d run(s), %.2f USD as reported by Claude Code, tokens in %d / out %d\n", un["unknown"], uc["unknown"], ti["unknown"], to["unknown"]
		}
		print ""
		print "Observations:"
		if (done < 10) { printf "- Not enough data: %d completed ticket(s). Observations start at 10.\n", done; exit }
		said = 0
		for (k = 1; k <= 3; k++) {
			r = order[k]; if (rn[r] < 5) continue
			if (resc[r] / rn[r] >= 0.3) { printf "- %s: %d of %d runs escalated after routing. Check whether triage inputs (files, uncertainty, signals) are underestimated for these tickets.\n", r, resc[r], rn[r]; said = 1 }
			if (rver[r] >= 5 && rfp[r] / rver[r] < 0.6) { printf "- %s: first-pass verification %s (%d/%d). Look at which checks fail first before changing anything.\n", r, pct(rfp[r], rver[r]), rfp[r], rver[r]; said = 1 }
		}
		if (rd["standard"] >= 5 && rdfix["standard"] / rd["standard"] >= 1) { printf "- standard: %.2f fix rounds on average over %d done tickets: the contract or the targeted tests may miss failure cases.\n", rdfix["standard"] / rd["standard"], rd["standard"]; said = 1 }
		if (rvn >= 5 && rvfix / rvn >= 0.3) { printf "- Independent review led to fixes in %d of %d reviewed runs: defects the checks did not catch. Consider tests for those cases.\n", rvfix, rvn; said = 1 }
		if (bn >= 5 && bv["INCOMPLETE"] / bn >= 0.3) { printf "- Browser verification was INCOMPLETE in %d of %d runs, usually the environment (dev server, tools, test account).\n", bv["INCOMPLETE"], bn; said = 1 }
		if (cnt["interrupted"] / n >= 0.2) { printf "- %d of %d runs were interrupted (no end recorded): chats closed mid-ticket, or the stop step was skipped.\n", cnt["interrupted"], n; said = 1 }
		if (!said) print "- No pattern stands out."
		print "These are observations, not experiments: different routes get different tickets, so they do not show"
		print "that another model would do better. Test a change with the A/B procedure in docs/benchmarking.md first."
	}'
}

list_runs() {
	awk -F '\t' 'BEGIN { printf "%-16s %-24s %-14s %-11s %-18s %-15s %8s %4s %4s %5s %-10s %s\n", "started", "run", "ticket", "status", "route (model)", "effort req>run", "active", "att", "fix", "1st", "browser", "review" }
		$1 != "#corrupt" { cmd = "date -d @" $3 " +%Y-%m-%dT%H:%M 2>/dev/null || date -r " $3 " +%Y-%m-%dT%H:%M"; cmd | getline when; close(cmd)
		printf "%-16s %-24s %-14s %-11s %-18s %-15s %7dm %4d %4d %5s %-10s %s\n", when, $2, $33, $4, $5 " (" $6 ")", $38 ">" ($39 == "-" ? "?" : $39), int($27 / 60 + 0.5), $11, $16, $14, $21, $22 }'
}

report() {
	if [ ! -d "$RUNS" ]; then echo "/ticket-dev Benchmark Report"; echo; echo "No runs recorded yet ($RUNS does not exist)."; return 0; fi
	case "$DAYS" in '' | *[!0-9]*) DAYS="" ;; esac
	since=0
	[ -z "$DAYS" ] || since=$(($(date +%s) - DAYS * 86400))
	if [ "$ALL" -eq 1 ]; then
		projects=$(ls "$RUNS" 2>/dev/null)
	elif [ -n "$REPO" ]; then
		projects=$(ls "$RUNS" 2>/dev/null | awk -v r="$REPO" '$0 == r || substr($0, 1, length(r) + 1) == r "-"')
		[ -n "$projects" ] || { echo "No recorded runs for repository '$REPO'. Recorded: $(ls "$RUNS" | tr '\n' ' ')"; return 0; }
	else
		projects=$(project_id)
	fi
	first=1
	for p in $projects; do
		[ -d "$RUNS/$p" ] || { echo "/ticket-dev Benchmark Report: $p"; echo; echo "No runs recorded for this repository."; continue; }
		[ "$first" -eq 1 ] || printf '\n%s\n\n' '----------------------------------------'
		first=0
		files=$(run_files "$RUNS/$p")
		[ -n "$files" ] || { echo "/ticket-dev Benchmark Report: $p"; echo; echo "No runs recorded."; continue; }
		_oldifs=$IFS
		IFS=$NL
		# shellcheck disable=SC2086
		sums=$(summarize $files)
		IFS=$_oldifs
		corrupt=$(printf '%s\n' "$sums" | grep -c '^#corrupt' | tr -d ' ')
		sums=$(printf '%s\n' "$sums" | awk -F '\t' -v s="$since" '$1 != "#corrupt" && $3 >= s')
		label=""
		[ -z "$DAYS" ] || label=" (runs started in the last $DAYS days)"
		printf '%s\n' "$sums" | grep . | aggregate "$p" "$label"
		[ "$corrupt" -eq 0 ] || printf '\nWarning: %d unreadable record(s) were skipped (corrupted or written by another tool).\n' "$corrupt"
		if [ "$LIST_RUNS" -eq 1 ]; then echo; printf '%s\n' "$sums" | grep . | list_runs; fi
	done
	return 0
}

# ------------------------------------------------------------------ commands
case "$CMD" in
start)
	[ -n "$ENABLED" ] || off || ENABLED=$(bash "$SCRIPT_DIR/route.sh" --print-config --project-dir "$DIR" 2>/dev/null | sed -n 's/^BENCHMARK_ENABLED=//p')
	if off || [ "$ENABLED" = off ]; then
		# Forget an earlier run of this checkout, so the scripts record nothing on it.
		_t=$(ticket_tmp)
		[ -z "$_t" ] || rm -f "$_t/benchmark-run"
		echo "benchmark=off"
		exit 0
	fi
	tmp=$(ticket_tmp)
	key=$(tenv ticket_key)
	{ [ -n "$tmp" ] && mkdir -p "$tmp" 2>/dev/null; } || { echo "benchmark=unavailable (no ticket temp dir)"; exit 0; }
	pid=$(project_id)
	(umask 077 && mkdir -p "$RUNS/$pid") 2>/dev/null || { echo "benchmark=unavailable (cannot write $RUNS)"; exit 0; }
	chmod 700 "$STATE" "$RUNS" "$RUNS/$pid" 2>/dev/null
	kind=$(tenv worktree)
	rid=$(clean_id "$RUN_ARG")
	if [ -n "$rid" ] && [ -f "$RUNS/$pid/$rid.jsonl" ] && ! ended "$RUNS/$pid/$rid.jsonl"; then
		# The same ticket in a new checkout (worktree handoff): point this checkout at it.
		write "$RUNS/$pid/$rid.jsonl" moved "key=$key" "worktree=$kind"
	elif old=$(current_file) && ! ended "$old" && [ "$(run_key "$old")" = "$key" ] &&
		[ "$(grep -vc '"event":"runtime"' "$old" | tr -d ' ')" -le 1 ] && grep -q "\"session\":\"$(clean_id "$SESSION")\"" "$old"; then
		# Preflight ran twice before anything happened (the orchestrator re-ran it): same run.
		rid=$(basename "$old" .jsonl)
	else
		# A run of this checkout that never stopped was abandoned for this new ticket. A
		# plan-only run stays plan-only: stopping there was the developer's choice.
		if old=$(current_file) && ! ended "$old" && [ "$(run_key "$old")" = "$key" ] &&
			! tail -n 1 "$old" | grep -q '"gate":"plan-only"'; then
			write "$old" stop status=INTERRUPTED reason=superseded-by-new-run
		fi
		rid="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%05d' $((($$ * 31 + ${RANDOM:-0}) % 100000)))"
		while [ -e "$RUNS/$pid/$rid.jsonl" ]; do rid="$rid$((${RANDOM:-1} % 10))"; done
		(umask 077 && : >"$RUNS/$pid/$rid.jsonl") 2>/dev/null || { echo "benchmark=unavailable (cannot write $RUNS/$pid)"; exit 0; }
		[ -n "$TICKET" ] || TICKET=${TICKET_DEV_TICKET:-}
		write "$RUNS/$pid/$rid.jsonl" start "session=$(clean_id "$SESSION")" "ticket=$TICKET" "key=$key" "worktree=$kind" \
			"isolation=$(clean_id "${ISOLATION:-standard}")"
	fi
	(umask 077 && printf '%s/%s\n' "$pid" "$rid" >"$tmp/benchmark-run") 2>/dev/null
	echo "run=$rid"
	;;

event | stop | pause | resume)
	off && exit 0
	f=$(current_file) || exit 0
	ARGS=$POS
	case "$CMD" in
	event)
		ev=$(printf '%s' "$ARGS" | head -n 1 | tr -cd 'a-z_' | cut -c1-24)
		case "$ev" in '' | start | moved | stop | pause | resume | correction | usage) exit 0 ;; esac
		ARGS=$(printf '%s' "$ARGS" | sed '1d')
		;;
	stop)
		st=$(printf '%s' "$ARGS" | head -n 1 | tr '[:lower:]' '[:upper:]' | tr -cd 'A-Z')
		case "$st" in DONE | PARTIAL | BLOCKED | CANCELLED) ;; *) echo "benchmark.sh: stop needs DONE, PARTIAL, BLOCKED or CANCELLED" >&2; exit 0 ;; esac
		ev=stop
		ARGS="status=$st$NL$(printf '%s' "$ARGS" | sed '1d')"
		;;
	pause)
		g=$(printf '%s' "$ARGS" | head -n 1 | tr -cd 'a-z-')
		case "$g" in questions | approval | plan | gpt | plan-only) ;; *) g=other ;; esac
		ev=pause
		ARGS="gate=$g"
		;;
	resume) ev=resume; ARGS="" ;;
	esac
	_oldifs=$IFS
	IFS=$NL
	# shellcheck disable=SC2086
	write "$f" "$ev" $ARGS
	IFS=$_oldifs
	[ "$ev" != stop ] || rm -f "$(ticket_tmp)/benchmark-run"
	exit 0
	;;

correction)
	off && exit 0
	if [ -n "$RUN_ARG" ]; then
		f=$(run_files "$RUNS" "$(clean_id "$RUN_ARG")" | head -n 1)
	else
		# The most recently written run of this repository.
		f=$(run_files "$RUNS/$(project_id)" | while IFS= read -r rf; do
			{ [ -z "${nf:-}" ] || [ "$rf" -nt "$nf" ]; } && nf=$rf
			echo "${nf:-}"
		done | tail -n 1)
	fi
	[ -n "$f" ] && [ -f "$f" ] || { echo "no recorded run to attach a correction to"; exit 0; }
	write "$f" correction "note=$(printf '%s' "$POS" | sed -n 's/^note=//p' | head -n 1)"
	echo "correction recorded on run $(basename "$f" .jsonl)"
	;;

usage)
	[ -n "$FROM" ] && [ -f "$FROM" ] || { echo "benchmark.sh: usage needs --from FILE (output of claude -p --output-format json)" >&2; exit 0; }
	case "$BASIS" in api | subscription | unknown) ;; *) BASIS=unknown ;; esac
	if command -v jq >/dev/null 2>&1 && [ -z "${TICKET_DEV_BENCH_NO_JQ:-}" ]; then
		vals=$(jq -r '[.session_id, .total_cost_usd, .duration_ms, .num_turns, .usage.input_tokens, .usage.output_tokens]
			| map(if . == null then "-" else tostring end) | join(" ")' "$FROM" 2>/dev/null)
	else
		field() { tr -d '\n' <"$FROM" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([0-9A-Za-z._-]*\).*/\1/p" | head -n 1; }
		vals=""
		for k in session_id total_cost_usd duration_ms num_turns input_tokens output_tokens; do
			v=$(field "$k")
			vals="$vals ${v:--}"
		done
	fi
	set -- $vals
	sid=$(clean_id "${1:-}")
	{ [ -n "$sid" ] && [ "$sid" != - ]; } || { echo "no session_id in $FROM; nothing recorded"; exit 0; }
	f=$(run_files "$RUNS" | while IFS= read -r rf; do
		grep -q "\"event\":\"start\".*\"session\":\"$sid\"" "$rf" && { echo "$rf"; break; }
	done)
	[ -n "$f" ] || { echo "no recorded run for session $sid; nothing recorded"; exit 0; }
	num() { case "$1" in *[!0-9.]* | '' | .) echo "" ;; *) echo "$1" ;; esac; }
	write "$f" usage "basis=$BASIS" "cost_usd=$(num "${2:-}")" "duration_ms=$(num "${3:-}")" \
		"turns=$(num "${4:-}")" "input_tokens=$(num "${5:-}")" "output_tokens=$(num "${6:-}")"
	echo "usage recorded on run $(basename "$f" .jsonl) (basis: $BASIS)"
	;;

path)
	echo "state=$STATE"
	echo "this_repository=$RUNS/$(project_id)"
	;;

report) report ;;

*) echo "benchmark.sh: unknown command '$CMD' (start, event, pause, resume, stop, correction, usage, report, path)" >&2; exit 2 ;;
esac
exit 0
