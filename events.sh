#!/usr/bin/env bash
set -euo pipefail

profile="${AWS_PROFILE:-${AWS_DEFAULT_PROFILE:-${PROFILE:-}}}"
region="${AWS_REGION:-${AWS_DEFAULT_REGION:-${REGION:-ca-central-1}}}"
stack_name="${STACK_NAME:-aws-lambda-zig-demo}"
explicit_profile=false
operations_api_url=

fail() { printf 'events: %s\n' "$1" >&2; exit 2; }
new_uuid() {
    local hex variant
    hex="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    [ "${#hex}" -eq 32 ] || fail 'could not generate Operation UUID'
    variant="$(printf '%x' "$(( (16#${hex:16:1} & 3) | 8 ))")"
    printf '%s\n' "${hex:0:8}-${hex:8:4}-4${hex:13:3}-$variant${hex:17:3}-${hex:20:12}"
}
usage() {
    cat <<'USAGE'
Usage:
  events.sh [--profile PROFILE] [--region REGION] [--stack-name STACK] [--api-url URL]
            <command>
  events.sh create --class TAG=COUNT [--class TAG=COUNT ...]
                   --description TEXT --sale-starts-at UNIX_SECONDS --sale-ends-at UNIX_SECONDS
                   [--timeout-seconds SECONDS] [--event-id UUID]
  events.sh read --tenant TENANT --event-id UUID
  events.sh get_event --event-id UUID
  events.sh get_events
  events.sh check_seats --event-id UUID
  events.sh reserve_seat --event-id UUID --class TAG --quantity COUNT
  events.sh confirm_seats --event-id UUID --reservation-id ID

Commands:
  create
    Requires explicit seat classes and counts, a description, UTC sale timestamps
    in Unix seconds, and PASETO_TOKEN. No stdin JSON.
    Submits a SeatReservation create_event Operation to POST /operations at OperationsApiUrl.
    The verified token supplies the tenant; processors allocate the ledger
    and native IDs. Output is the submitted Operation, not readiness evidence.

    Use --event-id to retry the same creation; otherwise a fresh UUID is
    generated. Reservation timeout defaults to 300 seconds. Counts and
    timeout are positive u32.

  read
    Returns persisted Event metadata directly from DynamoDB.
    Uses the prebuilt zig-out/bin/events.
    Requires explicit --tenant and --event-id.
    AWS credentials authorize metadata reads.

  get_event
    Returns public details for --event-id through a SeatReservation Operation.
    PASETO_TOKEN supplies the tenant.

  get_events
    Lists up to 100 public Event details in descending ledger order.
    Takes no command options and requires PASETO_TOKEN without Processor Grants.

  check_seats
    Requires --event-id and PASETO_TOKEN, which supplies the tenant.
    Any --tenant value supplied to check_seats is ignored.

  reserve_seat
    Requires --event-id, one --class tag, a positive u32 --quantity, and
    PASETO_TOKEN. Submits reserve_seats to create a timed hold.
    Tenant overrides are rejected; the verified token supplies the tenant.

  confirm_seats
    Requires --event-id, --reservation-id and PASETO_TOKEN.
    Confirms the full hold returned by reserve_seat.
    Reservation IDs are decimal strings from 1 through
    340282366920938463463374607431768211454, without leading zeros.
    Tenant overrides are rejected; the verified token supplies the tenant.

Operation output:
  Event details, lists, checks, reservations and confirmations submit a fresh
  Operation, then query every second until COMPLETED. Polling has no overall
  limit and requires no host binary.

  Each query prints its Operation; the final one includes its SUCCESS or
  FAILURE result. Either terminal result exits 0.

  Uncertain requests are not automatically resubmitted. HTTP/configuration
  errors exit 2 and report the Operation UUID when available.

HTTP endpoint:
  --api-url URL selects an existing HTTPS origin instead of OperationsApiUrl
  for processor commands. Supply it before the command. The origin must
  map to the selected stack's API and stage at the root. The read command uses
  DynamoDB directly and rejects this option.

AWS configuration:
  Options override the environment. Selection order:
    Profile: AWS_PROFILE, AWS_DEFAULT_PROFILE, PROFILE, AWS CLI default chain.
    Region:  AWS_REGION, AWS_DEFAULT_REGION, REGION, ca-central-1.
    Stack:   STACK_NAME, aws-lambda-zig-demo.

  An inherited profile preserves environment credentials; --profile explicitly
  selects it. Failed credential export for an SSO profile triggers one SSO
  login and export retry. Complete browser sign-in if prompted; login
  instructions go to stderr.
USAGE
}

while [ "$#" -gt 0 ]; do
    option="$1"
    case "$option" in
        --help|-h|help) usage; exit 0 ;;
        --profile|--region|--stack-name|--api-url)
            [ "$#" -ge 2 ] && [[ "$2" != --* && "$2" != -h ]] ||
                fail 'missing wrapper option value'
            value="$2"; shift 2 ;;
        --profile=*|--region=*|--stack-name=*|--api-url=*)
            value="${option#*=}"; option="${option%%=*}"; shift ;;
        create|read|get_event|get_events|check_seats|reserve_seat|confirm_seats) break ;;
        *) fail 'invalid invocation; use --help' ;;
    esac
    [ -n "$value" ] || fail 'wrapper option values must be nonempty'
    case "$option" in
        --profile) profile="$value"; explicit_profile=true ;;
        --region) region="$value" ;;
        --stack-name) stack_name="$value" ;;
        --api-url) operations_api_url="$value" ;;
    esac
done
[ "$#" -gt 0 ] || fail 'missing command; use --help'
command_name="$1"; shift
if [ "$#" -eq 1 ]; then
    case "$1" in --help|-h|help) usage; exit 0 ;; esac
fi
[[ -z "$profile" || "$profile" =~ [^[:space:]] ]] &&
    [[ "$region" =~ [^[:space:]] && "$stack_name" =~ [^[:space:]] ]] ||
    fail 'invalid wrapper configuration'
command -v jq >/dev/null 2>&1 || fail 'missing required command: jq'
if [ -n "$operations_api_url" ]; then
    [ "$command_name" != read ] || fail '--api-url is only supported for HTTP commands'
    printf '%s' "$operations_api_url" | jq -Rse \
        'test("\\Ahttps://(\\[[0-9a-fA-F:.]+\\]|[^/?#@:[:space:]]+)(:[0-9]+)?/?\\z")' \
        >/dev/null 2>&1 || fail '--api-url must be an HTTPS origin without a path, query, credentials, or fragment'
fi

event_id= tenant= timeout_seconds=300 classes='{}' class_count=0 seat_class= quantity= reservation_id=
description= sale_starts_at= sale_ends_at=
if [ "$command_name" = get_events ] && [ "$#" -ne 0 ]; then
    fail 'get_events takes no command options'
fi
while [ "$#" -gt 0 ]; do
    option="$1"
    case "$command_name:$option" in
        *:--event-id|*:--tenant|*:--timeout-seconds|*:--quantity|*:--reservation-id|\
        create:--description|create:--sale-starts-at|create:--sale-ends-at|\
        create:--class|reserve_seat:--class)
            [ "$#" -ge 2 ] && [[ "$2" != --* && "$2" != -h ]] ||
                fail 'missing command option value'
            value="$2"; shift 2 ;;
        *:--event-id=*|*:--tenant=*|*:--timeout-seconds=*|*:--quantity=*|*:--reservation-id=*|\
        create:--description=*|create:--sale-starts-at=*|create:--sale-ends-at=*|\
        create:--class=*|reserve_seat:--class=*)
            value="${option#*=}"; option="${option%%=*}"; shift ;;
        *) fail 'invalid command option; use --help' ;;
    esac
    [ -n "$value" ] || fail 'command option values must be nonempty'
    case "$option" in
        --event-id)
            [ -z "$event_id" ] || fail 'duplicate event ID'
            [[ "$value" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
                fail 'event ID must be a canonical UUID'
            event_id="$value" ;;
        --tenant)
            if [ "$command_name" = check_seats ]; then continue; fi
            [ "$command_name" = read ] && [ -z "$tenant" ] ||
                fail '--tenant is accepted once for read only'
            tenant="$value"
            printf '%s' "$tenant" | jq -Rse 'utf8bytelength >= 1 and utf8bytelength <= 64' \
                >/dev/null || fail 'tenant must contain 1-64 UTF-8 bytes' ;;
        --timeout-seconds)
            [ "$command_name" = create ] || fail '--timeout-seconds requires create'
            timeout_seconds="$value" ;;
        --description)
            [ -z "$description" ] || fail 'duplicate description'
            description="$value" ;;
        --sale-starts-at)
            [ -z "$sale_starts_at" ] || fail 'duplicate sale start'
            sale_starts_at="$value" ;;
        --sale-ends-at)
            [ -z "$sale_ends_at" ] || fail 'duplicate sale end'
            sale_ends_at="$value" ;;
        --quantity)
            [ "$command_name" = reserve_seat ] && [ -z "$quantity" ] ||
                fail '--quantity is accepted once for reserve_seat only'
            [[ "$value" =~ ^[0-9]+$ ]] &&
                jq -en --arg n "$value" '$n|tonumber|. >= 1 and . <= 4294967295' \
                    >/dev/null 2>&1 || fail 'quantity must be a positive u32 integer'
            quantity="$value" ;;
        --reservation-id)
            [ "$command_name" = confirm_seats ] && [ -z "$reservation_id" ] ||
                fail '--reservation-id is accepted once for confirm_seats only'
            # Compare decimal strings to retain the full u128 range without rounding.
            [[ "$value" =~ ^[1-9][0-9]*$ ]] &&
                jq -en --arg id "$value" '$id | length < 39 or
                    (length == 39 and . <= "340282366920938463463374607431768211454")' \
                    >/dev/null 2>&1 || fail 'reservation ID must be a canonical decimal string from 1 through 2^128-2'
            reservation_id="$value" ;;
        --class)
            if [ "$command_name" = reserve_seat ]; then
                [ -z "$seat_class" ] || fail "$command_name accepts exactly one --class tag"
                seat_class="$(jq -ern --arg tag "$value" '
                    $tag | select(utf8bytelength >= 1 and utf8bytelength <= 54 and
                        (explode|all(. > 31 and (. < 127 or . > 159))) and
                        . != "capacity" and . != "allocation")
                ' 2>/dev/null)" || fail 'invalid seat class tag'
                # Reject invalid UTF-8 rather than accepting jq replacement characters.
                [ "$seat_class" = "$value" ] || fail 'invalid seat class tag'
                continue
            fi
            [[ "$value" == *=* ]] || fail 'class must be TAG=COUNT'
            tag="${value%=*}" count="${value##*=}"
            [[ "$count" =~ ^[0-9]+$ ]] || fail 'seat counts must be positive u32 integers'
            class_count=$((class_count + 1))
            [ "$class_count" -le 31 ] || fail 'create accepts at most 31 classes'
            classes="$(printf '%s' "$classes" | jq -ce --arg tag "$tag" --arg n "$count" '
                ($n|tonumber) as $count
                | if ($tag|utf8bytelength) >= 1 and ($tag|utf8bytelength) <= 54 and
                    ($tag|explode|all(. > 31 and (. < 127 or . > 159))) and
                    $tag != "capacity" and $tag != "allocation" and (has($tag)|not) and
                    $count >= 1 and $count <= 4294967295
                  then . + {($tag):$count} else error("invalid class") end
            ' 2>/dev/null)" || fail 'invalid or duplicate class; use a valid tag and positive u32 count' ;;
    esac
done

owner_token="${PASETO_TOKEN:-}"
unset PASETO_TOKEN PASETO_FOREIGN_TOKEN PASETO_PRIVATE_KEY
root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$command_name" = create ]; then
    [ "$class_count" -gt 0 ] || fail 'create requires at least one --class TAG=COUNT'
    if [ -z "$description" ] || [ -z "$sale_starts_at" ] || [ -z "$sale_ends_at" ]; then
        fail 'create requires --description, --sale-starts-at and --sale-ends-at'
    fi
    # The suffix preserves trailing newlines during the UTF-8 round trip.
    description_check="$(jq -jen --arg text "$description" \
        '$text | select(utf8bytelength <= 512) + "."')" &&
        [ "$description_check" = "$description." ] || fail 'description must contain 1-512 UTF-8 bytes'
    [[ "$sale_starts_at" =~ ^[0-9]+$ && "$sale_ends_at" =~ ^[0-9]+$ ]] &&
        jq -en --arg start "$sale_starts_at" --arg end "$sale_ends_at" '
            ($start|tonumber) < ($end|tonumber) and ($end|tonumber) <= 9007199254740991
        ' >/dev/null 2>&1 || fail 'sale timestamps must be ordered nonnegative Unix seconds'
    [[ "$timeout_seconds" =~ ^[0-9]+$ ]] &&
        jq -en --arg n "$timeout_seconds" '$n|tonumber|. >= 1 and . <= 4294967295' \
            >/dev/null 2>&1 || fail 'timeout must be a positive u32 integer'
    if [ -z "$event_id" ]; then
        event_id="$(new_uuid)"
    fi
    operation_id="$event_id"
    request="$(jq -cn --arg id "$event_id" --argjson classes "$classes" \
        --arg timeout "$timeout_seconds" --arg description "$description" \
        --arg start "$sale_starts_at" --arg end "$sale_ends_at" \
        '{id:$id,name:"SeatReservation",body:{command:"create_event",classes:$classes,
            timeout_seconds:($timeout|tonumber),description:$description,
            sale_starts_at:($start|tonumber),sale_ends_at:($end|tonumber)}}')"
else
    if [ "$command_name" = read ]; then
        [ -n "$tenant" ] && [ -n "$event_id" ] || fail 'read requires --tenant and --event-id'
        [ -x "$root/zig-out/bin/events" ] || fail 'missing executable: run zig build build-events first'
    else
        if [ "$command_name" != get_events ]; then
            [ -n "$event_id" ] || fail "$command_name requires --event-id"
        fi
        if [ "$command_name" = reserve_seat ]; then
            [ -n "$seat_class" ] && [ -n "$quantity" ] ||
                fail 'reserve_seat requires --class and --quantity'
        elif [ "$command_name" = confirm_seats ]; then
            [ -n "$reservation_id" ] || fail 'confirm_seats requires --reservation-id'
        fi
        operation_id="$(new_uuid)"
        if [ "$command_name" = reserve_seat ]; then
            request="$(jq -cn --arg id "$operation_id" --arg event "$event_id" \
                --arg class "$seat_class" --arg n "$quantity" \
                '{id:$id,name:"SeatReservation",body:{command:"reserve_seats",event_id:$event,
                    class:$class,quantity:($n|tonumber)}}')"
        elif [ "$command_name" = confirm_seats ]; then
            request="$(jq -cn --arg id "$operation_id" --arg event "$event_id" \
                --arg pending "$reservation_id" \
                '{id:$id,name:"SeatReservation",body:{command:"confirm_seats",event_id:$event,
                    pending_id:$pending}}')"
        elif [ "$command_name" = get_events ]; then
            request="$(jq -cn --arg id "$operation_id" \
                '{id:$id,name:"SeatReservation",body:{command:"get_events"}}')"
        else
            request="$(jq -cn --arg id "$operation_id" --arg event "$event_id" \
                --arg command "$command_name" \
                '{id:$id,name:"SeatReservation",body:{command:$command,event_id:$event}}')"
        fi
    fi
fi
if [ "$command_name" != read ]; then
    [[ "$owner_token" =~ ^v4\.public\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?$ &&
        "${#owner_token}" -le 16384 ]] || fail 'PASETO_TOKEN must be a v4.public token'
    command -v curl >/dev/null 2>&1 || fail 'missing required command: curl'
fi
command -v aws >/dev/null 2>&1 || fail 'missing required command: aws'
aws_run() {
    if [ "$explicit_profile" = true ]; then
        aws "$@" --profile "$profile" --no-cli-pager --cli-connect-timeout 5 --cli-read-timeout 10
    else
        aws "$@" --no-cli-pager --cli-connect-timeout 5 --cli-read-timeout 10
    fi
}

# Let AWS resolve inherited credentials before exporting them for the host SDK.
[ -z "$profile" ] || export AWS_PROFILE="$profile"
unset AWS_DEFAULT_PROFILE
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region" AWS_EC2_METADATA_DISABLED=true
if ! credentials="$(aws_run configure export-credentials --format process 2>/dev/null)"; then
    sso_configuration="$(aws_run configure get sso_session 2>/dev/null || true)"
    if [ -z "$sso_configuration" ]; then
        sso_configuration="$(aws_run configure get sso_start_url 2>/dev/null || true)"
    fi
    [ -n "$sso_configuration" ] ||
        fail 'AWS credential export failed; authenticate the selected identity'
    printf 'events: AWS credentials unavailable; signing in with AWS SSO\n' >&2
    aws_run sso login >&2 || fail 'AWS SSO login failed; authenticate the selected identity'
    credentials="$(aws_run configure export-credentials --format process 2>/dev/null)" ||
        fail 'AWS credential export failed after SSO login; authenticate the selected identity'
    unset sso_configuration
fi
printf '%s' "$credentials" | jq -e 'type == "object" and
    all(.AccessKeyId,.SecretAccessKey; type == "string" and length > 0) and
    (.SessionToken == null or (.SessionToken|type == "string"))' >/dev/null 2>&1 ||
    fail 'AWS credential export omitted credentials'
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN
export AWS_ACCESS_KEY_ID="$(printf '%s' "$credentials" | jq -r .AccessKeyId)"
export AWS_SECRET_ACCESS_KEY="$(printf '%s' "$credentials" | jq -r .SecretAccessKey)"
session_token="$(printf '%s' "$credentials" | jq -r '.SessionToken // empty')"
[ -z "$session_token" ] || export AWS_SESSION_TOKEN="$session_token"
unset credentials session_token

if [ "$command_name" = read ]; then
    events_table="$(aws_run cloudformation describe-stack-resource \
        --stack-name "$stack_name" --logical-resource-id SeatEventsTable \
        --query StackResourceDetail.PhysicalResourceId --output text --region "$region" 2>/dev/null)" ||
        fail 'failed to resolve SeatEventsTable from the selected stack'
    [ -n "$events_table" ] && [ "$events_table" != None ] ||
        fail 'selected stack has no SeatEventsTable resource'
    export EVENTS_TABLE_NAME="$events_table"
    exec "$root/zig-out/bin/events" read --tenant "$tenant" --event-id "$event_id"
fi

stack_url() {
    local key="$1" url
    url="$(aws_run cloudformation describe-stacks --stack-name "$stack_name" \
        --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue | [0]" \
        --output text --region "$region" 2>/dev/null)" ||
        fail "failed to resolve $key from the selected stack"
    printf '%s' "$url" | jq -Rse \
        'test("^https://(\\[[0-9a-fA-F:.]+\\]|[^/?#@:[:space:]]+)(:[0-9]+)?/?$")' \
        >/dev/null || fail "selected stack has no valid $key output"
    printf '%s\n' "$url"
}

expected_tenant=null
http_operation() {
    local method="$1" url="$2" body="${3:-}" response status max_response_size=65536
    if [ "$command_name" = get_events ] && [ "$method" = GET ]; then
        # Match operation.output_size_max (Result, Body, and Operation fields).
        max_response_size=104448
    fi
    # Keep the bearer token out of process arguments and temporary files.
    response="$(
        {
            printf 'url = %s\n' "$(printf '%s' "$url" | jq -Rs .)"
            printf 'request = "%s"\nsilent\nshow-error\nconnect-timeout = 5\nmax-time = 30\n' "$method"
            printf 'max-filesize = %s\nproto = "=https"\nwrite-out = "\\n%%{http_code}"\n' \
                "$max_response_size"
            printf 'header = %s\n' "$(printf 'Authorization: Bearer %s' "$owner_token" | jq -Rs .)"
            if [ -n "$body" ]; then
                printf 'header = "Content-Type: application/json"\ndata = %s\n' \
                    "$(printf '%s' "$body" | jq -Rs .)"
            fi
        } | curl --disable --config - 2>/dev/null
    )" || {
        if [ "$command_name" = create ]; then
            fail "creation request failed; retry with --event-id $event_id and the same classes and timeout"
        fi
        fail "$method request failed for Operation $operation_id"
    }
    [[ "$response" == *$'\n'* ]] || fail "invalid $method response for Operation $operation_id"
    status="${response##*$'\n'}"
    [[ "$status" =~ ^[0-9]{3}$ ]] || fail "invalid $method HTTP status for Operation $operation_id"
    if [ "$status" != 200 ]; then
        if [ "$command_name" = create ]; then
            fail "intake returned HTTP $status for Operation $operation_id; retry with the same ID and configuration"
        fi
        fail "$method returned HTTP $status for Operation $operation_id"
    fi
    printf '%s' "${response%$'\n'*}" | jq -cse --arg id "$operation_id" \
        --argjson tenant "$expected_tenant" --arg command "$command_name" '
        (if length == 1 then .[0] else error("expected one Operation") end) |
        if type == "object" and .id == $id and .name == "SeatReservation" and
            (.state == "SUBMITTED" or .state == "COMPLETED") and
            (.tenant|type == "string" and utf8bytelength >= 1 and utf8bytelength <= 64) and
            ($tenant == null or .tenant == $tenant) and
            ($command == "create" or
                (if .state == "COMPLETED" then
                    (.result|type == "object" and
                        (.type == "SUCCESS" or .type == "FAILURE") and .payload != null)
                 else true end))
        then . else error("invalid Operation") end
    ' 2>/dev/null || fail "invalid $method Operation response for $operation_id"
}

if [ -z "$operations_api_url" ]; then
    operations_api_url="$(stack_url OperationsApiUrl)"
fi
intake_url="${operations_api_url%/}/operations"
if [ "$command_name" = create ]; then
    http_operation POST "$intake_url" "$request"
    exit 0
fi

# Both routes use the validated origin resolved before submitting work.
query_url="$intake_url"
operation="$(http_operation POST "$intake_url" "$request")"
# The authenticated handler supplies the tenant; preserve its exact JSON string.
expected_tenant="$(printf '%s' "$operation" | jq -c .tenant)"
while :; do
    operation="$(http_operation GET "${query_url%/}/$operation_id")"
    printf '%s\n' "$operation"
    if [ "$(printf '%s' "$operation" | jq -r .state)" = COMPLETED ]; then
        exit 0
    fi
    sleep 1
done
