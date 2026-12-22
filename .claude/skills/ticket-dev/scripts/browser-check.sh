#!/usr/bin/env bash
# browser-check.sh - deterministic support for /ticket-dev browser verification.
#
#   browser-check.sh config [--summary]          resolved browser.conf settings
#   browser-check.sh detect --baseline SHA [--untracked-at-baseline BLOB|none] [--override on|off] [--record]
#                                                should this ticket get browser verification?
#                                                (--record: also save an MP4 of it, this ticket only)
#   browser-check.sh env                         URL, tools, artifact dir, commands to use
#   browser-check.sh tools                       read-only: playwright-cli, Node.js and browser binary found
#   browser-check.sh server start|status|stop    the project-defined dev server for this ticket
#   browser-check.sh recording start|stop|status the optional private MP4 of the verification run
#                                                (BROWSER_RECORDING; not the PR recording). stop is
#                                                idempotent and says SAVED only for a real MP4 file
#   browser-check.sh url-allowed URL             exit 0 if the URL may be opened
#   browser-check.sh validate-report FILE [--required]
#                                                reject reports that claim more than they show
#   browser-check.sh save-report [--required] < REPORT
#                                                store the report in the artifact dir, then validate it
#   browser-check.sh init [--mode auto|required] [--dry-run] [--force]
#                                                create .claude/ticket-dev/browser.conf for this project
#                                                (never overwrites an existing one; idempotent; refuses
#                                                a project with no web framework unless --force)
#   browser-check.sh nav-check < TOOL_OUTPUT     record pages the browser reached outside the allowed
#                                                hosts (redirects); used by the verifier's PostToolUse hook
#   browser-check.sh nav-violations              exit 1 if this ticket's browser left the allowed hosts
#   browser-check.sh chrome-allowed              exit 0 if Claude in Chrome may be used (BROWSER_ALLOW_CHROME)
# Common option: --project-dir DIR (default: git root or $PWD).
#
# Never installs anything and never browses: the ticket-dev-browser-verifier agent
# does the interaction; this script decides, prepares and checks. Artifacts and the
# server log go to the ticket's private temp dir, never into the repository.
# Exit codes: 0 ok, 1 no / invalid, 2 usage, 3 unavailable, 4 failed or timed out.
# Env (tests): TICKET_DEV_PLAYWRIGHT_CLI, TICKET_DEV_NODE_BIN (default node),
# TICKET_DEV_CHROME_CANDIDATES (colon-separated paths checked instead of the standard
# Google Chrome locations). Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SKILL_DIR=$(dirname "$SCRIPT_DIR")
# playwright-cli 0.1.x declares Node 18+, but the playwright-core it bundles (1.65)
# declares Node 20+ in its package.json engines; the stricter one applies.
MIN_NODE_MAJOR=20
# First playwright-cli whose video-start writes MP4. Older ones accept a .mp4 name, exit 0
# and write WebM into it, and --help is the same in both, so only the version tells.
MIN_MP4_PCLI=0.1.26

die() { echo "browser-check.sh: $*" >&2; exit 2; }

CMD=${1:-}
[ -n "$CMD" ] || { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
case "$CMD" in -h | --help) sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac

SUB=""
ARG=""
SUMMARY=0
BASE=""
REC=none
OVERRIDE=""
REQUIRED_FLAG=0
RECORD_FLAG=0
PROJECT_DIR=""
INIT_MODE=auto
DRY=0
FORCE=0
while [ $# -gt 0 ]; do
	case "$1" in
	--summary) SUMMARY=1 ;;
	--force) FORCE=1 ;;
	--mode) INIT_MODE=${2:-}; shift ;;
	--dry-run) DRY=1 ;;
	--baseline) BASE=${2:-}; shift ;;
	--untracked-at-baseline) REC=${2:-none}; shift ;;
	--override) OVERRIDE=${2:-}; shift ;;
	--required) REQUIRED_FLAG=1 ;;
	--record) RECORD_FLAG=1 ;;
	--project-dir) PROJECT_DIR=${2:-}; shift ;;
	-*) die "unknown option $1" ;;
	*) case "$CMD:$SUB" in server: | recording:) SUB=$1 ;; *) ARG=$1 ;; esac ;;
	esac
	shift
done

[ -n "$PROJECT_DIR" ] || PROJECT_DIR=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
ROOT=$(cd "$PROJECT_DIR" 2>/dev/null && pwd) || die "cannot enter $PROJECT_DIR"

# ------------------------------------------------------------------ config
BROWSER_VERIFICATION=off
BROWSER_BASE_URL='http://127.0.0.1:{port}'
BROWSER_ALLOWED_HOSTS='localhost,127.0.0.1,::1'
BROWSER_DEV_COMMAND=''
BROWSER_READY_TIMEOUT=90
BROWSER_DESKTOP_VIEWPORT=1280x800
BROWSER_MOBILE_VIEWPORT=390x844
BROWSER_FRONTEND_PATHS=''
BROWSER_E2E_COMMAND=''
BROWSER_ALLOW_CHROME=no
BROWSER_BLOCK_OTHER_ORIGINS=yes
BROWSER_RECORDING=off
FW_NEXT=""
FW_ROUTES=""
SOURCES=""
WARNINGS=""
warn() { WARNINGS="${WARNINGS:+$WARNINGS; }$1"; }

load_conf() { # KEY=value; leading/trailing blanks trimmed, inner spaces kept, nothing executed
	[ -f "$1" ] || return 0
	SOURCES="${SOURCES:+$SOURCES }$1"
	while IFS= read -r _line || [ -n "$_line" ]; do
		_t=$(printf '%s' "$_line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
		case "$_t" in '' | '#'*) continue ;; *=*) ;; *) warn "ignored line without '=' in $1"; continue ;; esac
		_key=${_t%%=*}
		_val=${_t#*=}
		case "$_key" in
		BROWSER_VERIFICATION)
			case "$_val" in off | auto | required) BROWSER_VERIFICATION=$_val ;; *) warn "ignored invalid BROWSER_VERIFICATION=$_val in $1" ;; esac ;;
		BROWSER_RECORDING)
			case "$_val" in off | on | required) BROWSER_RECORDING=$_val ;; *) warn "ignored invalid BROWSER_RECORDING=$_val in $1 (off, on or required)" ;; esac ;;
		BROWSER_READY_TIMEOUT)
			case "$_val" in '' | *[!0-9]*) warn "ignored invalid BROWSER_READY_TIMEOUT=$_val in $1" ;; *) BROWSER_READY_TIMEOUT=$_val ;; esac ;;
		BROWSER_DESKTOP_VIEWPORT | BROWSER_MOBILE_VIEWPORT)
			if printf '%s' "$_val" | grep -Eq '^[0-9]+x[0-9]+$'; then eval "$_key=\$_val"; else warn "ignored invalid $_key=$_val in $1"; fi ;;
		BROWSER_BASE_URL | BROWSER_ALLOWED_HOSTS | BROWSER_DEV_COMMAND | BROWSER_FRONTEND_PATHS | BROWSER_E2E_COMMAND)
			eval "$_key=\$_val" ;;
		BROWSER_ALLOW_CHROME | BROWSER_BLOCK_OTHER_ORIGINS)
			case "$_val" in yes | no) eval "$_key=\$_val" ;; *) warn "ignored invalid $_key=$_val in $1 (yes or no)" ;; esac ;;
		*) warn "ignored unknown key $_key in $1" ;;
		esac
	done <"$1"
}
load_conf "$SKILL_DIR/browser.conf"
load_conf "$ROOT/.claude/ticket-dev/browser.conf"

envval() { printf '%s\n' "$TENV" | sed -n "s/^$1=//p"; }
TENV=$(bash "$SCRIPT_DIR/ticket-env.sh" "$ROOT" 2>/dev/null)
PORT=$(envval port)
TMPD=$(envval tmp)
KEY=$(envval ticket_key)
[ -n "$TMPD" ] || TMPD="${TMPDIR:-/tmp}/ticket-dev/unknown"
ART="$TMPD/browser"
subst() { printf '%s' "$1" | sed "s/{port}/$PORT/g"; }
URL=$(subst "$BROWSER_BASE_URL")
DEV_CMD=$(subst "$BROWSER_DEV_COMMAND")
# Pages the browser reached outside the allowed hosts in this ticket (nav-check).
NAVLOG="$ART/navigation-violations.log"
SESSION="td-$(printf '%s' "${KEY:-ticket}" | tr -c 'A-Za-z0-9-' '-' | cut -c1-40)"

# ------------------------------------------------------------------ url policy
url_host() { # scheme://[user@]host[:port][/...] -> host (lowercase, no brackets)
	printf '%s' "$1" | sed -n -E 's#^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]*@)?(\[[^]]*\]|[^]:/?#[]*).*#\2#p' |
		tr -d '[]' | tr '[:upper:]' '[:lower:]'
}
url_allowed() { # URL -> 0 allowed; prints the reason when not
	case "$1" in
	about:blank) return 0 ;;
	http://* | https://* | HTTP://* | HTTPS://*) ;;
	*) echo "scheme not allowed (only http and https to approved hosts): $1"; return 1 ;;
	esac
	_h=$(url_host "$1")
	[ -n "$_h" ] || { echo "cannot read the host of $1"; return 1; }
	case "$_h" in *.localhost) return 0 ;; esac
	for _a in $(printf '%s' "$BROWSER_ALLOWED_HOSTS" | tr ',' ' '); do
		[ "$_h" = "$(printf '%s' "$_a" | tr '[:upper:]' '[:lower:]')" ] && return 0
	done
	echo "host '$_h' is not in BROWSER_ALLOWED_HOSTS ($BROWSER_ALLOWED_HOSTS); production and external sites are not browsed"
	return 1
}

# playwright-cli network.allowedOrigins entries for BROWSER_ALLOWED_HOSTS (any port, http and https).
allowed_origins() {
	_o=""
	for _a in $(printf '%s' "$BROWSER_ALLOWED_HOSTS" | tr ',' ' ') '*.localhost'; do
		case "$_a" in *:*) _a="[$(printf '%s' "$_a" | tr -d '[]')]" ;; esac # IPv6 literal
		for _s in http https; do
			case "$_a" in \[*) _e="\"$_s://$_a\"" ;; *) _e="\"$_s://$_a\", \"$_s://$_a:*\"" ;; esac
			_o="${_o:+$_o, }$_e"
		done
	done
	printf '%s' "$_o"
}

# ------------------------------------------------------------------ server helpers
PIDFILE="$ART/server.pid"
SLOG="$ART/server.log"
responds() { # URL answers with any HTTP status
	if command -v curl >/dev/null 2>&1; then
		_code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$1" 2>/dev/null)
		[ -n "$_code" ] && [ "$_code" != 000 ]
		return
	fi
	_h=$(url_host "$1")
	_p=$(printf '%s' "$1" | sed -n -E 's#^[a-z]+://[^/]*:([0-9]+).*#\1#p')
	[ -n "$_p" ] || case "$1" in https://*) _p=443 ;; *) _p=80 ;; esac
	(exec 3<>"/dev/tcp/$_h/$_p") 2>/dev/null
}
alive() { # a zombie (exited, not yet reaped by this script) is not alive
	kill -0 "$1" 2>/dev/null || return 1
	case "$(ps -o stat= -p "$1" 2>/dev/null)" in *Z*) return 1 ;; esac
	return 0
}
our_pid() { [ -f "$PIDFILE" ] && _p=$(cat "$PIDFILE") && alive "$_p" && echo "$_p"; }
stop_server() {
	_p=$(our_pid) || { rm -f "$PIDFILE"; return 0; }
	kill -TERM -- "-$_p" 2>/dev/null || kill -TERM "$_p" 2>/dev/null
	_i=0
	while alive "$_p" && [ "$_i" -lt 10 ]; do sleep 0.5; _i=$((_i + 1)); done
	alive "$_p" && { kill -KILL -- "-$_p" 2>/dev/null || kill -KILL "$_p" 2>/dev/null; }
	rm -f "$PIDFILE"
	echo "server: stopped pid $_p (started by this ticket)"
}

# ------------------------------------------------------------------ tool discovery (read-only)
# Sets PCLI (playwright-cli command or ""), PCLI_VER, NODE_VER (x.y.z or ""), NODE_OK
# (yes | old | missing), CHROME (path or ""). Runs only --version; installs nothing.
discover_tools() {
	PCLI=${TICKET_DEV_PLAYWRIGHT_CLI:-}
	if [ -z "$PCLI" ]; then
		if command -v playwright-cli >/dev/null 2>&1; then PCLI=playwright-cli
		elif [ -x "$ROOT/node_modules/.bin/playwright-cli" ]; then PCLI="$ROOT/node_modules/.bin/playwright-cli"; fi
	fi
	[ -n "$PCLI" ] && command -v "$PCLI" >/dev/null 2>&1 || PCLI=""
	PCLI_VER=""
	[ -z "$PCLI" ] || PCLI_VER=$("$PCLI" --version 2>/dev/null </dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^[:space:]]*' | head -n 1)
	_nb=${TICKET_DEV_NODE_BIN:-node}
	NODE_VER=""
	NODE_OK=missing
	if command -v "$_nb" >/dev/null 2>&1; then
		NODE_VER=$("$_nb" --version 2>/dev/null </dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)
		_maj=${NODE_VER%%.*}
		case "$_maj" in '' | *[!0-9]*) NODE_OK=old ;; *) if [ "$_maj" -ge "$MIN_NODE_MAJOR" ]; then NODE_OK=yes; else NODE_OK=old; fi ;; esac
	fi
	# playwright-cli opens the "chrome" channel by default: the installed Google Chrome,
	# with a fresh in-memory profile (never the developer's own profile).
	CHROME=""
	if [ -n "${PLAYWRIGHT_MCP_EXECUTABLE_PATH:-}" ] && [ -x "$PLAYWRIGHT_MCP_EXECUTABLE_PATH" ]; then CHROME=$PLAYWRIGHT_MCP_EXECUTABLE_PATH; return 0; fi
	if [ -n "${TICKET_DEV_CHROME_CANDIDATES+x}" ]; then _cands=$TICKET_DEV_CHROME_CANDIDATES
	else
		_cands="/opt/google/chrome/chrome:/Applications/Google Chrome.app/Contents/MacOS/Google Chrome:$HOME/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
		for _c in google-chrome google-chrome-stable; do
			_p=$(command -v "$_c" 2>/dev/null) && _cands="$_p:$_cands"
		done
	fi
	_oifs=$IFS
	IFS=:
	for _c in $_cands; do
		[ -n "$_c" ] && [ -x "$_c" ] && { CHROME=$_c; break; }
	done
	IFS=$_oifs
	return 0
}
NODE_SETUP="Node.js $MIN_NODE_MAJOR+ (playwright-cli's bundled playwright-core requires it)"
PCLI_SETUP="npm install -g @playwright/cli@latest (needs $NODE_SETUP)"
CHROME_SETUP="install Google Chrome, or run 'playwright-cli install-browser chrome' yourself"

# ------------------------------------------------------------------ verification recording (MP4)
# One private video per run, in this checkout's artifact dir; the run before it is kept
# as verification.prev.mp4 and nothing older. Never part of the browser verdict.
RECDIR="$ART/recordings"
RECFILE="$RECDIR/verification.mp4"
RECSTATE="$RECDIR/recording.state"
rec_mode() { # off | on | required: what detect decided for this ticket, else browser.conf
	_m=$(sed -n 's/^artifact_recording=//p' "$ART/detect.state" 2>/dev/null | head -n 1)
	case "$_m" in off | on | required) echo "$_m" ;; *) echo "$BROWSER_RECORDING" ;; esac
}
mp4_unsupported() { # after discover_tools: exit 0 and print why when MP4 cannot be recorded
	if [ -z "$PCLI" ]; then echo "playwright-cli is not installed"; return 0; fi
	if [ "$NODE_OK" != yes ]; then echo "playwright-cli needs $NODE_SETUP"; return 0; fi
	# An unparseable version is tried: rec_stop checks what was really written.
	case "$PCLI_VER" in [0-9]*.[0-9]*.[0-9]*) ;; *) return 1 ;; esac
	printf '%s %s\n' "$PCLI_VER" "$MIN_MP4_PCLI" | awk '{ split($1, a, /[.-]/); split($2, b, /[.-]/)
		for (i = 1; i <= 3; i++) { if (a[i] + 0 > b[i] + 0) exit 0; if (a[i] + 0 < b[i] + 0) exit 1 } }' && return 1
	echo "playwright-cli $PCLI_VER cannot write MP4 (needs $MIN_MP4_PCLI+; upgrade it yourself: npm install -g @playwright/cli@latest)"
}
is_mp4() { # nonempty, starts with an ftyp box and has its index (moov); no video tools needed
	[ -s "$1" ] && [ "$(head -c 8 "$1" | tail -c 4 | tr -d '\000')" = ftyp ] && LC_ALL=C grep -aq moov "$1"
}
rec_set() { (umask 077 && printf 'status=%s\nreason=%s\n' "$1" "${2:-}" >"$RECSTATE"); }
rec_rotate() { # a new run never inherits the previous run's video or status
	if grep -qx 'status=RECORDING' "$RECSTATE" 2>/dev/null; then discover_tools; rec_stop; fi # left open by an interrupted run
	rm -f "$RECSTATE"
	[ ! -f "$RECFILE" ] || mv -f "$RECFILE" "$RECDIR/verification.prev.mp4"
}
rec_cli() { # playwright-cli in this ticket's session, bounded; sets REC_WHY on failure
	_tb=""
	for _t in timeout gtimeout; do command -v "$_t" >/dev/null 2>&1 && { _tb="$_t 60"; break; }; done
	_out=$($_tb "$PCLI" "-s=$SESSION" "$@" 2>&1 </dev/null)
	_rc=$?
	[ "$_rc" -ne 0 ] || printf '%s\n' "$_out" | grep -q '^### Error' || return 0
	REC_WHY=$(printf '%s\n' "$_out" | grep -iE 'error:|not open|not supported' | head -n 1 | cut -c1-200)
	REC_WHY="playwright-cli $1 failed (exit $_rc)${REC_WHY:+: $REC_WHY}"
	return 1
}
rec_stop() { # finalize an open recording; does nothing when none is open
	[ "$(sed -n 's/^status=//p' "$RECSTATE" 2>/dev/null)" = RECORDING ] || return 0
	REC_WHY=""
	rec_cli video-stop
	if is_mp4 "$RECFILE"; then
		chmod 600 "$RECFILE"
		rec_set SAVED
	elif [ -s "$RECFILE" ]; then
		rm -f "$RECFILE" # this run's own output, misleadingly named .mp4
		rec_set UNSUPPORTED "playwright-cli ${PCLI_VER:-(version unknown)} did not write a complete MP4 file"
	else
		rec_set FAILED "${REC_WHY:-no video was written (was the browser closed before recording stop?)}"
	fi
}
rec_show() { # status lines, always checked against the file itself
	_m=$(rec_mode)
	_s=$(sed -n 's/^status=//p' "$RECSTATE" 2>/dev/null)
	_w=$(sed -n 's/^reason=//p' "$RECSTATE" 2>/dev/null)
	if [ "$_m" = off ]; then _s=DISABLED; _w="BROWSER_RECORDING=off, or no browser stage for this ticket"; fi
	case "$_s" in
	SAVED) is_mp4 "$RECFILE" || { _s=FAILED; _w="the saved file is gone or no longer a valid MP4"; } ;;
	RECORDING) [ "${1:-}" = live ] || { _s=FAILED; _w="not finalized (browser-check.sh recording stop)"; } ;;
	'') _s=FAILED; _w="recording was never started" ;;
	esac
	echo "recording_mode=$_m"
	echo "recording_status=$_s"
	[ -z "$_w" ] || echo "recording_reason=$_w"
	[ "$_s" != SAVED ] || { echo "recording_format=MP4"; echo "recording_path=$RECFILE"; }
	if [ "$_m" = required ] && [ "$_s" != SAVED ] && [ "$_s" != RECORDING ]; then
		echo "recording_missing=yes (BROWSER_RECORDING=required: not a clean DONE, and publication is refused)"
	fi
	case "$_s" in UNSUPPORTED) return 3 ;; FAILED) return 4 ;; esac
	return 0
}

# ------------------------------------------------------------------ change detection
is_test_path() {
	case "/$1" in
	*.test.* | *.spec.* | */__tests__/* | */test/* | */tests/* | */e2e/* | */cypress/* | */playwright/* | *.stories.* | *.snap) return 0 ;;
	esac
	return 1
}
is_frontend_path() {
	_p=$1
	for _pat in $(printf '%s' "$BROWSER_FRONTEND_PATHS" | tr ',' ' '); do
		case "$_p" in $_pat) return 0 ;; esac
	done
	is_test_path "$_p" && return 1
	case "$_p" in
	*.tsx | *.jsx | *.vue | *.svelte | *.astro | *.html | *.htm | *.css | *.scss | *.sass | *.less | *.styl) return 0 ;;
	next.config.* | */next.config.* | vite.config.* | */vite.config.* | nuxt.config.* | svelte.config.* | astro.config.* | \
		tailwind.config.* | */tailwind.config.* | postcss.config.* | */postcss.config.*) return 0 ;;
	public/* | */public/* | static/* | */static/*) return 0 ;;
	esac
	case "$_p" in
	*.ts | *.js | *.mjs | *.cjs | *.mts)
		# Server-only code inside frontend folders: API routes, server modules, migrations.
		case "/$_p" in
		*/api/* | */server/* | */migrations/* | */migration/* | *.server.* | */+server.* | */middleware/*) return 1 ;;
		esac
		case "$_p" in middleware.* | src/middleware.*) [ -n "$FW_NEXT" ] && return 0 ;; esac
		case "/$_p" in
		*/app/* | */pages/* | */components/* | */views/* | */layouts/* | */hooks/* | */client/* | */frontend/* | \
			*/web/* | */ui/* | */styles/* | */store/* | */stores/* | */composables/*) return 0 ;;
		*/routes/* | */router/*) [ -n "$FW_ROUTES" ] && return 0 ;;
		esac
		;;
	esac
	return 1
}
web_frameworks() { # prints frameworks found in package.json files (depth <= 3)
	find "$ROOT" -maxdepth 3 -name package.json -not -path '*/node_modules/*' 2>/dev/null |
		xargs grep -hoE '"(next|react-dom|vue|nuxt|svelte|@sveltejs/kit|astro|@angular/core|solid-js|preact|@remix-run/react|gatsby|vite)"[[:space:]]*:' 2>/dev/null |
		sed -E 's/^"([^"]*)".*/\1/' | sort -u | tr '\n' ' ' | sed 's/ $//'
	for _f in index.html public/index.html src/index.html; do
		[ -f "$ROOT/$_f" ] && { echo " html:$_f"; break; }
	done
}

# ------------------------------------------------------------------ commands
case "$CMD" in
config)
	if [ "$SUMMARY" -eq 1 ]; then
		echo "browser: BROWSER_VERIFICATION=$BROWSER_VERIFICATION url=$URL dev_command=${DEV_CMD:-none}$([ "$BROWSER_RECORDING" = off ] || echo " recording=$BROWSER_RECORDING") (sources: ${SOURCES:-defaults})${WARNINGS:+ warnings: $WARNINGS}"
		exit 0
	fi
	echo "sources=${SOURCES:-none (built-in defaults)}"
	echo "BROWSER_VERIFICATION=$BROWSER_VERIFICATION"
	echo "url=$URL"
	echo "allowed_hosts=$BROWSER_ALLOWED_HOSTS,*.localhost"
	echo "dev_command=${DEV_CMD:-none}"
	echo "ready_timeout=$BROWSER_READY_TIMEOUT"
	echo "viewports=desktop $BROWSER_DESKTOP_VIEWPORT, mobile $BROWSER_MOBILE_VIEWPORT"
	echo "frontend_paths=${BROWSER_FRONTEND_PATHS:-none}"
	echo "BROWSER_RECORDING=$BROWSER_RECORDING"
	echo "warnings=$WARNINGS"
	;;

detect)
	[ -n "$BASE" ] || die "detect needs --baseline SHA (from preflight)"
	case "$OVERRIDE" in '' | on | off) ;; *) die "--override must be on or off" ;; esac
	mode=$BROWSER_VERIFICATION
	src="browser.conf"
	[ "$OVERRIDE" = on ] && { mode=required; src="--browser for this ticket"; }
	[ "$OVERRIDE" = off ] && { mode=off; src="--no-browser for this ticket"; }
	changes=$(bash "$SCRIPT_DIR/ticket-env.sh" --changed-files --baseline "$BASE" --untracked-at-baseline "$REC" "$ROOT") ||
		{ echo "decision=skip"; echo "reason=cannot list the ticket's changes (bad baseline?)"; exit 1; }
	fw=$(web_frameworks)
	# Framework-specific folders that are client routing only in these frameworks
	# (an Express app's routes/ is server code).
	case " $fw " in *" next "*) FW_NEXT=1 ;; esac
	case " $fw " in *" @sveltejs/kit "* | *" vue "* | *" nuxt "* | *" solid-js "* | *" @remix-run/react "*) FW_ROUTES=1 ;; esac
	# A new ticket's browser stage starts with a clean navigation record, and an earlier
	# report can never stand in for this run's (pr-handoff.sh reads report.md).
	[ -f "$NAVLOG" ] && mv -f "$NAVLOG" "$NAVLOG.prev" 2>/dev/null
	[ -f "$ART/report.md" ] && mv -f "$ART/report.md" "$ART/report.md.prev" 2>/dev/null
	# Nor can an earlier run's video be offered for this ticket's PR.
	[ -f "$ART/recording.webm" ] && mv -f "$ART/recording.webm" "$ART/recording.webm.prev" 2>/dev/null
	rec_rotate
	fe=""
	n=0
	total=0
	oldifs=$IFS
	IFS='
'
	for line in $changes; do
		IFS=$oldifs
		case "$line" in changed\ * | new\ *) ;; *) continue ;; esac
		p=${line#* }
		total=$((total + 1))
		if is_frontend_path "$p"; then
			n=$((n + 1))
			[ "$n" -le 8 ] && fe="${fe:+$fe, }$p"
		fi
	done
	IFS=$oldifs
	[ "$n" -gt 8 ] && fe="$fe, ... $((n - 8)) more"
	echo "mode=$mode ($src)"
	echo "web_project=$([ -n "$fw" ] && echo "yes ($fw)" || echo no)"
	echo "changed_files=$total"
	echo "frontend_changes=$n${fe:+: $fe}"
	required=no
	case "$mode" in
	off)
		echo "decision=skip"
		if [ "$n" -gt 0 ] && [ -n "$fw" ] && [ -z "$OVERRIDE" ]; then
			echo "reason=disabled (BROWSER_VERIFICATION=off) although browser-facing files changed; use --browser or set auto"
		else
			echo "reason=disabled ($src)"
		fi
		;;
	auto)
		if [ -z "$fw" ]; then
			echo "decision=skip"; echo "reason=not a web project (no web framework or index.html found)"
		elif [ "$n" -eq 0 ]; then
			echo "decision=skip"; echo "reason=no browser-facing files changed (backend, tests, docs or config only)"
		else
			echo "decision=run"; echo "reason=browser-facing files changed in a web project"
		fi
		;;
	required)
		required=yes
		echo "decision=run"
		echo "reason=required ($src)$([ -z "$fw" ] && echo '; warning: no web framework detected')"
		;;
	esac
	echo "required=$required"
	# Record the decision for publication (a decision=run without a valid report blocks
	# the draft PR) and for the benchmark's browser duration. No paths or file names.
	decision=skip
	[ "$mode" = required ] && decision=run
	[ "$mode" = auto ] && [ -n "$fw" ] && [ "$n" -gt 0 ] && decision=run
	rmode=$BROWSER_RECORDING
	[ "$RECORD_FLAG" -eq 1 ] && [ "$rmode" = off ] && rmode=on
	[ "$decision" = run ] || rmode=off
	echo "artifact_recording=$rmode"
	mkdir -p "$ART" 2>/dev/null
	printf 'decision=%s\nrequired=%s\nmode=%s\nts=%s\nartifact_recording=%s\n' "$decision" "$required" "$mode" "$(date +%s)" "$rmode" >"$ART/detect.state" 2>/dev/null
	bash "$SCRIPT_DIR/benchmark.sh" event browser_detect "decision=$decision" "mode=$mode" "required=$required" \
		"frontend_files=$n" "changed_files=$total" --dir "$ROOT" >/dev/null 2>&1 </dev/null
	;;

env)
	mkdir -p "$ART" 2>/dev/null
	allowed_msg=$(url_allowed "$URL") && ok=yes || ok=no
	echo "url=$URL"
	echo "url_allowed=$ok${allowed_msg:+ ($allowed_msg)}"
	echo "artifacts=$ART"
	echo "viewports=desktop $BROWSER_DESKTOP_VIEWPORT, mobile $BROWSER_MOBILE_VIEWPORT"
	echo "dev_command=${DEV_CMD:-none}"
	if our_pid >/dev/null; then echo "server=running (started by this ticket, pid $(our_pid))"
	elif responds "$URL"; then echo "server=responding (not started by ticket-dev)"
	else echo "server=down"; fi

	# Exploratory: Playwright CLI (agent-driven, headless by default).
	discover_tools
	pcli=$PCLI
	session=$SESSION
	if [ -n "$pcli" ] && [ "$NODE_OK" != yes ]; then
		# An environment problem, not an application defect: report it, never upgrade Node.
		echo "exploratory=unavailable"
		if [ "$NODE_OK" = missing ]; then echo "setup=exploratory: playwright-cli is installed but Node.js was not found; install $NODE_SETUP yourself (the workflow never installs)"
		else echo "setup=exploratory: playwright-cli needs $NODE_SETUP, found Node ${NODE_VER:-unknown}; upgrade Node yourself (the workflow never installs)"; fi
	elif [ -n "$pcli" ]; then
		ver=$PCLI_VER
		conf="$ART/playwright-cli.json"
		# The browser itself refuses requests to other origins (navigation, fetch, assets).
		# A server-side redirect is not caught by this; nav-check records those.
		if [ "$BROWSER_BLOCK_OTHER_ORIGINS" = yes ]; then
			printf '{\n  "outputDir": "%s",\n  "network": { "allowedOrigins": [%s] }\n}\n' "$ART" "$(allowed_origins)" >"$conf"
		else
			printf '{\n  "outputDir": "%s"\n}\n' "$ART" >"$conf"
		fi
		echo "exploratory=playwright-cli ${ver:-(version unknown)}"
		# --config is an option of `open` only; it binds the session's outputDir, so later
		# commands on the same -s= session write their default artifacts there too.
		echo "exploratory_open=$pcli -s=$session open --config $conf"
		echo "exploratory_cmd=$pcli -s=$session"
		# Test recording for the draft PR: a per-repository choice (pr-handoff.sh set-recording).
		# Verification is then the probe run (no video); pr-recording.sh records after publication.
		if [ "$(git -C "$ROOT" config --get ticket-dev.prRecording 2>/dev/null)" = on ]; then
			echo "recording=on (this run is the probe: no video; screenshot each journey's result and look at it)"
		else
			echo "recording=off"
		fi
		# The private MP4 of this run (BROWSER_RECORDING): independent of the PR recording above.
		rmode=$(rec_mode)
		if [ "$rmode" = off ]; then echo "artifact_recording=off"
		elif why=$(mp4_unsupported); then echo "artifact_recording=$rmode, UNSUPPORTED: $why"
		else echo "artifact_recording=$rmode (run 'browser-check.sh recording start' once the browser is open, 'recording stop' before close)"; fi
		if [ -n "$CHROME" ]; then echo "browser_binary=$CHROME"
		else echo "browser_binary=not found (playwright-cli opens Google Chrome by default; if 'open' fails to launch a browser: $CHROME_SETUP; that is an environment problem, report INCOMPLETE)"; fi
	else
		echo "exploratory=unavailable"
		echo "setup=exploratory: $PCLI_SETUP, then $CHROME_SETUP if Chrome is missing (developer runs these; the workflow never installs)"
	fi
	if [ "$BROWSER_ALLOW_CHROME" = yes ]; then
		echo "chrome=allowed (BROWSER_ALLOW_CHROME=yes): with 'claude --chrome' and the extension connected, mcp__claude-in-chrome__* tools may be used; they share your real browser profile and its logins"
	else
		echo "chrome=disabled (BROWSER_ALLOW_CHROME=no; Claude in Chrome shares your real browser profile, so it needs an explicit opt-in)"
	fi
	echo "origin_filter=$([ "$BROWSER_BLOCK_OTHER_ORIGINS" = yes ] && echo "on: the browser refuses requests to hosts outside BROWSER_ALLOWED_HOSTS" || echo off)"

	# Repeatable: Playwright Test (or a project-defined command).
	if [ -n "$BROWSER_E2E_COMMAND" ]; then
		echo "e2e_cmd=$(subst "$BROWSER_E2E_COMMAND")"
	else
		cfg=""
		for f in playwright.config.ts playwright.config.js playwright.config.mjs playwright.config.cjs; do
			[ -f "$ROOT/$f" ] && { cfg=$f; break; }
		done
		if [ -z "$cfg" ]; then
			echo "e2e=none (no playwright.config.* and no BROWSER_E2E_COMMAND)"
		elif [ -x "$ROOT/node_modules/.bin/playwright" ]; then
			echo "e2e_cmd=npx playwright test --reporter=line --output $ART/test-results"
			echo "e2e_note=$cfg found; its baseURL/webServer settings decide which server the suite uses"
		else
			echo "e2e=unavailable ($cfg found but node_modules/.bin/playwright is missing; dependencies are not installed)"
		fi
	fi
	;;

tools)
	discover_tools
	echo "playwright_cli=${PCLI:-missing}"
	echo "playwright_cli_version=$([ -n "$PCLI" ] && echo "${PCLI_VER:-unknown}" || echo none)"
	echo "node=${NODE_VER:-missing}"
	case "$NODE_OK" in
	yes) echo "node_ok=yes (playwright-cli needs Node $MIN_NODE_MAJOR+)" ;;
	old) echo "node_ok=no (found ${NODE_VER:-an unparseable version}; playwright-cli needs $NODE_SETUP)" ;;
	*) echo "node_ok=no (Node.js not found; playwright-cli needs $NODE_SETUP)" ;;
	esac
	echo "browser_binary=${CHROME:-not found}"
	if why=$(mp4_unsupported); then echo "mp4_recording=no ($why)"; else echo "mp4_recording=yes"; fi
	[ -n "$PCLI" ] && [ "$NODE_OK" = yes ] || exit 3
	;;

server)
	mkdir -p "$ART" 2>/dev/null
	case "$SUB" in
	status)
		if p=$(our_pid); then echo "server: running (pid $p, started by this ticket)"
		elif responds "$URL"; then echo "server: responding at $URL (not started by ticket-dev)"
		else echo "server: down at $URL"; exit 1; fi
		;;
	stop)
		if our_pid >/dev/null; then stop_server; else rm -f "$PIDFILE"; echo "server: nothing started by this ticket is running (other servers are left alone)"; fi
		;;
	start)
		msg=$(url_allowed "$URL") || { echo "server: refused: $msg"; exit 4; }
		if p=$(our_pid) && responds "$URL"; then echo "server: running at $URL (pid $p, started by this ticket)"; exit 0; fi
		if responds "$URL"; then
			if [ -z "$DEV_CMD" ]; then
				echo "server: reused at $URL (already responding; not started by ticket-dev, left running)"
				exit 0
			fi
			echo "server: refused: something not started by this ticket already answers at $URL (another ticket's server?). Stop it, or set TICKET_DEV_PORT for this session."
			exit 4
		fi
		[ -n "$DEV_CMD" ] || { echo "server: unavailable: nothing answers at $URL and BROWSER_DEV_COMMAND is not configured"; exit 3; }
		# The dev command comes from project config; still refuse anything the verifier
		# guard would block (deploys, migrations, installs, database clients...).
		if ! why=$(bash "$SCRIPT_DIR/guard.sh" verify --command "$DEV_CMD" 2>&1); then
			echo "server: refused: BROWSER_DEV_COMMAND is blocked by the guard: $(printf '%s' "$why" | head -n 1)"
			exit 4
		fi
		# A Node project whose dependencies were never installed in this checkout (a fresh
		# worktree, for example) cannot start; say so instead of reporting a crash.
		if [ -f "$ROOT/package.json" ] && [ ! -d "$ROOT/node_modules" ]; then
			case " $DEV_CMD " in *" npm "* | *" npx "* | *" pnpm "* | *" yarn "* | *" bun "* | *" bunx "* | *" next "* | *" vite "* | *" nuxt "* | *" astro "*)
				echo "server: unavailable: dependencies are not installed in $ROOT (no node_modules). Install them yourself in this checkout, then rerun; the workflow never installs"
				exit 3
				;;
			esac
		fi
		set -m # own process group, so stop also ends the server's children
		(cd "$ROOT" && PORT=$PORT exec nohup sh -c "$DEV_CMD" >"$SLOG" 2>&1 </dev/null) &
		pid=$!
		set +m
		echo "$pid" >"$PIDFILE"
		i=0
		while [ "$i" -lt "$BROWSER_READY_TIMEOUT" ]; do
			if ! alive "$pid"; then
				rm -f "$PIDFILE"
				echo "server: FAILED: the dev command exited before $URL answered (log: $SLOG)"
				tail -n 15 "$SLOG" 2>/dev/null | cut -c1-200 | sed 's/^/  /'
				exit 4
			fi
			if responds "$URL"; then echo "server: started at $URL (pid $pid, ready after ${i}s, log: $SLOG)"; exit 0; fi
			sleep 1
			i=$((i + 1))
		done
		stop_server >/dev/null
		echo "server: TIMEOUT: $URL did not answer within ${BROWSER_READY_TIMEOUT}s; stopped it (log: $SLOG)"
		tail -n 15 "$SLOG" 2>/dev/null | cut -c1-200 | sed 's/^/  /'
		exit 4
		;;
	*) die "server needs start, status or stop" ;;
	esac
	;;

recording)
	case "$SUB" in
	start)
		[ "$(rec_mode)" != off ] || { rec_show; exit 0; }
		discover_tools
		(umask 077 && mkdir -p "$RECDIR") && chmod 700 "$RECDIR" || die "cannot create $RECDIR"
		rec_rotate
		REC_WHY=""
		if why=$(mp4_unsupported); then rec_set UNSUPPORTED "$why"
		elif rec_cli video-start "$RECFILE" --size "$BROWSER_DESKTOP_VIEWPORT"; then rec_set RECORDING
		else rec_set FAILED "$REC_WHY"; fi
		rec_show live
		;;
	stop)
		discover_tools
		rec_stop
		rec_show
		;;
	status) rec_show live ;;
	*) die "recording needs start, stop or status" ;;
	esac
	exit
	;;

chrome-allowed)
	[ "$BROWSER_ALLOW_CHROME" = yes ] && { echo "allowed"; exit 0; }
	echo "Claude in Chrome is disabled for this project (it uses your real browser profile and logins). Use playwright-cli, or set BROWSER_ALLOW_CHROME=yes in .claude/ticket-dev/browser.conf."
	exit 1
	;;

nav-check)
	# Input: a tool result (any text or JSON). playwright-cli prints "Page URL: <url>"
	# after every command that changes the page, including after a redirect.
	bad=""
	for u in $(tr -d '\r' | sed -e 's/\\n/\
/g' | sed -n 's/.*Page URL:[[:space:]]*\([^[:space:]"\\]*\).*/\1/p'); do
		case "$u" in chrome-error:* | about:* | data:*) continue ;; esac
		if ! url_allowed "$u" >/dev/null; then
			mkdir -p "$ART" 2>/dev/null
			(umask 077 && printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$u" >>"$NAVLOG")
			bad="${bad:+$bad }$u"
		fi
	done
	[ -z "$bad" ] && exit 0
	echo "the browser reached a page outside BROWSER_ALLOWED_HOSTS: $bad (recorded in $NAVLOG). Stop browsing: close the session and report INCOMPLETE with this URL."
	exit 1
	;;

nav-violations)
	[ -s "$NAVLOG" ] || { echo "navigation: within allowed hosts"; exit 0; }
	echo "navigation: left the allowed hosts: $(awk '{ print $2 }' "$NAVLOG" | sort -u | tr '\n' ' ')"
	exit 1
	;;

init)
	conf="$ROOT/.claude/ticket-dev/browser.conf"
	case "$INIT_MODE" in auto | required) ;; *) die "--mode must be auto or required" ;; esac
	fw=$(web_frameworks)
	pm=npm
	[ -f "$ROOT/pnpm-lock.yaml" ] && pm=pnpm
	[ -f "$ROOT/yarn.lock" ] && pm=yarn
	{ [ -f "$ROOT/bun.lock" ] || [ -f "$ROOT/bun.lockb" ]; } && pm=bun
	dev=""
	if [ -f "$ROOT/package.json" ] && grep -Eq '"dev"[[:space:]]*:' "$ROOT/package.json"; then
		case "$pm" in npm) dev="npm run dev -- --port {port}" ;; *) dev="$pm run dev --port {port}" ;; esac
	fi
	content="# Browser verification for this project (see the ticket-dev README).
# Generated by: browser-check.sh init. Edit freely; unset keys come from the installed browser.conf.
BROWSER_VERIFICATION=$INIT_MODE
# localhost (not 127.0.0.1): Vite and others may listen on ::1 only.
BROWSER_BASE_URL=http://localhost:{port}
# Starts this checkout's own dev server on {port}. Check that your dev script passes --port through.
BROWSER_DEV_COMMAND=$dev"
	echo "web_project=$([ -n "$fw" ] && echo "yes ($fw)" || echo "no (no web framework or index.html found)")"
	if [ -e "$conf" ]; then
		# Idempotent: a project that already enables verification is left as it is and
		# reported as done; any other existing file is the developer's and stays unchanged.
		cur=$(sed -n 's/^[[:space:]]*BROWSER_VERIFICATION=[[:space:]]*\([a-z]*\).*/\1/p' "$conf" | tail -n 1)
		case "$cur" in auto | required)
			echo "status=already-enabled (BROWSER_VERIFICATION=$cur in $conf; left unchanged)"
			grep -q '^[[:space:]]*BROWSER_DEV_COMMAND=[[:space:]]*[^[:space:]]' "$conf" ||
				echo "note=BROWSER_DEV_COMMAND is empty in $conf: ticket-dev will only reuse a server you start yourself"
			exit 0
			;;
		esac
		echo "exists=$conf (left unchanged; BROWSER_VERIFICATION=${cur:-unset}). To enable automatic verification, edit it to contain:"
		printf '%s\n' "$content" | grep -v '^#' | sed 's/^/  /'
		exit 1
	fi
	if [ -z "$fw" ] && [ "$FORCE" -eq 0 ]; then
		echo "refused=no web framework (package.json dependency) or index.html found, so automatic browser verification would never run here; nothing written. Use --force if this is a web app the detector misses (then set BROWSER_FRONTEND_PATHS)"
		exit 1
	fi
	[ -n "$dev" ] || echo "note=no \"dev\" script in package.json: set BROWSER_DEV_COMMAND yourself, or start the server yourself before each ticket"
	[ -d "$ROOT/node_modules" ] || [ ! -f "$ROOT/package.json" ] ||
		echo "note=node_modules is missing: install dependencies yourself before a ticket needs the dev server (also in each new worktree)"
	if [ "$DRY" -eq 1 ]; then echo "dry_run=would create $conf with:"; printf '%s\n' "$content" | sed 's/^/  /'; exit 0; fi
	mkdir -p "$(dirname "$conf")" && printf '%s\n' "$content" >"$conf" || die "cannot write $conf"
	echo "created=$conf"
	printf '%s\n' "$content" | grep -v '^#' | sed 's/^/  /'
	echo "next=check BROWSER_DEV_COMMAND, then commit the file so the team shares it. Tools: browser-check.sh env"
	;;

url-allowed)
	[ -n "$ARG" ] || die "url-allowed needs a URL"
	if msg=$(url_allowed "$ARG"); then echo "allowed: $ARG"; exit 0; fi
	echo "refused: $msg"
	exit 1
	;;

save-report)
	mkdir -p "$ART" 2>/dev/null
	cat >"$ART/report.md"
	if [ "$(rec_mode)" != off ]; then
		# Written from the checked file, never from the agent's own words.
		{
			echo
			echo "Recording:"
			rec_show | sed -n -e 's/^recording_status=/  Status: /p' -e 's/^recording_format=/  Format: /p' \
				-e 's/^recording_path=/  Path: /p' -e 's/^recording_reason=/  Reason: /p'
		} >>"$ART/report.md"
	fi
	echo "saved: $ART/report.md"
	set -- validate-report "$ART/report.md"
	[ "$REQUIRED_FLAG" -eq 1 ] && set -- "$@" --required
	exec bash "$0" "$@" --project-dir "$ROOT"
	;;

validate-report)
	[ -n "$ARG" ] && [ -f "$ARG" ] || die "validate-report needs a report file"
	parsed=$(awk '
		function flush() {
			if (!inj) return
			nj++
			r = toupper(res); sub(/^[[:space:]]+/, "", r)
			if (r ~ /^PASS/) { np++; kind = "PASS" } else if (r ~ /^FAIL/) { nf++; kind = "FAIL" } else { no++; kind = "OTHER" }
			e = ev; gsub(/^[[:space:]]+|[[:space:]]+$/, "", e)
			le = tolower(e)
			if ((kind == "PASS" || kind == "FAIL") && (e == "" || le == "none" || le == "n/a" || le == "-")) print "noevidence " nj
			if (kind == "PASS" && (obs == "" )) print "noobserved " nj
			n = split(e, w, /[[:space:],;()]+/)
			for (i = 1; i <= n; i++) if (w[i] ~ /^\//) print "path " w[i]
			inj = 0; res = ""; ev = ""; obs = ""
		}
		/^BROWSER VERIFICATION:/ && status == "" { s = $0; sub(/^BROWSER VERIFICATION:[[:space:]]*/, "", s); split(s, a, /[[:space:]|]+/); status = a[1] }
		/^[[:space:]]*-[[:space:]]*Scenario:/ { flush(); inj = 1; next }
		inj && /^[[:space:]]*Result:/ { res = $0; sub(/^[[:space:]]*Result:/, "", res); next }
		inj && /^[[:space:]]*Observed:/ { obs = $0; sub(/^[[:space:]]*Observed:[[:space:]]*/, "", obs); next }
		inj && /^[[:space:]]*Evidence:/ { ev = $0; sub(/^[[:space:]]*Evidence:/, "", ev); next }
		/^(Console\/navigation errors|Responsive checks|Artifacts|Limitations):/ { flush(); sec[$0 ~ /^Console/ ? "console" : ($0 ~ /^Responsive/ ? "responsive" : "other")] = 1 }
		/^Artifacts:/ { a2 = $0; sub(/^Artifacts:/, "", a2); n2 = split(a2, w2, /[[:space:],;()]+/); for (i = 1; i <= n2; i++) if (w2[i] ~ /^\//) print "path " w2[i] }
		END { flush(); print "status " status; print "counts " nj + 0 " " np + 0 " " nf + 0 " " no + 0
			print "sections " (sec["console"] ? "console" : "-") " " (sec["responsive"] ? "responsive" : "-") }' "$ARG")
	claimed=$(printf '%s\n' "$parsed" | sed -n 's/^status //p')
	set -- $(printf '%s\n' "$parsed" | sed -n 's/^counts //p')
	nj=$1 np=$2 nf=$3 no=$4
	problems=""
	problem() { problems="${problems}  - $1
"; }
	case "$claimed" in PASS | FAIL | INCOMPLETE | SKIP) ;; *) problem "no 'BROWSER VERIFICATION: PASS|FAIL|INCOMPLETE|SKIP' status line" ;; esac
	for j in $(printf '%s\n' "$parsed" | sed -n 's/^noevidence //p'); do problem "journey $j has a PASS/FAIL result without evidence"; done
	for j in $(printf '%s\n' "$parsed" | sed -n 's/^noobserved //p'); do problem "journey $j passed without an Observed line"; done
	for pth in $(printf '%s\n' "$parsed" | sed -n 's/^path //p'); do
		[ -e "$pth" ] || problem "evidence file does not exist: $pth"
	done
	sections=$(printf '%s\n' "$parsed" | sed -n 's/^sections //p')
	if [ "$claimed" = PASS ]; then
		[ "$nj" -gt 0 ] || problem "PASS without any executed journey"
		[ "$nf" -eq 0 ] && [ "$no" -eq 0 ] || problem "PASS although $nf journey(s) failed and $no did not run"
		case "$sections" in console\ *) ;; *) problem "PASS without a 'Console/navigation errors:' section" ;; esac
		case "$sections" in *responsive) ;; *) problem "PASS without a 'Responsive checks:' section (write n/a and why if not relevant)" ;; esac
	fi
	[ "$nf" -gt 0 ] && [ "$claimed" != FAIL ] && problem "$nf journey(s) failed but the status is $claimed"
	# Secrets, cookies and tokens must not appear in the report.
	leaks=$(bash "$SCRIPT_DIR/scan-secrets.sh" "$ARG" 2>/dev/null | grep '^FOUND' | grep -vE '^FOUND (email address|ip address) ' || true)
	[ -z "$leaks" ] || problem "possible credentials in the report, redact them: $(printf '%s' "$leaks" | tr '\n' ' ')"
	# A page outside the allowed hosts (for example after a server-side redirect) means
	# the journeys did not stay on the app under test.
	[ ! -s "$NAVLOG" ] || problem "the browser left the allowed hosts during this ticket: $(awk '{ print $2 }' "$NAVLOG" | sort -u | tr '\n' ' ')"

	effective=$claimed
	if [ "$nf" -gt 0 ]; then effective=FAIL
	elif [ -n "$problems" ]; then effective=INCOMPLETE; fi
	[ "$REQUIRED_FLAG" -eq 1 ] && [ "$effective" = SKIP ] && effective=INCOMPLETE
	echo "claimed=${claimed:-none}"
	echo "effective=$effective"
	echo "journeys=$nj passed=$np failed=$nf not_run=$no"
	# Reported beside the verdict and never part of it (pr-handoff.sh enforces "required").
	[ "$(rec_mode)" = off ] || rec_show
	# Seconds since this ticket's detect (benchmark only; empty when unknown).
	dur=""
	dts=$(sed -n 's/^ts=//p' "$ART/detect.state" 2>/dev/null)
	case "$dts" in '' | *[!0-9]*) ;; *) dur=$(($(date +%s) - dts)) ;; esac
	bash "$SCRIPT_DIR/benchmark.sh" event browser "verdict=$effective" "claimed=${claimed:-none}" "journeys=$nj" "passed=$np" "failed=$nf" \
		${dur:+"duration=$dur"} "valid=$([ -z "$problems" ] && echo yes || echo no)" --dir "$ROOT" >/dev/null 2>&1 </dev/null
	if [ -n "$problems" ]; then
		echo "report: INVALID"
		printf '%s' "$problems"
		exit 1
	fi
	echo "report: valid"
	;;

*) die "unknown command '$CMD' (config, detect, env, tools, server, recording, url-allowed, validate-report, save-report, init, nav-check, nav-violations, chrome-allowed)" ;;
esac
exit 0
