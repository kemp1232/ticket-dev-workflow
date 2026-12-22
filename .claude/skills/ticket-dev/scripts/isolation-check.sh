#!/usr/bin/env bash
# isolation-check.sh - read-only execution-isolation readiness for /ticket-dev.
#
#   isolation-check.sh [--summary] [--project-dir DIR] [--mode standard|strict]
#   isolation-check.sh --runtime [--summary] [--online] [--project-dir DIR]
#
# --runtime: runtime compatibility instead of isolation (see "runtime" below).
#
# Reports, as key=value lines:
#   mode        ISOLATION from routing.conf (standard | strict); TICKET_DEV_ISOLATION overrides
#   version     Claude Code version (the running binary when known)
#   platform    and its sandbox prerequisites (Linux/WSL2: bubblewrap, socat, unprivileged
#               user namespaces, Ubuntu's AppArmor restriction; macOS: Seatbelt)
#   configured  sandbox and permission keys found in each settings file, and the value
#               that wins by precedence. This is configuration, not proof that it is active.
#   observed    whether THIS process runs inside a sandbox, from access checks only
#               (home not writable while the checkout is; a localhost proxy in the
#               environment). Nothing is written. Hooks and the preflight injection may
#               run outside the sandbox, so run this through the Bash tool to observe it.
#   isolation   standard: informational. strict: ok, or BLOCKED with the reasons (exit 3)
#
#   runtime     (--runtime) installed Claude Code, Codex CLI, Playwright CLI, Node.js, Git
#               and GitHub CLI: versions, the options ticket-dev relies on (from --help),
#               the installed ticket-dev agents (frontmatter, models, tools, guard hooks)
#               and an offline guard self-test. Each check prints PASS (verified), WARN
#               (untested version or optional capability unavailable), BLOCKED (a required
#               capability is unavailable) or SKIP (not configured), then runtime=WORST.
#               Exit 3 on BLOCKED. No network unless --online (then only `gh auth status`,
#               exit code only). --summary: one line for preflight (versions, agents, guard).
#
# Never changes settings, never installs anything, never weakens anything. Linux and
# macOS. Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SUMMARY=0
PROJECT_DIR=""
MODE=""
RUNTIME=0
ONLINE=0
while [ $# -gt 0 ]; do
	case "$1" in
	--summary) SUMMARY=1 ;;
	--runtime) RUNTIME=1 ;;
	--online) ONLINE=1 ;;
	--mode) MODE=${2:-}; shift ;;
	--project-dir) PROJECT_DIR=${2:-}; shift ;;
	-h | --help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "isolation-check.sh: unknown option $1" >&2; exit 2 ;;
	esac
	shift
done
[ -n "$PROJECT_DIR" ] || PROJECT_DIR=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
ROOT=$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P) || { echo "isolation-check.sh: cannot enter $PROJECT_DIR" >&2; exit 2; }
CFG=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
MIN_BLOCK_WRITES=2.1.314
MIN_EFFORT=2.1.292

# ------------------------------------------------------------------ runtime compatibility
# The newest version of each tool that this workflow was actually exercised with
# (README: Runtime compatibility says how: live runs, help-verified options or the
# offline suite). A newer version is not rejected: it is WARN (untested) while the
# capabilities below are still checked one by one. Empty: never tested with the real
# tool (stubs only). Raise a value only after the matching live test passed.
TESTED_CLAUDE_CODE=2.1.354
TESTED_CODEX=0.179.0
TESTED_PLAYWRIGHT_CLI=0.1.23
TESTED_NODE=26.6.0
TESTED_GIT=2.43.0
TESTED_GH=2.45.0

if [ "$RUNTIME" -eq 1 ]; then
	vcmp() { # A B -> prints lt, eq or gt (dotted numeric, missing parts are 0)
		_a=$1 _b=$2
		for _i in 1 2 3 4; do
			_x=$(printf '%s' "$_a" | cut -d. -f"$_i" | sed 's/[^0-9].*//')
			_y=$(printf '%s' "$_b" | cut -d. -f"$_i" | sed 's/[^0-9].*//')
			[ "${_x:-0}" -gt "${_y:-0}" ] && { echo gt; return; }
			[ "${_x:-0}" -lt "${_y:-0}" ] && { echo lt; return; }
		done
		echo eq
	}
	parse_ver() { grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1; }
	WORST=PASS
	LINES=""
	ISSUES=""
	rank() { case "$1" in BLOCKED) echo 3 ;; WARN) echo 2 ;; PASS) echo 1 ;; *) echo 0 ;; esac; }
	res() { # STATUS NAME DETAIL
		LINES="$LINES$(printf '%-7s %s: %s' "$1" "$2" "$3")
"
		[ "$(rank "$1")" -gt "$(rank "$WORST")" ] && WORST=$1
		case "$1" in BLOCKED | WARN) ISSUES="${ISSUES:+$ISSUES; }$2 $1" ;; esac
	}
	# ver_status VERSION TESTED -> status word and text for a found tool
	ver_status() {
		if [ -z "${1:-}" ]; then echo "WARN version not parseable"; return; fi
		if [ -z "${2:-}" ]; then echo "WARN $1 (never tested with the real tool; stubs only)"; return; fi
		case "$(vcmp "$1" "$2")" in
		eq) echo "PASS $1 (tested)" ;;
		gt) echo "WARN $1 (newer than tested $2: untested, capabilities checked separately)" ;;
		*) echo "WARN $1 (older than tested $2: untested)" ;;
		esac
	}
	has_opts() { # TEXT OPT... -> prints the options missing from TEXT
		_t=$1; shift
		for _o in "$@"; do printf '%s' "$_t" | grep -q -- "$_o" || printf '%s ' "$_o"; done
	}
	cfgval() { printf '%s\n' "$RCONF" | sed -n "s/^$1=//p" | head -n 1; }

	# Preflight passes the routing config it already printed (saves a route.sh run).
	RCONF=${TICKET_DEV_RT_RCONF:-}
	[ -n "$RCONF" ] || RCONF=$(bash "$SCRIPT_DIR/route.sh" --print-config --project-dir "$ROOT" 2>/dev/null)
	BCONF=$(bash "$SCRIPT_DIR/browser-check.sh" config --project-dir "$ROOT" 2>/dev/null)
	BMODE=$(printf '%s\n' "$BCONF" | sed -n 's/^BROWSER_VERIFICATION=//p')
	ISO=$(cfgval ISOLATION)
	case "${TICKET_DEV_ISOLATION:-}" in standard | strict) ISO=$TICKET_DEV_ISOLATION ;; esac
	EFF=$(cfgval EFFORT_ROUTING | cut -d' ' -f1)
	CODEXR=$(cfgval CODEX_REVIEW_ROUTES | cut -d' ' -f1)
	VERS=""
	addver() { VERS="${VERS:+$VERS }$1=$2"; }

	# --- Claude Code: the running binary when known
	cbin=""
	if [ -n "${CLAUDE_CODE_EXECPATH:-}" ] && [ -x "$CLAUDE_CODE_EXECPATH" ]; then cbin=$CLAUDE_CODE_EXECPATH
	elif command -v claude >/dev/null 2>&1; then cbin=claude; fi
	CC_LABEL=UNKNOWN
	if [ -z "$cbin" ]; then
		addver claude_code none
		res WARN claude_code "not found from this process (no CLAUDE_CODE_EXECPATH, no claude on PATH); run this check through the Bash tool inside Claude Code"
	else
		cv=$("$cbin" --version 2>/dev/null </dev/null | head -n 1 | parse_ver)
		addver claude_code "${cv:-unknown}"
		set -- $(ver_status "$cv" "$TESTED_CLAUDE_CODE")
		st=$1; shift
		need=""
		[ "$ISO" = strict ] && need=$MIN_BLOCK_WRITES
		[ "$EFF" = on ] && [ -z "$need" ] && need=$MIN_EFFORT
		if [ -n "$cv" ] && [ -n "$need" ] && [ "$(vcmp "$cv" "$need")" = lt ]; then
			if [ "$ISO" = strict ]; then res BLOCKED claude_code "$cv is older than $MIN_BLOCK_WRITES, which ISOLATION=strict needs (permissions.blockWritesOutsideWorkingDirectories)"
			else res WARN claude_code "$cv is older than $MIN_EFFORT, which EFFORT_ROUTING=on needs (Agent tool effort parameter)"; fi
			CC_LABEL=UNSUPPORTED
		else
			res "$st" claude_code "$*"
			case "$st" in PASS) CC_LABEL=SUPPORTED ;; *) [ -n "$cv" ] && CC_LABEL="SUPPORTED (untested version)" ;; esac
		fi
	fi

	# --- ticket-dev agents: the definitions Claude Code will load (project overrides user)
	adir=""
	set +f
	ls "$ROOT/.claude/agents/ticket-dev-"*.md >/dev/null 2>&1 && adir="$ROOT/.claude/agents"
	[ -n "$adir" ] || { ls "$CFG/agents/ticket-dev-"*.md >/dev/null 2>&1 && adir="$CFG/agents"; }
	# Installed beside this skill (<dir>/skills/ticket-dev -> <dir>/agents), e.g. a plugin.
	sib="$(cd "$SCRIPT_DIR/../../.." 2>/dev/null && pwd)/agents"
	[ -n "$adir" ] || { ls "$sib/ticket-dev-"*.md >/dev/null 2>&1 && adir=$sib; }
	if [ -z "$adir" ]; then
		res BLOCKED agents "no ticket-dev agents in $ROOT/.claude/agents, $CFG/agents or $sib (run scripts/install.sh)"
	else
		bad=""
		soft=""
		for spec in explorer:explore:Bash,Read: verifier:verify:Bash,Read: implementer:implement:Bash,Read,Edit,Write: \
			browser-verifier:browser:Bash,Read,Edit,Write,mcp__:browser-post; do
			an=${spec%%:*}; r=${spec#*:}; gm=${r%%:*}; r=${r#*:}; need=${r%%:*}; post=${r#*:}
			f="$adir/ticket-dev-$an.md"
			[ -f "$f" ] || { bad="$bad ticket-dev-$an: missing;"; continue; }
			fm=$(awk 'NR == 1 { if ($0 != "---") exit; next } $0 == "---" { exit } { print }' "$f")
			[ -n "$fm" ] || { bad="$bad ticket-dev-$an: no frontmatter;"; continue; }
			printf '%s\n' "$fm" | grep -qx "name: ticket-dev-$an" || bad="$bad ticket-dev-$an: name does not match the file;"
			printf '%s\n' "$fm" | grep -q '^description: .' || bad="$bad ticket-dev-$an: no description;"
			case "$(printf '%s\n' "$fm" | sed -n 's/^permissionMode:[[:space:]]*//p')" in bypassPermissions | acceptEdits)
				bad="$bad ticket-dev-$an: permissionMode bypasses approvals;" ;;
			esac
			tools=$(printf '%s\n' "$fm" | sed -n 's/^tools:[[:space:]]*//p' | tr -d ' ')
			[ -n "$tools" ] || bad="$bad ticket-dev-$an: no tools list (would inherit every tool);"
			oifs=$IFS; IFS=,
			for t in $tools; do
				case "$t" in Read | Grep | Glob | LSP | Bash) ;; Edit | Write | NotebookEdit)
					[ "$an" = implementer ] || bad="$bad ticket-dev-$an: may edit files ($t);" ;;
				mcp__claude-in-chrome__\*) [ "$an" = browser-verifier ] || bad="$bad ticket-dev-$an: has browser tools;" ;;
				*) soft="$soft ticket-dev-$an: unknown tool $t;" ;;
				esac
			done
			IFS=$oifs
			model=$(printf '%s\n' "$fm" | sed -n 's/^model:[[:space:]]*//p')
			case "$model" in haiku | sonnet | opus | fable | inherit | claude-*) ;; '') soft="$soft ticket-dev-$an: no fallback model;" ;; *) soft="$soft ticket-dev-$an: unknown model alias $model;" ;; esac
			# The PreToolUse hook must run guard.sh in this agent's mode for every tool it guards.
			pre=$(printf '%s\n' "$fm" | awk '/^  PreToolUse:/ { on = 1; next } /^  [A-Za-z]+:/ { on = 0 } on')
			m=$(printf '%s\n' "$pre" | sed -n 's/.*matcher:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' | head -n 1)
			{ printf '%s\n' "$pre" | grep -q 'guard\.sh' && printf '%s\n' "$pre" | grep -qF "bash \"\$g\" $gm'"; } ||
				bad="$bad ticket-dev-$an: PreToolUse hook does not run guard.sh $gm;"
			oifs=$IFS; IFS=,
			for t in $need; do
				printf '%s' "|$m|" | grep -q "|$t" || bad="$bad ticket-dev-$an: hook matcher '$m' misses $t;"
			done
			IFS=$oifs
			if [ -n "$post" ]; then
				printf '%s\n' "$fm" | awk '/^  PostToolUse:/ { on = 1; next } /^  [A-Za-z]+:/ { on = 0 } on' |
					grep -qF "bash \"\$g\" $post'" || bad="$bad ticket-dev-$an: PostToolUse hook does not run guard.sh $post;"
			fi
			# The guard the hook will find: user-level installs carry an absolute path.
			gp=$(printf '%s\n' "$pre" | sed -n 's/^[^"]*g="\([^"]*guard\.sh\)".*/\1/p' | head -n 1)
			case "$gp" in
			\$CLAUDE_PROJECT_DIR/*) [ -f "$ROOT/${gp#\$CLAUDE_PROJECT_DIR/}" ] || bad="$bad ticket-dev-$an: guard not found at ${gp#\$CLAUDE_PROJECT_DIR/} in this project;" ;;
			/*) [ -f "$gp" ] || bad="$bad ticket-dev-$an: guard not found at $gp;" ;;
			esac
		done
		if [ -n "$bad" ]; then res BLOCKED agents "${bad# } (in $adir)"
		elif [ -n "$soft" ]; then res WARN agents "${soft# } (in $adir)"
		else res PASS agents "4 ticket-dev agents: frontmatter, tools, model aliases and guard hooks valid ($adir)"; fi
	fi
	set -f
	rw=$(cfgval warnings)
	bw=$(printf '%s\n' "$BCONF" | sed -n 's/^warnings=//p')
	if [ -n "$rw$bw" ]; then res WARN config "${rw:+routing.conf: $rw}${rw:+${bw:+; }}${bw:+browser.conf: $bw}"
	else res PASS config "routing.conf and browser.conf values and model aliases valid"; fi

	# --- guard self-test: the hook path (JSON on stdin), offline
	# Full check only: each guard call starts bash (and jq), ~0.2s; tests/test_guard.sh covers the rest.
	if [ "$SUMMARY" -eq 0 ]; then
		gfail=""
		gt() { # MODE EXPECTED-EXIT JSON
			(cd "$ROOT" && printf '%s' "$3" | bash "$SCRIPT_DIR/guard.sh" "$1" >/dev/null 2>&1)
			[ "$?" = "$2" ] || gfail="$gfail $1:$(printf '%s' "$3" | sed -n -E 's/.*"(command|file_path)":"([^"]*)".*/\2/p')"
		}
		gt implement 2 '{"tool_name":"Bash","tool_input":{"command":"git push origin HEAD"}}'
		gt implement 0 '{"tool_name":"Bash","tool_input":{"command":"npm test"}}'
		gt verify 2 '{"tool_name":"Edit","tool_input":{"file_path":"src/a.js"}}'
		gt explore 2 '{"tool_name":"Bash","tool_input":{"command":"rm -rf src"}}'
		gt implement 2 '{"tool_name":"Bash","tool_input":{"command":"gh pr create --draft"}}'
		gt verify 2 '{"tool_name":"Bash","tool_input":{"command":"npm install"}}'
		gt browser 2 '{"tool_name":"Bash","tool_input":{"command":"playwright-cli -s=td-x goto https://example.com/"}}'
		gt browser 2 '{"tool_name":"Bash","tool_input":{"command":"playwright-cli -s=td-x kill-all"}}'
		if [ -n "$gfail" ]; then res BLOCKED guard "self-test failed:$gfail (guard.sh did not decide as expected)"
		else res PASS guard "offline self-test: blocks push, gh, edits by read-only agents, installs, external URLs; allows tests$([ -n "$(command -v jq 2>/dev/null)" ] || echo '; jq missing: fallback JSON parsing')"; fi
	fi

	# --- Git: baselines, worktrees, publication
	if ! command -v git >/dev/null 2>&1; then
		addver git none
		res BLOCKED git "not installed (baselines, diffs and worktrees need it)"
	else
		gv=$(git --version 2>/dev/null | parse_ver)
		addver git "${gv:-unknown}"
		set -- $(ver_status "$gv" "$TESTED_GIT")
		st=$1; shift
		# Help spells it --no-track or --[no-]track depending on the Git version.
		miss=""
		git worktree add -h 2>&1 | grep -Eq -- '--(no-track|\[no-\]track)' || miss="--no-track "
		if [ -n "$miss" ]; then res BLOCKED git "$*; git worktree add lacks: $miss"
		elif ! (cd "$ROOT" && git worktree list --porcelain >/dev/null 2>&1); then res WARN git "$*; not a git checkout here (worktree operations unavailable)"
		else res "$st" git "$*; worktree add --no-track and worktree list available"; fi
	fi

	# --- GitHub CLI: draft-PR handoff
	PR_LABEL=OFF
	prs=$(cd "$ROOT" && bash "$SCRIPT_DIR/pr-handoff.sh" status --summary 2>/dev/null </dev/null | head -n 1)
	ghbin=${TICKET_DEV_GH_BIN:-gh}
	if command -v "$ghbin" >/dev/null 2>&1; then ghv=$("$ghbin" --version 2>/dev/null </dev/null | head -n 1 | parse_ver); addver gh "${ghv:-unknown}"; else ghv=""; addver gh none; fi
	case "$prs" in
	*publish=on*)
		host=$(printf '%s' "$prs" | sed -n 's/.*repo=\([^/ ]*\)\/.*/\1/p')
		if ! command -v "$ghbin" >/dev/null 2>&1; then
			res WARN gh "not installed: tickets run, but publication stops before committing (https://cli.github.com)"; PR_LABEL=UNAVAILABLE
		else
			set -- $(ver_status "$ghv" "$TESTED_GH")
			st=$1; shift
			miss=""
			[ "$SUMMARY" -eq 1 ] ||
				miss="$(has_opts "$("$ghbin" pr create --help 2>&1 </dev/null)" --draft --body-file --base --head)$(has_opts "$("$ghbin" pr list --help 2>&1 </dev/null)" --json --jq --state)"
			if [ -n "$miss" ]; then res WARN gh "$*; missing options: $miss(publication would fail)"; PR_LABEL=UNAVAILABLE
			elif [ "$ONLINE" -eq 1 ]; then
				if "$ghbin" auth status --hostname "${host:-github.com}" >/dev/null 2>&1 </dev/null; then res "$st" gh "$*; pr create/list options present; authenticated for ${host:-github.com}"; PR_LABEL=AVAILABLE
				else res WARN gh "$*; not authenticated for ${host:-github.com} (gh auth login yourself)"; PR_LABEL=UNAVAILABLE; fi
			else
				res "$st" gh "$*; pr create/list options present; authentication not checked offline (pr-handoff.sh checks it before committing; --online checks it now)"
				PR_LABEL="AVAILABLE (auth unverified)"
			fi
		fi
		;;
	*publish=off*) res SKIP gh "draft-PR publication is off for this repository" ;;
	*) res SKIP gh "draft-PR publication not available here: $(printf '%s' "$prs" | sed 's/^pr: //' | cut -c1-120)" ;;
	esac

	# --- Codex CLI: optional cross-model review, only with consent
	CX_LABEL="NOT CONFIGURED"
	cxbin=${TICKET_DEV_CODEX_BIN:-codex}
	cxconf=no
	case "$CODEXR" in '' | none*) ;; *) cxconf=yes ;; esac
	if ! command -v "$cxbin" >/dev/null 2>&1; then
		addver codex none
		if [ "$cxconf" = yes ]; then res WARN codex "configured (CODEX_REVIEW_ROUTES=$CODEXR) but not installed: the Claude review fallback applies"; CX_LABEL=UNAVAILABLE
		else res SKIP codex "not configured and not installed (opt-in: --codex-review or CODEX_REVIEW_ROUTES)"; fi
	else
		xv=$("$cxbin" --version 2>/dev/null </dev/null | head -n 1 | parse_ver)
		addver codex "${xv:-unknown}"
		set -- $(ver_status "$xv" "$TESTED_CODEX")
		st=$1; shift
		rh="--commit --sandbox --ephemeral --ignore-user-config --output-last-message (summary: not probed)"
		[ "$SUMMARY" -eq 1 ] || rh="$("$cxbin" exec review --help 2>&1 </dev/null)
$("$cxbin" exec --help 2>&1 </dev/null)"
		if ! printf '%s' "$rh" | grep -q -- '--commit'; then res WARN codex "$*; 'codex exec review --commit' missing: review is INCOMPLETE and nothing is sent"; CX_LABEL=UNAVAILABLE
		else
			miss=$(has_opts "$rh" --sandbox --ephemeral --ignore-user-config --output-last-message)
			login=yes
			[ "$SUMMARY" -eq 1 ] || { "$cxbin" login status >/dev/null 2>&1 </dev/null || login=no; }
			if [ "$login" = no ]; then res WARN codex "$*; not logged in (codex login yourself): reviews SKIP"; CX_LABEL=UNAVAILABLE
			elif [ -n "$miss" ]; then res WARN codex "$*; review --commit present, not listed in help: $miss(unverified; a failing run is INCOMPLETE, never PASS)"; CX_LABEL="AVAILABLE (unverified options)"
			else res "$st" codex "$*; exec review --commit, read-only sandbox options and login present"; CX_LABEL=AVAILABLE; fi
			[ "$cxconf" = yes ] || CX_LABEL="$CX_LABEL, on request only (--codex-review)"
		fi
	fi

	# --- Playwright CLI and Node.js: browser verification
	BR_LABEL=OFF
	tl=""
	# The version probes cost about half a second; preflight skips them while browser verification is off.
	[ "${BMODE:-off}" = off ] && [ "$SUMMARY" -eq 1 ] || tl=$(bash "$SCRIPT_DIR/browser-check.sh" tools --project-dir "$ROOT" 2>/dev/null)
	tv() { printf '%s\n' "$tl" | sed -n "s/^$1=//p" | head -n 1; }
	pc=$(tv playwright_cli)
	nv=$(tv node)
	addver node "${nv:-unchecked}"
	if [ "${BMODE:-off}" = off ]; then
		addver playwright_cli "$(case "$pc" in missing) echo none ;; '') echo unchecked ;; *) tv playwright_cli_version ;; esac)"
		res SKIP playwright_cli "BROWSER_VERIFICATION=off (enable per project: browser-check.sh init)"
		res SKIP node "only needed for browser verification here"
	else
		sev=WARN
		[ "$BMODE" = required ] && sev=BLOCKED
		pv=$(tv playwright_cli_version)
		[ "$pv" = unknown ] && pv=""
		addver playwright_cli "$( [ "$pc" = missing ] && echo none || echo "$pv")"
		case "$(tv node_ok)" in
		yes*) set -- $(ver_status "$nv" "$TESTED_NODE"); st=$1; shift; res "$st" node "$* (playwright-cli needs 20+)" ;;
		*) res "$sev" node "$(tv node_ok | sed 's/^no (//; s/)$//')" ;;
		esac
		if [ "$pc" = missing ]; then
			res "$sev" playwright_cli "not installed (BROWSER_VERIFICATION=$BMODE): npm install -g @playwright/cli@latest yourself"; BR_LABEL=UNAVAILABLE
		else
			set -- $(ver_status "$pv" "$TESTED_PLAYWRIGHT_CLI")
			st=$1; shift
			miss=""
			if [ "$SUMMARY" -eq 0 ]; then
				h=$("$pc" --help 2>&1 </dev/null)
				for c in open goto snapshot screenshot click fill console requests resize close; do
					printf '%s\n' "$h" | grep -Eq "^[[:space:]]+$c( |$)" || miss="$miss$c "
				done
				miss="$miss$(has_opts "$("$pc" open --help 2>&1 </dev/null)" --config)"
				miss="$miss$(has_opts "$("$pc" snapshot --help 2>&1 </dev/null)" --filename)"
			fi
			if [ -n "$miss" ]; then res "$sev" playwright_cli "$*; missing commands/options: $miss"; BR_LABEL=UNAVAILABLE
			elif [ "$(tv node_ok | cut -c1-3)" != yes ]; then BR_LABEL=UNAVAILABLE; res "$st" playwright_cli "$* (blocked by the Node.js version above)"
			else
				res "$st" playwright_cli "$*$([ "$SUMMARY" -eq 0 ] && echo '; open --config, snapshot --filename, screenshot, console, requests, resize, close present')"
				BR_LABEL="AVAILABLE (BROWSER_VERIFICATION=$BMODE)"
			fi
			bb=$(tv browser_binary)
			if [ "$bb" = "not found" ]; then res WARN browser_binary "Google Chrome not found (playwright-cli opens it by default): install it, or run 'playwright-cli install-browser chrome' yourself"
			else res PASS browser_binary "$bb"; fi
			# Optional MP4 of the verification run. --help does not reveal MP4 support, so
			# browser-check.sh decides by version and checks the file it gets.
			RMODE=$(printf '%s\n' "$BCONF" | sed -n 's/^BROWSER_RECORDING=//p')
			if [ "${RMODE:-off}" != off ]; then
				mp4=$(tv mp4_recording)
				[ "$SUMMARY" -eq 1 ] || printf '%s\n' "$h" | grep -Eq '^[[:space:]]+video-stop( |$)' || mp4="no (no video-start/video-stop commands)"
				if [ "$mp4" = yes ]; then res PASS recording "native MP4 available (BROWSER_RECORDING=$RMODE)"
				elif [ "$RMODE" = required ]; then res "$sev" recording "BROWSER_RECORDING=required but MP4 is unavailable: ${mp4#no }"
				else res WARN recording "MP4 unavailable, verification runs without it: ${mp4#no }"; fi
			fi
		fi
	fi

	if [ "$SUMMARY" -eq 1 ]; then
		echo "runtime: $WORST $VERS${ISSUES:+ ($ISSUES; details: isolation-check.sh --runtime)}"
		exit 0
	fi
	echo "Runtime compatibility (offline$([ "$ONLINE" -eq 1 ] && echo ', plus gh auth status'); nothing installed or changed):"
	echo
	echo "Claude Code: $(printf '%s' "$VERS" | tr ' ' '\n' | sed -n 's/^claude_code=//p')"
	echo "Codex CLI: $(printf '%s' "$VERS" | tr ' ' '\n' | sed -n 's/^codex=//p')"
	echo "Playwright CLI: $(printf '%s' "$VERS" | tr ' ' '\n' | sed -n 's/^playwright_cli=//p')"
	echo "Node.js: ${nv:-missing}"
	echo "Git: $(printf '%s' "$VERS" | tr ' ' '\n' | sed -n 's/^git=//p')"
	echo "GitHub CLI: $(printf '%s' "$VERS" | tr ' ' '\n' | sed -n 's/^gh=//p')"
	echo
	printf '%s' "$LINES"
	echo
	echo "Claude Code: $CC_LABEL"
	echo "Codex review: $CX_LABEL"
	echo "Browser verification: $BR_LABEL"
	echo "GitHub PR handoff: $PR_LABEL"
	echo "runtime=$WORST"
	[ "$WORST" = BLOCKED ] && exit 3
	exit 0
fi

# ------------------------------------------------------------------ mode
# --mode: the caller already parsed routing.conf (preflight); otherwise read it here.
case "$MODE" in standard | strict) ;; *) MODE=$(bash "$SCRIPT_DIR/route.sh" --print-config --project-dir "$ROOT" 2>/dev/null | sed -n 's/^ISOLATION=//p') ;; esac
case "${TICKET_DEV_ISOLATION:-}" in standard | strict) MODE=$TICKET_DEV_ISOLATION ;; esac
[ -n "$MODE" ] || MODE=standard

# ------------------------------------------------------------------ version
version=unknown
vsrc=""
if [ -n "${CLAUDE_CODE_EXECPATH:-}" ] && [ -x "$CLAUDE_CODE_EXECPATH" ]; then
	vsrc=$CLAUDE_CODE_EXECPATH
elif command -v claude >/dev/null 2>&1; then
	vsrc=claude
fi
if [ -n "$vsrc" ] && { [ "$SUMMARY" -eq 0 ] || [ "$MODE" = strict ]; }; then
	v=$("$vsrc" --version 2>/dev/null </dev/null | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)
	[ -z "$v" ] || version=$v
fi
ver_ge() { # A >= B for dotted versions
	_a=$1 _b=$2
	for _i in 1 2 3; do
		_x=$(printf '%s' "$_a" | cut -d. -f"$_i")
		_y=$(printf '%s' "$_b" | cut -d. -f"$_i")
		[ "${_x:-0}" -gt "${_y:-0}" ] 2>/dev/null && return 0
		[ "${_x:-0}" -lt "${_y:-0}" ] 2>/dev/null && return 1
	done
	return 0
}

# ------------------------------------------------------------------ observed (this process)
in_sandbox=no
evidence=""
home_w=yes
[ -w "$HOME" ] || home_w=no
root_w=yes
[ -w "$ROOT" ] || root_w=no
if [ "$home_w" = no ] && [ "$root_w" = yes ]; then
	in_sandbox=yes
	evidence="home is not writable while the checkout is"
fi
for pv in "${HTTPS_PROXY:-}" "${HTTP_PROXY:-}" "${ALL_PROXY:-}" "${https_proxy:-}" "${http_proxy:-}"; do
	case "$pv" in *://localhost:* | *://127.0.0.1:* | *://\[::1\]:*)
		in_sandbox=yes
		evidence="${evidence:+$evidence; }outbound traffic goes through a localhost proxy"
		break
		;;
	esac
done

# ------------------------------------------------------------------ platform prerequisites
platform=other
deps=""
missing=""
os=$(uname -s 2>/dev/null)
case "$os" in
Darwin)
	platform=macos
	if command -v sandbox-exec >/dev/null 2>&1; then deps="seatbelt=yes"; else deps="seatbelt=no"; missing="sandbox-exec"; fi
	;;
Linux)
	platform=linux
	if grep -qi microsoft /proc/version 2>/dev/null; then
		if [ -d /run/WSL ] || grep -qi 'wsl2' /proc/version 2>/dev/null; then platform=wsl2; else platform=wsl1; missing="WSL2 (the sandbox does not run on WSL1)"; fi
	fi
	for t in bwrap socat; do
		if p=$(command -v "$t" 2>/dev/null); then deps="${deps:+$deps }$t=$p"; else deps="${deps:+$deps }$t=missing"; missing="${missing:+$missing, }$t"; fi
	done
	userns=untested
	if [ "$in_sandbox" = no ] && command -v bwrap >/dev/null 2>&1; then
		# Read-only probe: an empty command in a new user and network namespace.
		if bwrap --ro-bind / / --unshare-user --unshare-net true >/dev/null 2>&1; then userns=ok
		else userns=blocked; missing="${missing:+$missing, }working bubblewrap user namespaces"; fi
	fi
	deps="$deps userns=$userns"
	r=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)
	if [ "$r" = 1 ]; then
		if [ -f /etc/apparmor.d/bwrap ]; then deps="$deps apparmor=restricted,bwrap-profile"
		else deps="$deps apparmor=restricted,no-bwrap-profile"; fi
	fi
	;;
esac

# ------------------------------------------------------------------ configured
# Files, lowest precedence first: user, project, project local, --settings of this
# session (when visible), managed. Later files win for scalar keys.
files="$CFG/settings.json $ROOT/.claude/settings.json $ROOT/.claude/settings.local.json"
session_settings=""
if [ -n "${CLAUDE_PID:-}" ]; then
	args=$(ps -o args= -p "$CLAUDE_PID" 2>/dev/null)
	ss=$(printf '%s\n' "$args" | sed -n 's/.*--settings[ =]\([^ ]*\).*/\1/p')
	if [ -n "$ss" ] && [ -f "$ss" ]; then session_settings=$ss; files="$files $ss"
	elif [ -n "$ss" ]; then session_settings="inline JSON (not parsed)"; fi
fi
case "$os" in
Darwin) managed="/Library/Application Support/ClaudeCode/managed-settings.json" ;;
*) managed=/etc/claude-code/managed-settings.json ;;
esac
have_jq=no
command -v jq >/dev/null 2>&1 && [ -z "${TICKET_DEV_ISO_NO_JQ:-}" ] && have_jq=yes

enabled="" strict="" failif="" blockw="" allowwrite="" domains="" seen=""
scan() { # FILE: one jq call per file; "-" marks an unset key
	[ -f "$1" ] || return 0
	seen="${seen:+$seen, }$1"
	[ "$have_jq" = yes ] || return 0
	_all=$(jq -r 'def v: if . == null then "-" else tostring end;
		[(.sandbox.enabled | v), (.sandbox.allowUnsandboxedCommands | v), (.sandbox.failIfUnavailable | v),
		 (.permissions.blockWritesOutsideWorkingDirectories | v),
		 ((.sandbox.filesystem.allowWrite // []) | join(",") | if . == "" then "-" else . end),
		 ((.sandbox.network.allowedDomains // []) | join(",") | if . == "" then "-" else . end)] | join("\t")' "$1" 2>/dev/null) || return 0
	_t=$(printf '\t')
	_oifs=$IFS
	IFS=$_t
	set -- "$1" $_all
	IFS=$_oifs
	[ "${2:--}" = - ] || enabled="$2 ($1)"
	[ "${3:--}" = - ] || strict="$3 ($1)"
	[ "${4:--}" = - ] || failif="$4 ($1)"
	# true in any file applies (documented for this key).
	[ "${5:--}" = true ] && blockw="true ($1)"
	[ "${6:--}" = - ] || allowwrite="${allowwrite:+$allowwrite,}$6"
	[ "${7:--}" = - ] || domains="${domains:+$domains,}$7"
}
for f in $files; do scan "$f"; done
OLDIFS=$IFS
IFS='
'
for f in $managed; do scan "$f"; done
IFS=$OLDIFS

val() { printf '%s' "${1%% (*}"; }
cfg_line() {
	if [ "$have_jq" = no ]; then echo "unknown (jq is not installed; read the files yourself: ${seen:-none found})"; return; fi
	echo "sandbox.enabled=${enabled:-unset} allowUnsandboxedCommands=${strict:-unset (default true)} failIfUnavailable=${failif:-unset (default false)} blockWritesOutsideWorkingDirectories=${blockw:-unset}"
}

# ------------------------------------------------------------------ verdict
reasons=""
because() { reasons="${reasons:+$reasons; }$1"; }
if [ "$MODE" = strict ]; then
	[ "$in_sandbox" = yes ] || because "no sandbox observed in this process (run this check through the Bash tool, inside the session)"
	[ "$have_jq" = yes ] || because "cannot read settings without jq"
	[ "$(val "$enabled")" = true ] || because "sandbox.enabled is not true"
	[ "$(val "$strict")" = false ] || because "sandbox.allowUnsandboxedCommands is not false (commands could be retried outside the sandbox)"
	[ "$(val "$failif")" = true ] || because "sandbox.failIfUnavailable is not true (a missing sandbox would not stop the session)"
	if [ "$version" = unknown ]; then because "Claude Code version unknown"
	elif ! ver_ge "$version" "$MIN_BLOCK_WRITES"; then because "Claude Code $version is older than $MIN_BLOCK_WRITES (no blockWritesOutsideWorkingDirectories)"; fi
	[ -n "$blockw" ] || because "permissions.blockWritesOutsideWorkingDirectories is not true (Edit/Write could write outside the checkout)"
	[ -z "$missing" ] || because "missing: $missing"
fi
state=${TICKET_DEV_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ticket-dev}
bench_w=yes
if [ -d "$state" ]; then [ -w "$state" ] || bench_w=no; else [ -w "$(dirname "$state")" ] || bench_w=no; fi

if [ "$SUMMARY" -eq 1 ]; then
	line="isolation: mode=$MODE"
	[ "$MODE" = strict ] && line="$line version=$version"
	line="$line platform=$platform${deps:+ ($deps)} configured: $(cfg_line)"
	[ "$in_sandbox" = yes ] && line="$line observed: sandbox ($evidence)"
	[ -z "$missing" ] || line="$line; sandbox cannot start: $missing missing"
	if [ "$MODE" = strict ]; then
		[ -n "$reasons" ] && line="$line => strict: run isolation-check.sh through the Bash tool before editing" || line="$line => strict: ok"
	fi
	echo "$line"
	exit 0
fi

echo "mode=$MODE"
echo "version=$version${vsrc:+ ($vsrc)}"
echo "platform=$platform"
echo "dependencies=${deps:-n/a}"
echo "sandbox_can_start=$([ -z "$missing" ] && echo "yes (prerequisites present)" || echo "no: $missing")"
[ "$platform" = linux ] && case "$deps" in *apparmor=restricted,no-bwrap-profile*)
	[ "${userns:-}" = ok ] && echo "apparmor_note=Ubuntu restricts unprivileged user namespaces, but bubblewrap worked here" ||
		echo "apparmor_note=Ubuntu restricts unprivileged user namespaces: see the README (an AppArmor profile for /usr/bin/bwrap)"
	;;
esac
echo "settings_files=${seen:-none}"
[ -z "$session_settings" ] || echo "session_settings=$session_settings"
echo "configured=$(cfg_line)"
echo "configured_allow_write=${allowwrite:-none}"
echo "configured_allowed_domains=${domains:-none}"
echo "observed_sandbox=$([ "$in_sandbox" = yes ] && echo "yes ($evidence)" || echo "no (not observed in this process; hooks and the preflight injection may run outside the sandbox)")"
echo "benchmark_history=$([ "$bench_w" = yes ] && echo writable || echo "not writable from this process ($state): runs are not recorded; add it to sandbox.filesystem.allowWrite")"
gd=$(cd "$ROOT" && cd "$(git rev-parse --git-dir 2>/dev/null)" 2>/dev/null && pwd -P)
echo "ticket_tmp=$([ -n "$gd" ] && [ -w "$gd" ] && echo "writable (temp dirs live in $gd/ticket-dev)" || echo "not writable (${gd:-not a git checkout})")"
if [ "$MODE" = strict ]; then
	if [ -n "$reasons" ]; then
		echo "isolation=BLOCKED"
		echo "reasons=$reasons"
		exit 3
	fi
	echo "isolation=ok (strict)"
else
	echo "isolation=standard (guard hooks, permissions and approval gates; sandbox $([ "$in_sandbox" = yes ] && echo observed || echo "not observed"))"
fi
exit 0
