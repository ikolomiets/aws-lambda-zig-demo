#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: analyze_seat_simulator_log.sh LOG | -\n'
    printf 'Summarize one Seat Reservation simulator run. Use - to read stdin.\n'
}

if [ "$#" -ne 1 ]; then
    usage >&2
    exit 2
fi
case "$1" in
    -h|--help) usage; exit 0 ;;
    -) ;;
    *) exec < "$1" ;;
esac

# A marker attaches to an unterminated last line so awk can detect a torn write.
{ cat && printf '\001\n'; } | LC_ALL=C awk '
# Class tags are JSON strings and can contain spaces, quotes, and equals signs.
function read_fields(record,    key, field, separator) {
    for (key in fields) delete fields[key]
    while (match(record, /^[[:space:]]*[a-z_]+=("[^"\\]*(\\.[^"\\]*)*"|[^"[:space:]][^[:space:]]*)?([[:space:]]+|$)/)) {
        field = substr(record, 1, RLENGTH)
        record = substr(record, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", field)
        sub(/[[:space:]]+$/, "", field)
        separator = index(field, "=")
        fields[substr(field, 1, separator - 1)] = substr(field, separator + 1)
    }
}

function complete_final(    required, count, key, i) {
    if ($NF !~ /^stop_reason=[A-Za-z_][A-Za-z0-9_]*$/) return 0
    if (fields["phase"] !~ /^(startup|preflight|warmup|active|drain)$/) return 0
    count = split("phase_index elapsed_ns active_eventgoers visits_ended visits_interrupted" \
        " pending_operations posts gets reservations confirmed abandonments failures missed" \
        " peak_participants peak_slots peak_pending attempts unresolved", required, " ")
    for (i = 1; i <= count; i++) {
        key = required[i]
        if (fields[key] !~ /^[0-9]+$/) return 0
    }
    if (fields["status"] == "completed") {
        return fields["stop_reason"] ~ /^(profile_complete|unresolved_limit|attempt_limit)$/
    }
    if (fields["status"] == "interrupted") return fields["stop_reason"] == "interrupted"
    # Failed runs use Zig error names, which can vary with the underlying I/O error.
    return fields["status"] == "failed" && fields["stop_reason"] != ""
}

/^startup / { startups++ }

/^preflight / {
    read_fields(substr($0, length($1) + 2))
    preflight = fields["status"]
}

/^initial_(event|inventory) / {
    read_fields(substr($0, length($1) + 2))
    if ($1 == "initial_event") {
        inventory[++inventory_count] = sprintf("  Event %s, hold %s s", fields["event_id"], fields["timeout_seconds"])
    } else {
        inventory[++inventory_count] = sprintf("  %s  %s  %s/%s available",
            fields["event_id"], fields["class"], fields["available"], fields["total"])
    }
}

/^outcome=/ {
    read_fields($0)
    outcome = fields["outcome"]
    detail = fields["code"] fields["reason"]
    label = outcome
    if (detail != "") label = label " (" detail ")"
    if (!(label in outcomes)) outcome_order[++outcome_count] = label
    outcomes[label]++
    visits++
    contentions += fields["contentions"]
    disposition_count = split(fields["dispositions"], dispositions, ",")
    for (i = 1; i <= disposition_count; i++) {
        if (dispositions[i] == "failure") failed_results++
    }
    if (!shortage_line && (outcome == "insufficient_seats" || detail == "insufficient_seats")) {
        shortage_line = NR
        if (has_active) shortage_sample = (counts["elapsed_ns"] - active_start) / 1e9
    }
}

/^(progress|phase|drain|final) / {
    read_fields(substr($0, length($1) + 2))
    if ($1 == "final") {
        finals++
        has_final = complete_final()
        if (!has_final) next
    }
    has_progress = 1
    for (key in counts) delete counts[key]
    for (key in fields) counts[key] = fields[key]
    if ($1 == "phase" && counts["phase"] == "active" && !has_active) {
        has_active = 1
        active_start = counts["elapsed_ns"]
    }
    if ($1 == "drain" && !has_drain) {
        has_drain = 1
        drain_start = counts["elapsed_ns"]
    }
}

END {
    if (startups > 1 || finals > 1) {
        print "Multiple runs found. Supply one simulator run per log."
        exit 1
    }
    if (has_final) printf "Run: %s (%s)\n", counts["status"], counts["stop_reason"]
    else print "Run: incomplete (missing complete final summary)"
    if (preflight != "") printf "Preflight: %s\n", preflight
    if (has_progress) {
        if (!has_final) print "Last recorded counters:"
        printf "Elapsed: %.3f s", counts["elapsed_ns"] / 1e9
        if (has_active && has_drain) printf " | Active: %.3f s", (drain_start - active_start) / 1e9
        if (has_drain) printf " | Drain: %.3f s", (counts["elapsed_ns"] - drain_start) / 1e9
        print ""
        if (has_final) printf "Peaks: %s participants, %s HTTP slots, %s pending operations\n",
            counts["peak_participants"], counts["peak_slots"], counts["peak_pending"]
        printf "HTTP: %.0f attempts (%s POST, %s GET)\n",
            counts["posts"] + counts["gets"], counts["posts"], counts["gets"]
        printf "Reservations: %s held, %s confirmed, %s abandoned\n",
            counts["reservations"], counts["confirmed"], counts["abandonments"]
        printf "Health: %s operational failures, %s unresolved operations, %s missed starts\n",
            counts["failures"], counts["unresolved"], counts["missed"]
    }
    if (inventory_count) {
        print "Starting inventory:"
        for (i = 1; i <= inventory_count; i++) print inventory[i]
    }
    if (visits) {
        printf "Visit records: %d total, %d contentions, %d terminal failure results\n",
            visits, contentions, failed_results
        for (i = 1; i <= outcome_count; i++) {
            label = outcome_order[i]
            printf "  %5d  %s\n", outcomes[label], label
        }
    }
    if (shortage_line) {
        printf "First insufficient-seat outcome: line %d", shortage_line
        if (shortage_sample != "") printf " (preceding sample %.3f s since active start)", shortage_sample
        print ""
    }
    if (has_final && visits + 0 != counts["visits_ended"] + 0) {
        printf "Visit count differs from final summary (%s ended, %d records)\n", counts["visits_ended"], visits
    }
    if (!has_final) exit 1
}
'
