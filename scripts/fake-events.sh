#!/bin/bash
# Synthetic event generator for developing the UI without live agents.
# Usage:
#   scripts/fake-events.sh demo      # three sessions doing things
#   scripts/fake-events.sh perm      # one blocking permission request (prints decision when resolved)
#   scripts/fake-events.sh clear     # end all demo sessions
set -u
PORT="${ISLAND_PORT:-43117}"
URL="http://127.0.0.1:${PORT}/event"

post() {
  curl -s -X POST "$URL" -H 'Content-Type: application/json' -d "$1"
  echo
}

now() { date -u +%FT%TZ; }

case "${1:-demo}" in
  demo)
    post '{"agent":"claude-code","session_id":"fake-cc-1","event_type":"session_start","cwd":"/Users/me/dev/billing-api","session_title":"Fix invoice rounding bug","timestamp":"'"$(now)"'"}'
    post '{"agent":"claude-code","session_id":"fake-cc-1","event_type":"notification","user_prompt":"fix the rounding bug in invoice totals and add a regression test","timestamp":"'"$(now)"'"}'
    post '{"agent":"claude-code","session_id":"fake-cc-1","event_type":"tool_start","tool_name":"Bash","tool_input_summary":"npm test","cwd":"/Users/me/dev/billing-api","timestamp":"'"$(now)"'"}'
    post '{"agent":"claude-code","session_id":"fake-cc-1","event_type":"notification","tasks":[{"subject":"Reproduce rounding bug","status":"done"},{"subject":"Fix banker-rounding in totals","status":"in_progress"},{"subject":"Add regression test","status":"open"}],"timestamp":"'"$(now)"'"}'
    post '{"agent":"gemini","session_id":"fake-gm-1","event_type":"session_start","cwd":"/Users/me/dev/web-frontend","timestamp":"'"$(now)"'"}'
    post '{"agent":"gemini","session_id":"fake-gm-1","event_type":"notification","user_prompt":"why does the navbar flicker on route change?","timestamp":"'"$(now)"'"}'
    post '{"agent":"gemini","session_id":"fake-gm-1","event_type":"tool_start","tool_name":"read_file","tool_input_summary":"src/App.tsx","cwd":"/Users/me/dev/web-frontend","timestamp":"'"$(now)"'"}'
    post '{"agent":"codex","session_id":"fake-cx-1","event_type":"session_start","cwd":"/Users/me/dev/data-pipeline","timestamp":"'"$(now)"'"}'
    post '{"agent":"codex","session_id":"fake-cx-1","event_type":"notification","user_prompt":"run the install hooks dry run","timestamp":"'"$(now)"'"}'
    post '{"agent":"codex","session_id":"fake-cx-1","event_type":"notification","status":"done","assistant_reply":"Dry run passed. 16 hook entries would be added across 3 configs; nothing was written.","timestamp":"'"$(now)"'"}'
    ;;
  perm)
    echo "Blocking until you click Allow/Deny in the panel (or POST /decide)..."
    post '{"agent":"claude-code","session_id":"fake-cc-1","event_type":"permission_request","tool_name":"Bash","tool_input_summary":"rm -rf build/ && npm run deploy","cwd":"/Users/me/dev/billing-api","timestamp":"'"$(now)"'"}'
    ;;
  gemini-gated)
    echo "Gemini tool_start on run_shell_command should be promoted to a blocking permission request..."
    post '{"agent":"gemini","session_id":"fake-gm-1","event_type":"tool_start","tool_name":"run_shell_command","tool_input_summary":"git push origin main","cwd":"/Users/me/dev/web-frontend","timestamp":"'"$(now)"'"}'
    ;;
  clear)
    for s in '"claude-code","session_id":"fake-cc-1"' '"gemini","session_id":"fake-gm-1"' '"codex","session_id":"fake-cx-1"'; do
      post '{"agent":'"$s"',"event_type":"session_end","timestamp":"'"$(now)"'"}'
    done
    ;;
  *)
    echo "usage: $0 demo|perm|gemini-gated|clear" >&2
    exit 1
    ;;
esac
