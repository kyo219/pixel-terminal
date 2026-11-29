#!/bin/bash
# MOCK hook events for demoing the office without Claude Code.
# Run it inside a Pixel Terminal tab (it uses that tab's PIXELTERM_SOCK / PIXELTERM_PANE),
# or pass them explicitly:  PIXELTERM_SOCK=… PIXELTERM_PANE=… scripts/mock-events.sh <scenario>
#
# Scenarios:
#   demo [name]      one fake session walking through every state (default)
#   start|prompt|bash|read|edit|approve|input|done|error|end [session] [cwd]   single events
#   subagents [name] a session delegating to two subagents
#
# Events go through the real pixel-hook helper and the app's socket. For demo/subagents the fake
# "claude pid" is this script's own pid, so the session also ends when the script exits (this
# exercises process-exit detection). Single events use MOCK_PID (default 0 = no process to watch).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="${PIXEL_HOOK:-}"
for c in "$HOOK" "$HOME/Library/Application Support/PixelTerminal/bin/pixel-hook" "$ROOT/.build/release/pixel-hook" "$ROOT/.build/debug/pixel-hook"; do
  [ -n "$c" ] && [ -x "$c" ] && HOOK="$c" && break
done
[ -x "$HOOK" ] || { echo "pixel-hook not found (build first)" >&2; exit 1; }
[ -n "${PIXELTERM_SOCK:-}" ] && [ -n "${PIXELTERM_PANE:-}" ] || { echo "run inside a Pixel Terminal tab (PIXELTERM_SOCK/PANE unset)" >&2; exit 1; }
export PIXELTERM_HOOK_PID=$$
case "${1:-demo}" in demo|subagents) ;; *) export PIXELTERM_HOOK_PID="${MOCK_PID:-0}" ;; esac
STEP="${STEP:-2}"

send() {  # send <session> <cwd> <event> [extra json fields]
  local extra="${4:-}"
  printf '{"session_id":"%s","cwd":"%s","hook_event_name":"%s","transcript_path":"/dev/null","permission_mode":"default"%s}' \
    "$1" "$2" "$3" "${extra:+,$extra}" | "$HOOK"
  echo "[mock] $1 $3 ${extra}"
}

single() {  # single <kind> <session> <cwd>
  local s="$2" d="$3"
  case "$1" in
    start)   send "$s" "$d" SessionStart '"source":"startup"' ;;
    prompt)  send "$s" "$d" UserPromptSubmit '"prompt":"(mock)"' ;;
    bash)    send "$s" "$d" PreToolUse '"tool_name":"Bash","tool_use_id":"mock-bash","tool_input":{"command":"npm test","description":"Run tests"}' ;;
    read)    send "$s" "$d" PreToolUse '"tool_name":"Read","tool_use_id":"mock-read","tool_input":{"file_path":"'"$d"'/README.md"}' ;;
    edit)    send "$s" "$d" PreToolUse '"tool_name":"Edit","tool_use_id":"mock-edit","tool_input":{"file_path":"'"$d"'/main.swift"}' ;;
    approve) send "$s" "$d" PermissionRequest '"tool_name":"Bash","tool_input":{"command":"rm -rf build"}' ;;
    input)   send "$s" "$d" Notification '"notification_type":"idle_prompt","message":"Claude is waiting for your input"' ;;
    done)    send "$s" "$d" Stop '"stop_hook_active":false' ;;
    error)   send "$s" "$d" StopFailure '"error":"rate_limit"' ;;
    end)     send "$s" "$d" SessionEnd '"reason":"prompt_input_exit"' ;;
    *) echo "unknown event $1" >&2; exit 1 ;;
  esac
}

scenario="${1:-demo}"
case "$scenario" in
  demo)
    n="${2:-mock-$$}"; d="/tmp/${3:-demo-project}"; s="$n"
    single start "$s" "$d"; sleep "$STEP"
    single prompt "$s" "$d"; sleep "$STEP"
    single read "$s" "$d"; sleep "$STEP"
    send "$s" "$d" PostToolUse '"tool_name":"Read","tool_use_id":"mock-read"'; sleep 1
    single edit "$s" "$d"; sleep "$STEP"
    send "$s" "$d" PostToolUse '"tool_name":"Edit","tool_use_id":"mock-edit"'; sleep 1
    single bash "$s" "$d"; single approve "$s" "$d"; sleep "$((STEP * 2))"
    send "$s" "$d" PostToolUse '"tool_name":"Bash","tool_use_id":"mock-bash"'; sleep 1
    single done "$s" "$d"; sleep "$STEP"
    single input "$s" "$d"; sleep "$STEP"
    single prompt "$s" "$d"; sleep 1; single error "$s" "$d"; sleep "$STEP"
    single end "$s" "$d"
    ;;
  subagents)
    s="${2:-mock-sub-$$}"; d="/tmp/${3:-team-project}"
    single start "$s" "$d"; single prompt "$s" "$d"; sleep 1
    send "$s" "$d" PreToolUse '"tool_name":"Agent","tool_use_id":"mock-agent-1","tool_input":{"description":"Survey the code","subagent_type":"Explore"}'
    send "$s" "$d" PreToolUse '"tool_name":"Agent","tool_use_id":"mock-agent-2","tool_input":{"description":"Write the tests","subagent_type":"general-purpose"}'
    sleep 1
    send "$s" "$d" SubagentStart '"agent_id":"mock-a1","agent_type":"Explore"'
    send "$s" "$d" SubagentStart '"agent_id":"mock-a2","agent_type":"general-purpose"'
    sleep 1
    send "$s" "$d" PreToolUse '"agent_id":"mock-a1","agent_type":"Explore","tool_name":"Grep","tool_use_id":"mock-g1","tool_input":{"pattern":"TODO"}'
    send "$s" "$d" PreToolUse '"agent_id":"mock-a2","agent_type":"general-purpose","tool_name":"Write","tool_use_id":"mock-w1","tool_input":{"file_path":"'"$d"'/Tests.swift"}'
    sleep "$((STEP * 2))"
    send "$s" "$d" PostToolUse '"agent_id":"mock-a1","agent_type":"Explore","tool_name":"Grep","tool_use_id":"mock-g1"'
    send "$s" "$d" SubagentStop '"agent_id":"mock-a1","agent_type":"Explore"'
    send "$s" "$d" PostToolUse '"tool_name":"Agent","tool_use_id":"mock-agent-1"'
    sleep "$((STEP * 2))"
    send "$s" "$d" PostToolUse '"agent_id":"mock-a2","agent_type":"general-purpose","tool_name":"Write","tool_use_id":"mock-w1"'
    send "$s" "$d" SubagentStop '"agent_id":"mock-a2","agent_type":"general-purpose"'
    send "$s" "$d" PostToolUse '"tool_name":"Agent","tool_use_id":"mock-agent-2"'
    sleep 1; single done "$s" "$d"
    ;;
  *)
    single "$scenario" "${2:-mock-$$}" "${3:-/tmp/demo-project}"
    ;;
esac
