#!/bin/bash
# End-to-end tests for costline: status line rendering and recording, backfill, hook, migrate.
# Runs offline against a temporary data directory.
# shellcheck disable=SC2016  # single-quoted patterns are intentional
set -uo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp="$root/tests/tmp"; rm -rf "$tmp"; mkdir -p "$tmp/costs"
export LC_ALL=C COSTLINE_DIR="$tmp/costs" COSTLINE_OFFLINE=1 CLAUDE_PROJECTS_DIR="$root/tests/fixtures/projects" HOME="$tmp/home"
mkdir -p "$HOME"
cp "$root/tests/fixtures/prices.json" "$COSTLINE_DIR/prices.json"
sl="$root/bin/statusline.sh"; py="python3 -I $root/bin/costline.py"
fails=0
check() { # check <name> <condition...>
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails+1)); fi
}
payload() { # payload <sid> <project_dir> <cost> [model]
  jq -nc --arg sid "$1" --arg dir "$2" --argjson cost "$3" --arg model "${4:-Test}" \
    '{session_id:$sid, cwd:$dir, model:{display_name:$model}, workspace:{current_dir:$dir, project_dir:$dir},
      context_window:{used_percentage:42}, cost:{total_cost_usd:$cost, total_duration_ms:125000}}'
}
strip() { sed $'s/\x1b\\[[0-9;]*m//g'; }  # ANSI-C quoting: BSD sed has no \x escapes

out=$(payload s1 /p/a 0.4 | "$sl" | strip)
check "renders model, dir, context, cost, duration" grep -q 'Test.*/p/a.*42%.*\$0.40.*2m' <<<"$out"
check "no project total for a lone session" bash -c '! grep -q proj <<<"$1"' _ "$out"
check "session record written" test -f "$COSTLINE_DIR/sessions/s1.json"
check "record holds leg 0.4" test "$(jq .leg "$COSTLINE_DIR/sessions/s1.json")" = 0.4

out=$(payload s1 /p/a 0.1 | "$sl" | strip)
check "counter restart closes the leg" test "$(jq -c '[.leg,.closed]' "$COSTLINE_DIR/sessions/s1.json")" = "[0.1,0.4]"
check "shows Claude Code's current figure" grep -q '\$0.10' <<<"$out"

out=$(payload s2 /p/a 1.0 | "$sl" | strip)
check "project total = other sessions + mine" grep -q 'proj \$1.50' <<<"$out"
out=$(payload s9 /p/b 0.2 | "$sl" | strip)
check "other project has no total" bash -c '! grep -q proj <<<"$1"' _ "$out"
before=$(date -r "$COSTLINE_DIR/sessions/s2.json" +%s)
sleep 1; payload s2 /p/a 1.0 | "$sl" >/dev/null
after=$(date -r "$COSTLINE_DIR/sessions/s2.json" +%s)
check "unchanged cost does not rewrite the record" test "$before" = "$after"
out=$(payload s1 /p/a 0.1 | COSTLINE_ASCII=1 "$sl" | strip)
check "ascii mode emits only ascii" bash -c '[ -z "$(printf %s "$1" | LC_ALL=C tr -d "[:print:]")" ]' _ "$out"
check "ascii mode still renders cost" grep -q '\$0.10' <<<"$out"
check "no limits segment without rate_limits" bash -c '! grep -q "5h\|7d" <<<"$1"' _ "$out"
out=$(payload s1 /p/a 0.1 | jq -c --argjson now "$(date +%s)" '. + {rate_limits: {
    five_hour: {used_percentage: 23.5, resets_at: ($now + 7290)},
    seven_day: {used_percentage: 81, resets_at: ($now + 3 * 86400 + 4 * 3600 + 90)}}}' | COSTLINE_ASCII=1 "$sl" | strip)
check "limits show percentage and time until reset" grep -q 'lim 5h 23% (2h1m) / 7d 81% (3d4h)' <<<"$out"
out=$(payload s1 /p/a 0.1 | jq -c '. + {rate_limits: {seven_day: {used_percentage: 5, resets_at: 1}}}' | COSTLINE_ASCII=1 "$sl" | strip)
check "missing window and past reset are left out" grep -q 'lim 7d 5%  |' <<<"$out"
out=$(echo '{}' | "$sl" | strip)
check "empty payload still renders" grep -q '\$0.00' <<<"$out"

out=$($py backfill 2>&1)
check "backfill prices the fixture transcript" grep -q 'backfilled 1 session' <<<"$out"
check "backfill cost: dedupes streamed ids, ignores synthetic, matches dated model" \
  test "$(jq .leg "$COSTLINE_DIR/sessions/s3.json")" = 0.022
check "backfill record uses the transcript folder as project" test "$(jq -r .project "$COSTLINE_DIR/sessions/s3.json")" = "-p-a"
out=$($py backfill 2>&1)
check "second backfill skips recorded sessions" grep -q 'backfilled 0 session' <<<"$out"

echo '{"session_id":"s1","cwd":"/p/a","transcript_path":"'"$root"'/tests/fixtures/projects/-p-a/s3.jsonl"}' | $py hook
check "hook never overwrites a status line record" test "$(jq -r .source "$COSTLINE_DIR/sessions/s1.json")" = statusline
cp "$root/tests/fixtures/projects/-p-a/s3.jsonl" "$tmp/s4.jsonl"
echo '{"session_id":"s4","cwd":"/p/a","transcript_path":"'"$tmp"'/s4.jsonl"}' | $py hook
check "hook records a session the status line never saw" test "$(jq -r .source "$COSTLINE_DIR/sessions/s4.json")" = transcript

mkdir -p "$COSTLINE_DIR/ledger"; cp "$root/tests/fixtures/ledger/-p-legacy.json" "$COSTLINE_DIR/ledger/"
out=$($py migrate)
check "migrate imports legacy ledger" grep -q 'migrated 1 session' <<<"$out"
check "legacy record has the old amount" test "$(jq .leg "$COSTLINE_DIR/sessions/old1.json")" = 1.5

out=$($py report)
check "report lists /p/a with four sessions" grep -qE '^ +1\.54 +4 +/p/a' <<<"$out"
check "report lists /p/legacy" grep -q '/p/legacy' <<<"$out"
check "report total" grep -qE '^ +3\.24 +6 +total' <<<"$out"
out=$($py project /p/a)
check "project command" grep -q '1.54 USD over 4 session' <<<"$out"
out=$($py prices 2>&1)
check "prices lists override and bundled sources" grep -q 'bundled prices.default.json.*overrides' <<<"$out"
check "prices resolves test-model" grep -q '^test-model ' <<<"$out"

# install.sh and uninstall.sh against a throwaway CLAUDE_HOME that already has a foreign status line and hook
ch="$tmp/claude"; mkdir -p "$ch"; export CLAUDE_HOME="$ch"
echo '{"statusLine":{"type":"command","command":"other.sh"},"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"keep.sh"}]}]}}' > "$ch/settings.json"
check "install refuses to replace a foreign status line" bash -c '! "$1/install.sh" --no-backfill' _ "$root"
check "refused install copies nothing" test ! -e "$ch/costline"
check "refused install leaves settings.json alone" test "$(jq -r .statusLine.command "$ch/settings.json")" = other.sh
"$root/install.sh" --force --ascii --no-backfill >/dev/null 2>&1
"$root/install.sh" --force --ascii --no-backfill >/dev/null 2>&1
check "install --force --ascii sets the status line" \
  test "$(jq -r .statusLine.command "$ch/settings.json")" = 'COSTLINE_ASCII=1 ~/.claude/costline/bin/statusline.sh'
check "install keeps the foreign hook and adds its own once" \
  test "$(jq -c '[.hooks.SessionEnd[].hooks[].command | test("costline.py")]' "$ch/settings.json")" = '[false,true]'
check "install copies the scripts" test -x "$ch/costline/bin/statusline.sh" -a -f "$ch/costline/prices.default.json"
check "install backs up settings.json" bash -c 'ls "$1"/backups/settings.json.*' _ "$ch"
"$root/uninstall.sh" >/dev/null 2>&1
check "uninstall removes status line and own hook, keeps the foreign hook" \
  test "$(jq -c '[.statusLine, [.hooks.SessionEnd[].hooks[].command]]' "$ch/settings.json")" = '[null,["keep.sh"]]'
check "uninstall deletes the scripts" test ! -e "$ch/costline"
check "unknown option is rejected" bash -c '"$1/install.sh" --bogus; [ $? = 2 ]' _ "$root"
check "--help prints the options" bash -c '"$1/install.sh" --help | grep -q -- --no-backfill' _ "$root"
mkdir -p "$tmp/ci/ledger"; cp "$root/tests/fixtures/ledger/-p-legacy.json" "$tmp/ci/ledger/"
out=$(COSTLINE_DIR="$tmp/ci" "$root/install.sh" --link 2>&1)
check "install --link symlinks to the checkout" test -L "$ch/costline/bin" -a -L "$ch/costline/prices.default.json"
check "install migrates a legacy ledger and backfills" \
  bash -c 'grep -q "migrated 1 session" <<<"$1" && grep -q "backfilled 1 session" <<<"$1"' _ "$out"
# shellcheck disable=SC2088  # the literal string install.sh writes; Claude Code expands it
check "install without --ascii sets the plain command" \
  test "$(jq -r .statusLine.command "$ch/settings.json")" = '~/.claude/costline/bin/statusline.sh'
"$root/uninstall.sh" >/dev/null 2>&1
check "uninstalling a linked install leaves the checkout alone" test -f "$root/bin/costline.py" -a ! -e "$ch/costline"
unset CLAUDE_HOME

# status line details, in their own data directory so the totals above stay put
git init -q -b tb "$tmp/repo"
raw=$(payload s1 "$tmp/repo" 0.1 | jq -c --argjson now "$(date +%s)" '.workspace.git_worktree = "w1"
  | .context_window.used_percentage = 85 | .cost.total_duration_ms = 3900000
  | .rate_limits = {five_hour: {used_percentage: 10, resets_at: ($now + 330)}}' | COSTLINE_ASCII=1 COSTLINE_DIR="$tmp/sl2" "$sl")
out=$(strip <<<"$raw")
check "git branch and worktree" grep -q 'git tb (wt:w1)' <<<"$out"
check "duration over an hour" grep -q 't 1h 5m$' <<<"$out"
check "reset under an hour shows minutes" grep -q '5h 10% (5m)' <<<"$out"
check "context at 80% or more is red" grep -qF '248;81;73mctx 85%' <<<"$raw"
out=$(payload s2 "$HOME/x" 0.1 | COSTLINE_ASCII=1 COSTLINE_DIR="$tmp/sl2" "$sl" | strip)
check "home directory is shortened to ~" grep -q 'dir ~/x ' <<<"$out"
evil=$(printf '/p/z\x1fpd\x1f\x1f0\x1f0\x1fx[$(touch %s/pwned)]' "$tmp")
out=$(payload s1 "$evil" 0.1 | COSTLINE_ASCII=1 COSTLINE_DIR="$tmp/sl2" "$sl" 2>&1 | strip)
check "control characters in a directory name cannot shift fields or run commands" \
  bash -c '[ ! -e "$1/pwned" ] && grep -q "\$0.10" <<<"$2"' _ "$tmp" "$out"
out=$(payload ../escape /p/z 0.1 | jq -c '.context_window.used_percentage = "x[0]" | .cost.total_duration_ms = 1.5' \
  | COSTLINE_ASCII=1 COSTLINE_DIR="$tmp/sl2" "$sl" 2>&1 | strip)
check "unsafe session id is never used as a path" test ! -e "$tmp/sl2/escape.json"
check "non-numeric fields fall back to zero" grep -q 'ctx 0%.*t 0m$' <<<"$out"

# pricing details: long context, old cache format, prefix match, unpriced models, --force, --json
d2="$tmp/costs2"; p2="$tmp/projects2"; mkdir -p "$d2" "$p2/-p-c"
c2() { env COSTLINE_DIR="$d2" CLAUDE_PROJECTS_DIR="$p2" python3 -I "$root/bin/costline.py" "$@"; }
rest='"cache_write_5m":2.5,"cache_write_1h":4,"cache_read":0.2,"output":10'
echo '{"big":{"input":1,'"$rest"',"long_context_threshold":1000,"long_context_multiplier":2},"fam":{"input":2,'"$rest"'}}' > "$d2/prices.json"
cat > "$p2/-p-c/s5.jsonl" <<'EOF'
{"type":"user","cwd":"/p/c","sessionId":"s5","message":{"role":"user","content":"hi"}}
{"type":"assistant","message":{"id":"a","model":"big","usage":{"input_tokens":2000,"output_tokens":0}}}
{"type":"assistant","message":{"id":"b","model":"fam-mini-x","usage":{"input_tokens":0,"cache_creation_input_tokens":1000,"output_tokens":0}}}
{"type":"assistant","message":{"id":"c","model":"mystery","usage":{"input_tokens":1000,"output_tokens":0}}}
EOF
out=$(c2 backfill --project /p/c 2>&1)
check "backfill --project prices that project" grep -q 'backfilled 1 session' <<<"$out"
check "backfill names unpriced models" grep -q 'unpriced models .*: mystery$' <<<"$out"
check "long context multiplier, old cache format, prefix match" \
  test "$(jq -c '[.leg,.unpriced]' "$d2/sessions/s5.json")" = '[0.0065,{"mystery":1}]'
out=$(c2 report)
check "report flags unpriced models" grep -q '/p/c  (unpriced: mystery)' <<<"$out"
out=$(c2)
check "no command means report" grep -q ' total$' <<<"$out"
check "report --json" test "$(c2 report --json | jq '.["-p-c"].sessions')" = 1
check "project --json" test "$(c2 project /p/c --json | jq .usd)" = 0.0065
out=$(cd "$tmp" && c2 project)
check "project defaults to the current directory" grep -q '^0.00 USD over 0 session(s) in ' <<<"$out"
out=$(c2 migrate)
check "migrate without a legacy ledger" grep -q 'nothing to migrate' <<<"$out"
echo '{"session_id":"gone","transcript_path":"/nonexistent"}' | c2 hook
check "hook ignores a missing transcript" test ! -e "$d2/sessions/gone.json"
jq -c '.mystery = .fam' "$d2/prices.json" > "$d2/p.tmp" && mv "$d2/p.tmp" "$d2/prices.json"
out=$(c2 backfill 2>&1)
check "backfill without --force keeps existing records" grep -q 'backfilled 0 session' <<<"$out"
payload s6 /p/c 0.7 | COSTLINE_DIR="$d2" "$sl" >/dev/null; cp "$p2/-p-c/s5.jsonl" "$p2/-p-c/s6.jsonl"
c2 backfill --force >/dev/null 2>&1
check "backfill --force re-prices transcript records" test "$(jq -c '[.leg,.unpriced]' "$d2/sessions/s5.json")" = '[0.0085,{}]'
check "backfill --force never replaces a status line record" \
  test "$(jq -c '[.leg,.source]' "$d2/sessions/s6.json")" = '[0.7,"statusline"]'

# LiteLLM price table: the real fetch and conversion code, pointed at a local file instead of the network
lite() { # lite <data dir> <url>
  env -u COSTLINE_OFFLINE COSTLINE_DIR="$1" python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import costline
costline.LITELLM_URL = sys.argv[2]; costline.main(["prices", "--refresh"])' "$root/bin" "$2"
}
cat > "$tmp/litellm.json" <<'EOF'
{"sample_spec": "not a model",
 "anthropic/lite-a": {"litellm_provider": "anthropic", "input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06, "input_cost_per_token_above_200k_tokens": 2e-06},
 "lite-b": {"litellm_provider": "anthropic", "input_cost_per_token": 3e-06, "output_cost_per_token": 1.5e-05, "cache_creation_input_token_cost": 4e-06, "cache_read_input_token_cost": 3e-07},
 "gpt-x": {"litellm_provider": "openai", "input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06}}
EOF
out=$(lite "$tmp/costs3" "file://$tmp/litellm.json" 2>&1)
check "prices --refresh fetches the LiteLLM table" grep -q 'LiteLLM community table' <<<"$out"
check "LiteLLM: strips anthropic/ and derives cache prices" grep -qE '^lite-a +1\.000 +1\.250 +2\.000 +0\.100 +5\.000$' <<<"$out"
check "LiteLLM: uses explicit cache prices" grep -qE '^lite-b +3\.000 +4\.000 +6\.000 +0\.300 +15\.000$' <<<"$out"
check "LiteLLM: skips other providers" bash -c '! grep -q gpt-x <<<"$1"' _ "$out"
check "LiteLLM: long context pricing is cached" jq -e '.["lite-a"] | .long_context_threshold == 200000
  and .long_context_multiplier > 1.99 and .long_context_multiplier < 2.01' "$tmp/costs3/prices.cache.json"
out=$(COSTLINE_DIR="$tmp/costs3" $py prices 2>&1)
check "offline run uses the cached table" grep -q '^lite-a ' <<<"$out"
out=$(lite "$tmp/costs4" "file://$tmp/missing.json" 2>&1); rc=$?
check "failed fetch warns and falls back to bundled prices" \
  bash -c '[ "$2" = 0 ] && grep -q "could not refresh prices" <<<"$1" && grep -q "bundled prices.default.json" <<<"$1"' _ "$out" "$rc"

rm -rf "$tmp"
if [ "$fails" = 0 ]; then echo "all tests passed"; else echo "$fails test(s) failed"; exit 1; fi
