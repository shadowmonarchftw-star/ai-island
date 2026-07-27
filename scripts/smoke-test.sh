#!/bin/bash
# AI Island smoke-test suite. Boots a headless instance on port 43119 with
# sandboxed state/watcher dirs and asserts every core flow end-to-end:
# server, store transitions, permission hold/decide, gemini gating,
# questions, adapters, watchers, liveness, persistence.
#   scripts/smoke-test.sh
# Exit 0 = all green. Safe to run while the real app is running (port 43117).
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
PORT=43119
BASE="http://127.0.0.1:$PORT"
TMP=$(mktemp -d /tmp/island-smoke.XXXXXX)
mkdir -p "$TMP/state" "$TMP/codex/2026/01/01" "$TMP/ag"
PASS=0; FAIL=0
APP_PID=""

say()  { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS+1)); say "  PASS $1"; }
bad()  { FAIL=$((FAIL+1)); say "  FAIL $1 — $2"; }

# assert "name" "python-expr-over-stdin-json" <<< "$json"
assert_json() {
  local name="$1" expr="$2" json="$3"
  if printf '%s' "$json" | /usr/bin/python3 -c "
import json,sys
d=json.load(sys.stdin)
sys.exit(0 if ($expr) else 1)" 2>/dev/null; then ok "$name"; else bad "$name" "expr failed: $expr | got: $(printf '%s' "$json" | head -c 200)"; fi
}

post() { curl -s -m 5 -X POST "$BASE/event" -H 'Content-Type: application/json' -d "$1"; }
sessions() { curl -s -m 5 "$BASE/sessions"; }
sess() { sessions | /usr/bin/python3 -c "
import json,sys
d=[s for s in json.load(sys.stdin) if s['session_id']=='$1']
print(json.dumps(d[0] if d else {}))"; }
pending_id() { sessions | /usr/bin/python3 -c "
import json,sys
for s in json.load(sys.stdin):
    if s.get('pending'): print(s['pending']['request_id']); break"; }
decide() { curl -s -m 5 -X POST "$BASE/decide" -d "{\"request_id\":\"$1\",\"decision\":\"$2\",\"reason\":\"${3:-}\"}" > /dev/null; }

launch() {
  # Evict any stale occupant of the test port (a previous aborted run) —
  # otherwise our fresh instance self-quits and tests run against old code.
  lsof -ti tcp:$PORT 2>/dev/null | xargs kill 2>/dev/null
  sleep 0.5
  env ISLAND_PORT=$PORT ISLAND_HEADLESS=1 ISLAND_STATE_DIR="$TMP/state" \
      ISLAND_CODEX_DIR="$TMP/codex" ISLAND_ANTIGRAVITY_DIR="$TMP/ag" \
      ISLAND_LIVENESS_FAST=1 ISLAND_CODEX_STALL_SECS=3 \
      "$REPO/.build/debug/AIIsland" > "$TMP/app.log" 2>&1 &
  APP_PID=$!
  for _ in $(seq 1 40); do
    curl -s -m 1 "$BASE/health" > /dev/null 2>&1 && return 0
    sleep 0.25
  done
  say "FATAL: instance did not come up"; cat "$TMP/app.log"; exit 2
}

cleanup() { [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

say "==> Building"
(cd "$REPO" && swift build > /dev/null) || { say "build failed"; exit 2; }
say "==> Launching headless instance on :$PORT"
launch

say "== Server + store =="
assert_json "T01 health" "d['ok']==True" "$(curl -s $BASE/health)"

post '{"agent":"claude-code","session_id":"s1","event_type":"session_start","cwd":"/tmp/proj-one"}' > /dev/null
assert_json "T02 session_start → idle" "d['status']=='idle' and d['label']=='proj-one'" "$(sess s1)"

post '{"agent":"claude-code","session_id":"s1","event_type":"tool_start","tool_name":"Bash","tool_input_summary":"npm test"}' > /dev/null
assert_json "T03 tool_start → working + activity" "d['status']=='working' and d['activity']=='Running: npm test'" "$(sess s1)"

post '{"agent":"claude-code","session_id":"s1","event_type":"notification","user_prompt":"do the thing","tasks":[{"subject":"a","status":"done"},{"subject":"b","status":"in_progress"},{"subject":"c","status":"open"}]}' > /dev/null
assert_json "T04 prompt + tasks stored" "d['user_prompt']=='do the thing' and len(d['tasks'])==3" "$(sess s1)"

post '{"agent":"claude-code","session_id":"s1","event_type":"notification","status":"done","assistant_reply":"finished"}' > /dev/null
assert_json "T05 done + reply" "d['status']=='done' and d['assistant_reply']=='finished'" "$(sess s1)"

( post '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"rm -rf build"}' > "$TMP/t06.out" ) &
J=$!
sleep 1
RID=$(pending_id)
[ -n "$RID" ] && ok "T06a permission held" || bad "T06a permission held" "no pending"
decide "$RID" allow
wait "$J" 2>/dev/null
assert_json "T06b allow delivered" "d['decision']=='allow'" "$(cat "$TMP/t06.out")"

# allow_always rides the same held-connection path; the adapter turns it into
# a permissionUpdates rule. The island only has to relay the decision verbatim.
( post '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"git clone x","always_rule":"Bash(git clone:*)"}' > "$TMP/t06c.out" ) &
J=$!
sleep 1
decide "$(pending_id)" allow_always
wait "$J" 2>/dev/null
assert_json "T06c allow_always delivered" "d['decision']=='allow_always'" "$(cat "$TMP/t06c.out")"

( post '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"git push"}' > "$TMP/t07.out" ) &
J=$!
sleep 1
decide "$(pending_id)" deny "use pnpm instead"
wait "$J" 2>/dev/null
assert_json "T07 deny + custom reason" "d['decision']=='deny' and d['reason']=='use pnpm instead'" "$(cat "$TMP/t07.out")"

post '{"agent":"gemini","session_id":"g1","event_type":"session_start","cwd":"/tmp/gem"}' > /dev/null
( post '{"agent":"gemini","session_id":"g1","event_type":"tool_start","tool_name":"run_shell_command","tool_input_summary":"make deploy"}' > "$TMP/t08.out" ) &
J=$!
sleep 1
RID=$(pending_id)
[ -n "$RID" ] && ok "T08a gemini gating promotes" || bad "T08a gemini gating promotes" "no pending"
decide "$RID" deny "nope"
wait "$J" 2>/dev/null
assert_json "T08b gated deny" "d['decision']=='deny'" "$(cat "$TMP/t08.out")"
assert_json "T09 gemini read passthrough" "d['decision']=='none'" \
  "$(post '{"agent":"gemini","session_id":"g1","event_type":"tool_start","tool_name":"read_file","tool_input_summary":"a.ts"}')"

( post '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"AskUserQuestion","tool_input_summary":"Pick a db","question_options":["Postgres","SQLite"]}' > "$TMP/t10.out" ) &
J=$!
sleep 1
Q=$(sessions | /usr/bin/python3 -c "
import json,sys
for s in json.load(sys.stdin):
    p=s.get('pending')
    if p: print(json.dumps(p)); break")
assert_json "T10a question options surface" "d.get('summary')=='Pick a db'" "$Q"
decide "$(pending_id)" deny "The user answered: SQLite"
wait "$J" 2>/dev/null
assert_json "T10b answer rides reason" "d['reason']=='The user answered: SQLite'" "$(cat "$TMP/t10.out")"

curl -s -m 1 -X POST "$BASE/event" -d '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"x"}' > /dev/null 2>&1
sleep 2
assert_json "T11 disconnect clears pending" "d.get('pending') is None" "$(sess s1)"

# Answered in the agent's own prompt: the session moves on while we still hold
# the request. The card must clear and the hook must get NO decision.
( post '{"agent":"claude-code","session_id":"s1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"npm run deploy"}' > "$TMP/t11b.out" ) &
J=$!
sleep 1
[ -n "$(pending_id)" ] && ok "T11b request held" || bad "T11b request held" "no pending"
post '{"agent":"claude-code","session_id":"s1","event_type":"tool_end","tool_name":"Bash"}' > /dev/null
wait "$J" 2>/dev/null
assert_json "T11c stale card released with no decision" "d['decision']=='none'" "$(cat "$TMP/t11b.out")"
assert_json "T11d stale card gone from board" "d.get('pending') is None and d['status']=='working'" "$(sess s1)"

post '{"agent":"gemini","session_id":"g1","event_type":"session_end"}' > /dev/null
assert_json "T12 session_end removes" "d=={}" "$(sess g1)"

say "== Watchers =="
cat > "$TMP/codex/2026/01/01/rollout-2026-01-01T00-00-00-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:00:00Z","type":"session_meta","payload":{"cwd":"/tmp/cx-proj","originator":"Codex Desktop"}}
{"timestamp":"2026-01-01T00:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"fix the tests"}]}}
{"timestamp":"2026-01-01T00:00:02Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Tests green."}}
EOF
sleep 4
assert_json "T13 codex watcher" "d.get('user_prompt')=='fix the tests' and d.get('origin')=='codex-desktop' and d.get('status')=='done'" \
  "$(sess aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee)"

# Codex approval stall: tool call with no output → waiting nudge; output clears it.
cat >> "$TMP/codex/2026/01/01/rollout-2026-01-01T00-00-00-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:01:00Z","type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\"cmd\":\"rm -rf x\"}"}}
EOF
sleep 8
assert_json "T13b codex stall nudge" "d.get('status')=='waiting' and 'approval in Codex' in (d.get('activity') or '')" \
  "$(sess aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee)"
# The tool name is the only detail available — Codex Desktop records nothing
# about the approval itself — so the nudge must carry it.
assert_json "T13b2 nudge names the pending tool" "'shell' in (d.get('activity') or '')" \
  "$(sess aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee)"
cat >> "$TMP/codex/2026/01/01/rollout-2026-01-01T00-00-00-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:01:20Z","type":"response_item","payload":{"type":"function_call_output"}}
EOF
sleep 4
assert_json "T13c stall clears on output" "d.get('status')=='working'" \
  "$(sess aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee)"

AG="$TMP/ag/convo-smoke-1"
mkdir -p "$AG/.system_generated/logs"
printf '%s\n' '{"step_index":0,"type":"USER_INPUT","status":"DONE","created_at":"2026-01-01T00:00:00Z","content":"<USER_REQUEST>\nbuild the widget\n</USER_REQUEST>"}' > "$AG/.system_generated/logs/transcript.jsonl"
printf -- '- [x] step one\n- [ ] step two\n' > "$AG/task.md"
printf '{"summary":"Widget build task"}\n' > "$AG/task.md.metadata.json"
sleep 4
assert_json "T14 antigravity watcher" "d.get('user_prompt')=='build the widget' and d.get('title')=='Widget build task' and len(d.get('tasks',[]))==2" \
  "$(sess convo-smoke-1)"

say "== Adapters =="
A="$REPO/adapters"
( printf '%s' '{"session_id":"ad1","hook_event_name":"PermissionRequest","cwd":"/tmp/ad","tool_name":"Bash","tool_input":{"command":"ls"}}' \
  | env -u CLAUDE_CODE_ENTRYPOINT ISLAND_PORT=$PORT "$A/adapter-claude.sh" > "$TMP/a1.out" ) &
J=$!
sleep 1.2; decide "$(pending_id)" allow; wait "$J" 2>/dev/null
assert_json "T15 claude decision shape" "d['hookSpecificOutput']['decision']['behavior']=='allow'" "$(cat "$TMP/a1.out")"

( printf '%s' '{"session_id":"ad1","hook_event_name":"PreToolUse","cwd":"/tmp/ad","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which?","options":[{"label":"A"},{"label":"B"}]}]}}' \
  | env -u CLAUDE_CODE_ENTRYPOINT ISLAND_PORT=$PORT "$A/adapter-claude.sh" > "$TMP/a2.out" ) &
J=$!
sleep 1.2; decide "$(pending_id)" deny "The user answered: B"; wait "$J" 2>/dev/null
assert_json "T16 question answer shape" "d['hookSpecificOutput']['permissionDecision']=='deny' and 'answered: B' in d['hookSpecificOutput']['permissionDecisionReason']" "$(cat "$TMP/a2.out")"

( printf '%s' '{"session_id":"ad2","hook_event_name":"PermissionRequest","cwd":"/tmp/ad","tool_name":"shell","tool_input":{"command":["rm","-rf","x"]}}' \
  | env -u CLAUDE_CODE_ENTRYPOINT ISLAND_PORT=$PORT "$A/adapter-codex.sh" > "$TMP/a3.out" ) &
J=$!
sleep 1.2; decide "$(pending_id)" deny "too risky"; wait "$J" 2>/dev/null
assert_json "T17 codex deny message" "d['hookSpecificOutput']['decision']['message']=='too risky'" "$(cat "$TMP/a3.out")"

( printf '%s' '{"session_id":"ad3","hook_event_name":"BeforeTool","cwd":"/tmp/ad","tool_name":"run_shell_command","tool_input":{"command":"make"}}' \
  | env -u CLAUDE_CODE_ENTRYPOINT ISLAND_PORT=$PORT "$A/adapter-gemini.sh" > "$TMP/a4.out" ) &
J=$!
sleep 1.2; decide "$(pending_id)" allow; wait "$J" 2>/dev/null
assert_json "T18 gemini allow shape" "d['decision']=='allow'" "$(cat "$TMP/a4.out")"

OUT=$(printf 'not json' | ISLAND_PORT=$PORT "$A/adapter-claude.sh"; echo "rc=$?")
[ "$OUT" = "rc=0" ] && ok "T19 bad payload: silent, exit 0" || bad "T19 bad payload" "got: $OUT"

OUT=$(printf '%s' '{"session_id":"skipme","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{}}' | AI_ISLAND_SKIP=1 ISLAND_PORT=$PORT "$A/adapter-claude.sh")
S=$(sess skipme)
{ [ -z "$OUT" ] && [ "$S" = "{}" ]; } && ok "T20 AI_ISLAND_SKIP honored" || bad "T20 AI_ISLAND_SKIP" "out=$OUT sess=$S"

say "== Liveness + persistence =="
sleep 300 & DUMMY=$!
post "{\"agent\":\"claude-code\",\"session_id\":\"live1\",\"event_type\":\"session_start\",\"cwd\":\"/tmp/l\",\"agent_pid\":$DUMMY}" > /dev/null
kill $DUMMY 2>/dev/null
GONE=0
for _ in $(seq 1 12); do sleep 1; [ "$(sess live1)" = "{}" ] && { GONE=1; break; }; done
[ "$GONE" = "1" ] && ok "T21 liveness evicts dead pid" || bad "T21 liveness" "session still present"

post '{"agent":"claude-code","session_id":"keep1","event_type":"session_start","cwd":"/tmp/keeper","user_prompt":"remember me"}' > /dev/null
sleep 4   # debounced save
kill "$APP_PID" 2>/dev/null; wait "$APP_PID" 2>/dev/null
launch
assert_json "T22 persistence across restart" "d.get('user_prompt')=='remember me'" "$(sess keep1)"

# A finished session with no live process is retired after the finished TTL
# (12s in fast mode) even though nothing proves its host app is gone — the
# case where done desktop-app cards used to linger for up to 48h.
post '{"agent":"codex","session_id":"old1","event_type":"notification","cwd":"/tmp/old","status":"done","origin":"codex-desktop"}' > /dev/null
# A working session must never be aged out, however long it sits.
post '{"agent":"claude-code","session_id":"busy1","event_type":"tool_start","cwd":"/tmp/busy","tool_name":"Bash"}' > /dev/null
GONE=0
for _ in $(seq 1 18); do sleep 1; [ "$(sess old1)" = "{}" ] && { GONE=1; break; }; done
[ "$GONE" = "1" ] && ok "T22b finished session ages out" || bad "T22b age-out" "old1 still present"
assert_json "T22c working session never ages out" "d.get('status')=='working'" "$(sess busy1)"

# Model reported by an agent surfaces on the session, prettified.
post '{"agent":"codex","session_id":"mdl1","event_type":"notification","cwd":"/tmp/m","status":"working","model":"gpt-5.5"}' > /dev/null
assert_json "T22d model shown, prettified" "d.get('model')=='GPT-5.5'" "$(sess mdl1)"

say "== Process discovery =="
# Discovery reads host process state, so it is exercised through the dump mode
# rather than the sandboxed instance. A stub named like an agent, on a real
# tty, proves classification + lsof cwd resolution end to end.
mkdir -p "$TMP/fakebin"
printf '#!/bin/sh\nsleep 60\n' > "$TMP/fakebin/gemini"
chmod +x "$TMP/fakebin/gemini"
( cd "$TMP" && script -q /dev/null "$TMP/fakebin/gemini" >/dev/null 2>&1 & )
sleep 2
DUMP=$(ISLAND_DISCOVERY_DUMP=1 "$REPO/.build/debug/AIIsland" 2>/dev/null)
DUMP_RC=$?
[ "$DUMP_RC" = "0" ] && ok "T23 discovery dump exits clean" \
  || bad "T23 discovery dump exits clean" "exit $DUMP_RC"
printf '%s' "$DUMP" | grep -q "^gemini	pid=" \
  && ok "T24 finds tty-attached agent process" \
  || bad "T24 finds tty-attached agent process" "not in dump: $(printf '%s' "$DUMP" | head -c 200)"
RTMP=$(cd "$TMP" && pwd -P)   # /tmp is a symlink; lsof reports the real path
printf '%s' "$DUMP" | grep -q "cwd=$RTMP" \
  && ok "T25 resolves process cwd via lsof" \
  || bad "T25 resolves process cwd via lsof" "cwd=$RTMP not in dump"
pkill -f "$TMP/fakebin/gemini" 2>/dev/null
sleep 2
printf '%s' "$(ISLAND_DISCOVERY_DUMP=1 "$REPO/.build/debug/AIIsland" 2>/dev/null)" | grep -q "cwd=$RTMP" \
  && bad "T26 dead process leaves discovery" "still listed" \
  || ok "T26 dead process leaves discovery"

say ""
say "==> $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
