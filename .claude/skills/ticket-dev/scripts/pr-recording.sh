#!/usr/bin/env bash
# pr-recording.sh - the test recording that replaces "[Test Recording to be added]" in a
# draft PR: overlay, simulated states, report checks and export (references/pr-recording.md).
#
#   pr-recording.sh start [--pr N]       begin the recording stage (needs ticket-dev.prRecording=on,
#                                        a valid PASS browser report and the PR number)
#   pr-recording.sh changed TARGET [--hold S]
#                                        solid green box + "Changed in PR #N" tag on an element
#   pr-recording.sh context TARGET [--label TEXT] [--hold S]
#                                        dashed blue outline: unchanged, explains the change
#   pr-recording.sh caption TEXT [--simulated]
#                                        the scene's caption bar (and the legend)
#   pr-recording.sh phone [--width PX]   the current page in a centred phone-width frame (default
#                                        390) inside the full-size video; prints overflow=yes|no
#   pr-recording.sh phone-off | clear    remove the phone frame | remove boxes and tags
#   pr-recording.sh hold [S]             pause on a highlight (2.5-4.5 s, default 3)
#   pr-recording.sh simulate PATTERN [--status N] [--body TEXT]
#                                        force a fallback, empty or error state for matching
#                                        requests (logged: the report must name it as simulated)
#   pr-recording.sh unsimulate [PATTERN] remove simulated responses
#   pr-recording.sh save-report < REPORT store and validate the recording report
#   pr-recording.sh validate             check the saved report against the PR and the video
#   pr-recording.sh finish               end the stage: video present, report valid
#   pr-recording.sh export               orchestrator only: copy the video to ~/Downloads,
#                                        compressed (up to 3 tries) when over GitHub's 10 MB
#   pr-recording.sh active               exit 0 while the recording stage is open
#
# TARGET is a ref from the page snapshot (e12) or a unique CSS selector. The overlay is
# drawn into the page by this script only, never by application code, and is labelled on
# screen as not part of the app. The video, state and report stay in the ticket's
# private temp dir (browser-check.sh env: artifacts=). Nothing is uploaded.
# Exit: 0 ok, 1 refused or invalid, 2 usage, 3 unavailable.
# Env: TICKET_DEV_VIDEO_LIMIT_BYTES (default 10000000), TICKET_DEV_FFMPEG (default: ffmpeg
# on PATH, else the one Playwright downloaded; never installed). Tests: TICKET_DEV_DOWNLOADS
# (default ~/Downloads), TICKET_DEV_PLAYWRIGHT_CLI.
# Bash 3.2 compatible.

set -u
set -f

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
VIDEO_SIZE=1440x900
die() { echo "pr-recording: $*" >&2; exit 2; }
refuse() { echo "recording=REFUSED"; echo "reason=$1"; exit 1; }
usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in -h | --help | help) usage 0 ;; esac

ARG=""
PR=""
HOLD=""
LABEL=""
SIM=0
WIDTH=390
STATUS=""
BODY=""
HAVE_BODY=0
while [ $# -gt 0 ]; do
	case "$1" in
	--pr) PR=${2:-}; shift ;;
	--hold) HOLD=${2:-}; shift ;;
	--label) LABEL=${2:-}; shift ;;
	--simulated) SIM=1 ;;
	--width) WIDTH=${2:-}; shift ;;
	--status) STATUS=${2:-}; shift ;;
	--body) BODY=${2:-}; HAVE_BODY=1; shift ;;
	-*) die "unknown option $1 (see --help)" ;;
	*) [ -z "$ARG" ] || die "unexpected argument '$1'"; ARG=$1 ;;
	esac
	shift
done

TOP=$(git rev-parse --show-toplevel 2>/dev/null) || TOP=$(pwd)
ENVOUT=$(cd "$TOP" && bash "$SCRIPT_DIR/browser-check.sh" env 2>/dev/null </dev/null)
kv() { printf '%s\n' "$ENVOUT" | sed -n "s/^$1=//p" | head -n 1; }
ART=$(kv artifacts)
[ -n "$ART" ] || { echo "recording=UNAVAILABLE"; echo "reason=browser-check.sh env printed no artifacts dir"; exit 3; }
STATE="$ART/record.state"
SIMS="$ART/record.sims"
CHECKS="$ART/record.checks"
VIDEO="$ART/recording.webm"
REPORT="$ART/recording.md"
GITDIR=$(git -C "$TOP" rev-parse --absolute-git-dir 2>/dev/null || true)
PRSTATE="$GITDIR/ticket-dev-pr"

st_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -n 1; }
active() { [ -f "$STATE" ]; }
need_active() { active || refuse "no recording stage is open (pr-recording.sh start)"; }

# The ticket's playwright-cli session (the same one browser-check.sh env names).
pcli_cmd=$(kv exploratory_cmd)
SESSION=${pcli_cmd##* }
PCLI=${pcli_cmd% *}
pw() {
	[ -n "$pcli_cmd" ] || { echo "recording=UNAVAILABLE"; echo "reason=playwright-cli is not available (browser-check.sh env)"; exit 3; }
	$PCLI "$SESSION" "$@"
}

# A JavaScript string literal for untrusted text (selectors, captions, labels).
js() { printf '"%s"' "$(printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/</\\u003c/g' -e 's/>/\\u003e/g')"; }

hold() {
	h=${1:-3}
	case "$h" in '' | *[!0-9.]* | *.*.*) h=3 ;; esac
	# Clamp to 2.5-4.5 s: long enough to read, short enough for a 25-40 s video.
	h=$(awk -v h="$h" 'BEGIN { if (h < 2.5) h = 2.5; if (h > 4.5) h = 4.5; print h }')
	sleep "$h"
}

# Shared overlay code: inline styles only (they also work inside the phone frame), every
# node marked data-td-overlay so it can be removed, and a legend that says the boxes,
# tags and captions are not part of the app.
PRELUDE='const Z = "2147483647"; const top = window.top.document;
const mk = (doc, kind, css, text) => { const n = doc.createElement("div"); n.setAttribute("data-td-overlay", kind); n.style.cssText = "position:fixed;pointer-events:none;z-index:" + Z + ";box-sizing:border-box;font:600 13px/1.3 system-ui,-apple-system,Segoe UI,sans-serif;" + css; if (text) n.textContent = text; (doc.body || doc.documentElement).appendChild(n); return n; };
const place = () => { const l = top.querySelector("[data-td-overlay=legend]"); if (!l) return; const W = top.defaultView.innerWidth, H = top.defaultView.innerHeight;
  const busy = [...top.querySelectorAll("[data-td-overlay=mark],[data-td-overlay=caption]")].map(n => n.getBoundingClientRect());
  const f = top.getElementById("__td_phone_frame"); if (f) { const o = f.getBoundingClientRect(); busy.push(o); if (f.contentDocument) f.contentDocument.querySelectorAll("[data-td-overlay=mark]").forEach(n => { const r = n.getBoundingClientRect(); busy.push({ left: r.left + o.left, right: r.right + o.left, top: r.top + o.top, bottom: r.bottom + o.top }); }); }
  const w = l.offsetWidth, h = l.offsetHeight; const spots = [[16, H - h - 16], [W - w - 16, H - h - 16], [16, 16], [W - w - 16, 16]];
  const hit = (x, y) => busy.some(b => x < b.right && x + w > b.left && y < b.bottom && y + h > b.top);
  const s = spots.find(p => !hit(p[0], p[1])) || spots[0]; l.style.left = s[0] + "px"; l.style.top = s[1] + "px"; };
const legend = (pr) => { if (top.querySelector("[data-td-overlay=legend]")) return; const l = mk(top, "legend", "left:16px;top:16px;background:rgba(255,255,255,.96);color:#111827;border:1px solid #d1d5db;border-radius:8px;padding:10px 12px;box-shadow:0 2px 8px rgba(0,0,0,.15);max-width:300px;");
  const row = (sw, t) => { const r = top.createElement("div"); r.style.cssText = "display:flex;align-items:center;gap:8px;margin:2px 0;"; const s = top.createElement("span"); s.style.cssText = "display:inline-block;width:22px;height:14px;box-sizing:border-box;" + sw; const x = top.createElement("span"); x.textContent = t; r.appendChild(s); r.appendChild(x); l.appendChild(r); };
  row("border:3px solid #16a34a;", "Changed in PR #" + pr); row("border:3px dashed #2563eb;", "Unchanged context");
  const note = top.createElement("div"); note.style.cssText = "margin-top:6px;font-weight:400;font-size:11px;color:#4b5563;"; note.textContent = "Boxes, tags and captions are recording overlays, not part of the app."; l.appendChild(note); };
const mark = (el, kind, color, dashed, tag) => { el.scrollIntoView({ block: "center", inline: "center" }); const doc = el.ownerDocument; const r = el.getBoundingClientRect();
  mk(doc, "mark", "left:" + (r.left - 4) + "px;top:" + (r.top - 4) + "px;width:" + (r.width + 8) + "px;height:" + (r.height + 8) + "px;border:3px " + (dashed ? "dashed " : "solid ") + color + ";border-radius:4px;");
  if (tag) { const ty = r.top - 4 - 22 < 0 ? r.bottom + 6 : r.top - 4 - 22; mk(doc, "mark", "left:" + (r.left - 4) + "px;top:" + ty + "px;background:" + color + ";color:#fff;padding:2px 8px;border-radius:4px;white-space:nowrap;", tag); } };'

ov() { # function-body [target]: run overlay code in the page; prints only its result
	_body="const run = async () => { $1 }; const out = await run(); place(); return out;"; shift
	if [ $# -gt 0 ]; then _o=$(pw eval "async (el) => { $PRELUDE $_body }" "$1" 2>&1)
	else _o=$(pw eval "async () => { $PRELUDE $_body }" 2>&1); fi
	_rc=$?
	if [ "$_rc" -ne 0 ] || printf '%s\n' "$_o" | grep -q '^### Error'; then
		printf '%s\n' "$_o" | sed -n '/^### Error/,/^###/p' | grep -v '^### [^E]' | head -n 5 >&2
		return 1
	fi
	_r=$(printf '%s\n' "$_o" | sed -n '/^### Result/{n;p;}' | head -n 1 | sed 's/^"//; s/"$//')
	echo "${_r:-done}"
}

# GitHub refuses PR attachments over 10 MB.
LIMIT=${TICKET_DEV_VIDEO_LIMIT_BYTES:-10000000}
case "$LIMIT" in '' | *[!0-9]*) LIMIT=10000000 ;; esac
bytes() { wc -c <"$1" 2>/dev/null | tr -d ' '; }
mb() { awk -v b="$1" 'BEGIN { printf "%.1f MB", b / 1000000 }'; }

# An ffmpeg that can write VP9 webm: the developer's own, or the one Playwright downloaded
# for its video recording (ms-playwright/ffmpeg-*/ffmpeg-linux|ffmpeg-mac). Never installed.
find_ffmpeg() {
	if [ -n "${TICKET_DEV_FFMPEG:-}" ]; then [ -x "$TICKET_DEV_FFMPEG" ] && echo "$TICKET_DEV_FFMPEG"; return; fi
	if command -v ffmpeg >/dev/null 2>&1 && ffmpeg -hide_banner -encoders 2>/dev/null | grep -q libvpx-vp9; then command -v ffmpeg; return; fi
	set +f
	for d in "${PLAYWRIGHT_BROWSERS_PATH:-}" "$HOME/.cache/ms-playwright" "$HOME/Library/Caches/ms-playwright"; do
		[ -n "$d" ] && [ -d "$d" ] || continue
		for f in $(ls -d "$d"/ffmpeg-*/ffmpeg-linux "$d"/ffmpeg-*/ffmpeg-mac 2>/dev/null | sort -r); do
			[ -x "$f" ] && { set -f; echo "$f"; return; }
		done
	done
	set -f
}

# Bugs seen while recording: the lines under Findings: (0 when it says none).
findings() {
	awk '/^Findings:/ { f = 1; s = $0; sub(/^Findings:[[:space:]]*/, "", s); if (s != "" && tolower(s) !~ /^none/) n++; next }
		f && /^[A-Z][A-Za-z ]*:/ { f = 0 } f && /^[[:space:]]*- / { n++ } END { print n + 0 }' "$REPORT" 2>/dev/null || echo 0
}

# Description bullets of the published PR (the report must account for each one).
pr_bullets() {
	[ -f "$PRSTATE.body" ] || { echo 0; return; }
	awk '/^## Description/ { d = 1; next } /^## / { d = 0 } d && /^- / { n++ } END { print n + 0 }' "$PRSTATE.body"
}

case "$CMD" in
active) active ;;

start)
	[ "$(git -C "$TOP" config --get ticket-dev.prRecording 2>/dev/null)" = on ] ||
		refuse "test recording is not on for this repository (pr-handoff.sh set-recording on)"
	[ -n "$PR" ] || PR=$(sed -n 's/^pr_number=//p' "$PRSTATE" 2>/dev/null | head -n 1)
	case "$PR" in '' | *[!0-9]*) refuse "no PR number: publish the draft PR first, or pass --pr N" ;; esac
	[ -f "$ART/report.md" ] || refuse "no browser verification report: the probe run (SKILL.md step 7) comes first"
	be=$(cd "$TOP" && TICKET_DEV_BENCHMARK=off bash "$SCRIPT_DIR/browser-check.sh" validate-report "$ART/report.md" 2>/dev/null </dev/null | sed -n 's/^effective=//p')
	[ "$be" = PASS ] || refuse "the probe run is ${be:-invalid}, not PASS: fix, verify again and publish before recording"
	[ -n "$pcli_cmd" ] || { echo "recording=UNAVAILABLE"; echo "reason=playwright-cli is not available (browser-check.sh env)"; exit 3; }
	mkdir -p "$ART"
	for f in "$VIDEO" "$REPORT"; do [ -f "$f" ] && mv -f "$f" "$f.prev"; done
	: >"$SIMS"; : >"$CHECKS"
	printf 'pr=%s\nts=%s\n' "$PR" "$(date +%s)" >"$STATE"
	w=${VIDEO_SIZE%x*}; h=${VIDEO_SIZE#*x}
	echo "recording=STARTED"
	echo "pr=$PR"
	echo "bullets=$(pr_bullets)"
	echo "video=$VIDEO"
	echo "open=$(kv exploratory_open)"
	echo "cmd=$pcli_cmd"
	echo "resize=$pcli_cmd resize $w $h"
	echo "video_start=$pcli_cmd video-start $VIDEO --size $VIDEO_SIZE"
	echo "video_stop=$pcli_cmd video-stop"
	echo "target=25-40 s in all, 2.5-4.5 s on each highlight"
	;;

changed)
	need_active
	[ -n "$ARG" ] || die "changed needs a TARGET (snapshot ref or CSS selector)"
	ov "legend($(js "$(st_get pr)")); mark(el, \"changed\", \"#16a34a\", false, \"Changed in PR #\" + $(js "$(st_get pr)")); return \"marked changed\";" "$ARG" || refuse "could not mark $ARG (stale ref? take a new snapshot)"
	hold "$HOLD"
	;;

context)
	need_active
	[ -n "$ARG" ] || die "context needs a TARGET (snapshot ref or CSS selector)"
	tag=""
	[ -z "$LABEL" ] || tag="Context: $LABEL"
	ov "legend($(js "$(st_get pr)")); mark(el, \"context\", \"#2563eb\", true, $(js "$tag")); return \"marked context\";" "$ARG" || refuse "could not mark $ARG (stale ref? take a new snapshot)"
	[ -z "$HOLD" ] || hold "$HOLD"
	;;

caption)
	need_active
	[ -n "$ARG" ] || die "caption needs the scene's text"
	text=$ARG
	[ "$SIM" -eq 0 ] || text="Simulated: $ARG"
	ov "legend($(js "$(st_get pr)")); top.querySelectorAll(\"[data-td-overlay=caption]\").forEach(n => n.remove());
mk(top, \"caption\", \"left:50%;bottom:24px;transform:translateX(-50%);max-width:80%;background:rgba(17,24,39,.92);color:#fff;font-size:20px;font-weight:500;padding:10px 18px;border-radius:8px;text-align:center;\", $(js "$text")); return \"caption shown\";" || refuse "could not draw the caption"
	;;

phone)
	need_active
	case "$WIDTH" in '' | *[!0-9]*) die "--width needs pixels" ;; esac
	r=$(ov "legend($(js "$(st_get pr)")); const old = top.getElementById(\"__td_phone\"); if (old) old.remove();
const wrap = mk(top, \"phone\", \"inset:0;background:#e5e7eb;display:flex;align-items:center;justify-content:center;pointer-events:auto;z-index:2147483646;\");
wrap.id = \"__td_phone\"; const f = top.createElement(\"iframe\"); f.id = \"__td_phone_frame\"; f.title = \"phone width\";
f.style.cssText = \"width:\" + $WIDTH + \"px;height:\" + Math.min(844, window.innerHeight - 64) + \"px;border:1px solid #9ca3af;border-radius:18px;background:#fff;box-shadow:0 8px 30px rgba(0,0,0,.25);\";
const loaded = new Promise(res => { f.onload = res; setTimeout(res, 10000); }); f.src = location.href; wrap.appendChild(f); await loaded;
await new Promise(res => setTimeout(res, 300)); const d = f.contentDocument; if (!d) return \"overflow=unknown (frame not readable)\";
const sw = Math.max(d.documentElement.scrollWidth, d.body ? d.body.scrollWidth : 0); const cw = d.documentElement.clientWidth;
return (sw > cw + 1 ? \"overflow=yes (content \" + sw + \"px wide in a \" + cw + \"px viewport)\" : \"overflow=no (\" + cw + \"px viewport, nothing scrolls sideways)\");") || refuse "could not open the phone frame"
	echo "$r"
	# Sideways scroll at phone width is a finding the report must name.
	case "$r" in overflow=yes*) printf 'phone %s %s\n' "$WIDTH" "$r" >>"$CHECKS"; echo "finding=sideways scroll at ${WIDTH}px: name it under Findings:" ;; esac
	;;

phone-off)
	need_active
	ov 'const p = top.getElementById("__td_phone"); if (p) p.remove(); return "phone frame removed";'
	;;

clear)
	need_active
	ov 'const docs = [top]; const f = top.getElementById("__td_phone_frame"); if (f && f.contentDocument) docs.push(f.contentDocument);
docs.forEach(d => d.querySelectorAll("[data-td-overlay=mark],[data-td-overlay=caption]").forEach(n => n.remove())); return "cleared";'
	;;

hold) hold "$ARG" ;;

simulate)
	need_active
	[ -n "$ARG" ] || die "simulate needs a URL pattern (for example '**/api/clients/*')"
	case "$STATUS" in '' | [1-5][0-9][0-9]) ;; *) die "--status needs an HTTP status code" ;; esac
	[ -n "$STATUS" ] || [ "$HAVE_BODY" -eq 1 ] || STATUS=503
	set -- route "$ARG"
	[ -z "$STATUS" ] || set -- "$@" --status "$STATUS"
	[ "$HAVE_BODY" -eq 0 ] || set -- "$@" --body "$BODY"
	pw "$@" || refuse "playwright-cli route failed for $ARG"
	printf '%s\t%s\n' "$ARG" "${STATUS:-200 with test body}" >>"$SIMS"
	echo "simulated=$ARG -> ${STATUS:-200 with test body} (name it under Simulated: and caption the scene with --simulated)"
	;;

unsimulate)
	need_active
	if [ -n "$ARG" ]; then pw unroute "$ARG"; else pw unroute; fi
	;;

save-report)
	mkdir -p "$ART"
	cat >"$REPORT"
	echo "saved: $REPORT"
	exec bash "$0" validate
	;;

validate)
	[ -f "$REPORT" ] || refuse "no recording report saved ($REPORT)"
	problems=""
	problem() { problems="${problems}  - $1
"; }
	st=$(sed -n 's/^RECORDING:[[:space:]]*\([A-Z]*\).*/\1/p' "$REPORT" | head -n 1)
	case "$st" in DONE | INCOMPLETE) ;; *) problem "no 'RECORDING: DONE|INCOMPLETE' status line" ;; esac
	for sec in "Findings:" "Scenes:" "Not shown:" "Simulated:" "Console:" "Phone:" "Cosmetic:"; do
		grep -q "^$sec" "$REPORT" || problem "missing '$sec' section"
	done
	if [ "$st" = DONE ]; then
		[ -s "$VIDEO" ] || problem "no video at $VIDEO (video-stop not run?)"
		grep -Eq '^[[:space:]]*- S[0-9]+' "$REPORT" || problem "DONE without any scene line ('- S1 ...')"
		# Every description bullet has a scene or a reason it cannot be shown.
		n=$(pr_bullets)
		named=$(grep -Eo '[Bb]ullets? [0-9][0-9, and&]*' "$REPORT" | grep -Eo '[0-9]+' | sort -un | tr '\n' ' ')
		i=1
		while [ "$i" -le "$n" ]; do
			case " $named" in *" $i "*) ;; *) problem "PR bullet $i has no scene and no 'cannot be shown' reason" ;; esac
			i=$((i + 1))
		done
		# A simulated state must be named as simulated.
		while IFS="$(printf '\t')" read -r pat code; do
			[ -n "$pat" ] || continue
			grep -F -- "$pat" "$REPORT" | grep -qi 'simulat' || grep -A20 '^Simulated:' "$REPORT" | grep -qF -- "$pat" ||
				problem "simulated request $pat ($code) is not named under Simulated:"
		done <<EOF
$(cat "$SIMS" 2>/dev/null)
EOF
		if [ -s "$SIMS" ] && grep -Eqi '^Simulated:[[:space:]]*none' "$REPORT"; then problem "Simulated: none, but states were simulated"; fi
	fi
	# Bugs seen while recording are reported to the developer, never left out.
	if grep -Eqi '^Findings:[[:space:]]*none' "$REPORT"; then
		[ ! -s "$CHECKS" ] || problem "Findings: none, but the phone frame scrolled sideways ($(head -n 1 "$CHECKS" | cut -d' ' -f3-))"
		grep -Ei '^Console:' "$REPORT" | grep -Eiq 'other:[[:space:]]*none' || problem "Findings: none, but Console: lists errors other than expected ones (write 'other: none' or name them as findings)"
	fi
	leaks=$(bash "$SCRIPT_DIR/scan-secrets.sh" "$REPORT" 2>/dev/null | grep '^FOUND' | grep -vE '^FOUND (email address|ip address) ' || true)
	[ -z "$leaks" ] || problem "possible credentials in the report, redact them: $(printf '%s' "$leaks" | tr '\n' ' ')"
	echo "status=${st:-none}"
	echo "bullets=$(pr_bullets)"
	echo "simulated=$(grep -c . "$SIMS" 2>/dev/null || echo 0)"
	echo "findings=$(findings)"
	if [ -n "$problems" ]; then
		echo "report: INVALID"
		printf '%s' "$problems"
		exit 1
	fi
	echo "report: valid"
	;;

finish)
	need_active
	out=$(bash "$0" validate) || { printf '%s\n' "$out"; refuse "the recording report is not valid yet; fix it and save it again"; }
	printf '%s\n' "$out"
	dur=$(($(date +%s) - $(st_get ts)))
	rm -f "$STATE"
	echo "recording=FINISHED"
	echo "video=$VIDEO"
	echo "stage_seconds=$dur (includes setup; the video itself should be 25-40 s)"
	;;

export)
	active && refuse "the recording stage is still open (pr-recording.sh finish)"
	v=$(bash "$0" validate) || { printf '%s\n' "$v"; refuse "no valid recording report"; }
	printf '%s\n' "$v" | grep -q '^status=DONE' || refuse "the recording is INCOMPLETE; nothing to attach"
	[ -s "$VIDEO" ] || refuse "no video at $VIDEO"
	dl=${TICKET_DEV_DOWNLOADS:-$HOME/Downloads}
	mkdir -p "$dl" || refuse "cannot create $dl"
	key=$(sed -n '1s/^\([A-Z][A-Z0-9]*-[0-9][0-9]*\): .*/\1/p' "$PRSTATE.title" 2>/dev/null)
	pr=$(sed -n 's/^pr_number=//p' "$PRSTATE" 2>/dev/null | head -n 1)
	name="${key:+$key-}pr${pr:-draft}-test-recording"
	dest="$dl/$name.webm"
	k=2
	while [ -e "$dest" ]; do dest="$dl/$name-$k.webm"; k=$((k + 1)); done
	# Fit GitHub's limit: keep the original when it fits, otherwise up to three tries,
	# each smaller (720p first, then fewer frames and stronger compression).
	src=$VIDEO
	orig=$(bytes "$VIDEO")
	size=$orig
	tries=0
	how="original 1440x900"
	if [ "$orig" -gt "$LIMIT" ]; then
		ff=$(find_ffmpeg)
		if [ -z "$ff" ]; then
			how="not compressed: no ffmpeg with VP9 found (install ffmpeg yourself; the workflow never installs)"
		else
			best=""
			for t in "1 1152 25 36" "2 1152 15 42" "3 960 12 48"; do
				set -- $t
				tries=$1
				out="$ART/recording-try$1.webm"
				rm -f "$out"
				if "$ff" -hide_banner -loglevel error -nostdin -y -i "$VIDEO" -vf "scale=$2:-2" -r "$3" \
					-c:v libvpx-vp9 -b:v 0 -crf "$4" -deadline good -cpu-used 4 -row-mt 1 -an "$out" </dev/null 2>"$ART/compress.log" && [ -s "$out" ]; then
					sz=$(bytes "$out")
					echo "compress_try_$1=${2}px wide, ${3} fps, crf $4: $(mb "$sz")"
					if [ -z "$best" ] || [ "$sz" -lt "$size" ]; then best=$out; size=$sz; how="compressed (try $1 of 3: ${2}px wide, ${3} fps, crf $4)"; fi
					[ "$sz" -le "$LIMIT" ] && break
				else
					echo "compress_try_$1=FAILED ($(tail -n 1 "$ART/compress.log" 2>/dev/null | cut -c1-120))"
				fi
			done
			[ -z "$best" ] || src=$best
		fi
	fi
	cp "$src" "$dest" || refuse "cannot copy the video to $dl"
	echo "exported=$dest"
	echo "size=$(mb "$size") ($how; original $(mb "$orig"), limit $(mb "$LIMIT"))"
	if [ "$size" -gt "$LIMIT" ]; then
		echo "size_check=OVER: still $(mb "$size") after $tries compression tries; GitHub refuses attachments over $(mb "$LIMIT"). Tell the developer: shorten the recording (fewer or shorter scenes) and record again, or attach it another way"
	else
		echo "size_check=OK"
	fi
	nf=$(findings)
	[ "$nf" -eq 0 ] || echo "findings=$nf bug(s) seen while recording: tell the developer first, before the video (Findings: in $REPORT)"
	echo "next=drag it into the PR editor in place of the [Test Recording to be added] line; if GitHub shows a link instead of a player, put the bare user-attachments URL on its own line (untested)"
	;;

*) die "unknown command '$CMD' (see --help)" ;;
esac
