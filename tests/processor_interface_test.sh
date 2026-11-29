#!/usr/bin/env bash
set -euo pipefail
REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/processor-interface-test.XXXXXX")"
trap 'rm -rf -- "$TEST_DIR"' EXIT
mkdir "$TEST_DIR/bin"
cat >"$TEST_DIR/bin/aws" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$AWS_CALLS"
case "$1:$2:${MOCK_AUTHENTICATION_LOGS:-}" in
    cloudformation:describe-stacks:1|cloudformation:describe-stacks:missing|cloudformation:describe-stacks:denied)
        printf '%s\n' 'fixture-authentication-lambda'
        ;;
    logs:filter-log-events:1)
        printf '%s\n' '[{"timestamp":1234,"eventId":"auth-log-1","message":"Authentication invocation"}]'
        ;;
    logs:filter-log-events:missing)
        printf '%s\n' 'aws: [ERROR]: An error occurred (ResourceNotFoundException) when calling the FilterLogEvents operation: The specified log group does not exist.' >&2
        exit 254
        ;;
    logs:filter-log-events:denied)
        printf '%s\n' 'aws: [ERROR]: An error occurred (AccessDeniedException) when calling the FilterLogEvents operation: Access denied.' >&2
        exit 254
        ;;
    *) exit 99 ;;
esac
MOCK
chmod +x "$TEST_DIR/bin/aws"
export PATH="$TEST_DIR/bin:$PATH" AWS_CALLS="$TEST_DIR/aws-calls"
: >"$AWS_CALLS"
fail_test() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
contains() { case "$1" in *"$2"*) ;; *) fail_test "missing: $2" ;; esac; }

for helper in deploy.sh wireguard-gateway-setup.sh; do
    for processor in execution completion; do
        replacement=tiger-beetle-processor
        retired_env=EXECUTION_FUNCTION_NAME
        replacement_env=TIGER_BEETLE_PROCESSOR_NAME
        if [ "$processor" = completion ]; then
            replacement=tiger-beetle-completion-processor
            retired_env=COMPLETION_FUNCTION_NAME
            replacement_env=TIGER_BEETLE_COMPLETION_PROCESSOR_NAME
        fi
        for form in separate equals; do
            args=("--$processor-function-name" old-name)
            if [ "$form" = equals ]; then args=("--$processor-function-name=old-name"); fi
            if output="$(bash "$REPOSITORY_ROOT/$helper" "${args[@]}" 2>&1)"; then
                fail_test "$helper accepted a retired flag"
            fi
            contains "$output" "use --$replacement-name"
        done
        for value in old-name ''; do
            if output="$(env "$retired_env=$value" bash "$REPOSITORY_ROOT/$helper" --dry-run 2>&1)"; then
                fail_test "$helper accepted retired environment override"
            fi
            contains "$output" "use $replacement_env"
        done
    done
    if output="$(env COMPLETION_PROCESSOR_NAME=old-name bash "$REPOSITORY_ROOT/$helper" --dry-run 2>&1)"; then
        fail_test "$helper accepted the former completion processor environment name"
    fi
    contains "$output" 'use TIGER_BEETLE_COMPLETION_PROCESSOR_NAME'
    if output="$(bash "$REPOSITORY_ROOT/$helper" --completion-processor-name old-name 2>&1)"; then
        fail_test "$helper accepted the former completion processor flag"
    fi
    contains "$output" 'use --tiger-beetle-completion-processor-name'
    output="$(bash "$REPOSITORY_ROOT/$helper" --help)"
    contains "$output" '--tiger-beetle-processor-name'
    contains "$output" '--tiger-beetle-completion-processor-name'
done
for selector in execution completion; do
    if output="$(bash "$REPOSITORY_ROOT/lambda_logs.sh" "$selector" 2>&1)"; then
        fail_test "retired log selector accepted"
    fi
    contains "$output" 'is retired; use'
done
[ ! -s "$AWS_CALLS" ] || fail_test "retired interfaces contacted AWS"

# Exercise both shared-parser forms as forwarded by the WireGuard entrypoint.
source "$REPOSITORY_ROOT/wireguard-gateway-setup.sh"
parse_wireguard_options --tiger-beetle-processor-name custom-tb --tiger-beetle-completion-processor-name custom-completion
parse_deployment_options "${COMMON_DEPLOYMENT_ARGS[@]}"
[ "$TIGER_BEETLE_PROCESSOR_NAME" = custom-tb ] && [ "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" = custom-completion ] ||
    fail_test "WireGuard did not forward separate processor arguments"
parse_wireguard_options --tiger-beetle-processor-name=equal-tb --tiger-beetle-completion-processor-name=equal-completion
parse_deployment_options "${COMMON_DEPLOYMENT_ARGS[@]}"
[ "$TIGER_BEETLE_PROCESSOR_NAME" = equal-tb ] && [ "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" = equal-completion ] ||
    fail_test "WireGuard did not forward equals processor arguments"
parse_wireguard_options --seat-reservation-processor-name chosen-seat \
    --seat-reservation-completion-processor-name chosen-seat-completion \
    --existing-ledger-counter-table-name shared-ledgers --ledger-counter-id sequence.B
parse_deployment_options "${COMMON_DEPLOYMENT_ARGS[@]}"
[ "$SEAT_RESERVATION_PROCESSOR_NAME" = chosen-seat ] &&
    [ "$SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME" = chosen-seat-completion ] &&
    [ "$EXISTING_LEDGER_COUNTER_TABLE_NAME" = shared-ledgers ] &&
    [ "$LEDGER_COUNTER_ID" = sequence.B ] ||
    fail_test "WireGuard did not forward seat configuration"

# Keep override argument boundaries intact, including synthetic values with spaces.
for overrides in empty populated; do
    output="$(env TIGER_BEETLE_PROCESSOR_NAME=env-tb TIGER_BEETLE_COMPLETION_PROCESSOR_NAME=env-completion \
        GITHUB_OAUTH_CALLBACK_URL= GITHUB_BROWSER_REDIRECT_URIS= OPERATIONS_BROWSER_ORIGINS= \
        bash -c '
            source "$1/deploy.sh"
            if [ "$2" = populated ]; then
                DEPLOYMENT_PARAMETER_OVERRIDES=(
                    "EnableWireGuardGateway=true"
                    "WireGuardPrivateKeyParameterName=/fixture path/with spaces"
                    "WireGuardGatewayPublicKey=fixture+key="
                )
            fi
            build_sam_parameter_overrides
            printf "ArgumentCount=%s\n" "${#SAM_PARAMETER_OVERRIDES[@]}"
            printf "%s\n" "${SAM_PARAMETER_OVERRIDES[@]}"
        ' bash "$REPOSITORY_ROOT" "$overrides")"
    contains "$output" 'TigerBeetleProcessorName=env-tb'
    contains "$output" 'TigerBeetleCompletionProcessorName=env-completion'
    if [ "$overrides" = empty ]; then
        contains "$output" 'ArgumentCount=18'
    else
        contains "$output" 'ArgumentCount=21'
        contains "$output" $'EnableWireGuardGateway=true\nWireGuardPrivateKeyParameterName=/fixture path/with spaces\nWireGuardGatewayPublicKey=fixture+key='
    fi
done

# A deliberately failing lookup checks the selected output key without writing
# any downloaded logs or issuing a CloudWatch request.
for selector in tiger-beetle-processor tiger-beetle-completion-processor; do
    : >"$AWS_CALLS"
    if output="$(bash "$REPOSITORY_ROOT/lambda_logs.sh" "$selector" 2>&1)"; then
        fail_test "failed stack lookup unexpectedly succeeded"
    fi
    key=TigerBeetleProcessorName
    if [ "$selector" = tiger-beetle-completion-processor ]; then key=TigerBeetleCompletionProcessorName; fi
    contains "$(cat "$AWS_CALLS")" "OutputKey=='$key'"
done

# Run the downloader in the fixture directory so it can write its normal log file.
cp "$REPOSITORY_ROOT/lambda_logs.sh" "$TEST_DIR/lambda_logs.sh"
output="$(bash "$TEST_DIR/lambda_logs.sh" --help)"
contains "$output" '|authentication'
auth_log="$TEST_DIR/fixture-authentication-lambda.log"
if ! output="$(MOCK_AUTHENTICATION_LOGS=missing bash "$TEST_DIR/lambda_logs.sh" authentication 2>&1)"; then
    fail_test "missing Authentication log group failed: $output"
fi
contains "$output" 'No log group found for fixture-authentication-lambda'
[ ! -e "$auth_log" ] || fail_test 'missing Authentication log group created a local log'

: >"$AWS_CALLS"
MOCK_AUTHENTICATION_LOGS=1 bash "$TEST_DIR/lambda_logs.sh" authentication >/dev/null
calls="$(cat "$AWS_CALLS")"
contains "$calls" "OutputKey=='AuthenticationFunctionName'"
contains "$calls" 'logs filter-log-events --log-group-name /aws/lambda/fixture-authentication-lambda --start-time 0'
expected_auth_log='1970-01-01T00:00:01.234 Authentication invocation'
[ "$(cat "$auth_log")" = "$expected_auth_log" ] ||
    fail_test "Authentication log was not written to the deployed function's log file"

if output="$(MOCK_AUTHENTICATION_LOGS=denied bash "$TEST_DIR/lambda_logs.sh" authentication 2>&1)"; then
    fail_test 'CloudWatch access denial unexpectedly succeeded'
fi
contains "$output" '(AccessDeniedException)'
case "$output" in *'aws sso login'*) fail_test 'CloudWatch access denial suggested refreshing SSO' ;; esac
[ "$(cat "$auth_log")" = "$expected_auth_log" ] || fail_test 'CloudWatch access denial changed the local log'

printf 'PASS: processor interface regression tests\n'
