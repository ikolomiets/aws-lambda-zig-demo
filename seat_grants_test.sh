#!/usr/bin/env bash
set +x
set -euo pipefail

fail() { printf 'seat grants test: %s\n' "$1" >&2; exit 1; }

if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    cat <<'USAGE'
Usage: ./seat_grants_test.sh [--api-url HTTPS_ORIGIN]

Export PASETO_PRIVATE_KEY for the deployed development stack. The API origin
defaults to OPERATIONS_API_URL. Build the signer with zig build build-paseto.

Creates a new Event with two general seats and places a five-minute hold on
one seat using a reservation-scoped token. Checks that malformed grants, Event
mismatches, and disallowed commands are rejected. Prints the reservation JSON
when all checks pass.
USAGE
    exit 0
fi

api_url="${OPERATIONS_API_URL:-}"
if [ "$#" -ne 0 ]; then
    [ "$#" -eq 2 ] && [ "$1" = --api-url ] || fail 'expected --api-url HTTPS_ORIGIN or --help'
    api_url="$2"
fi
https_origin='^https://(\[[a-fA-F0-9:.]+\]|[a-zA-Z0-9.-]+)(:[0-9]+)?/?$'
[[ "$api_url" =~ $https_origin ]] || fail 'supply an HTTPS origin via --api-url or OPERATIONS_API_URL'
operations_url="${api_url%/}/operations"

signing_key="${PASETO_PRIVATE_KEY:-}"
[ -n "$signing_key" ] || fail 'export PASETO_PRIVATE_KEY for the deployed public key'
unset PASETO_PRIVATE_KEY
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
paseto="$script_dir/zig-out/bin/paseto"
[ -x "$paseto" ] || fail 'build the host signer with zig build build-paseto'
for tool in curl jq uuidgen; do
    command -v "$tool" >/dev/null || fail "missing required command: $tool"
done

new_uuid() { uuidgen | tr '[:upper:]' '[:lower:]'; }

issue_token() {
    local token
    token="$(PASETO_PRIVATE_KEY="$signing_key" "$paseto" issue \
        --subject "$tenant" --ttl-seconds 300 "$@")" || fail 'could not issue PASETO'
    [[ "$token" =~ ^v4\.public\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?$ ]] || fail 'invalid PASETO output'
    printf '%s\n' "$token"
}

http_operation() {
    local method="$1" url="$2" token="$3" id="$4" response status
    shift 4
    # Pass the bearer header through stdin, keeping it out of curl arguments.
    response="$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
        curl --disable --config - --silent --show-error --globoff --proto '=https' \
            --connect-timeout 5 --max-time 10 --max-filesize 65536 --write-out '\n%{http_code}' \
            --request "$method" "$@" --url "$url")" || fail "$method failed for Operation $id"
    status="${response##*$'\n'}"
    [[ "$response" == *$'\n'* && "$status" =~ ^[0-9]{3}$ ]] ||
        fail "invalid HTTP status for Operation $id"
    [ "$status" = 200 ] || fail "$method returned HTTP $status for Operation $id"
    printf '%s' "${response%$'\n'*}" | jq -cse --arg id "$id" --arg tenant "$tenant" '
        select(length == 1) | .[0] |
        select(type == "object" and .id == $id and .tenant == $tenant and
            .name == "SeatReservation" and (.state == "SUBMITTED" or .state == "COMPLETED"))
    ' 2>/dev/null || fail "invalid Operation response for $id"
}

submit_and_wait() {
    local id="$1" token="$2" body="$3" request operation deadline
    request="$(jq -cn --arg id "$id" --argjson body "$body" \
        '{id:$id,name:"SeatReservation",body:$body}')" || return 1
    operation="$(http_operation POST "$operations_url" "$token" "$id" \
        --header 'Content-Type: application/json' --data-binary "$request")" || return 1
    deadline=$((SECONDS + 120))
    while ! jq -e '.state == "COMPLETED"' >/dev/null <<< "$operation"; do
        (( SECONDS < deadline )) || fail "timed out waiting for Operation $id"
        sleep 1 || return 1
        operation="$(http_operation GET "$operations_url/$id" "$token" "$id")" || return 1
    done
    printf '%s\n' "$operation"
}

expect_success() {
    local id="$1" operation="$2" code
    if ! jq -e '.result.type == "SUCCESS"' >/dev/null 2>&1 <<< "$operation"; then
        code="$(jq -r '.result.payload.code' 2>/dev/null <<< "$operation")" || code=unknown
        [[ "$code" =~ ^[a-z_]{1,40}$ && "$code" != null ]] || code=unknown
        fail "Operation $id completed with failure code $code"
    fi
}

expect_grant_rejection() {
    local label="$1" token="$2" body="$3" id operation
    id="$(new_uuid)" || fail 'could not generate rejection test Operation UUID'
    printf 'Checking %s (Operation %s)\n' "$label" "$id" >&2
    operation="$(submit_and_wait "$id" "$token" "$body")"
    jq -e '.result == {type:"FAILURE",payload:{code:"invalid_request"}}' \
        >/dev/null <<< "$operation" || fail "expected invalid_request for $label (Operation $id)"
    printf 'Rejected %s with invalid_request\n' "$label" >&2
}

event_id="$(new_uuid)" || fail 'could not generate Event UUID'
tenant="seat-grants-test-$event_id"
owner_token="$(issue_token)"
printf 'Creating Event %s\n' "$event_id" >&2
created="$(submit_and_wait "$event_id" "$owner_token" \
    '{"command":"create_event","classes":{"general":2},"timeout_seconds":300}')"
expect_success "$event_id" "$created"
jq -e --arg event_id "$event_id" '.result.payload == {event_id:$event_id}' \
    >/dev/null <<< "$created" || fail "invalid creation Result for Event $event_id"
unset owner_token

grant="$(jq -cn --arg event_id "$event_id" \
    '{SeatReservation:{command:"reserve_seat",event_id:$event_id}}')"
reservation_token="$(issue_token --processor-grants "$grant")"
reservation_operation_id="$(new_uuid)" || fail 'could not generate reservation Operation UUID'
reserve_body="$(jq -cn --arg event_id "$event_id" \
    '{command:"reserve_seats",event_id:$event_id,class:"general",quantity:1}')"
printf 'Reserving one seat on Event %s (Operation %s)\n' "$event_id" "$reservation_operation_id" >&2
reserved="$(submit_and_wait "$reservation_operation_id" "$reservation_token" "$reserve_body")"
expect_success "$reservation_operation_id" "$reserved"
reservation="$(jq -ce --arg event_id "$event_id" '
    . as $operation | .result.payload |
    select(.event_id == $event_id and .class == "general" and .quantity == 1 and
        (.reservation_id | type == "string" and test("^[1-9][0-9]{0,38}$"))) |
    {event_id,class,quantity,reservation_id,operation_id:$operation.id}
' 2>/dev/null <<< "$reserved")" || fail "invalid reservation Result for Operation $reservation_operation_id"

check_body="$(jq -cn --arg event_id "$event_id" '{command:"check_seats",event_id:$event_id}')"
expect_grant_rejection 'command outside the grant (check_seats)' "$reservation_token" "$check_body"
unset reservation_token

# Use a distinct canonical UUID in the grant while reserving on the ready Event.
wrong_event_grant="$(jq -c --arg other_id "$reservation_operation_id" \
    '.SeatReservation.event_id = $other_id' <<< "$grant")"
wrong_event_token="$(issue_token --processor-grants "$wrong_event_grant")"
expect_grant_rejection 'grant for a different Event' "$wrong_event_token" "$reserve_body"
unset wrong_event_token

malformed_grant="$(jq -c '.SeatReservation' <<< "$grant")"
malformed_token="$(issue_token --processor-grants "$malformed_grant")"
unset signing_key
expect_grant_rejection 'malformed grant (missing SeatReservation key)' "$malformed_token" "$reserve_body"

printf '%s\n' "$reservation"
