#!/usr/bin/env bash
# coverage-check.sh - hold the verifier's verdict to its own evidence.
#
#   coverage-check.sh save < REPORT      the verifier stores its report in the ticket's
#                                        temp dir, then gets it validated (below)
#   coverage-check.sh validate [FILE]    the orchestrator re-validates (default: the saved
#                                        report) and uses the printed verdict=
#
# Reads the verifier's report (VERDICT line, run-check status lines, and acceptance
# criteria lines "- AC1 MET|NOT MET|UNVERIFIED [COVERED|PARTIAL|GAP|MANUAL] [critical] - evidence")
# and never upgrades a verdict, only downgrades it:
#   FAIL        a [FAIL] or [TIMEOUT] check, or a criterion NOT MET
#   INCOMPLETE  claimed PASS, but a check was skipped, blocked by the sandbox or not run, a criterion is
#               UNVERIFIED, a critical criterion is not COVERED by a passing test, a
#               criterion cites a check that did not print [PASS], or no criteria were listed
# Missing tests (GAP), failures and skipped checks are counted separately. Records the
# result as the run's verify event (benchmark.sh). Exit 0 valid, 1 adjusted or invalid,
# 2 usage. Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CMD=${1:-}
FILE=${2:-}

tmp_dir() { bash "$SCRIPT_DIR/ticket-env.sh" 2>/dev/null | sed -n 's/^tmp=//p'; }

case "$CMD" in
save)
	t=$(tmp_dir)
	[ -n "$t" ] && mkdir -p "$t" 2>/dev/null || { echo "coverage-check.sh: no ticket temp dir" >&2; exit 2; }
	FILE="$t/verifier-report.md"
	(umask 077 && cat >"$FILE")
	echo "saved: $FILE"
	;;
validate)
	if [ -z "$FILE" ]; then
		t=$(tmp_dir)
		FILE="$t/verifier-report.md"
	fi
	[ -f "$FILE" ] || { echo "coverage-check.sh: no verifier report at $FILE (the verifier saves it with: coverage-check.sh save)" >&2; exit 2; }
	;;
-h | --help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
*) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

parsed=$(awk '
	/^VERDICT:/ && claimed == "" { s = $0; sub(/^VERDICT:[[:space:]]*/, "", s); split(s, a, /[[:space:]|]+/); claimed = a[1] }
	/^[[:space:]]*\[(PASS|FAIL|SKIP|TIMEOUT|BLOCKED)\][[:space:]]/ {
		s = $0; sub(/^[[:space:]]*\[/, "", s); st = substr(s, 1, index(s, "]") - 1)
		rest = substr(s, index(s, "]") + 1); sub(/^[[:space:]]+/, "", rest); split(rest, w, /[[:space:]]+/)
		chk[st]++; if (st == "PASS") passed[w[1]] = 1
		next }
	/^Not run:/ { s = $0; sub(/^Not run:[[:space:]]*/, "", s); if (s != "" && tolower(s) !~ /^(none|-|n\/a)\.?$/) notrun = 1 }
	/^[[:space:]]*-[[:space:]]*AC[0-9]+[[:space:]]/ {
		s = $0; sub(/^[[:space:]]*-[[:space:]]*/, "", s)
		id = s; sub(/[[:space:]].*/, "", id)
		rest = substr(s, length(id) + 1); sub(/^[[:space:]]+/, "", rest)
		if (rest ~ /^NOT MET/) st = "NOT_MET"; else if (rest ~ /^MET/) st = "MET"; else if (rest ~ /^UNVERIFIED/) st = "UNVERIFIED"; else st = "?"
		head = rest; i = index(head, " - "); if (i) head = substr(head, 1, i - 1)
		cov = "NONE"
		if (head ~ /(^|[[:space:]])COVERED([[:space:]]|$)/) cov = "COVERED"
		else if (head ~ /(^|[[:space:]])PARTIAL([[:space:]]|$)/) cov = "PARTIAL"
		else if (head ~ /(^|[[:space:]])GAP([[:space:]]|$)/) cov = "GAP"
		else if (head ~ /(^|[[:space:]])MANUAL([[:space:]]|$)/) cov = "MANUAL"
		crit = (tolower(head) ~ /(^|[[:space:]])critical([[:space:]]|$)/) ? 1 : 0
		n++; ac[st]++; cv[cov]++
		if (crit) { ncrit++; if (cov != "COVERED" || st != "MET") { critgap++; print "problem critical " id " is " st " " cov } }
		if (st == "?") print "problem status " id " has no MET, NOT MET or UNVERIFIED status"
		r = rest
		while (match(r, /passed in [A-Za-z0-9._-]+/)) {
			nm = substr(r, RSTART + 10, RLENGTH - 10); cites[id] = cites[id] " " nm; r = substr(r, RSTART + RLENGTH) }
		next }
	END {
		for (id in cites) { m = split(cites[id], c, " "); for (k = 1; k <= m; k++) if (!(c[k] in passed)) print "problem cites " id " cites " c[k] ", which did not print [PASS] in this report" }
		print "claimed " (claimed == "" ? "none" : claimed)
		print "counts " n + 0 " " ac["MET"] + 0 " " ac["NOT_MET"] + 0 " " ac["UNVERIFIED"] + 0
		print "coverage " cv["COVERED"] + 0 " " cv["PARTIAL"] + 0 " " cv["GAP"] + 0 " " cv["MANUAL"] + 0 " " cv["NONE"] + 0
		print "critical " ncrit + 0 " " critgap + 0
		print "checks " chk["PASS"] + 0 " " chk["FAIL"] + 0 " " chk["SKIP"] + chk["BLOCKED"] + 0 " " chk["TIMEOUT"] + 0 " " notrun + 0 " " chk["BLOCKED"] + 0
	}' "$FILE")

val() { printf '%s\n' "$parsed" | sed -n "s/^$1 //p" | head -n 1; }
claimed=$(val claimed)
set -- $(val counts) $(val coverage) $(val critical) $(val checks)
n=$1 met=$2 notmet=$3 unver=$4 covered=$5 partial=$6 gap=$7 manual=$8 unassessed=$9
shift 9
ncrit=$1 critgap=$2 cpass=$3 cfail=$4 cskip=$5 ctime=$6 notrun=$7 cblocked=${8:-0}

reasons=$(printf '%s\n' "$parsed" | sed -n 's/^problem [a-z]* //p')
case "$claimed" in PASS | FAIL | INCOMPLETE) ;; *) reasons="${reasons:+$reasons
}no 'VERDICT: PASS|FAIL|INCOMPLETE' line" ;; esac

if [ "$cfail" -gt 0 ] || [ "$ctime" -gt 0 ] || [ "$notmet" -gt 0 ]; then
	verdict=FAIL
	[ "$claimed" = FAIL ] || reasons="${reasons:+$reasons
}$cfail failed and $ctime timed-out check(s), $notmet criterion(s) NOT MET"
elif [ "$claimed" = PASS ]; then
	verdict=PASS
	[ "$cskip" -eq 0 ] && [ "$notrun" -eq 0 ] || reasons="${reasons:+$reasons
}PASS although a check was skipped, blocked or not run"
	[ "$unver" -eq 0 ] || reasons="${reasons:+$reasons
}PASS although $unver criterion(s) are UNVERIFIED"
	[ "$n" -gt 0 ] || reasons="${reasons:+$reasons
}PASS without any acceptance criterion line"
	[ -z "$reasons" ] || verdict=INCOMPLETE
else
	verdict=${claimed:-INCOMPLETE}
	case "$verdict" in FAIL | INCOMPLETE) ;; *) verdict=INCOMPLETE ;; esac
fi

echo "claimed=${claimed:-none}"
echo "verdict=$verdict"
echo "criteria=$n met=$met not_met=$notmet unverified=$unver"
echo "coverage=covered:$covered partial:$partial gap:$gap manual:$manual unassessed:$unassessed"
echo "critical=$ncrit critical_gaps=$critgap"
echo "checks=pass:$cpass fail:$cfail skip:$((cskip - cblocked)) timeout:$ctime not_run:$notrun blocked:$cblocked"

bash "$SCRIPT_DIR/benchmark.sh" event verify "verdict=$verdict" "claimed=${claimed:-none}" "criteria=$n" \
	"covered=$covered" "gaps=$gap" "manual=$manual" "unverified=$unver" "critical_gaps=$critgap" "blocked_checks=$cblocked" >/dev/null 2>&1 </dev/null

if [ "$verdict" != "${claimed:-none}" ]; then
	echo "report: ADJUSTED ($claimed -> $verdict)"
	printf '%s\n' "$reasons" | grep . | sed 's/^/  - /'
	exit 1
fi
if [ -n "$reasons" ]; then
	echo "report: valid, with notes"
	printf '%s\n' "$reasons" | grep . | sed 's/^/  - /'
	exit 0
fi
echo "report: valid"
exit 0
