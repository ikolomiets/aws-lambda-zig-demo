#!/usr/bin/env bash
set -euo pipefail

analyzer=scripts/analyze_seat_simulator_log.sh
counts='phase=drain phase_index=2 elapsed_ns=500000000 active_eventgoers=0 visits_ended=0 visits_interrupted=0 pending_operations=0 posts=2 gets=1 reservations=1 confirmed=0 abandonments=0 failures=0 missed=0 peak_participants=1 peak_slots=2 peak_pending=1 attempts=3 unresolved=1'

check_complete() {
    local status=$1 reason=$2 output
    output=$(printf 'final status=%s %s stop_reason=%s\n' "$status" "$counts" "$reason" | bash "$analyzer" -)
    [[ "$output" == *"Run: $status ($reason)"* ]]
    [[ "$output" == *"HTTP: 3 attempts (2 POST, 1 GET)"* ]]
}

check_incomplete() {
    local record=$1 status=0 output
    output=$(printf '%s' "$record" | bash "$analyzer" -) || status=$?
    [[ "$status" -eq 1 ]]
    [[ "$output" == *'Run: incomplete (missing complete final summary)'* ]]
}

check_complete completed profile_complete
check_complete completed attempt_limit
check_complete completed unresolved_limit
check_complete failed WriteFailed
check_complete interrupted interrupted
check_incomplete $'final status=completed stop_reason=profile_complete\n'
check_incomplete "final status=completed $counts stop_reason=pr"$'\n'
check_incomplete "final status=failed $counts stop_reason=WriteFail"
check_incomplete "final status=completed $counts stop_reason=profile_complete"
check_incomplete "final status=completed ${counts/posts=2/posts=x} stop_reason=profile_complete"$'\n'
