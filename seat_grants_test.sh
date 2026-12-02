#!/usr/bin/env bash
set +x
set -euo pipefail

fail() { printf 'seat grants test: %s\n' "$1" >&2; exit 1; }

if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    cat <<'USAGE'
Usage: ./seat_grants_test.sh [--api-url HTTPS_ORIGIN]

Export PASETO_PRIVATE_KEY and PASETO_PUBLIC_KEY for the deployed development
stack. The API origin defaults to OPERATIONS_API_URL. Build the PASETO CLI with
zig build build-paseto. The stack must expose /auth/paseto/exchange.

Tests exchanging an unrestricted token with inherited and shorter expirations,
and checks that equal expiration and a restricted source token are rejected.
Creates a new Event with two general seats, reads its details, and places a
five-minute hold on one seat using the exchanged token for both commands.
Checks that malformed grants, Event mismatches, and disallowed commands are
rejected. Prints the reservation JSON when all checks pass.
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
exchange_url="${api_url%/}/auth/paseto/exchange"

signing_key="${PASETO_PRIVATE_KEY:-}"
[ -n "$signing_key" ] || fail 'export PASETO_PRIVATE_KEY for the deployed public key'
unset PASETO_PRIVATE_KEY
[ -n "${PASETO_PUBLIC_KEY:-}" ] || fail 'export PASETO_PUBLIC_KEY to verify the exchanged tokens'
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

http_request() {
    local method="$1" url="$2" token="$3" expected_status="$4" label="$5" response status
    shift 5
    # Pass the bearer header through stdin, keeping it out of curl arguments.
    response="$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
        curl --disable --config - --silent --show-error --globoff --proto '=https' \
            --connect-timeout 5 --max-time 10 --max-filesize 65536 --write-out '\n%{http_code}' \
            --request "$method" "$@" --url "$url")" || fail "$method failed for $label"
    status="${response##*$'\n'}"
    [[ "$response" == *$'\n'* && "$status" =~ ^[0-9]{3}$ ]] || fail "invalid HTTP status for $label"
    [ "$status" = "$expected_status" ] || fail "$method returned HTTP $status for $label (expected $expected_status)"
    printf '%s' "${response%$'\n'*}"
}

http_operation() {
    local method="$1" url="$2" token="$3" id="$4" response
    shift 4
    response="$(http_request "$method" "$url" "$token" 200 "Operation $id" "$@")" || return 1
    jq -cse --arg id "$id" --arg tenant "$tenant" '
        select(length == 1) | .[0] |
        select(type == "object" and .id == $id and .tenant == $tenant and
            .name == "SeatReservation" and (.state == "SUBMITTED" or .state == "COMPLETED"))
    ' 2>/dev/null <<< "$response" || fail "invalid Operation response for $id"
}

exchange_grants() {
    local token="$1" body="$2" expected_status="$3" label="$4"
    http_request POST "$exchange_url" "$token" "$expected_status" "$label" \
        --header 'Content-Type: application/json' --data-binary "$body"
}

expect_exchanged_token() {
    local source_token="$1" body="$2" expected_exp="$3" label="$4" response token claims
    printf 'Checking %s\n' "$label" >&2
    response="$(exchange_grants "$source_token" "$body" 200 "$label")" || return 1
    token="$(jq -rse '
        select(length == 1) | .[0] |
        select(type == "object" and .token_type == "Bearer" and
            (.expires_in | type == "number" and . >= 0 and . == floor)) |
        .access_token | strings
    ' 2>/dev/null <<< "$response")" || fail "invalid token response for $label"
    [[ "$token" =~ ^v4\.public\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?$ ]] || fail "invalid PASETO for $label"
    claims="$(printf '%s\n' "$token" | "$paseto" verify)" || fail "could not verify PASETO for $label"
    jq -e --arg tenant "$tenant" --arg exp "$expected_exp" --argjson request "$body" '
        .sub == $tenant and .exp == $exp and .processor_grants == $request.processor_grants
    ' >/dev/null 2>&1 <<< "$claims" || fail "unexpected PASETO claims for $label"
    printf '%s\n' "$token"
}

expect_exchange_rejection() {
    local token="$1" body="$2" expected_status="$3" expected_error="$4" label="$5" response
    printf 'Checking %s\n' "$label" >&2
    response="$(exchange_grants "$token" "$body" "$expected_status" "$label")" || return 1
    jq -se --arg error "$expected_error" '. == [{error:$error}]' \
        >/dev/null 2>&1 <<< "$response" || fail "unexpected error response for $label"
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
owner_claims="$(printf '%s\n' "$owner_token" | "$paseto" verify)" || fail 'could not verify source PASETO'
owner_exp="$(jq -er '.exp | strings' <<< "$owner_claims")" || fail 'missing source expiration'
shorter_exp="$(jq -er '.exp | fromdateiso8601 - 60 | todateiso8601' <<< "$owner_claims")" ||
    fail 'could not calculate shorter expiration'
grant="$(jq -cn --arg event_id "$event_id" \
    '{SeatReservation:{commands:["get_event","reserve_seats"],event_id:$event_id}}')"
exchange_body="$(jq -cn --argjson grant "$grant" '{processor_grants:$grant}')"
shorter_body="$(jq -c --arg exp "$shorter_exp" '.exp = $exp' <<< "$exchange_body")"
equal_body="$(jq -c --arg exp "$owner_exp" '.exp = $exp' <<< "$exchange_body")"

reservation_token="$(expect_exchanged_token "$owner_token" "$exchange_body" "$owner_exp" 'exchange with inherited expiration')"
expect_exchanged_token "$owner_token" "$shorter_body" "$shorter_exp" 'exchange with shorter expiration' >/dev/null
expect_exchange_rejection "$owner_token" "$equal_body" 400 bad_request 'exchange with equal expiration'
expect_exchange_rejection "$reservation_token" "$exchange_body" 403 access_denied 'exchange of a restricted token'

printf 'Creating Event %s\n' "$event_id" >&2
sale_now="$(date +%s)"
sale_start=$((sale_now - 60))
sale_end=$((sale_now + 3600))
create_body="$(jq -cn --argjson start "$sale_start" --argjson end "$sale_end" '
    {command:"create_event",classes:{general:2},timeout_seconds:300,
        description:"Seat grants scenario",sale_starts_at:$start,sale_ends_at:$end}' )"
created="$(submit_and_wait "$event_id" "$owner_token" "$create_body")"
expect_success "$event_id" "$created"
jq -e --arg event_id "$event_id" '.result.payload == {event_id:$event_id}' \
    >/dev/null <<< "$created" || fail "invalid creation Result for Event $event_id"
unset owner_token

details_operation_id="$(new_uuid)" || fail 'could not generate Event details Operation UUID'
details_body="$(jq -cn --arg event_id "$event_id" '{command:"get_event",event_id:$event_id}')"
printf 'Reading Event %s (Operation %s)\n' "$event_id" "$details_operation_id" >&2
details="$(submit_and_wait "$details_operation_id" "$reservation_token" "$details_body")"
expect_success "$details_operation_id" "$details"
jq -e --arg event_id "$event_id" --argjson start "$sale_start" --argjson end "$sale_end" '
    .result.payload as $payload | ($payload.created_at | type == "number" and . >= 0) and
    $payload == {event_id:$event_id,state:"ready",timeout_seconds:300,classes:{general:2},
        description:"Seat grants scenario",created_at:$payload.created_at,sale_starts_at:$start,sale_ends_at:$end}
' >/dev/null <<< "$details" || fail "invalid Event details Result for Operation $details_operation_id"

reservation_operation_id="$(new_uuid)" || fail 'could not generate reservation Operation UUID'
reserve_body="$(jq -cn --arg event_id "$event_id" \
    '{command:"reserve_seats",event_id:$event_id,class:"general",quantity:1}')"
printf 'Reserving one seat on Event %s (Operation %s)\n' "$event_id" "$reservation_operation_id" >&2
reserved="$(submit_and_wait "$reservation_operation_id" "$reservation_token" "$reserve_body")"
expect_success "$reservation_operation_id" "$reserved"
reservation="$(jq -ce --arg event_id "$event_id" '
    . as $operation | .result.payload |
    select(.event_id == $event_id and .class == "general" and .quantity == 1 and
        (.reservation_id | type == "string" and length == 36 and
            test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") and
            . != "00000000-0000-0000-0000-000000000000" and
            . != "ffffffff-ffff-ffff-ffff-ffffffffffff")) |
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
