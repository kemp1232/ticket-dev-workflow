#!/usr/bin/env bash
# isolation-check.sh - read-only execution-isolation readiness for /ticket-dev.
#
#   isolation-check.sh [--summary] [--project-dir DIR] [--mode standard|strict]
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
# Never changes settings, never installs anything, never weakens anything. Linux and
# macOS. Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SUMMARY=0
PROJECT_DIR=""
MODE=""
while [ $# -gt 0 ]; do
	case "$1" in
	--summary) SUMMARY=1 ;;
	--mode) MODE=${2:-}; shift ;;
	--project-dir) PROJECT_DIR=${2:-}; shift ;;
	-h | --help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "isolation-check.sh: unknown option $1" >&2; exit 2 ;;
	esac
	shift
done
[ -n "$PROJECT_DIR" ] || PROJECT_DIR=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
ROOT=$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P) || { echo "isolation-check.sh: cannot enter $PROJECT_DIR" >&2; exit 2; }
CFG=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
MIN_BLOCK_WRITES=2.1.314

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
