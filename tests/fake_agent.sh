#!/bin/sh
# Deterministic fake CLI standing in for claude / codex / agy during E2E tests.
# Behavior controlled via FAKE_MODE env var:
#   auto (default): detects role from injected prompt headers (used by tests/run_e2e.lua)
#   code-ok       : writes file from FAKE_WRITE_FILE (relative to cwd) and exits 0
#   code-fail     : prints a repeatable error and exits 1
#   code-quota    : prints Codex quota error and exits 1
#   review-pass   : emits review JSON pass with no findings
#   review-fix    : emits review JSON changes_requested (1 major)
#   triage-rework : emits triage JSON rework
#   triage-spec   : emits triage JSON needs_spec_change
#   triage-pass   : emits triage JSON pass (1 rejected finding)
#   summary-ok    : prints Markdown summary

set -u

tool_name=$(basename "$0")
mode="${FAKE_MODE:-auto}"
prompt="$*"
out_file=""

# Parse minimal flags used by agent.lua so we also assert real flag compatibility!
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then
    out_file="$arg"
  fi
  prev="$arg"
done

case "$mode" in
  auto)
    case "$prompt" in
      *"Implementer"*)
        if printf '%s' "$prompt" | grep -q "/tasks/T1/"; then
          echo "t1-ok" > t1.txt
        elif printf '%s' "$prompt" | grep -q "/tasks/T2/"; then
          echo "t2-ok" > t2.txt
        elif printf '%s' "$prompt" | grep -q "/tasks/T3/"; then
          cat t1.txt t2.txt > t3.txt
        else
          target="${FAKE_WRITE_FILE:-feat.txt}"
          mkdir -p "$(dirname "$target")"
          printf '%s\n' "${FAKE_WRITE_CONTENT:-implemented by $tool_name}" > "$target"
        fi
        if [ "$tool_name" = "codex" ]; then
          echo '{"type":"thread.started","thread_id":"e2e-codex-1"}'
          echo '{"type":"item.completed","item":{"type":"agent_message","text":"DONE"}}'
          echo '{"type":"turn.completed"}'
        elif [ "$tool_name" = "claude" ]; then
          echo '{"type":"result","subtype":"success","is_error":false,"session_id":"e2e-claude-1","result":"DONE"}'
        else
          echo '{"event":"result","result":{"conversation_id":"e2e-agy-1","status":"SUCCESS","response":"DONE"}}'
        fi
        exit 0
        ;;
      *"Independent Reviewer"*)
        if printf '%s' "$prompt" | grep -q "Review task T2 "; then
          json='{"verdict":"changes_requested","summary":"Minor nit","test_coverage_ok":true,"findings":[{"id":"F1","severity":"minor","location":"t2.txt:1","issue":"trailing newline check","suggestion":"optional"}]}'
        else
          json='{"verdict":"pass","summary":"All good","test_coverage_ok":true,"findings":[]}'
        fi
        [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
        if [ "$tool_name" = "codex" ]; then
          echo '{"type":"thread.started","thread_id":"e2e-rev-1"}'
          printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$(printf '%s' "$json" | sed 's/"/\\"/g')"
          echo '{"type":"turn.completed"}'
        else
          printf '%s\n' "$json"
        fi
        exit 0
        ;;
      *"Review Triage"*)
        printf '%s\n' '{"decision":"pass","summary":"Reject minor nit","spec_change_reason":null,"items":[{"finding_id":"F1","action":"reject","reason":"Stylistic only"}]}'
        exit 0
        ;;
      *"Aggregator"*)
        printf '# Acceptance Summary (E2E)\n\nAll 3 tasks merged and verified.\n'
        exit 0
        ;;
      *)
        echo "fake_agent(auto): unknown role" >&2
        exit 2
        ;;
    esac
    ;;
  code-ok)
    target="${FAKE_WRITE_FILE:-feat.txt}"
    content="${FAKE_WRITE_CONTENT:-implemented by $tool_name}"
    mkdir -p "$(dirname "$target")"
    printf '%s\n' "$content" > "$target"
    if [ "$tool_name" = "codex" ]; then
      echo '{"type":"thread.started","thread_id":"fake-codex-thread-1"}'
      echo '{"type":"item.completed","item":{"type":"agent_message","text":"DONE"}}'
      echo '{"type":"turn.completed"}'
    elif [ "$tool_name" = "claude" ]; then
      echo '{"type":"result","subtype":"success","is_error":false,"session_id":"fake-claude-sid-1","result":"DONE"}'
    else
      echo '{"event":"result","result":{"conversation_id":"fake-agy-conv-1","status":"SUCCESS","response":"DONE"}}'
    fi
    exit 0
    ;;
  code-fail)
    echo "FAIL: AssertionError expected 42 got 0 at test.lua:10" >&2
    exit 1
    ;;
  code-quota)
    echo "You've hit your usage limit. Please try again at 2026-12-30 09:00." >&2
    exit 1
    ;;
  review-pass)
    json='{"verdict":"pass","summary":"Looks solid","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    if [ "$tool_name" = "codex" ]; then
      echo '{"type":"thread.started","thread_id":"fake-review-1"}'
      printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$(printf '%s' "$json" | sed 's/"/\\"/g')"
      echo '{"type":"turn.completed"}'
    else
      printf '%s\n' "$json"
    fi
    exit 0
    ;;
  review-fix)
    json='{"verdict":"changes_requested","summary":"Missing edge test","test_coverage_ok":false,"findings":[{"id":"F1","severity":"major","location":"feat.txt:1","issue":"missing boundary check","suggestion":"handle empty input"}]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    exit 0
    ;;
  triage-rework)
    printf '%s\n' '{"decision":"rework","summary":"F1 is valid","spec_change_reason":null,"items":[{"finding_id":"F1","action":"fix","reason":"Handle empty input"}]}'
    exit 0
    ;;
  triage-spec)
    printf '%s\n' '{"decision":"needs_spec_change","summary":"Spec conflict","spec_change_reason":"Empty input contract undefined","items":[{"finding_id":"F1","action":"needs_spec_change","reason":"Clarify spec"}]}'
    exit 0
    ;;
  triage-pass)
    printf '%s\n' '{"decision":"pass","summary":"False positive","spec_change_reason":null,"items":[{"finding_id":"F1","action":"reject","reason":"Out of scope"}]}'
    exit 0
    ;;
  summary-ok)
    printf '# Acceptance Summary\n\nAll tasks passed deterministic verification and independent review.\n'
    exit 0
    ;;
  *)
    echo "unknown FAKE_MODE=$mode" >&2
    exit 2
    ;;
esac
