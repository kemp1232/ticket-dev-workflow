#!/usr/bin/env bash
# Adaptive effort: a separate decision from the model, off by default (output and
# behavior unchanged), only ever raised from the configured levels, never applied by
# claim: the applied level is what the guard hook observes (Claude Code's
# `effort.level` hook input). MOCKED: hook JSON fixtures stand in for Claude Code;
# no real session runs here.
. "$(dirname "$0")/lib.sh"

R="$TEST_TMP/app"
new_repo "$R"
mkdir -p "$R/.claude/ticket-dev"
export TICKET_DEV_CLAUDE_VERSION=2.1.319
route() { (cd "$R" && bash "$SCRIPTS/route.sh" "$@"); }
conf() { printf '%s\n' "$@" >"$R/.claude/ticket-dev/routing.conf"; }
LIGHT="--files 1 --modules 1 --uncertainty none --tests good"
STD="--files 4 --modules 2 --uncertainty low --tests good"
CPLX="--files 9 --modules 4 --uncertainty high --tests partial"

describe "off by default: models, routes and gates exactly as before, no effort requested"
off_l=$(route $LIGHT); off_s=$(route $STD); off_c=$(route $CPLX)
assert_eq "$(kv effort_routing "$off_l")" "off"
for o in "$off_l" "$off_s" "$off_c"; do
	assert_eq "$(kv effort "$o")" "default" "no level requested"
	assert_eq "$(kv verifier_effort "$o")" "default"
	assert_eq "$(kv browser_verifier_effort "$o")" "default"
done
assert_eq "$(kv explorer_effort "$(route --triage --ticket "fix a typo")")" "default" "triage"
assert_contains "$(cat "$SKILL/routing.conf")" "EFFORT_ROUTING=off" "shipped default"
strip() { printf '%s\n' "$1" | grep -vE '^(effort|effort_reason|effort_routing|verifier_effort|browser_verifier_effort|effective_effort|effort_note|explorer_effort)='; }

describe "on: models and routes unchanged; effort per route from the configured levels"
conf EFFORT_ROUTING=on
on_l=$(route $LIGHT); on_s=$(route $STD); on_c=$(route $CPLX)
assert_eq "$(strip "$on_l")" "$(strip "$off_l")" "light: every other output identical"
assert_eq "$(strip "$on_s")" "$(strip "$off_s")" "standard: every other output identical"
assert_eq "$(strip "$on_c")" "$(strip "$off_c")" "complex: every other output identical"
assert_eq "$(kv model "$on_l")/$(kv effort "$on_l")" "haiku/low" "light"
assert_eq "$(kv model "$on_s")/$(kv effort "$on_s")" "sonnet/medium" "standard"
assert_eq "$(kv model "$on_c")/$(kv effort "$on_c")" "opus/high" "complex"
assert_eq "$(kv effort_reason "$on_s")" "standard route"
assert_eq "$(kv verifier_effort "$on_l")/$(kv verifier_effort "$on_c")" "low/medium" "verifier: targeted vs broad"
assert_eq "$(kv browser_verifier_effort "$on_s")/$(kv browser_verifier_effort "$on_c")" "medium/high" "browser verifier"
assert_eq "$(kv explorer_effort "$(route --triage --ticket "fix a typo in the footer")")" "low" "narrow lookup"
assert_eq "$(kv explorer_effort "$(route --triage --ticket "rotate the stripe payment webhook secret")")" "medium" "risky ticket"
assert_contains "$(kv effective_effort "$on_s")" "unknown" "requested is never reported as applied"

describe "effort only goes up: uncertainty, concurrency and HIGH risk"
o=$(route --files 3 --modules 1 --uncertainty high --tests good)
assert_eq "$(kv route "$o")/$(kv effort "$o")" "standard/high" "high uncertainty raises standard"
assert_contains "$(kv effort_reason "$o")" "raised for high uncertainty"
o=$(route --files 4 --modules 1 --uncertainty low --tests good --signals concurrency)
assert_eq "$(kv effort "$o")" "high" "transactions and concurrency"
o=$(route --files 1 --modules 1 --uncertainty none --tests good --signals auth --ticket "fix login")
assert_eq "$(kv route "$o")/$(kv effort "$o")" "complex/high" "HIGH risk"
conf EFFORT_ROUTING=on EFFORT_COMPLEX=xhigh
o=$(route --files 1 --modules 1 --uncertainty none --tests good --signals migration --ticket "add a column")
assert_eq "$(kv effort "$o")" "xhigh" "migration gets the complex level"
conf EFFORT_ROUTING=on
o=$(route $LIGHT --model opus)
assert_eq "$(kv model "$o")/$(kv effort "$o")" "opus/low" "developer --model keeps the model; effort follows the route"
o=$(route --files 1 --modules 1 --uncertainty none --tests good --signals payments --model haiku --ticket "refund")
assert_eq "$(kv model "$o")/$(kv effort "$o")" "haiku/high" "a cheaper model override never lowers the effort of HIGH risk"
assert_contains "$(kv warnings "$o")" "below the computed complex route" "override warning kept"

describe "configuration: validated, clamped upwards, per project"
conf EFFORT_ROUTING=yes
assert_contains "$(kv warnings "$(route $LIGHT)")" "ignored invalid EFFORT_ROUTING=yes"
assert_eq "$(kv effort "$(route $LIGHT)")" "default" "invalid switch leaves it off"
conf EFFORT_ROUTING=on EFFORT_LIGHT=turbo EFFORT_STANDARD=high EFFORT_COMPLEX=low
o=$(route $CPLX)
assert_contains "$(kv warnings "$o")" "ignored invalid EFFORT_LIGHT=turbo"
assert_contains "$(kv warnings "$o")" "EFFORT_COMPLEX=low is below EFFORT_STANDARD"
assert_eq "$(kv effort "$o")" "high" "complex never below standard"
assert_eq "$(kv effort "$(route $LIGHT)")" "low" "invalid value ignored, default kept"
conf EFFORT_ROUTING=on EFFORT_LIGHT=medium
assert_eq "$(kv effort "$(route $LIGHT)")" "medium" "project override"
assert_contains "$(route --print-config)" "EFFORT_ROUTING=on (light medium, standard medium, complex high)"

describe "capability limits are reported, not hidden"
conf EFFORT_ROUTING=on
o=$(TICKET_DEV_CLAUDE_VERSION=2.1.250 route $STD)
assert_eq "$(kv effort "$o")" "default" "too old for per-invocation effort"
assert_contains "$(kv effort_reason "$o")" "needs 2.1.292"
o=$(CLAUDE_CODE_EFFORT_LEVEL=max route $STD)
assert_contains "$(kv effort_note "$o")" "CLAUDE_CODE_EFFORT_LEVEL=max overrides every requested level"
o=$(ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-haiku-4-5-20251001 route $LIGHT)
assert_contains "$(kv effort_note "$o")" "does not support effort"
o=$(TICKET_DEV_CLAUDE_VERSION= CLAUDE_CODE_EXECPATH= route $STD)
assert_eq "$(kv effort "$o")" "medium" "unknown version: request, and say so"
assert_contains "$(kv effort_note "$o")" "version unknown"

describe "the applied level comes from the hook input, once per run and agent"
export TICKET_DEV_STATE_DIR="$TEST_TMP/state"
run=$(cd "$R" && bash "$SCRIPTS/benchmark.sh" start --enabled on --session e1 | sed 's/^run=//')
(cd "$R" && bash "$SCRIPTS/route.sh" $STD >/dev/null)
F=$(find "$TICKET_DEV_STATE_DIR" -name "$run.jsonl")
assert_contains "$(grep '"event":"route"' "$F")" '"effort":"medium"' "requested level recorded"
hook() { (cd "$R" && printf '%s' "$2" | bash "$SCRIPTS/guard.sh" "$1" >/dev/null 2>&1); }
LS='{"tool_name":"Bash","tool_input":{"command":"ls"},"effort":{"level":"low"}}'
hook implement "$LS"
hook implement "$LS"
hook implement "$LS"
assert_eq "$(grep -c '"event":"effort"' "$F" | tr -d ' ')" "1" "recorded once"
assert_contains "$(grep '"event":"effort"' "$F")" '"agent":"implement","level":"low"'
hook verify '{"tool_name":"Bash","tool_input":{"command":"ls"},"effort":{"level":"low"}}'
assert_eq "$(grep -c '"event":"effort"' "$F" | tr -d ' ')" "2" "each agent separately"
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"},"effort":{"level":"high"}}' | (cd "$R" && TICKET_DEV_GUARD_NO_JQ=1 bash "$SCRIPTS/guard.sh" implement >/dev/null 2>&1)
assert_contains "$(grep '"event":"effort"' "$F" | tail -n 1)" '"level":"high"' "without jq too"
hook implement '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
hook implement '{"tool_name":"Bash","tool_input":{"command":"ls"},"effort":{"level":"turbo"}}'
assert_eq "$(grep -c '"event":"effort"' "$F" | tr -d ' ')" "3" "no level or an unknown one: nothing recorded"
(cd "$R" && printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git push"},"effort":{"level":"high"}}' | bash "$SCRIPTS/guard.sh" implement 2>/dev/null)
assert_eq "$?" "2" "recording never changes the guard's decision"
(cd "$R" && bash "$SCRIPTS/benchmark.sh" stop DONE)
rep=$(cd "$R" && bash "$SCRIPTS/benchmark.sh" report --runs)
assert_contains "$rep" "Effort: requested in 1 run(s); applied level observed in 1; different from the request in 1"
assert_contains "$rep" "medium>high" "requested and applied side by side"
assert_contains "$(cd "$R" && bash "$SCRIPTS/benchmark.sh" report --by-effort)" "STANDARD/MEDIUM" "comparison grouped by requested effort"
before=$(find "$TICKET_DEV_STATE_DIR" -type f -name '*.jsonl' -exec cat {} + | wc -l)
hook implement "$LS"
assert_eq "$(find "$TICKET_DEV_STATE_DIR" -type f -name '*.jsonl' -exec cat {} + | wc -l)" "$before" "no open run: nothing recorded"

describe "the orchestrator passes the level through the documented Agent parameter only"
SK=$(cat "$SKILL/SKILL.md")
assert_contains "$SK" "also pass it as the Agent tool's \`effort\` parameter; with \`default\`, omit \`effort\`"
assert_contains "$SK" "never rerun a subagent to try another level"
for a in explorer implementer verifier browser-verifier; do
	assert_not_contains "$(sed -n '1,/^---$/p' "$AGENTS/ticket-dev-$a.md" | sed '1d')" "effort:" "no static effort in $a frontmatter (off must stay unchanged)"
done
assert_eq "$(ls "$AGENTS" | grep -c '^ticket-dev-implementer')" "1" "still one implementer"

finish
